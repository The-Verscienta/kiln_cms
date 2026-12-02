defmodule KilnCMS.Backups.DestinationConfig.Validations.ConsoleOrigin do
  @moduledoc """
  Refuses a destination write while the console shares an origin with
  several organizations' sites, or that can't be told (threat model,
  residual 16; `KilnCMS.Backups.console_origin_refusal/1`).

  On `:create`, `:update`, `:trust_host_key` and `:adopt_directories`: what
  decides where a backup goes. A site's injected code running with a
  platform admin's session could otherwise add a destination it controls,
  trust its host key and enable it. `:reorder`, `:destroy` and
  `:record_test_result` don't take it: none of them sends a backup anywhere
  new, and deleting a destination is how an admin removes one that
  shouldn't be there.

  Declared first on each action, and what follows it on `:create` and
  `:update` that does any work (encrypting the secrets, the adapter's
  `validate/1` and the DNS pin in `Validations.AdapterSettings`, counting
  the enabled destinations) is `only_when_valid?: true`: a refused write
  does nothing else, and its only error is the refusal, a
  `KilnCMS.Backups.Refused` with reason `:console_shares_origin`.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Backups

  @impl true
  def init(opts), do: {:ok, opts}

  @impl true
  def validate(_changeset, _opts, context) do
    case Backups.console_origin_refusal(context.actor) do
      nil -> :ok
      reason -> {:error, KilnCMS.Backups.Refused.exception(reason: reason)}
    end
  end
end
