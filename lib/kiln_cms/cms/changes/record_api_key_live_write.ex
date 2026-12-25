defmodule KilnCMS.CMS.Changes.RecordApiKeyLiveWrite do
  @moduledoc """
  Records an `:api_key_live_write` security event when an API key writes
  something that is public the moment it commits: a taxonomy term
  (`KilnCMS.CMS.Taxonomy`'s `:create` and `:update`) or a payload link
  (`KilnCMS.CMS.ContentLink`'s `:create_link`, `:update_link` and
  `:destroy_link`).

      change {KilnCMS.CMS.Changes.RecordApiKeyLiveWrite, event: "updated"}

  These writes have no draft and no version history, so the security log is
  where an admin finds out which key renamed a category or hung a link off a
  published page. Every key and every surface is recorded (`surface` is
  `"mcp"` for a tool call, `"api"` otherwise); a person's own write
  (console, session) is not.

  ## What the event holds

  The actor is the key's owner; the target is the record (`"tag"`,
  `"category"`, `"tag_group"` or `"content_link"`, and its id). Metadata,
  flat and length-capped by `KilnCMS.Security.Changes.SanitizeMetadata`:

    * `key_id`, `key_name`, `surface`, `action` (`"created"`, `"updated"` or
      `"deleted"`);
    * a taxonomy term: `from_name` / `from_slug` (an update, the values
      before) and `to_name` / `to_slug`;
    * a link: `source_state` (its source record's state, or `"scheduled"`
      for an unpublished source with a publish date) and `from_label` /
      `to_label`.

  A description, a link's `metadata` and the tail of a long label are not
  kept, so the event says who changed what through which key; it is not a
  copy to restore from.

  ## When it runs

  In the write's transaction (`KilnCMS.Security.Changes.Record`,
  `:in_transaction`): if the event cannot be written, the write rolls back,
  so there is no unrecorded key write. Implements `atomic/3` because
  Category's `:update` is atomic, and `Record` has no atomic form. Like
  `KilnCMS.CMS.Changes.NotifyTaxonomyWebhooks` it declines the atomic form
  of an update when the row was not loaded (a bulk update, which is how the
  `/mcp` `update_*` tools write), since the "from" values are read off it.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.PayloadLinks
  alias KilnCMS.Security.Changes.Record

  @events ~w(created updated deleted)

  @impl true
  def init(opts) do
    if Keyword.get(opts, :event) in @events,
      do: {:ok, opts},
      else: {:error, "event must be one of #{Enum.join(@events, ", ")}"}
  end

  @impl true
  def change(changeset, opts, context) do
    event = Keyword.fetch!(opts, :event)

    Record.change(
      changeset,
      [
        type: :api_key_live_write,
        mode: :in_transaction,
        when: fn _record, changeset -> api_key(changeset) != nil end,
        target: fn record, _changeset -> {target_type(record), record.id} end,
        metadata: fn record, changeset -> metadata(event, changeset, record) end
      ],
      context
    )
  end

  @impl true
  def atomic(changeset, opts, context) do
    if Keyword.get(opts, :event) == "updated" and
         is_struct(changeset.data, Ash.Changeset.OriginalDataNotAvailable),
       do: {:not_atomic, "the live-write audit event needs the previous values"},
       else: {:ok, change(changeset, opts, context)}
  end

  @doc false
  # The presenting key of an API-key actor, or nil for anyone else.
  def api_key(changeset) do
    case changeset.context[:private][:actor] do
      %User{__metadata__: %{using_api_key?: true, api_key: %{id: _} = key}} -> key
      _other -> nil
    end
  end

  # Compared by module rather than matched as a struct, which would make a
  # compile-time cycle with the resources that name this change in their DSL.
  defp link?(record), do: record.__struct__ == KilnCMS.CMS.ContentLink

  defp target_type(record) do
    if link?(record), do: "content_link", else: record.__struct__.__kiln_taxonomy_type__()
  end

  defp metadata(event, changeset, record) do
    key = api_key(changeset)

    %{
      "key_id" => key.id,
      "key_name" => key.name,
      "surface" => surface(changeset),
      "action" => event
    }
    |> Map.merge(values(event, changeset, record))
  end

  defp surface(%{context: %{kiln_surface: :mcp}}), do: "mcp"
  defp surface(_changeset), do: "api"

  defp values(event, changeset, record) do
    if link?(record) do
      %{"source_state" => source_state(record, changeset)}
      |> put_change(event, changeset, record, :label, "label")
    else
      %{}
      |> put_change(event, changeset, record, :name, "name")
      |> put_change(event, changeset, record, :slug, "slug")
    end
  end

  # `to_*` is the value written (none on a delete); `from_*` the value it
  # replaced, on an update that moved it, or the value removed on a delete.
  defp put_change(map, "created", _changeset, record, field, key),
    do: Map.put(map, "to_" <> key, Map.get(record, field))

  defp put_change(map, "deleted", _changeset, record, field, key),
    do: Map.put(map, "from_" <> key, Map.get(record, field))

  defp put_change(map, "updated", changeset, record, field, key) do
    old = Map.get(changeset.data, field)
    new = Map.get(record, field)
    map = Map.put(map, "to_" <> key, new)

    if old != new, do: Map.put(map, "from_" <> key, old), else: map
  end

  defp source_state(link, changeset) do
    case PayloadLinks.locate(link.source_id, changeset.to_tenant || changeset.tenant) do
      {:ok, source} ->
        if Map.get(source, :state) in [:draft, :in_review] and
             not is_nil(Map.get(source, :scheduled_at)),
           do: "scheduled",
           else: Map.get(source, :state)

      :error ->
        nil
    end
  end
end
