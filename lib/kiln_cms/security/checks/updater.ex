defmodule KilnCMS.Security.Checks.Updater do
  @moduledoc """
  Matches a `%KilnCMS.Security.Updater{}` that names its credential, and
  nothing else: not a person, not a `KilnCMS.SystemActor`, not a map shaped
  like one.

  The one way the updater (ADR 0121) is authorized. It appears on
  `KilnCMS.Security.UpgradeRequest` (`:open`, `:claim`) and
  `KilnCMS.Security.UpgradeReport` (`:report`) and nowhere else.

  Matches on the actor struct only. `KilnCMS.Security.Updater` is a plain
  struct that depends on nothing, so naming it here is no compile-time cycle
  with a `policies` block (see `KilnCMS.Checks.SystemActor`).
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts), do: "the actor is the updater, with its credential"

  @impl Ash.Policy.SimpleCheck
  def match?(%KilnCMS.Security.Updater{credential_id: id}, _context, _opts) when is_binary(id),
    do: true

  def match?(_actor, _context, _opts), do: false
end
