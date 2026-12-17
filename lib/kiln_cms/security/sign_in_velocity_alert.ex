defmodule KilnCMS.Security.SignInVelocityAlert do
  @moduledoc """
  What the deployment-wide failed sign-in signal raises
  (`KilnCMS.Accounts.SignInVelocity`): an instance security event,
  `sign_in_velocity_exceeded`, and the platform security alert
  `sign_in_velocity` to every platform admin.

  Raised when, in one window, the installation has `instance_distinct` (50)
  submitted addresses with a failed password sign-in not since resolved, or
  `instance_failures` (500) credential failures in all. Modelled on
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
  address, never per network), `"api_exempt"` (the browser sign-in is
  challenged, `POST /api/auth/sign_in` is not: `CHALLENGE_API_SIGN_IN` is
  off), or `"no_provider"` (nothing can challenge a sign-in: no usable
  provider, or sign-in challenges switched off). No address, network or
  account is named.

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

  defp crossed(%{failures: failures, distinct: distinct, window_index: window_index}) do
    unresolved =
      if is_integer(distinct) and distinct >= SignInVelocity.threshold(:instance_distinct),
        do: SignInVelocity.unresolved(distinct, window_index)

    cond do
      is_integer(unresolved) and unresolved >= SignInVelocity.threshold(:instance_distinct) ->
        {:distinct, unresolved}

      failures >= SignInVelocity.threshold(:instance_failures) ->
        {:failures, nil}

      true ->
        {nil, nil}
    end
  end

  defp record(failures, distinct, window, count) do
    metadata = %{
      "failures" => failures,
      "distinct" => distinct,
      "window_minutes" => div(window, :timer.minutes(1)),
      "challenge" => challenge()
    }

    result =
      Repo.transaction(fn ->
        case Recorder.record(:sign_in_velocity_exceeded,
               scope: :instance,
               user: nil,
               metadata: Map.reject(metadata, fn {_key, value} -> is_nil(value) end)
             ) do
          {:ok, event} ->
            alert(count)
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
  # crossed: unresolved addresses, or credential failures.
  defp alert(count) do
    if Alerts.enabled?() and Alerts.platform_enabled?(kind()) do
      AlertGate.claim("platform", kind(), :platform, Accounts.default_org_id(), nil,
        window_ms: alert_window(),
        threshold_count: count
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

  defp failed(error) do
    Logger.error(
      "Security alerts: the failed sign-in signal was not recorded (#{inspect(error_kind(error))})"
    )

    :ok
  end

  defp error_kind(%{__struct__: module}), do: module
  defp error_kind(other), do: other
end
