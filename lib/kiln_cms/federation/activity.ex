defmodule KilnCMS.Federation.Activity do
  @moduledoc """
  ActivityStreams 2.0 objects and activities built from Kiln content (#491).

  A published document becomes an AS2 `Article` addressed to the public
  collection; publishing, editing and unpublishing become `Create`, `Update`
  and `Delete` wrapping it.

  ## Ids are built from the record id, never the slug

  An AS2 `id` is how every remote server deduplicates. Building it from the
  slug would mean a rename re-announces the same article as a new one to
  everyone who already has it — the same reason the Atom feed uses a stable
  `tag:` URI rather than the page URL. Unlike the feed's, this id must also
  *dereference*, so it is the delivery URL with the record id as a fragment-free
  path: `<origin>/ap/object/<uuid>`.

  A document that has been withdrawn with a `Delete` and published again gets
  a suffixed id instead, `<origin>/ap/object/<uuid>/<suffix>` (#3712): Mastodon
  tombstones an object URI on `Delete` and refuses any later `Create` of it.
  The document map carries the suffix as `:object_suffix`
  (`KilnCMS.Federation.FederatedObject`); without one the id is the bare form,
  which is what every document that was never withdrawn keeps.

  ## Content is Markdown-derived, not the raw block tree

  The `:llm` fired surface is already clean chunked Markdown of exactly the
  published content, which is what a Mastodon post wants — the `:web` surface
  is a full HTML document body and would arrive as a wall of markup that most
  clients strip anyway. `content` carries a short HTML rendering (a summary
  paragraph and a link back), and `source` carries the Markdown, which is the
  AS2-sanctioned way to say "here is the original".
  """

  @public "https://www.w3.org/ns/activitystreams#Public"

  @typedoc "What a federated document needs to become an activity."
  @type document :: %{
          required(:id) => String.t(),
          required(:type) => String.t(),
          required(:title) => String.t() | nil,
          required(:url) => String.t(),
          optional(:summary) => String.t() | nil,
          optional(:published_at) => DateTime.t() | nil,
          optional(:updated_at) => DateTime.t() | nil,
          optional(:object_suffix) => non_neg_integer() | nil
        }

  @doc "The AS2 public collection every federated object is addressed to."
  @spec public_collection() :: String.t()
  def public_collection, do: @public

  @doc """
  The dereferenceable AS2 id for a Kiln document under a pinned origin.

  `suffix` is the document's current `object_suffix`
  (`KilnCMS.Federation.FederatedObject`, #3712): `nil` for the bare
  `<origin>/ap/object/<id>` every document starts with, an integer once a
  withdrawn document has been published again.
  """
  @spec object_id(String.t(), String.t(), non_neg_integer() | nil) :: String.t()
  def object_id(origin, document_id, suffix \\ nil)
  def object_id(origin, document_id, nil), do: "#{origin}/ap/object/#{document_id}"

  def object_id(origin, document_id, suffix) when is_integer(suffix),
    do: "#{origin}/ap/object/#{document_id}/#{suffix}"

  @doc """
  The AS2 id of a document's `Create` or `Delete` — distinct from the object's.

  One per document, verb and **publish** (#3677): the suffix is the publish's
  `published_at`, to the microsecond. A document can be published, unpublished
  and published again, and with one id per document and verb the second
  `Create` (and the second `Delete`) arrived under an id every receiver that
  deduplicates on activity id had already seen — and dropped.

  `published_at` rather than `updated_at` or a fresh UUID, because the same
  `Create` is built in two places that must agree: the delivery and the outbox,
  which rebuilds it on every request. It is stable across edits and retries,
  and changes only when the document is published again. An unpublish keeps
  `published_at`, so a `Delete` carries the time of the publish it ends: one
  `Delete` per `Create`, paired by suffix. A document with no `published_at`
  (a `Delete` for a record that has since been hard-deleted) gets a random
  suffix: a duplicate `Delete` is harmless, a dropped one is not.

  An `Update` does not use it: a document is edited many times, and each edit
  is its own activity (`update/2`).
  """
  @spec activity_id(String.t(), String.t(), String.t(), DateTime.t() | nil) :: String.t()
  def activity_id(origin, document_id, verb, published_at),
    do: "#{origin}/ap/activity/#{String.downcase(verb)}/#{document_id}/#{suffix(published_at)}"

  @doc """
  The `Article` object for a document.

  `attributedTo` is the site's actor rather than the human author: the site is
  what a follower followed, and putting an editor's name in a federated object
  publishes staffing information nobody opted into.
  """
  @spec object(map(), map()) :: map()
  def object(document, identity) do
    id = object_id(identity.origin, document.id, document[:object_suffix])

    %{
      "id" => id,
      "type" => "Article",
      "attributedTo" => identity.actor_id,
      "to" => [@public],
      "cc" => [identity.followers],
      "url" => document.url,
      "content" => content_html(document)
    }
    |> put_present("name", document.title)
    |> put_present("summary", document[:summary])
    |> put_present("published", iso8601(document[:published_at]))
    |> put_present("updated", iso8601(document[:updated_at]))
    |> put_source(document[:markdown])
  end

  @doc "A `Create` announcing a newly published document."
  @spec create(map(), map()) :: map()
  def create(document, identity),
    do: wrap("Create", object(document, identity), document, identity)

  @doc """
  An `Update` announcing an edit to an already-federated document.

  Its id carries the edit's time (`updated_at`, to the microsecond) after the
  document id (#3401). A receiver that deduplicates on activity id would
  otherwise drop every edit after the first, because each one arrived under
  the id it had already seen. Built from the record rather than minted fresh,
  so a retry of the same edit (a re-run `AnnounceWorker`, a re-sent delivery)
  keeps its id, and only a real edit gets a new one. A document with no
  `updated_at` gets a random suffix: a duplicate is cheaper than a dropped edit.
  """
  @spec update(map(), map()) :: map()
  def update(document, identity) do
    id = update_activity_id(identity.origin, document.id, document[:updated_at])
    wrap("Update", id, object(document, identity), document, identity)
  end

  @doc """
  A `Delete` withdrawing an unpublished document.

  The object is a bare `Tombstone` rather than the full article: the point is
  that the content is gone, and re-sending it in the activity that says so
  would hand every follower a copy of what was just withdrawn.

  `document` must carry the `published_at` of the publish being withdrawn
  (`activity_id/4`), or the `Delete` gets a random id, and the
  `:object_suffix` of the object being withdrawn (#3712), or the `Tombstone`
  names the bare id.
  """
  @spec delete(map(), map()) :: map()
  def delete(document, identity) do
    tombstone = %{
      "id" => object_id(identity.origin, document.id, document[:object_suffix]),
      "type" => "Tombstone"
    }

    wrap("Delete", tombstone, document, identity)
  end

  @doc """
  An `Update` of the site's own actor, sent after a re-key (#1487) so servers
  that process actor updates replace the `publicKeyPem` they cached.

  The object is the full actor document (`KilnCMS.Federation.Actor.document/1`)
  rather than a key alone: an actor `Update` replaces the actor, and one
  carrying only a key would read as the actor losing everything else. The id
  is fresh per re-key — two re-keys are two updates, and a receiver that
  deduplicates on activity id must not drop the second.
  """
  @spec update_actor(map(), map()) :: map()
  def update_actor(actor_document, identity) do
    %{
      "@context" => actor_document["@context"],
      "id" => "#{identity.origin}/ap/activity/update/actor/#{Ash.UUID.generate()}",
      "type" => "Update",
      "actor" => identity.actor_id,
      "to" => [@public],
      "cc" => [identity.followers],
      "object" => Map.delete(actor_document, "@context")
    }
  end

  @doc """
  An `Accept` of a remote `Follow`, which is what makes the follow stick.

  The echoed `object` is **rebuilt** from four known fields rather than being
  the inbound activity verbatim. Echoing the whole thing would let a caller
  choose the size of what this server then stores for 30 days and POSTs back —
  a megabyte of padding in, a megabyte out, retried. A receiver only needs
  enough to match the Accept to its Follow.
  """
  @spec accept_follow(map(), map()) :: map()
  def accept_follow(follow_activity, identity) do
    echoed =
      %{"type" => "Follow"}
      |> put_present("id", follow_activity["id"])
      |> put_present("actor", follow_activity["actor"])
      |> put_present("object", identity.actor_id)

    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => "#{identity.origin}/ap/activity/accept/#{Ash.UUID.generate()}",
      "type" => "Accept",
      "actor" => identity.actor_id,
      "to" => [follow_activity["actor"]],
      "object" => echoed
    }
  end

  @doc """
  An `OrderedCollection` page of activities — the outbox.

  A single page rather than a paginated collection in phase 1. `totalItems` is
  the page's own count, not a table count: claiming a total the collection does
  not enumerate is worse than a smaller honest number.
  """
  @spec outbox([map()], map()) :: map()
  def outbox(activities, identity) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => identity.outbox,
      "type" => "OrderedCollection",
      "totalItems" => length(activities),
      "orderedItems" => activities
    }
  end

  @doc """
  The followers collection.

  Count only, with no `items`: who follows a publication is not the
  publication's information to publish, and Mastodon itself hides follower
  lists by default. The count is what a remote server renders.
  """
  @spec followers_collection(non_neg_integer(), map()) :: map()
  def followers_collection(count, identity) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => identity.followers,
      "type" => "OrderedCollection",
      "totalItems" => count
    }
  end

  # ── internals ───────────────────────────────────────────────────────────────

  defp wrap(verb, object, document, identity) do
    id = activity_id(identity.origin, document.id, verb, document[:published_at])
    wrap(verb, id, object, document, identity)
  end

  defp wrap(verb, id, object, document, identity) do
    %{
      "@context" => "https://www.w3.org/ns/activitystreams",
      "id" => id,
      "type" => verb,
      "actor" => identity.actor_id,
      "to" => [@public],
      "cc" => [identity.followers],
      "object" => object
    }
    |> put_present("published", iso8601(document[:published_at]))
  end

  defp update_activity_id(origin, document_id, updated_at),
    do: "#{origin}/ap/activity/update/#{document_id}/#{suffix(updated_at)}"

  # A time to the microsecond when the record has one; otherwise a fresh UUID,
  # because an id that repeats is a dropped activity and a fresh one is at
  # worst a duplicate.
  defp suffix(%DateTime{} = at), do: DateTime.to_unix(at, :microsecond)
  defp suffix(_no_time), do: Ash.UUID.generate()

  # Deliberately small: a title link plus the summary. A federated post is a
  # pointer to an article, not the article — and sending the whole body would
  # both flood timelines and hand every instance a full copy to cache.
  defp content_html(document) do
    title = escape(document.title || document.url)
    summary = document[:summary]

    body =
      if is_binary(summary) and summary != "" do
        "<p>#{escape(summary)}</p>"
      else
        ""
      end

    ~s(<p><a href="#{escape(document.url)}">#{title}</a></p>) <> body
  end

  defp put_source(map, markdown) when is_binary(markdown) and markdown != "" do
    Map.put(map, "source", %{"content" => markdown, "mediaType" => "text/markdown"})
  end

  defp put_source(map, _markdown), do: map

  defp iso8601(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)
  defp iso8601(_other), do: nil

  defp put_present(map, _key, value) when value in [nil, ""], do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp escape(value),
    do: value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
