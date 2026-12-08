defmodule KilnCMSWeb.ArtifactController do
  @moduledoc """
  Headless delivery of **fired artifacts** (Kiln v2 — decision D9).

  `GET /api/content/:type/:slug?surface=json` serves the immutable, pre-serialized
  output a published document compiled to on publish — read from the artifact
  cache/table via `KilnCMS.Firing.Engine.read/4`, **never** the live block tree.
  This is the v2 headless surface (the raw editable block tree is no longer auto-
  exposed). Surfaces (`KilnCMS.Firing.Surfaces`): `json` (default, structured
  intent), `json_ld` (schema.org graph), `web` (`%{"html" => …}`) and `llm`
  (raw `text/markdown`, #357).

  A published document with no stored artifact yet (the brief window after an
  async publish — perf #201 — or content published before firing shipped) is
  **not** compiled on the request path. Instead the endpoint enqueues a
  background firing job and answers `503` with `Retry-After`, so a four-surface
  render can't block (or be used to flood) the API hot path (perf #208).

  ## Locale

  `?locale=` picks where the site's fallback chain starts (`fr-CA → fr → en`,
  `KilnCMS.I18n.Fallback`); `?fallback=false` serves that locale or nothing,
  and `?fallback_locale=` replaces the chain with one locale. The served locale
  is on the response as `x-kiln-locale` and `Content-Language`, and in the ETag.
  A locale the site does not run is `400 unsupported_locale` — see
  `KilnCMSWeb.DeliveryLocale`.

  ## Expanding references

  `?expand=<field>[,<field>…]` (`surface=json` only) adds the targets of those
  `:reference` custom fields under `"expanded"`, each with its own `json`
  artifact — see `KilnCMSWeb.ReferenceExpansion` for the shape, who sees which
  targets, and why this lives here rather than in JSON:API `included`.

  ## Sparse fieldsets

  `?fields=<name>[,<name>…]` (`surface=json` only) keeps just those top-level
  keys, and `custom_fields.<name>` just one custom field; `id` and `type`
  always stay. See `KilnCMSWeb.ArtifactFields` for the rules and how the
  fieldset reaches the `ETag`.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.CMS.ContentPassword
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Experiments
  alias KilnCMS.Firing.Cache
  alias KilnCMS.Firing.Delivery
  alias KilnCMS.Firing.Engine
  alias KilnCMS.Firing.PointInTime
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.ArtifactFields
  alias KilnCMSWeb.DeliveryLocale
  alias KilnCMSWeb.Params
  alias KilnCMSWeb.PreviewDraft
  alias KilnCMSWeb.ReferenceExpansion
  alias KilnCMSWeb.ViewTracking

  @surfaces KilnCMS.Firing.Surfaces.name_map()
  # How long clients should wait before retrying a still-compiling artifact.
  @retry_after_seconds 2
  # Artifacts change only when a fire rewrites them, so they're cacheable; the
  # ETag (a digest of the body, `validate/6`) lets a CDN/static build revalidate
  # cheaply after the window (#188), and moves whenever a fire changed the body.
  @max_age_seconds 300

  def show(conn, %{"as_of" => _} = params), do: show_point_in_time(conn, params)

  def show(%{assigns: %{preview_grant: grant}} = conn, params),
    do: show_preview(conn, grant, params)

  def show(conn, %{"type" => type, "slug" => slug} = params) do
    case DeliveryLocale.parse(params) do
      {:ok, request} -> show_live(conn, type, slug, request, params)
      error -> DeliveryLocale.send_error(conn, error)
    end
  end

  defp show_live(conn, type, slug, %{locale: locale, mode: mode}, params) do
    # The request's tenant, resolved from the host by KilnCMSWeb.Plugs.SetTenant
    # (epic #336). Delivery is scoped to this org so one site's slug never serves
    # another's content.
    org_id = current_org_id(conn)

    # Resolution and body reads go through KilnCMS.Firing.Delivery, which is
    # cache-first and DB-error-tolerant: a warm request touches no database at
    # all, so delivery keeps answering through a Postgres outage (#341).
    with ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
         surface when not is_nil(surface) <- Map.get(@surfaces, params["surface"] || "json"),
         {:ok, expand} <- parse_expand(params, surface),
         {:ok, fields} <- parse_fields(params, surface),
         {:ok, record} <-
           Delivery.published(org_id, ct.type, slug, locale, grants(conn, params), mode),
         {:ok, body} <- artifact(record, surface),
         {:ok, body, expansion_tag} <- expand(body, record, expand) do
      surface_name = params["surface"] || "json"

      # Count the fetch, so a headless front end's traffic reaches
      # `/editor/analytics` instead of reading as zero (the visitor's browser
      # never touches Kiln, so this request is the only delivery event there
      # is). Tracked here rather than inside `serve/4` for two reasons: the
      # public type name is `ct.type`, which `serve/4` doesn't carry (a dynamic
      # type's *storage* type is the shared `:entry` tier, so deriving it from
      # the record would file every dynamic document under one name), and a
      # revalidating client that gets the 304 below is still actively serving
      # this document — excluding it would make a CDN-fronted site report
      # near-zero, which is the gap this closes. Only live delivery counts:
      # `?as_of=` snapshots (compliance reads) and the draft visual-editing
      # surface deliberately do not.
      ViewTracking.track(conn, surface_name, to_string(ct.type), record.id, record.org_id)

      # A/B experiments (#499). Deterministic on this surface: `?variant_key=`
      # always resolves to the same arm, so the caller owns stickiness and an
      # edge cache can vary on the answer. Only the `:json` surface is patched —
      # `:json_ld` is the machine-readable graph and must stay canonical
      # (invariant 3), and `:web`/`:llm` are pre-rendered.
      variant =
        if surface == :json,
          do:
            Experiments.Delivery.assign_keyed(
              to_string(ct.type),
              record,
              Params.string(params, "variant_key")
            ),
          else: nil

      # The fieldset is cut last: the variant patch writes `blocks` back
      # whether or not the body still had them.
      body =
        body
        |> Experiments.Assignment.apply_to_artifact(variant)
        |> ArtifactFields.select(fields)

      serve(conn, record, surface_name, body, variant, {expansion_tag, fields})
    else
      {:invalid_expand, message} ->
        ApiError.send(conn, :bad_request, "invalid_expand", message)

      {:invalid_fields, message} ->
        ApiError.send(conn, :bad_request, "invalid_fields", message)

      :backfilling ->
        backfilling(conn)

      :unavailable ->
        unavailable(conn)

      # Before answering 404, ask whether the miss was a lock (#496). Only a
      # document that is published AND locked reaches this, so the 401 says
      # nothing about content the caller couldn't already discover — an unlocked
      # document at the same URL would have been served, and a nonexistent one
      # still 404s.
      _ ->
        locked_or_not_found(conn, org_id, type, slug, locale, mode)
    end
  end

  # Headless draft mode (#1887): a verified preview token
  # (`KilnCMSWeb.Plugs.PreviewGrant`) gets the record it names rendered live
  # from its working copy, on any surface, in the same shape a published
  # artifact has, so a front end renders it with the templates it already
  # has. Never stored or cached (`private, no-store`, no `ETag`), not counted
  # as a view, and no experiment arm — a reviewer sees the document as written.
  # `?fields=` and `?expand=` apply as on the published read, the expansion
  # following the working copy's own `:reference` values rather than the live
  # row's edges. The locale is the token's record's: `?locale=` is validated
  # as on the published read and, when named, must be that record's; the
  # fallback options have nothing to walk, since the token names one variant.
  defp show_preview(conn, grant, %{"type" => type, "slug" => slug} = params) do
    surface_name = params["surface"] || "json"

    with {:ok, _request} <- DeliveryLocale.parse(params),
         ct when not is_nil(ct) <- ContentTypes.get(type, grant.org_id),
         surface when not is_nil(surface) <- Map.get(@surfaces, surface_name),
         {:ok, expand} <- parse_expand(params, surface),
         {:ok, fields} <- parse_fields(params, surface),
         {:ok, record} <- PreviewDraft.fetch(grant, ct, slug, Params.string(params, "locale")),
         {:ok, %{^surface => body}} <- Engine.fire(record, mode: :preview, surfaces: [surface]),
         {:ok, body, _expansion_tag} <- expand(body, record, expand, edges: :from_record) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> DeliveryLocale.put_served(record.locale)
      |> put_fields_header(fields)
      |> respond(surface_name, ArtifactFields.select(body, fields))
    else
      {:error, _code, _message} = error ->
        DeliveryLocale.send_error(conn, error)

      {:invalid_expand, message} ->
        ApiError.send(conn, :bad_request, "invalid_expand", message)

      {:invalid_fields, message} ->
        ApiError.send(conn, :bad_request, "invalid_fields", message)

      :unavailable ->
        unavailable(conn)

      {:error, :invalid_preview} ->
        ApiError.send(conn, :not_found, "invalid_preview", "Invalid or expired preview token.")

      _ ->
        ApiError.send(conn, :not_found, "not_found", "Content not found.")
    end
  end

  @doc """
  `POST /api/content/:type/:slug/unlock` — exchange a passphrase for a grant
  token (#496).

  The token goes back on subsequent reads as `x-kiln-unlock` (or `?unlock=`),
  the same shape as the built-in site's cookie holds. It expires on its own and
  stops working the moment an editor rotates the passphrase, because it names
  the passphrase's fingerprint rather than the document.

  A wrong passphrase and an unlocked document answer identically, so this cannot
  be used to enumerate which documents are locked.
  """
  def unlock(conn, %{"type" => type, "slug" => slug} = params) do
    case DeliveryLocale.parse(params) do
      {:ok, request} -> unlock_document(conn, type, slug, request, params)
      error -> DeliveryLocale.send_error(conn, error)
    end
  end

  # The same chain walk the GET that answered `401` made, so the passphrase is
  # verified against the document that 401 was about.
  defp unlock_document(conn, type, slug, %{locale: locale, mode: mode}, params) do
    org_id = current_org_id(conn)

    with ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
         {:ok, record} <- Delivery.locked(org_id, ct.type, slug, locale, mode),
         true <- ContentPassword.verify(record.access_password_hash, params["passphrase"]) do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> json(%{
        token: ContentPassword.sign(record.password_fingerprint),
        expires_in: ContentPassword.max_age_seconds()
      })
    else
      _ ->
        ApiError.send(
          conn,
          :unauthorized,
          "invalid_passphrase",
          "That passphrase is not valid for this content."
        )
    end
  end

  # `?expand=` is parsed before the document is resolved, so a malformed one is
  # a 400 whatever the slug. It joins only the `json` surface: the other
  # surfaces are pre-rendered (`web`, `llm`) or a canonical graph (`json_ld`).
  defp parse_expand(params, surface) do
    case ReferenceExpansion.parse(params) do
      {:ok, nil} -> {:ok, nil}
      {:ok, _fields} when surface != :json -> {:invalid_expand, "`expand` needs `surface=json`."}
      {:ok, fields} -> {:ok, fields}
      {:error, message} -> {:invalid_expand, message}
    end
  end

  # Same placement and surface rule as `?expand=`: a 400 whatever the slug, and
  # only the `json` surface has keys to choose between.
  defp parse_fields(params, surface) do
    case ArtifactFields.parse(params) do
      {:ok, nil} -> {:ok, nil}
      {:ok, _fields} when surface != :json -> {:invalid_fields, "`fields` needs `surface=json`."}
      {:ok, fields} -> {:ok, fields}
      {:error, message} -> {:invalid_fields, message}
    end
  end

  defp expand(body, record, fields, opts \\ [])

  defp expand(body, _record, nil, _opts), do: {:ok, body, nil}

  defp expand(body, record, fields, opts) do
    case ReferenceExpansion.expand(record, fields, record.org_id, opts) do
      {:ok, expanded, tag} -> {:ok, Map.put(body, "expanded", expanded), tag}
      :unavailable -> :unavailable
    end
  end

  # The grants a headless request carries. The header is the documented channel;
  # the query parameter exists for callers that cannot set headers (a static
  # build step, an `<img>`-style fetch). Both are read here and nowhere else, so
  # there is one place that decides what counts as a grant.
  defp grants(conn, params) do
    tokens = get_req_header(conn, "x-kiln-unlock") ++ List.wrap(Params.string(params, "unlock"))

    Enum.flat_map(tokens, fn token ->
      case ContentPassword.verify_grant(token) do
        {:ok, fingerprint} -> [fingerprint]
        {:error, _} -> []
      end
    end)
  end

  defp locked_or_not_found(conn, org_id, type, slug, locale, mode) do
    with ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
         {:ok, _record} <- Delivery.locked(org_id, ct.type, slug, locale, mode) do
      conn
      # Never shared-cached: this response is a function of the caller's grant,
      # not of the URL.
      |> put_resp_header("cache-control", "private, no-store")
      |> ApiError.send(
        :unauthorized,
        "password_required",
        "This content is protected. POST the passphrase to /api/content/#{type}/#{slug}/unlock to get a token."
      )
    else
      _ -> ApiError.send(conn, :not_found, "not_found", "Content not found.")
    end
  end

  # Point-in-time delivery (#338): `?as_of=<ISO8601 date or datetime>` serves the
  # artifact for this content *as it was published on that date*, reconstructed
  # from PaperTrail history and re-fired in memory (KilnCMS.Firing.PointInTime).
  @doc """
  `GET /api/content/:type?as_of=` — the **collection as of a date** (#338
  phase 2): index entries for every document of `type` that was published at
  that instant (title/slug reconstructed from history), each linking its
  point-in-time artifact. `as_of` is required — the live collection view is
  the JSON:API / GraphQL surface's job.
  """
  def index_point_in_time(conn, %{"type" => type, "as_of" => raw} = params) do
    org_id = current_org_id(conn)

    with {:ok, as_of} <- parse_as_of(raw),
         ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
         {resource, definition_id} when not is_nil(resource) <- storage(ct) do
      limit = index_limit(params)

      # Not put in the shared cache, deliberately. `as_of` has microsecond
      # precision and `limit` ranges to 500, both the caller's to choose, so a
      # key built from them let an anonymous caller mint an entry of up to 500
      # rows per request and push hot delivery entries out of a bounded cache
      # (`EventIndexController` skips it for the same reason). The response's
      # own `max-age` is the cache; the `:api` bucket bounds the reads.
      entries =
        PointInTime.index(org_id, resource, as_of,
          limit: limit,
          type_definition_id: definition_id
        )

      entries =
        Enum.map(entries, fn entry ->
          %{
            slug: entry.slug,
            title: entry.title,
            published_at: entry.published_at,
            # The per-document snapshot endpoint resolves by CURRENT slug and
            # published state — a since-unpublished or since-renamed document
            # has no working snapshot URL (id-addressable history is the
            # documented later phase), so emit an honest null over a dead link.
            href: snapshot_href(org_id, ct.type, type, entry.slug, as_of)
          }
        end)

      conn
      |> put_resp_header("cache-control", "public, max-age=#{@max_age_seconds}")
      |> put_resp_header("x-kiln-as-of", DateTime.to_iso8601(as_of))
      |> json(%{as_of: as_of, type: type, entries: entries})
    else
      :error ->
        ApiError.send(
          conn,
          :bad_request,
          "invalid_as_of",
          "`as_of` must be an ISO 8601 date or datetime."
        )

      _ ->
        ApiError.send(conn, :not_found, "not_found", "Unknown content type.")
    end
  end

  def index_point_in_time(conn, _params) do
    ApiError.send(
      conn,
      :bad_request,
      "missing_as_of",
      "This collection view is historical: pass `as_of` (the live collection is served by the JSON:API/GraphQL surfaces)."
    )
  end

  # Where a content type's history actually lives (D17): a compiled type owns
  # its own table, every dynamic type shares `KilnCMS.CMS.Entry`. The
  # definition id comes back with it because that shared table needs scoping —
  # without it, one dynamic type's historical index would list every other
  # type's documents.
  defp storage(%{source: :dynamic, definition: %{id: id}}), do: {KilnCMS.CMS.Entry, id}
  defp storage(%{resource: resource}), do: {resource, nil}

  defp snapshot_href(org_id, storage_type, public_type, slug, as_of) do
    locale = KilnCMS.I18n.default_locale()

    case Delivery.published(org_id, storage_type, slug, locale) do
      {:ok, _record} ->
        "/api/content/#{public_type}/#{slug}?as_of=#{DateTime.to_iso8601(as_of)}"

      _ ->
        nil
    end
  end

  # Bounded page size for the historical index.
  defp index_limit(params), do: Params.integer(params, "limit", 100, 1..500)

  # The content must still be resolvable now (lookup is by the current record's
  # id); see the module for scope.
  defp show_point_in_time(conn, %{"expand" => _}) do
    ApiError.send(
      conn,
      :bad_request,
      "invalid_expand",
      "`expand` reads the live targets, so it cannot be combined with `as_of`."
    )
  end

  defp show_point_in_time(conn, %{"type" => type, "slug" => slug} = params) do
    case DeliveryLocale.parse(params) do
      {:ok, request} -> show_as_of(conn, type, slug, request, params)
      error -> DeliveryLocale.send_error(conn, error)
    end
  end

  defp show_as_of(conn, type, slug, %{locale: locale, mode: mode}, params) do
    org_id = current_org_id(conn)

    # The storage resource comes from the resolved RECORD, not the registry
    # descriptor: a dynamic type's descriptor carries `resource: nil` because
    # its documents live on the shared entry tier (D17), and the record already
    # knows which table it came from.
    with {:ok, as_of} <- parse_as_of(params["as_of"]),
         ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
         surface when not is_nil(surface) <- Map.get(@surfaces, params["surface"] || "json"),
         {:ok, fields} <- parse_fields(params, surface),
         record when not is_nil(record) <-
           published(org_id, ct.type, slug, locale, grants(conn, params), mode),
         {:ok, body, published_at} <-
           PointInTime.read(org_id, record.__struct__, record.id, surface, as_of) do
      body = ArtifactFields.select(body, fields)

      conn
      |> DeliveryLocale.put_served(record.locale)
      |> put_fields_header(fields)
      |> serve_point_in_time(record, as_of, published_at, params["surface"] || "json", body)
    else
      {:invalid_fields, message} ->
        ApiError.send(conn, :bad_request, "invalid_fields", message)

      :error ->
        ApiError.send(
          conn,
          :bad_request,
          "invalid_as_of",
          "`as_of` must be an ISO 8601 date or datetime."
        )

      {:error, :not_published} ->
        ApiError.send(conn, :not_found, "not_published", "No published version as of that date.")

      # Distinct from never-published: this content existed and had been taken
      # down at that moment. A compliance reader asking "what did this say on
      # date X" is owed "it wasn't published then", not the prior publish.
      {:error, :withdrawn} ->
        ApiError.send(
          conn,
          :not_found,
          "withdrawn",
          "This content had been withdrawn as of that date."
        )

      # Readable now, but it was gated then (`PointInTime.read/5`). Saying so
      # discloses only that a document the caller can already read was once
      # members-only — never the body it had.
      {:error, :not_public} ->
        ApiError.send(
          conn,
          :not_found,
          "not_public",
          "This content was not publicly available as of that date."
        )

      _ ->
        ApiError.send(conn, :not_found, "not_found", "Content not found.")
    end
  end

  # A client picks the *shape* of a query param, not just its value: `?as_of[]=`
  # arrives as a list and `?as_of[a]=` as a map, neither of which
  # `DateTime.from_iso8601/1` has a clause for. Refused as invalid rather than
  # read as absent (`KilnCMSWeb.Params`), because absent here means "serve the
  # live document" — the wrong answer to a compliance reader asking what this
  # said on a date.
  defp parse_as_of(raw) when not is_binary(raw), do: :error

  # Accept a full ISO 8601 datetime, or a bare date (treated as the end of that
  # day, UTC — "as of that day" captures the last publish during it).
  defp parse_as_of(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, datetime, _offset} ->
        {:ok, datetime}

      _ ->
        case Date.from_iso8601(raw) do
          {:ok, date} -> {:ok, DateTime.new!(date, ~T[23:59:59.999999], "Etc/UTC")}
          _ -> :error
        end
    end
  end

  # Historical snapshots are immutable for a given (content, as_of), so they're
  # cacheable; the headers name the requested moment and the effective publish.
  #
  # Except a locked one (#496). It resolved above only because the caller
  # presented a grant — often in the `x-kiln-unlock` HEADER, which no shared
  # cache keys on — so its body is a function of the request, not the URL, and
  # a `public` answer would hand the unlocked body to the next caller who
  # presented nothing. The rule live delivery's `put_cache_headers/4` applies.
  defp serve_point_in_time(conn, record, as_of, published_at, surface, body) do
    locked? = not is_nil(Map.get(record, :access_password_hash))

    conn
    |> put_point_in_time_cache_headers(locked?)
    |> put_resp_header("x-kiln-as-of", DateTime.to_iso8601(as_of))
    |> put_resp_header("x-kiln-published-at", DateTime.to_iso8601(published_at))
    # Same per-surface envelope as live delivery — :llm is raw text/markdown
    # with or without as_of.
    |> respond(surface, body)
  end

  defp put_point_in_time_cache_headers(conn, true),
    do: put_resp_header(conn, "cache-control", "private, no-store")

  defp put_point_in_time_cache_headers(conn, false),
    do: put_resp_header(conn, "cache-control", "public, max-age=#{@max_age_seconds}")

  # Serve a fired artifact with CDN/static-build cache headers (#188). Honour a
  # matching `If-None-Match` with a 304 so revalidation skips the body.
  defp serve(conn, record, surface, body, variant, {expansion_tag, fields}) do
    {etag, body} = validate(record, surface, body, variant, expansion_tag, fields)
    locked? = not is_nil(Map.get(record, :access_password_hash))

    conn =
      conn
      |> put_cache_headers(record, etag, locked?)
      |> DeliveryLocale.put_served(record.locale)
      |> put_variant_headers(variant)
      |> put_fields_header(fields)
      |> maybe_provenance_header(record, surface)

    # No conditional revalidation for a locked document either. The ETag has no
    # grant dimension, so a cache holding the unlocked body would 304 a caller
    # who presented nothing straight into it.
    if not locked? and KilnCMSWeb.Plugs.PublicCache.fresh?(conn, etag) do
      send_resp(conn, :not_modified, "")
    else
      respond(conn, surface, body)
    end
  end

  # A locked document (#496) reached here only because the caller presented a
  # grant, so the body is a function of the request and not of the URL — the same
  # rule the built-in site applies, for the same reason.
  defp put_cache_headers(conn, _record, _etag, true),
    do: put_resp_header(conn, "cache-control", "private, no-store")

  defp put_cache_headers(conn, record, etag, false) do
    conn
    |> put_resp_header("cache-control", "public, max-age=#{@max_age_seconds}")
    |> put_resp_header("etag", etag)
    |> put_resp_header("last-modified", http_date(record.updated_at))
    # The site's surrogate key, so the publish purge `KilnCMS.CDN` sends reaches
    # this response as well as the JSON:API/GraphQL/search ones.
    |> KilnCMSWeb.Plugs.PublicCache.put_surrogate_keys()
  end

  # The :llm surface is raw Markdown (#357) — LLM crawlers fetch it directly,
  # so no JSON envelope; every other surface keeps the JSON body.
  defp respond(conn, "llm", %{"markdown" => markdown}) do
    conn
    |> put_resp_content_type("text/markdown")
    |> send_resp(200, markdown)
  end

  defp respond(conn, _surface, {:encoded, json}) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(200, json)
  end

  defp respond(conn, _surface, body), do: json(conn, body)

  # Advertise the signed provenance manifest for this artifact (#340) when
  # provenance is enabled, so consumers can discover the verification surface
  # from the delivery response. A no-op (cheap config read) when disabled.
  defp maybe_provenance_header(conn, record, surface) do
    if KilnCMS.Provenance.enabled?() do
      url = "/api/provenance/#{Engine.public_type(record)}/#{record.slug}?surface=#{surface}"
      put_resp_header(conn, "x-kiln-provenance", url)
    else
      conn
    end
  end

  # The validator, and the body as `respond/3` sends it.
  #
  # The ETag is a digest of the body served (#2463). A stored artifact can be
  # rewritten without its document's `updated_at` moving — a re-fire after a
  # deploy that changes what firing produces, or `KilnCMS.Firing.refire/3` — so
  # an ETag of the record's timestamps went on answering `304` to a client
  # holding the old body. A digest moves exactly when the bytes do, and stays
  # put across a republish or a re-fire that changed nothing.
  #
  # The record id, the served locale and the surface are named beside it, so
  # a front end can tell which document and translation a validator is for,
  # and the variant, so a conditional request can never `304` a caller into an
  # arm it was not assigned. A `?fields=` or `?expand=` response is digested
  # after the cut or the expansion, so it outlives a republish that changed
  # none of what it kept, and every spelling of one fieldset shares it.
  #
  # Weak because Bandit will not gzip a response carrying a strong one (a
  # strong validator promises byte-identical bodies, and the compressed body is
  # not), and `If-None-Match` compares weakly anyway — so a client still holding
  # the strong form from before revalidates against the weak one.
  defp validate(
         record,
         "llm",
         %{"markdown" => markdown} = body,
         variant,
         _expansion_tag,
         _fields
       ),
       do: {etag(record, "llm", markdown, variant), body}

  # The whole artifact, untouched: the firing cache already holds its JSON
  # (`KilnCMS.Firing.Cache.get_json/4`), so neither a `304` nor a `200` encodes
  # it again. The cache stores a body and its JSON in one write, normalized so
  # a body cached from a fire and one cached from the table encode alike.
  defp validate(record, surface, body, nil, nil, nil) do
    json =
      case Cache.get_json(
             record.org_id,
             Engine.document_type(record),
             record.id,
             @surfaces[surface]
           ) do
        {:ok, json} -> json
        :miss -> Jason.encode_to_iodata!(body)
      end

    {etag(record, surface, json, nil), {:encoded, json}}
  end

  defp validate(record, surface, body, variant, _expansion_tag, _fields) do
    json = Jason.encode_to_iodata!(body)
    {etag(record, surface, json, variant), {:encoded, json}}
  end

  defp etag(record, surface, served, variant) do
    digest =
      :sha256
      |> :crypto.hash(served)
      |> binary_part(0, 12)
      |> Base.url_encode64(padding: false)

    ~s(W/"#{record.id}-#{record.locale}-#{surface}-b#{digest}#{variant_suffix(variant)}")
  end

  defp variant_suffix(nil), do: ""
  defp variant_suffix(variant), do: "-#{variant.id}"

  # No `Vary`. The assignment key is a **query parameter**, so it is already part
  # of the cache key — every distinct `?variant_key=` is a distinct URL, and a
  # shared cache stores one entry per arm without being told to. An earlier
  # version advertised `Vary: X-Kiln-Variant-Key`, which was wrong twice over:
  # nothing reads that header, so a caller who followed it would get no variant
  # at all, and `put_resp_header/3` replaces rather than appends, so it would
  # silently drop any `Vary` set upstream.
  #
  # This is also why headless keeps its `public` cacheability where the HTML
  # surface cannot: the key is in the URL and belongs to the caller.
  defp put_variant_headers(conn, nil), do: conn

  defp put_variant_headers(conn, variant),
    do: put_resp_header(conn, "x-kiln-variant", variant.id)

  # The canonical spelling of the fieldset that was served, so a client can
  # send that one and share a CDN entry with every other client that does.
  defp put_fields_header(conn, nil), do: conn

  defp put_fields_header(conn, fields),
    do: put_resp_header(conn, "x-kiln-fields", Enum.join(fields, ","))

  defp http_date(%DateTime{} = dt) do
    Calendar.strftime(dt, "%a, %d %b %Y %H:%M:%S GMT")
  end

  defp published(org_id, type, slug, locale, unlocks, mode) do
    # authorize?: false — delivery (see `KilnCMSWeb.ContentController`'s
    # moduledoc): the anonymous reader has no actor; the `:public_by_slug`
    # action's own filter carries the published + audience + unlock grant,
    # and `tenant:` pins the read to this site.
    ContentTypes.get_published_by_slug(type, slug, locale,
      unlocks: unlocks,
      fallback: mode,
      authorize?: false,
      tenant: org_id
    )
  rescue
    _ -> nil
  end

  defp current_org_id(conn), do: KilnCMSWeb.Tenant.current_org_id(conn)

  # Serve the fired artifact. On a miss, enqueue a background firing job (deduped
  # by FireWorker's uniqueness) and signal `:backfilling` rather than compiling
  # every surface synchronously on this request.
  # Artifacts are stored under the record's *storage* type — for dynamic types
  # that's the generic `:entry` tier (D17), not the requested type name, so the
  # key comes from the record struct rather than the registry descriptor.
  defp artifact(record, surface) do
    type = Engine.document_type(record)

    # `record.org_id` == the request tenant (the record was resolved through the
    # tenant-scoped `Delivery.published/4`), so the artifact read + backfill stay
    # in the same org.
    case Delivery.read_artifact(record.org_id, type, record.id, surface) do
      {:ok, body} ->
        {:ok, body}

      :unavailable ->
        :unavailable

      :miss ->
        enqueue_backfill(record.org_id, type, record.id)
        :backfilling
    end
  end

  # A read miss: a fire already running for the document answers it (#3360).
  defp enqueue_backfill(org_id, type, id) do
    %{"org_id" => org_id, "type" => to_string(type), "id" => id}
    |> KilnCMS.Firing.FireWorker.new(unique: KilnCMS.Firing.FireWorker.read_miss_unique())
    |> Oban.insert()
  end

  defp backfilling(conn) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(@retry_after_seconds))
    |> ApiError.send(
      :service_unavailable,
      "artifact_compiling",
      "Artifact is compiling; retry shortly."
    )
  end

  # The database is down and this content isn't warm in cache (#341). Warm
  # content is served above without ever reaching here. Signal a retryable 503 —
  # no Oban enqueue (that would need the DB too).
  defp unavailable(conn) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(@retry_after_seconds))
    |> ApiError.send(
      :service_unavailable,
      "temporarily_unavailable",
      "Content is temporarily unavailable; retry shortly."
    )
  end
end
