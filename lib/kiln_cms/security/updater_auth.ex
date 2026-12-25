defmodule KilnCMS.Security.UpdaterAuth do
  @moduledoc """
  Turns a presented updater token into the actor a request runs as (ADR
  0121): `KilnCMS.Security.UpdaterCredential` in,
  `KilnCMS.Security.Updater` out. `KilnCMSWeb.Plugs.UpdaterAuth` is its one
  caller.

  `authenticate/3` answers `{:ok, updater}` or `:error`, and `:error` says
  nothing about why. A token is refused when:

    * it does not start with `kilnup_`, or is longer than any token this
      makes. Nothing else about it is read before it is hashed;
    * no credential has its hash, or the one that has is revoked or expired
      (on the database's clock, in the lookup's filter);
    * the credential is bound to networks (`allowed_cidrs`) and the address
      is outside every one, or unknown (`nil`). The matcher is the one an
      API key's networks use (`KilnCMS.Security.Cidr.any_contains?/2`), and
      it fails closed.

  The lookup and the note of use run as
  `KilnCMS.Security.upgrades_system/0`. A lookup that fails (the database
  down, the grant taken away) raises: that is not a verdict on the token.

  ## What is recorded

  Nothing for a token that authenticated, and nothing for one that is
  unknown, revoked or expired: an API key records none of those either, and
  anyone can send a made-up token. A **live credential presented from
  outside its networks** records `updater_credential_network_refused` in the
  instance security log, as an API key's `api_key_network_refused` does,
  with the credential as the target, its name, and the request's address and
  user agent. Only a holder of the token can cause it, and it is written at
  most once per credential per alert window on each node
  (`KilnCMSWeb.RateLimit`, the gate `KilnCMS.Security.ApiKeyNetwork` uses).
  It raises no alert.

  ## The note of use

  `last_used_at` is written at most once a minute per credential
  (`KilnCMS.Security.UpdaterCredential.touch_interval_seconds/0`). The
  credential just read says when it was last written, so a poll inside the
  minute sends no statement at all; the action's filter covers two requests
  that raced past that. The write is best-effort: a failure, one that
  raises or exits included (a dropped connection, a pool with no free
  connection), is logged at warning, without the token, its hash or the
  credential's id, and the request goes on. A refused presentation is never
  noted as a use.
  """

  require Logger

  alias KilnCMS.Security
  alias KilnCMS.Security.Alerts
  alias KilnCMS.Security.Cidr
  alias KilnCMS.Security.Recorder
  alias KilnCMS.Security.Updater
  alias KilnCMS.Security.UpdaterCredential
  alias KilnCMSWeb.RateLimit

  @token_prefix UpdaterCredential.prefix() <> "_"

  # Longer than any token `:mint` makes (68 bytes): bounds what is hashed.
  @max_token_bytes 128

  @doc "What every updater token starts with, underscore included."
  @spec token_prefix() :: String.t()
  def token_prefix, do: @token_prefix

  @doc """
  The updater `token` signs in as when presented from `ip`, or `:error` (see
  the moduledoc). `request` is the request's context
  (`KilnCMS.Security.Recorder.request_context/1`), for the event a refusal
  by network records. `touch` is the last-use write, a seam for tests.
  """
  @spec authenticate(term(), :inet.ip_address() | nil, map(), (struct() -> term())) ::
          {:ok, Updater.t()} | :error
  def authenticate(token, ip, request \\ %{}, touch \\ &touch/1)

  def authenticate(@token_prefix <> _ = token, ip, request, touch)
      when byte_size(token) <= @max_token_bytes do
    hash = UpdaterCredential.hash_token(token)

    case Security.live_updater_credential_by_token_hash!(hash,
           actor: Security.upgrades_system(),
           authorize_with: :error
         ) do
      nil -> :error
      credential -> admit(credential, ip, request, touch)
    end
  end

  def authenticate(_token, _ip, _request, _touch), do: :error

  defp admit(credential, ip, request, touch) do
    if allowed_from?(credential, ip) do
      note_use(credential, touch)
      {:ok, Updater.new(credential.id)}
    else
      refuse(credential, request)
      :error
    end
  end

  defp allowed_from?(%{allowed_cidrs: cidrs}, _ip) when cidrs in [nil, []], do: true
  defp allowed_from?(%{allowed_cidrs: cidrs}, ip), do: Cidr.any_contains?(cidrs, ip)

  # Skipped without a statement while the last write is inside the interval.
  defp note_use(credential, touch) do
    if stale?(credential.last_used_at), do: best_effort(credential, touch)
    :ok
  end

  # The request was authenticated before this ran, and when the credential
  # was last used is bookkeeping: nothing that goes wrong here, a raised
  # database error or an exit from the pool included, may refuse or fail the
  # request. So this is a boundary that rescues, and logs the error's type
  # only: its fields may carry the credential's id.
  defp best_effort(credential, touch) do
    case touch.(credential) do
      {:ok, _credential} ->
        :ok

      # The filter matched no row: another request wrote it first, or the
      # credential was revoked since the lookup.
      {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} ->
        :ok

      {:error, %{__struct__: type}} ->
        touch_failed(type)

      _other ->
        touch_failed(:unexpected_answer)
    end
  rescue
    error -> touch_failed(error.__struct__)
  catch
    :exit, _reason -> touch_failed(:exit)
  end

  defp touch(credential),
    do: Security.touch_updater_credential_last_used(credential, actor: Security.upgrades_system())

  defp touch_failed(type),
    do: Logger.warning("Updater credential last-use write failed (#{inspect(type)})")

  defp stale?(nil), do: true

  defp stale?(%DateTime{} = at),
    do: DateTime.diff(DateTime.utc_now(), at) >= UpdaterCredential.touch_interval_seconds()

  # Always `:ok`: the refusal is what matters, and it is sent whatever
  # happens here.
  defp refuse(credential, request) do
    case RateLimit.hit("security_updater_network:#{credential.id}", Alerts.window_ms(), 1) do
      {:allow, _count} -> dispatch(credential, request)
      {:deny, _retry_after} -> :ok
    end

    :ok
  rescue
    _error ->
      Logger.warning("UpdaterAuth: could not note a refused credential; skipped")
      :ok
  end

  # Off the request path, as `ApiKeyNetwork` does: `:async_analytics` is off
  # under test, where a detached task would run outside the SQL sandbox.
  defp dispatch(credential, request) do
    if Application.get_env(:kiln_cms, :async_analytics, true) do
      Task.Supervisor.start_child(KilnCMS.TaskSupervisor, fn -> record(credential, request) end)
    else
      record(credential, request)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  defp record(credential, request) do
    Recorder.record_after_commit(:updater_credential_network_refused,
      scope: :instance,
      user: nil,
      target_type: "updater_credential",
      target_id: credential.id,
      metadata: %{"name" => credential.name},
      request: request
    )
  end
end
