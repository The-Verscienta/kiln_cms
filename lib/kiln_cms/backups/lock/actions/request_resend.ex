defmodule KilnCMS.Backups.Lock.Actions.RequestResend do
  @moduledoc """
  `KilnCMS.Backups.Lock`'s `:request_resend` action (#2949): re-send a partly
  off-site run to the destinations it missed (`KilnCMS.Backups.Chain.request_resend/1`).

  The policy has decided who may ask by the time this runs (a platform admin,
  or the `:backups` system actor); the lock itself is written as
  `KilnCMS.Backups.system/0`, never as the caller. Not audited (owner
  decision O10): a re-send changes no file and no run outcome a person
  could want traced, and its Cancel is audited.

  A person asking (the Backups page's Re-send, as a platform admin) is
  refused first, before anything is read or written, while the console
  shares an origin with several organizations' sites, or that can't be told
  (`:console_shares_origin`, `KilnCMS.Backups.console_origin_refusal/1`;
  threat model, residual 16). The `:backups` system actor (a release
  console) is not a browser and is never refused.

  A refusal is a `KilnCMS.Backups.Refused` carrying the reason, which
  `KilnCMS.Backups.resend_offsite/2` unwraps.
  """
  use Ash.Resource.Actions.Implementation

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Chain, Refused}

  @impl true
  def run(input, _opts, context) do
    with :ok <- check_origin(context.actor) do
      case Chain.request_resend(Ash.ActionInput.get_argument(input, :stamp)) do
        {:ok, result} -> {:ok, result}
        {:error, reason} -> {:error, Refused.exception(reason: reason)}
      end
    end
  end

  defp check_origin(actor) do
    case Backups.console_origin_refusal(actor) do
      nil -> :ok
      reason -> {:error, Refused.exception(reason: reason)}
    end
  end
end
