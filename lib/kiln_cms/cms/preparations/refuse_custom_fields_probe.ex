defmodule KilnCMS.CMS.Preparations.RefuseCustomFieldsProbe do
  @moduledoc """
  Refuses a filter or sort on the whole `custom_fields` map of a
  **related** content record: `filter[posts][custom_fields]` on a category, a
  tag, a tag group or a media item. Below editor always, and for an editor a read
  restriction hides a field from (`HiddenFields.probes_hidden?/3`).

  Whether the row matched depends on every stored key, the ones
  `Preparations.MaskPrivateFields` leaves out of such a reader's response
  included. That preparation refuses the same filter on content itself, whatever
  relationships it goes through; this is its counterpart on the resources that
  are not content but have a public relationship to it, directly or through one
  another.

  Skipped like the mask: `authorize?: false` reads and a `KilnCMS.SystemActor`.
  The reader's tier is resolved only for a query that touches the map, so an
  ordinary read costs nothing.
  """
  use Ash.Resource.Preparation

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.HiddenFields

  @impl true
  # authorize?: false — a match on the read's own flag, not a bypass: such a
  # read is internal plumbing.
  def prepare(query, _opts, %{authorize?: false}), do: query
  def prepare(query, _opts, %{actor: %KilnCMS.SystemActor{}}), do: query

  # Checked once the query is final: the API layers add `filter`/`sort` in
  # their own order.
  def prepare(query, _opts, context) do
    actor = Map.get(context, :actor)

    Ash.Query.before_action(query, fn query ->
      if HiddenFields.touches_custom_fields?(query) and probe?(actor, query),
        do: refuse(query),
        else: query
    end)
  end

  defp probe?(actor, query) do
    case Scoping.effective_tier(actor, query) do
      :admin -> false
      :editor -> HiddenFields.probes_hidden?(actor, query, query.tenant)
      _below_editor -> true
    end
  end

  @doc "The refusal, shared with `Preparations.MaskPrivateFields`."
  @spec refuse(Ash.Query.t()) :: Ash.Query.t()
  def refuse(query) do
    Ash.Query.add_error(query,
      field: :custom_fields,
      message: "cannot be filtered or sorted as a whole: use custom_filter and custom_sort"
    )
  end
end
