defmodule KilnCMSWeb.FederationController do
  @moduledoc """
  The public ActivityPub surface: WebFinger, the actor document, the outbox,
  the followers collection, and the inbox (#491).

  **Every route 404s when federation is off** — for the deployment or for the
  site. That is the `KilnCMSWeb.Plugs.ApiDocs` and billing-webhook posture: a
  404 is what any unrouted path answers, so an instance that does not federate
  is indistinguishable from one built without the feature. A 403 would confirm
  the route exists and is merely closed, which is the one bit of information a
  disabled endpoint should not volunteer.

  Responses are served with `send_resp/3` and an explicit
  `application/activity+json` content type rather than through `json/2`: the
  MIME type is not one Phoenix negotiates, and registering it would be a
  compile-time change to the `mime` application for a header this can just set.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Federation.Activity
  alias KilnCMS.Federation.Actor
  alias KilnCMS.Federation.Follower
  alias KilnCMS.Federation.Inbox
  alias KilnCMSWeb.Params
  alias KilnCMSWeb.Tenant

  require Logger

  # The outbox is a single page in phase 1. Bounded for the same reason the feed
  # is: a client that ignores paging should not be able to make a site serialize
  # its whole archive.
  @outbox_limit 40

  # Discovery documents change when an admin edits federation settings, which is
  # rare; content-derived ones change on publish. Both are safe for a shared
  # cache to hold briefly, and remote servers fetch them often.
  @discovery_max_age 3600
  @outbox_max_age 300

  # Everything the outbox reads. Deliberately narrow — see `select_fields/1`.
  @base_fields [:id, :title, :slug, :locale, :published_at, :inserted_at, :updated_at]

  @doc "`GET /.well-known/webfinger?resource=acct:<user>@<host>`"
  def webfinger(conn, params) do
    resource = Params.string(params, "resource", "")

    with {:ok, settings} <- site(conn),
         true <- Actor.matches_resource?(settings, resource) do
      send_jrd(conn, Actor.webfinger(settings), @discovery_max_age)
    else
      # An unknown resource is a 404 rather than an empty JRD: WebFinger's own
      # answer for "no such subject" is 404, and an empty document would be read
      # as a malformed record instead.
      _other -> not_found(conn)
    end
  end

  @doc "`GET /actor`"
  def actor(conn, _params) do
    case site(conn) do
      {:ok, settings} ->
        send_activity(conn, Actor.document(settings), @discovery_max_age)

      :error ->
        not_found(conn)
    end
  end

  @doc "`GET /actor/outbox`"
  def outbox(conn, _params) do
    org_id = Tenant.current_org_id(conn)

    with {:ok, settings} <- site(conn),
         identity = Actor.identity(settings),
         {:ok, activities} <- outbox_activities(org_id, identity) do
      send_activity(conn, Activity.outbox(activities, identity), @outbox_max_age)
    else
      _other -> not_found(conn)
    end
  end

  # One read for the page (#3712): each `Create` names the object id its
  # delivery named, suffixed for a document withdrawn and published again. A
  # document whose id is withdrawn and not yet replaced has no `Create` to
  # show: one naming the withdrawn id is one receivers refuse.
  defp outbox_activities(org_id, identity) do
    documents = recent_documents(org_id, identity)

    with {:ok, objects} <-
           KilnCMS.Federation.federated_objects(org_id, Enum.map(documents, & &1.id)) do
      {:ok,
       for document <- documents,
           {:ok, suffix} <- [current_suffix(objects[document.id])] do
         document
         |> Map.put(:object_suffix, suffix)
         |> Activity.create(identity)
       end}
    end
  end

  @doc "`GET /actor/followers`"
  def followers(conn, _params) do
    case site(conn) do
      {:ok, settings} ->
        org_id = Tenant.current_org_id(conn)

        # authorize?: false — an ActivityPub fetch has no actor and `Follower`'s
        # read policy is editor-only. Only the tenant-scoped COUNT leaves here —
        # display data for the public collection, never a follower row.
        count = Follower |> Ash.count!(authorize?: false, tenant: org_id)

        send_activity(
          conn,
          Activity.followers_collection(count, Actor.identity(settings)),
          @outbox_max_age
        )

      :error ->
        not_found(conn)
    end
  end

  @doc """
  `GET /ap/object/:id` and `GET /ap/object/:id/:suffix` — the AS2 object for
  one document.

  Every activity this site delivers carries an object `id` under this path, and
  an id that does not dereference is a broken post on the receiving side:
  Mastodon re-resolves objects on refresh, on thread expansion, and to confirm
  a `Delete`.

  Only published, `:public`, default-locale content of a syndicated type —
  the same set the outbox serves, because an object that federated must stay
  resolvable and one that never did must not become resolvable here.

  And only under the document's **current** object id (#3712): the bare one
  until it is withdrawn and published again, the suffixed one after
  (`KilnCMS.Federation.FederatedObject`). A stale suffix, a suffix on a
  document that has none, the bare id once a suffix is current, and any id
  of a document withdrawn and not yet re-announced all 404 —
  an id that resolved for a withdrawn object would hand back content under a
  URI its receivers have tombstoned.
  """
  def object(conn, %{"id" => id} = params) do
    org_id = Tenant.current_org_id(conn)

    with {:ok, settings} <- site(conn),
         {:ok, suffix} <- requested_suffix(params),
         {:ok, document, descriptor} <- federated_document(conn, id),
         {:ok, objects} <- KilnCMS.Federation.federated_objects(org_id, [document.id]),
         {:ok, ^suffix} <- current_suffix(objects[document.id]) do
      identity = Actor.identity(settings)

      document =
        document
        |> document(descriptor, identity)
        |> Map.put(:object_suffix, suffix)

      send_activity(
        conn,
        Map.put(
          Activity.object(document, identity),
          "@context",
          "https://www.w3.org/ns/activitystreams"
        ),
        @outbox_max_age
      )
    else
      _other -> not_found(conn)
    end
  end

  @doc """
  `POST /actor/inbox`

  202 for anything handled or deliberately ignored, 401 for a request whose
  signature does not check out. Never 5xx on a malformed activity — a remote
  server would retry it for days.
  """
  def inbox(conn, _params) do
    org_id = Tenant.current_org_id(conn)

    with {:ok, settings} <- site(conn),
         {:ok, raw_body} <- raw_body(conn),
         {:ok, activity} <- decode_activity(raw_body),
         :ok <-
           Inbox.handle(
             settings,
             activity,
             conn.req_headers,
             raw_body,
             org_id,
             # Test seam only (#1659): server-side `conn.private`, which no
             # request can set.
             Map.get(conn.private, :kiln_inbox_opts, [])
           ) do
      send_resp(conn, 202, "")
    else
      :error ->
        not_found(conn)

      {:error, %Jason.DecodeError{}} ->
        send_resp(conn, 400, "")

      {:error, :not_an_object} ->
        send_resp(conn, 400, "")

      # The replay store could not record the signature, so a replay cannot be
      # ruled out (#1659). Transient, and the sender's fault is not assumed:
      # 503 is the one answer that makes an honest server retry.
      {:error, :unavailable} ->
        conn
        |> put_resp_header("retry-after", "60")
        |> send_resp(503, "")

      {:error, reason} ->
        Logger.info("Federation inbox refused a request: #{reason}")
        send_resp(conn, 401, "")
    end
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  # The suffix in the URL, if any. Only the canonical form of a non-negative
  # integer: `/0012` is not the id `/12` was minted as, so it does not resolve.
  defp requested_suffix(%{"suffix" => raw}) do
    with {suffix, ""} when suffix >= 0 <- Integer.parse(raw),
         ^raw <- Integer.to_string(suffix) do
      {:ok, suffix}
    else
      _other -> :error
    end
  end

  defp requested_suffix(_params), do: {:ok, nil}

  # The suffix of a document's current object id, from its `FederatedObject`
  # row: `nil` (the bare id) with no row. `:withdrawn` when the current id has
  # been tombstoned and the next `Create` has not minted a new one yet: no id
  # of the document resolves then — the withdrawn one would hand content back
  # under a URI receivers have tombstoned.
  defp current_suffix(nil), do: {:ok, nil}
  defp current_suffix(%{tombstoned_at: %DateTime{}}), do: :withdrawn
  defp current_suffix(%{object_suffix: suffix}), do: {:ok, suffix}

  defp site(conn) do
    conn |> Tenant.current_org_id() |> Inbox.settings()
  end

  # Published, public, default-locale content of types that syndicate — the
  # same set `KilnCMS.Federation` delivers, so the outbox and the timeline agree.
  defp recent_documents(org_id, identity) do
    org_id
    |> KilnCMS.Feeds.syndicated_types()
    |> Enum.flat_map(&type_documents(&1, org_id, identity))
    |> Enum.sort_by(& &1.published_at, {:desc, DateTime})
    |> Enum.take(@outbox_limit)
  end

  defp type_documents(%{resource: nil}, _org_id, _identity), do: []

  defp type_documents(descriptor, org_id, identity) do
    descriptor
    |> KilnCMS.CMS.ContentTypes.list!(
      authorize?: true,
      tenant: org_id,
      query: [
        filter: [audience: :public, locale: KilnCMS.I18n.default_locale()],
        sort: [published_at: :desc],
        limit: @outbox_limit,
        # Without this every entry drags its whole `blocks` union tree and its
        # embedding vector into memory — on an anonymous route. Same reason
        # `FeedController` and `SitemapController` select.
        select: select_fields(descriptor)
      ]
    )
    |> Enum.map(&document(&1, descriptor, identity))
  end

  # Resolved by scanning the syndicated types rather than by a type hint in the
  # URL: the id is minted from the record id alone, deliberately, so that a slug
  # rename does not re-announce the article as a new one.
  defp federated_document(conn, id) do
    org_id = Tenant.current_org_id(conn)

    org_id
    |> KilnCMS.Feeds.syndicated_types()
    |> Enum.reject(&is_nil(&1.resource))
    |> Enum.find_value(:error, fn descriptor ->
      case Ash.get(descriptor.resource, id, authorize?: true, tenant: org_id) do
        {:ok, record} -> resolvable(record, descriptor)
        _other -> nil
      end
    end)
  end

  # `authorize?: true` with no actor already limits this to published content;
  # the audience and locale checks make it the same set the outbox serves.
  defp resolvable(record, descriptor) do
    if Map.get(record, :audience, :public) == :public and
         record.locale == KilnCMS.I18n.default_locale() do
      {:ok, record, descriptor}
    end
  end

  defp select_fields(%{excerpt?: true}), do: @base_fields ++ [:excerpt]
  defp select_fields(_descriptor), do: @base_fields

  # Built from the actor's **pinned** origin, exactly as `AnnounceWorker` does.
  # Using the site's current base URL here would make the outbox and the
  # delivered activities disagree the day a `custom_domain` is added — the very
  # drift pinning the origin exists to prevent.
  defp document(record, descriptor, identity) do
    prefix = KilnCMS.CMS.ContentTypes.public_prefix(descriptor)

    %{
      id: record.id,
      type: to_string(descriptor.type),
      title: record.title,
      url: identity.origin <> "#{prefix}/#{record.slug}",
      summary: Map.get(record, :excerpt),
      published_at: record.published_at || record.inserted_at,
      updated_at: record.updated_at
    }
  end

  # Stashed by `KilnCMSWeb.Plugs.RawBodyReader` in `conn.private`. It must be the
  # exact bytes: the `Digest` header covers them, and a re-encoded parse differs
  # in key order, whitespace and unicode escaping.
  # An activity is a JSON object. `[]` or `1` is valid JSON and nothing the
  # inbox can read a `"type"` from, so it is refused here as malformed.
  defp decode_activity(raw_body) do
    case Jason.decode(raw_body) do
      {:ok, %{} = activity} -> {:ok, activity}
      {:ok, _other} -> {:error, :not_an_object}
      {:error, error} -> {:error, error}
    end
  end

  defp raw_body(conn) do
    case conn.private[:raw_body] do
      body when is_binary(body) -> {:ok, body}
      _other -> {:error, "request body was not captured for signature verification"}
    end
  end

  # The content type is a literal in each of these rather than a parameter: it
  # is never caller-influenced, and writing it once through a variable is
  # indistinguishable from the header-injection shape a scanner is looking for.
  #
  # sobelow_skip ["XSS.SendResp"]
  defp send_activity(conn, document, max_age) do
    conn
    |> put_resp_content_type("application/activity+json")
    |> put_resp_header("cache-control", "public, max-age=#{max_age}")
    |> send_resp(200, Jason.encode!(document))
  end

  # sobelow_skip ["XSS.SendResp"]
  defp send_jrd(conn, document, max_age) do
    conn
    |> put_resp_content_type("application/jrd+json")
    |> put_resp_header("cache-control", "public, max-age=#{max_age}")
    |> send_resp(200, Jason.encode!(document))
  end

  # sobelow_skip ["XSS.SendResp"]
  defp not_found(conn) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(404, ~s({"error":"not_found"}))
  end
end
