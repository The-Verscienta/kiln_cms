defmodule KilnCMS.Accounts.RecoveryRequest do
  @moduledoc """
  Headless account-recovery requests (#2511): `POST /api/auth/recovery` asks
  for a password-reset link, a magic sign-in link or a sign-in unlock link, and
  is answered the same way whatever the address.

  Until this, `/api/auth` had sign-in and its second step only, so a headless
  front end had no way to start a recovery. Redeeming stays in the browser:
  each mail carries the same link the browser forms send, and the API has no
  route that spends one.

  ## The same answer, and the same time, for every address

  `request/3` checks the input (a known `kind`, a non-blank address), then hands
  the work off and returns `:ok` before anything is looked up, so the caller's
  `202` can depend neither in body nor in timing on whether the address has an
  account, is held after a restore, is the demo's, is paused, or is out of mail
  budget:

    * `:sign_in_unlock` goes through `KilnCMS.Accounts.request_sign_in_unlock/2`,
      which already hands off to `KilnCMS.Accounts.SignInUnlock.TaskSupervisor`;
    * `:password_reset` and `:magic_link` run AshAuthentication's own request
      actions (`User.:request_password_reset_token`, `User.:request_magic_link`)
      in a task under this module's supervisor (`task_supervisor/0`, at most
      20 at a time). Those are the actions the browser forms run, so the
      restore-hold lookup, the per-address mail budgets and the senders apply
      unchanged.

  A full supervisor drops the request: `[:kiln_cms, :accounts,
  :recovery_request_shed]` (measurement `count`, metadata `kind`; never an
  address) and a warning at most once a minute. The caller was answered either
  way and can ask again.

  ## Charged to the caller's address once

  The route sits behind `KilnCMSWeb.Plugs.RateLimit`'s `:auth` bucket. The
  reset and magic-link actions also charge `:auth` from inside
  (`KilnCMS.Accounts.ClientIpBudget`), but only when their context carries a
  client address, which only the LiveView sign-in pages put there; this path
  does not, so it is billed once.
  """
  require Logger

  alias AshAuthentication.Info
  alias AshAuthentication.Strategy
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security.Recorder

  @kinds [:password_reset, :magic_link, :sign_in_unlock]
  @shed_log_interval_seconds 60

  @typedoc "What a recovery request asks for."
  @type kind :: :password_reset | :magic_link | :sign_in_unlock

  @doc "The kinds a request may name, as atoms."
  @spec kinds() :: [kind()]
  def kinds, do: @kinds

  @doc "The kind a request's `kind` string names, or `:error`."
  @spec parse_kind(term()) :: {:ok, kind()} | :error
  def parse_kind(kind) when is_binary(kind) do
    case Enum.find(@kinds, &(Atom.to_string(&1) == kind)) do
      nil -> :error
      found -> {:ok, found}
    end
  end

  def parse_kind(_other), do: :error

  @doc "The supervisor the reset and magic-link requests hand off to."
  @spec task_supervisor() :: module()
  def task_supervisor, do: __MODULE__.TaskSupervisor

  @doc """
  Ask for a recovery mail of `kind` for `email`, with `context` the request's
  security context (`KilnCMS.Security.AuthEvents.context/2`). `:ok` for every
  address; `{:error, :invalid}` only for input that names no address, which
  says nothing about any account.
  """
  @spec request(kind(), term(), map()) :: :ok | {:error, :invalid}
  def request(kind, email, context) when kind in @kinds and is_map(context) do
    case address(email) do
      nil -> {:error, :invalid}
      address -> start(kind, address, context)
    end
  end

  defp address(email) when is_binary(email) do
    case String.trim(email) do
      "" -> nil
      address -> address
    end
  end

  defp address(_other), do: nil

  defp start(:sign_in_unlock, address, context) do
    # authorize?: false — a system-only action with no actor, as from
    # `/sign-in/unlock`; the org is the request host's, from `context`.
    case Accounts.request_sign_in_unlock(address,
           authorize?: false,
           context: Map.put(context, :recovery_surface, "api")
         ) do
      :ok -> :ok
      {:error, _invalid_input} -> {:error, :invalid}
    end
  end

  defp start(kind, address, context) do
    dispatch(kind, fn -> deliver(kind, address, context) end)
  end

  defp dispatch(kind, fun) do
    if config(:async, true) do
      case Task.Supervisor.start_child(task_supervisor(), fun) do
        {:ok, _pid} -> :ok
        {:error, _max_children} -> shed(kind)
      end
    else
      fun.()
    end

    :ok
  catch
    # `start_child/2` is a call: a supervisor that is restarting exits the
    # caller, and the requester must still get the one fixed answer.
    :exit, _reason -> shed(kind)
  end

  # The task's own boundary: the requester was answered before it started, so
  # a failure is logged and goes no further.
  defp deliver(kind, address, context) do
    {strategy, phase} = strategy(kind)

    # The strategy's own request action, as the browser forms run it. It
    # answers `:ok` whatever the address, and an error only for the per-IP
    # refusal, which this path never meets (see the moduledoc).
    #
    # `tenant:` is the request host's site, which the senders brand the mail
    # from (`KilnCMS.Branding.for_org/1`); the user lookup is not tenant-scoped.
    _ok_or_refused =
      Strategy.action(Info.strategy!(User, strategy), phase, %{"email" => address},
        context: context,
        tenant: context[Recorder.tenant_key()]
      )

    :ok
  rescue
    # Only the error's type: a message can quote the address, and anyone can
    # name any address here.
    error ->
      Logger.warning("Headless #{kind} request failed: #{inspect(error.__struct__)}")
      :ok
  catch
    :exit, _reason ->
      Logger.warning("Headless #{kind} request exited")
      :ok
  end

  defp strategy(:password_reset), do: {:password, :reset_request}
  defp strategy(:magic_link), do: {:magic_link, :request}

  defp shed(kind) do
    :telemetry.execute(
      [:kiln_cms, :accounts, :recovery_request_shed],
      %{count: 1},
      %{kind: kind}
    )

    now = System.monotonic_time(:second)
    clock = shed_clock()
    last = :atomics.get(clock, 1)

    if now - last >= @shed_log_interval_seconds and
         :atomics.compare_exchange(clock, 1, last, now) == :ok do
      Logger.warning(
        "Dropped a headless recovery request: the recovery task supervisor is full. " <>
          "Further drops are not logged for a minute."
      )
    end

    :ok
  end

  defp shed_clock do
    case :persistent_term.get({__MODULE__, :shed_clock}, nil) do
      nil ->
        clock = :atomics.new(1, signed: true)
        :atomics.put(clock, 1, System.monotonic_time(:second) - @shed_log_interval_seconds)
        :persistent_term.put({__MODULE__, :shed_clock}, clock)
        clock

      clock ->
        clock
    end
  end

  defp config(key, default) do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end
end
