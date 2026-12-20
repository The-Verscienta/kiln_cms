defmodule KilnCMS.CMS.Changes.ReadbackTargetUnchanged do
  @moduledoc """
  Saving a read-back target approves what the admin was shown (#3951), so an
  update is refused once the stored address, withdrawal condition or switch is
  not the one on the struct it was made from.

  Without it an admin who changed only the condition would approve an address
  somebody else had put there meanwhile: Ash writes what differs from the
  struct, and the unchanged address does not.

  The row is read under a lock in the update's own transaction, rather than
  named in a filter on the `UPDATE`: an update that changes nothing is never
  sent, and "saved" would be as wrong there.

  Switching off, and changing nothing else, is let through: it approves nothing,
  and must not wait for anyone to look again.

  A miss is an `Ash.Error.Changes.StaleRecord`, as for the other
  compare-and-swaps (ADR 0074).
  """
  use Ash.Resource.Change

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS

  @approved [:url_template, :withdrawal_condition, :active]

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      if only_switches_off?(changeset) or stored(changeset, context) == approved(changeset.data),
        do: changeset,
        else: Ash.Changeset.add_error(changeset, stale(changeset))
    end)
  end

  defp only_switches_off?(changeset) do
    Ash.Changeset.get_attribute(changeset, :active) == false and
      Ash.Changeset.changing_attribute?(changeset, :active) and
      not Ash.Changeset.changing_attribute?(changeset, :url_template) and
      not Ash.Changeset.changing_attribute?(changeset, :withdrawal_condition)
  end

  # As the person saving it, who may read what they may write.
  defp stored(%{data: %{id: id}}, context) do
    opts = [not_found_error?: false, query: Ash.Query.lock(CMS.ReadbackTarget, :for_update)]

    case CMS.get_readback_target!(id, opts ++ Ash.Context.to_opts(context)) do
      nil -> nil
      target -> approved(target)
    end
  end

  defp approved(target), do: Map.take(target, @approved)

  defp stale(%{resource: resource, data: data}),
    do: StaleRecord.exception(resource: resource, filter: Map.take(data, [:id | @approved]))
end
