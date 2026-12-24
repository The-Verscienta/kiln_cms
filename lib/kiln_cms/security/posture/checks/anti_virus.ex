defmodule KilnCMS.Security.Posture.Checks.AntiVirus do
  @moduledoc """
  `core.antivirus` (part of #2263): whether the malware scanner
  (`KilnCMS.AntiVirus`) is set up correctly, answers, and has signatures less
  than a week old.

  **Not configured is not applicable, not a warning**: nothing in Kiln uses the
  scanner until forms can take file uploads. Everything else that is wrong is
  **Review**, never **Fix now**: a scanner that is down refuses files, it lets
  none through.

  Unlike every other check, this one makes a network call, to the operator's
  own `clamd`. `KilnCMS.AntiVirus.status/0` bounds it at 3 seconds, inside this
  check's deadline, and it is made only when a scanner is configured.

  `assess/2` judges what `status/0` answered, so a test needs no daemon.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.AntiVirus
  alias KilnCMS.Security.Posture

  @max_age_days 7

  @impl Kiln.Security.Check
  def id, do: "core.antivirus"

  @impl Kiln.Security.Check
  def title, do: gettext("Malware scanner")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "A scanner that is down refuses every file, and one with old signatures misses new malware."
      )

  @impl Kiln.Security.Check
  def scope, do: :deployment

  @impl Kiln.Security.Check
  def timeout, do: 4_000

  @impl Kiln.Security.Check
  def run(_context), do: assess(AntiVirus.status(), NaiveDateTime.utc_now())

  @doc false
  # The judgement, apart from the daemon it is about (see the moduledoc).
  @spec assess({:ok, AntiVirus.info()} | {:error, AntiVirus.reason()}, NaiveDateTime.t()) ::
          Kiln.Security.Check.Result.t()
  def assess({:error, :not_configured}, _now) do
    n_a(
      gettext("No malware scanner is set up. Nothing in Kiln uses one yet."),
      opts(%{configured: false})
    )
  end

  def assess({:error, :invalid_config}, _now) do
    warn(
      gettext(
        "The malware scanner's settings can't be used, so it is off. Set CLAMAV_HOST or CLAMAV_SOCKET, not both, and give the socket's full path."
      ),
      opts(%{configured: false})
    )
  end

  def assess({:error, reason}, _now) do
    warn(
      gettext("The malware scanner doesn't answer, so every file would be refused."),
      opts(%{configured: true, reachable: false, reason: Atom.to_string(reason)})
    )
  end

  def assess({:ok, %{version: version, signatures_at: nil}}, _now) do
    warn(
      gettext("The malware scanner answers, but doesn't say how old its signatures are."),
      opts(%{configured: true, reachable: true, version: version}, [version])
    )
  end

  def assess({:ok, %{version: version, signatures_at: at}}, now) do
    days = max(NaiveDateTime.diff(now, at, :day), 0)
    date = at |> NaiveDateTime.to_date() |> Date.to_iso8601()

    opts =
      opts(
        %{
          configured: true,
          reachable: true,
          version: version,
          signatures_date: date,
          signatures_age_days: days
        },
        [version, gettext("Signatures from %{date}.", date: date)]
      )

    if days > @max_age_days,
      do:
        warn(
          gettext(
            "The malware scanner's signatures are more than %{days} days old. Check that freshclam runs.",
            days: @max_age_days
          ),
          opts
        ),
      else: pass(gettext("The malware scanner answers and its signatures are up to date."), opts)
  end

  defp opts(facts, details \\ []),
    do: [details: details, docs_url: Posture.docs_url("malware-scanner"), facts: facts]
end
