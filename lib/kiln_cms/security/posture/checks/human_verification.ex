defmodule KilnCMS.Security.Posture.Checks.HumanVerification do
  @moduledoc """
  `core.human_verification` (#2252): whether sign-in and registration can ask
  for a human-verification challenge (`KilnCMS.Challenge`, #2249). Reads
  `KilnCMS.Challenge.config/0`, the configuration the gate itself uses: a
  usable provider with a mode that is not off passes; a usable provider with
  both sign-in and registration `:off`, no provider, an unusable one (an
  unknown id, a missing key), or the kill switch (`KILN_CHALLENGE_DISABLED`)
  warns.

  A usable provider that challenges browser sign-ins but leaves
  `POST /api/auth/sign_in` exempt (`CHALLENGE_API_SIGN_IN` off, the default)
  warns too: nothing on that door is asked for a challenge. Turning it on
  challenges the API per account and address; the per-network check of the
  deployment-wide failed sign-in signal (`KilnCMS.Accounts.SignInVelocity`)
  is the browser sign-in's alone either way. With no provider the warning says
  that such failures are detected and alerted on, but not challenged. The
  facts carry the signal's thresholds.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Challenge
  alias KilnCMS.Security.Posture

  @impl Kiln.Security.Check
  def id, do: "core.human_verification"

  @impl Kiln.Security.Check
  def title, do: gettext("Human verification")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "A challenge on suspicious sign-ins and registrations slows down password guessing and fake sign-ups."
      )

  @impl Kiln.Security.Check
  def scope, do: :deployment

  @impl Kiln.Security.Check
  def run(_context) do
    config = Challenge.config()
    settings = Application.get_env(:kiln_cms, Challenge, [])
    opts = [docs_url: Posture.docs_url("human-verification")]

    cond do
      Challenge.enabled?(config) ->
        enabled(config, opts)

      # Usable, but both modes are `:off`: nothing ever asks for a challenge.
      config.provider != nil ->
        warn(
          gettext(
            "A human-verification provider is set up, but switched off for both sign-in and registration."
          ),
          Keyword.put(opts, :facts, %{
            provider: config.descriptor.id,
            sign_in: Atom.to_string(config.sign_in),
            registration: Atom.to_string(config.registration)
          })
        )

      settings[:disabled] == true ->
        warn(
          gettext("Human verification is turned off (KILN_CHALLENGE_DISABLED)."),
          Keyword.put(opts, :facts, %{provider: nil, kill_switch: true})
        )

      settings[:provider] not in [nil, ""] and is_nil(config.provider) ->
        warn(
          gettext(
            "A human-verification provider is named but can't be used (check its id and keys)."
          ),
          Keyword.put(opts, :facts, %{provider: nil, kill_switch: false})
        )

      true ->
        warn(
          gettext(
            "No human-verification provider is set up (CHALLENGE_PROVIDER). Failed sign-ins across many accounts are detected and alerted on, but not challenged."
          ),
          Keyword.put(
            opts,
            :facts,
            Map.merge(%{provider: nil, kill_switch: false}, signal_facts())
          )
        )
    end
  end

  # A usable provider that challenges browser sign-ins while the API door is
  # exempt warns: nothing on that door is asked for a challenge.
  defp enabled(%Challenge.Config{sign_in: sign_in, api_sign_in: false} = config, opts)
       when sign_in != :off do
    warn(
      gettext(
        "Suspicious sign-ins in the browser are asked to prove they're human, but sign-ins through the API aren't. CHALLENGE_API_SIGN_IN asks them too, per account and address; the check per network stays on the browser sign-in."
      ),
      Keyword.put(opts, :facts, provider_facts(config))
    )
  end

  defp enabled(config, opts) do
    pass(
      gettext("Suspicious sign-ins and registrations are asked to prove they're human."),
      Keyword.put(opts, :facts, provider_facts(config))
    )
  end

  defp provider_facts(config) do
    Map.merge(
      %{
        provider: config.descriptor.id,
        sign_in: Atom.to_string(config.sign_in),
        registration: Atom.to_string(config.registration),
        api_sign_in: config.api_sign_in
      },
      signal_facts()
    )
  end

  # The deployment-wide failed sign-in signal's thresholds.
  defp signal_facts do
    %{
      failed_sign_in_network_threshold: SignInVelocity.threshold(:network_challenge),
      failed_sign_in_instance_threshold: SignInVelocity.threshold(:instance_distinct),
      failed_sign_in_instance_failures: SignInVelocity.threshold(:instance_failures),
      failed_sign_in_window_minutes: div(SignInVelocity.threshold(:window), :timer.minutes(1))
    }
  end
end
