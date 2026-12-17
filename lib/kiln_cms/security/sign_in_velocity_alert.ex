defmodule KilnCMS.Security.SignInVelocityAlert do
  @moduledoc """
  What the deployment-wide failed sign-in signal raises
  (`KilnCMS.Accounts.SignInVelocity`): an instance security event,
  `sign_in_velocity_exceeded`, and the platform security alert
  `sign_in_velocity` to every platform admin.

  Raised when, in one window, the installation has `instance_distinct` (50)
  submitted addresses with a failed password sign-in not since resolved, or
  `instance_failures` (500) credential failures in all
  (`KilnCMS.Accounts.SignInVelocity.instance_over?/3`, the same condition
  installation-wide pressure reads). A crossing seen here also switches this
  node's reading of that pressure on at once
  (`SignInVelocity.arm_instance_pressure/0`), on every crossing rather than
  only the one that records the event. Modelled on
  `KilnCMS.Backups.Destination.Sftp.HostKeyAlert`. The event is recorded at
  most once per counting window across the cluster:
  `KilnCMS.Security.AlertTrips` lets one crossing per node and window through
  without a database write, and a first-seen claim
  (`KilnCMS.Accounts.ThrottleStore.hit/5` with a limit of one) picks one
  across nodes. The alert is claimed in the event's transaction
  (`KilnCMS.Security.AlertGate`, scope `"platform"`) in its own, longer
  window, `alert_window/0`: at most one alert an hour across the cluster.

  The event's metadata: `failures` (credential failures in the window so
  far), `distinct` (unresolved addresses, when that threshold is the one
  crossed), `window_minutes`, and
  `challenge`, the challenge configuration in effect: `"enforced"` (a
  usable provider; the browser sign-in is challenged for its network, its
  account and its address, and `POST /api/auth/sign_in` per account and
  client range, address and network), `"api_exempt"` (the browser sign-in is
  challenged, `POST /api/auth/sign_in` is not: `CHALLENGE_API_SIGN_IN` is
  off), or `"no_provider"` (nothing can challenge a sign-in: no usable
  provider, or sign-in challenges switched off); and
  `installation_challenge`, a boolean: true when a usable provider, sign-in
  challenges on and `instance_challenge` on all hold, so browser sign-ins are
  asked for a challenge while the installation is under pressure
  (`installation_challenge/0`). The alert says so too. No address, network
  or account is named.

  The alert is a platform kind a platform admin can turn off
  (`KilnCMS.Security.Alerts.platform_optional_kinds/0`); the event is
  recorded either way.

  Best-effort: called after the sign-in's transaction, and nothing that
  fails here fails or delays the sign-in beyond the time it took; a failure
  is logged, never raised.
  """

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Repo
  alias KilnCMS.Security.{AlertGate, Alerts, AlertTrips, Recorder}

  @claim_bucket "velocity:alerted"

  @doc "The platform alert kind the signal raises."
  @spec kind() :: :sign_in_velocity
  def kind, do: :sign_in_velocity

  @doc "The `ThrottleStore` bucket the once-per-window claim is made in."
  @spec claim_bucket() :: String.t()
  def claim_bucket, do: @claim_bucket

  @doc """
  The window the alert is claimed in: `alert_window` (an hour), or the
  counting window when that is longer.
  """
  @spec alert_window() :: pos_integer()
  def alert_window,
    do: max(SignInVelocity.threshold(:alert_window), SignInVelocity.threshold(:window))

  @doc """
  Raises the event and the alert when `tally` (from
  `KilnCMS.Accounts.SignInVelocity.record_failure/2`) is past a threshold and
  this is the window's first crossing. `:ok` whatever happens.
  """
  @spec check(SignInVelocity.tally() | nil) :: :ok
  def check(nil), do: :ok

  def check(%{window_index: window_index, source: source} = tally) do
    window = SignInVelocity.threshold(:window)

    with {reason, distinct} when reason != nil <- crossed(tally),
         :ok <- SignInVelocity.arm_instance_pressure(),
         true <- AlertTrips.first?({kind(), source, window, window_index}, window),
         {:allow, 1} <- ThrottleStore.hit(@claim_bucket, "instance", window, 1) do
      SignInVelocity.emit(%{event: :threshold, reason: reason})
      count = if reason == :failures, do: tally.failures, else: distinct
      record(tally.failures, distinct, window, count)
    else
      _below_or_claimed -> :ok
    end
  rescue
    error -> failed(error)
  catch
    :exit, reason -> failed(reason)
  end

  # `distinct` is only on the call that claimed a new address; the resolved
  # count is read only when it could matter.
  defp crossed(%{failures: failures, distinct: distinct, window_index: window_index}) do
    distinct = distinct || 0

    released =
      if distinct >= SignInVelocity.threshold(:instance_distinct),
        do: distinct - SignInVelocity.unresolved(distinct, window_index),
        else: 0

    case SignInVelocity.instance_crossed(failures, distinct, released) do
      :distinct -> {:distinct, distinct - released}
      :failures -> {:failures, nil}
      nil -> {nil, nil}
    end
  end

  defp record(failures, distinct, window, count) do
    metadata = %{
      "failures" => failures,
      "distinct" => distinct,
      "window_minutes" => div(window, :timer.minutes(1)),
      "challenge" => challenge(),
      "installation_challenge" => installation_challenge()
    }

    result =
      Repo.transaction(fn ->
        case Recorder.record(:sign_in_velocity_exceeded,
               scope: :instance,
               user: nil,
               metadata: Map.reject(metadata, fn {_key, value} -> is_nil(value) end)
             ) do
          {:ok, event} ->
            alert(count, metadata["installation_challenge"])
            event

          {:error, error} ->
            Repo.rollback(error)

          :skipped ->
            Repo.rollback(:skipped)
        end
      end)

    case result do
      {:ok, _event} -> :ok
      {:error, error} -> failed(error)
    end
  end

  # In the event's transaction, as `Sftp.HostKeyAlert` claims its own: a
  # rolled-back event leaves no alert. The event is in the instance log,
  # which an alert's delivery doesn't read, so none is named; the alert
  # links to the instance log. `count` is the figure of the threshold
  # crossed: unresolved addresses, or credential failures. Whether browser
  # sign-ins are now challenged is kept on the row (`details`) for the
  # alert to say.
  defp alert(count, installation_challenge?) do
    if Alerts.enabled?() and Alerts.platform_enabled?(kind()) do
      AlertGate.claim("platform", kind(), :platform, Accounts.default_org_id(), nil,
        window_ms: alert_window(),
        threshold_count: count,
        details: %{"installation_challenge" => installation_challenge?}
      )
    end

    :ok
  end

  @doc """
  What a sign-in the signal marks is asked for, from the challenge
  configuration in effect: `"enforced"`, `"api_exempt"` or `"no_provider"`
  (see the moduledoc).
  """
  @spec challenge() :: String.t()
  def challenge do
    case Challenge.config() do
      %Challenge.Config{provider: nil} -> "no_provider"
      %Challenge.Config{sign_in: :off} -> "no_provider"
      %Challenge.Config{api_sign_in: false} -> "api_exempt"
      %Challenge.Config{} -> "enforced"
    end
  end

  @doc """
  Whether browser sign-ins are asked for a challenge while the installation
  is under pressure: a usable provider, sign-in challenges not off, and
  `instance_challenge` on (`KilnCMS.Accounts.SignInVelocity.instance_challenge?/0`).
  """
  @spec installation_challenge() :: boolean()
  def installation_challenge do
    case Challenge.config() do
      %Challenge.Config{provider: nil} -> false
      %Challenge.Config{sign_in: :off} -> false
      %Challenge.Config{} -> SignInVelocity.instance_challenge?()
    end
  end

  defp failed(error) do
    Logger.error(
      "Security alerts: the failed sign-in signal was not recorded (#{inspect(error_kind(error))})"
    )

    :ok
  end

  defp error_kind(%{__struct__: module}), do: module
  defp error_kind(other), do: other
end
