defmodule KilnCMS.AntiVirus do
  @moduledoc """
  Scans a file for malware with the operator's ClamAV daemon (#2263).

  It scans the files visitors send through a public form's file field, and
  nothing else: only `KilnCMS.Forms.Files.accept/2` calls it, for
  `KilnCMS.Forms.Uploads`, after every cheaper refusal of the submission
  (`KilnCMS.Forms.submit/3`). Without a scanner no form takes a file.

  Off unless `CLAMAV_HOST` or `CLAMAV_SOCKET` is set (`config/runtime/media.exs`).
  Kiln boots, and runs, whether or not the daemon answers.

  ## It fails closed

  `scan/1` answers `:clean` for one thing only: the scanner read the whole
  file and said, in exactly the words it uses for that, that it found nothing.
  Every other outcome is `{:infected, name}` or `{:error, reason}`, and **a
  caller must refuse the file on both**. That includes a scanner that is not
  configured, a daemon that is down, slow, or answers something unexpected, a
  file over the daemon's size limit, and a crash in here.

  | `reason` | Meaning |
  | --- | --- |
  | `:not_configured` | neither `CLAMAV_HOST` nor `CLAMAV_SOCKET` is set |
  | `:invalid_config` | both are set, or the socket path is not absolute |
  | `:busy` | too many scans at once on this node (`KilnCMS.AntiVirus.Gate`) |
  | `:unreachable` | no connection to the daemon |
  | `:timeout` | the scan did not finish within `CLAMAV_TIMEOUT_MS` |
  | `:connection_lost` | the daemon hung up without an answer, or before it could be read |
  | `:size_limit` | the file is over the daemon's `StreamMaxLength` |
  | `:limits_exceeded` | the daemon stopped part-way, at one of its scan limits |
  | `:too_small` | 5 bytes or fewer: the daemon answers `OK` to those without looking |
  | `:scanner_error` | the daemon answered an error |
  | `:unexpected_reply` | the answer was cut, too long, too early or unknown |
  | `:unreadable_file` | the file could not be read, or changed size while it was |
  | `:failed` | something raised or exited |

  ## What a clean answer does not cover

  "Clean" is the daemon's word, within the daemon's own limits. By default
  `clamd` also answers `OK` for a file it stopped scanning part-way (too many
  nested archives, `MaxScanTime` reached) and for an encrypted document it
  could not open, and it has no command that says whether it is set up that
  way. The operator has to set `AlertExceedsMax yes`, which turns the first into
  `:limits_exceeded` here; `docs/environment-variables.md` lists the
  `clamd.conf` settings. A caller that must refuse encrypted documents checks
  for them itself.

  ## Configuration

      config :kiln_cms, KilnCMS.AntiVirus,
        host: "clamav",            # or socket: "/run/clamav/clamd.sock"
        port: 3310,
        timeout_ms: 30_000

  Set by the operator only, never from a site's settings, so the address is not
  checked against private ranges: a private address is what it should be.

  ## Telemetry

  `[:kiln_cms, :antivirus, :scan]`, once per `scan/1`: `duration` (native
  units, waiting for a slot included), and `result` (`:clean`, `:infected`,
  `:error`) with `reason` (one of the above, or `:none`). Never a file name or
  a signature name.
  """

  alias KilnCMS.AntiVirus.{Clamd, Gate}

  require Logger

  @reasons ~w(not_configured invalid_config busy unreachable timeout connection_lost size_limit
              limits_exceeded too_small scanner_error unexpected_reply unreadable_file failed)a

  @default_timeout_ms 30_000
  # How long a scan may wait for a slot: at most half its deadline, so that a
  # full node answers `:busy` and not `:timeout`, and a scan that gets a slot has
  # time left to use it.
  @max_queue_ms 10_000
  # Under the posture check's own deadline (`core.antivirus`, 4 s).
  @status_timeout_ms 3_000

  @type reason ::
          :not_configured
          | :invalid_config
          | :busy
          | :unreachable
          | :timeout
          | :connection_lost
          | :size_limit
          | :limits_exceeded
          | :too_small
          | :scanner_error
          | :unexpected_reply
          | :unreadable_file
          | :failed

  @type result :: :clean | {:infected, String.t()} | {:error, reason()}

  @typedoc """
  What a reachable scanner says about itself. `signatures_at` is `nil` when the
  daemon did not name a date (it has no signatures loaded, or an unknown format).
  """
  @type info :: %{version: String.t(), signatures_at: NaiveDateTime.t() | nil}

  @doc """
  Scans the file at `path`. `config` is this module's configuration, and
  `deadline` the `System.monotonic_time(:millisecond)` to answer by.
  """
  @callback scan(path :: Path.t(), config :: keyword(), deadline :: integer()) :: result()

  @doc "Asks the scanner whether it is up, and how old its signatures are."
  @callback status(config :: keyword(), deadline :: integer()) ::
              {:ok, info()} | {:error, reason()}

  @doc "Every reason `scan/1` and `status/0` can answer."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc "Whether a scanner is set up. It may still be down: see `status/0`."
  @spec configured?() :: boolean()
  def configured?, do: check_config(config()) == :ok

  @doc """
  Scans the file at `path`. Only `:clean` lets a file through; see the
  moduledoc.
  """
  @spec scan(Path.t()) :: result()
  def scan(path) when is_binary(path) do
    started = System.monotonic_time()
    config = config()

    result =
      config
      |> bounded(timeout_ms(config), fn deadline ->
        Gate.run(fn -> adapter(config).scan(path, config, deadline) end,
          timeout: min(div(timeout_ms(config), 2), @max_queue_ms)
        )
      end)
      |> normalize_scan()

    report(result, System.monotonic_time() - started)
    result
  end

  @doc """
  Whether the scanner answers, and what it says about itself. Takes at most
  3 seconds, and does not wait for a scan slot.
  """
  @spec status() :: {:ok, info()} | {:error, reason()}
  def status do
    config = config()

    config
    |> bounded(@status_timeout_ms, fn deadline -> adapter(config).status(config, deadline) end)
    |> case do
      {:ok, %{version: version, signatures_at: _at}} = ok when is_binary(version) -> ok
      {:error, reason} when reason in @reasons -> {:error, reason}
      _off_contract -> {:error, :failed}
    end
  end

  # An adapter that breaks its contract has not said "clean".
  defp normalize_scan(:clean), do: :clean
  defp normalize_scan({:infected, name}) when is_binary(name), do: {:infected, name}
  defp normalize_scan({:error, reason}) when reason in @reasons, do: {:error, reason}
  defp normalize_scan(_off_contract), do: {:error, :failed}

  # Runs `fun` in a process of its own, killed at the deadline, because not every
  # step takes one: OTP's name lookup ignores the timeout it is given and can
  # block for many seconds. Linked, so it dies with a killed caller, and its
  # slot, socket and file are freed with it.
  defp bounded(config, timeout, fun) do
    with :ok <- check_config(config), do: run_bounded(timeout, fun)
  end

  defp run_bounded(timeout, fun) do
    deadline = System.monotonic_time(:millisecond) + timeout
    task = Task.async(fn -> guarded(fn -> fun.(deadline) end) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      nil -> {:error, :timeout}
      {:exit, _reason} -> {:error, :failed}
    end
  end

  # The last line of "fails closed": whatever goes wrong, including a gate that
  # is not running, is an error the caller refuses on. Logs the kind of failure
  # and not its message, which can quote the file's path.
  defp guarded(fun) do
    fun.()
  rescue
    error ->
      Logger.error("Antivirus: the scanner client raised #{inspect(error.__struct__)}")
      {:error, :failed}
  catch
    kind, _reason ->
      Logger.error("Antivirus: the scanner client failed (#{kind})")
      {:error, :failed}
  end

  defp report(result, duration) do
    {outcome, reason} =
      case result do
        :clean -> {:clean, :none}
        {:infected, _name} -> {:infected, :none}
        {:error, reason} -> {:error, reason}
      end

    :telemetry.execute([:kiln_cms, :antivirus, :scan], %{duration: duration}, %{
      result: outcome,
      reason: reason
    })

    case result do
      :clean -> :ok
      {:infected, name} -> Logger.warning("Antivirus: a file was refused, found #{name}")
      {:error, reason} -> Logger.warning("Antivirus: a file could not be scanned (#{reason})")
    end
  end

  defp check_config(config) do
    host = config[:host]
    socket = config[:socket]

    cond do
      config[:invalid] -> {:error, :invalid_config}
      host && socket -> {:error, :invalid_config}
      host || socket -> :ok
      true -> {:error, :not_configured}
    end
  end

  defp timeout_ms(config), do: Keyword.get(config, :timeout_ms, @default_timeout_ms)
  defp adapter(config), do: Keyword.get(config, :adapter, Clamd)
  defp config, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
