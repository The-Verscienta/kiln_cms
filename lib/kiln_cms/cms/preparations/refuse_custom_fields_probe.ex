defmodule KilnCMS.CMS.Preparations.RefuseCustomFieldsProbe do
  @moduledoc """
  Refuses a filter or sort on the `custom_fields` map of a **related** content
  record, whole or by a path into it: `filter[posts][custom_fields]` on a
  category, a tag, a tag group or a media item
  (`HiddenFields.touches_custom_fields?/1`). Below editor always, and for an
  editor a read restriction hides a field from (`HiddenFields.probes_hidden?/3`).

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

  require Ash.Query

  @refusal "cannot be filtered or sorted as a whole: use custom_filter and custom_sort"

  @impl true
  # authorize?: false — a match on the read's own flag, not a bypass: such a
  # read is internal plumbing.
  def prepare(query, _opts, %{authorize?: false}), do: query
  def prepare(query, _opts, %{actor: %KilnCMS.SystemActor{}}), do: query

  def prepare(query, _opts, context) do
    actor = Map.get(context, :actor)
    checked(query, &(HiddenFields.touches_custom_fields?(&1) and probe?(actor, &1)))
  end

  @doc """
  `query` refused (by `refuse`) when `probe?` says so: as it is now, and again
  once it is final.

  The API layers add `filter`/`sort` in their own order, some after the action
  is prepared, so the final query is checked in a `before_action` hook. A
  query that is never run gets no hook: a GraphQL subscription evaluates its
  filter in memory against the record that changed, the masked keys included,
  so what the query already holds is refused here and now.
  """
  @spec checked(Ash.Query.t(), (Ash.Query.t() -> boolean()), (Ash.Query.t() -> Ash.Query.t())) ::
          Ash.Query.t()
  def checked(query, probe?, refuse \\ &refuse/1) do
    check = fn query -> if probe?.(query), do: refuse.(query), else: query end
    query |> check.() |> Ash.Query.before_action(check)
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
  def refuse(query), do: refuse(query, @refusal)

  @doc """
  `query` with the error `message` on `custom_fields`, once, and matching no
  row.

  The error is what a read returns. `filter(false)` is for a query that is
  evaluated without being run: AshGraphql tests a subscription's filter in
  memory against each changed record, whole, and does not look at the errors,
  so the filter itself has to answer the same for every record.
  """
  @spec refuse(Ash.Query.t(), String.t()) :: Ash.Query.t()
  def refuse(query, message) do
    if Enum.any?(query.errors, &match?(%{field: :custom_fields, message: ^message}, &1)) do
      query
    else
      query
      |> Ash.Query.filter(false)
      |> Ash.Query.add_error(field: :custom_fields, message: message)
    end
  end
end
