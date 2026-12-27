defmodule KilnCMS.Backups.Run.Actions.Rescan do
  @moduledoc """
  `KilnCMS.Backups.Run`'s `:rescan` action (#3838): `KilnCMS.Backups.Rescan`,
  as whoever may ask. The policy admits a platform admin and the `:backups`
  system actor; this refuses a person while the console shares an origin with
  several organizations' sites (`KilnCMS.Backups.console_origin_refusal/1`,
  ADR 0093), before a destination is asked anything. The page checks both as
  well, so its answer is worded; this one decides.
  """
  use Ash.Resource.Actions.Implementation

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Refused, Rescan}
  alias KilnCMS.Security.Recorder

  @impl true
  def run(input, _opts, %{actor: actor}) do
    request = %{
      destinations: Ash.ActionInput.get_argument(input, :destinations),
      user: person(actor),
      security: input.context[Recorder.context_key()]
    }

    with nil <- Backups.console_origin_refusal(actor),
         {:ok, result} <- Rescan.run(request, config()) do
      {:ok, result}
    else
      {:error, reason} -> {:error, Refused.exception(reason: reason)}
      reason -> {:error, Refused.exception(reason: reason)}
    end
  end

  defp person(%KilnCMS.SystemActor{}), do: nil
  defp person(user), do: user

  # Test seams, `KilnCMS.Backups.Rescan.run/2`'s options. Never set outside
  # the tests.
  defp config, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
