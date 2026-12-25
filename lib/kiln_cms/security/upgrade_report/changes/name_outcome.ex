defmodule KilnCMS.Security.UpgradeReport.Changes.NameOutcome do
  @moduledoc """
  Turns `:report`'s `outcome`, `reason` and `trigger` text into the stored
  values of a `KilnCMS.Security.UpgradeReport`.

  A name this release knows is stored as itself. One it does not know (a
  newer updater's) is stored as `:unknown` (outcome, trigger) or `:other`
  (reason):
  `KilnCMS.Types.KnownAtom` writes known values only, so the text is not
  kept. The lookup is against the known lists, so no atom is ever made from
  what the updater sent.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.UpgradeReport

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> name(:outcome, UpgradeReport.outcomes(), :unknown)
    |> name(:reason, UpgradeReport.reasons(), :other)
    |> name(:trigger, UpgradeReport.triggers(), :unknown)
  end

  defp name(changeset, field, known, fallback) do
    case Ash.Changeset.get_argument(changeset, field) do
      text when is_binary(text) ->
        value = Enum.find(known, fallback, &(Atom.to_string(&1) == text))
        Ash.Changeset.force_change_attribute(changeset, field, value)

      _absent ->
        changeset
    end
  end
end
