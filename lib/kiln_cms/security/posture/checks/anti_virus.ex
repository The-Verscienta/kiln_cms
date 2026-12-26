defmodule KilnCMS.Security.Posture.Checks.AntiVirus do
  @moduledoc """
  `core.antivirus` (part of #2263): whether the malware scanner
  (`KilnCMS.AntiVirus`) is set up correctly, answers, and has signatures less
  than a week old.

  **Not configured is not applicable** while no form on the deployment has a
  file upload field: nothing else in Kiln uses the scanner. Once one does it is
  **Review**: without a scanner forms take no files, and a form with a required
  file upload is closed (`KilnCMS.Forms.Uploads`). Everything else that is wrong
  is **Review** too, never **Fix now**: a scanner that is down refuses files, it
  lets none through.

  Unlike every other check, this one makes a network call, to the operator's
  own `clamd`. `KilnCMS.AntiVirus.status/0` bounds it at 3 seconds, inside this
  check's deadline, and it is made only when a scanner is configured.

  `assess/3` judges what `status/0` answered and whether any form has a file
  field, so a test needs no daemon and no form.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.AntiVirus
  alias KilnCMS.Repo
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
  def run(_context) do
    # Asked only when it decides something: with a scanner set up the answer
    # is about the scanner alone.
    case AntiVirus.status() do
      {:error, :not_configured} = status ->
        assess(status, NaiveDateTime.utc_now(), file_fields?())

      status ->
        assess(status, NaiveDateTime.utc_now(), false)
    end
  end

  # Whether any form of any site has a file upload field. Asks the table for
  # a yes or no across sites, as this check is the deployment's: no row, name
  # or site leaves the query.
  defp file_fields? do
    Repo.exists?(from(f in "form_fields", where: f.field_type == "file"))
  end

  @doc false
  # The judgement, apart from the daemon and the forms it is about (see the
  # moduledoc). `file_fields?` is read only when no scanner is set up.
  @spec assess(
          {:ok, AntiVirus.info()} | {:error, AntiVirus.reason()},
          NaiveDateTime.t(),
          boolean()
        ) :: Kiln.Security.Check.Result.t()
  def assess({:error, :not_configured}, _now, false) do
    n_a(
      gettext(
        "No malware scanner is set up. No form has a file upload field, so nothing uses one."
      ),
      opts(%{configured: false, file_fields: false})
    )
  end

  def assess({:error, :not_configured}, _now, true) do
    warn(
      gettext(
        "No malware scanner is set up, so forms can't take files: a form with a required file upload is closed."
      ),
      opts(%{configured: false, file_fields: true})
    )
  end

  def assess({:error, :invalid_config}, _now, _file_fields?) do
    warn(
      gettext(
        "The malware scanner's settings can't be used, so it is off. Set CLAMAV_HOST or CLAMAV_SOCKET, not both, and give the socket's full path."
      ),
      opts(%{configured: false})
    )
  end

  def assess({:error, reason}, _now, _file_fields?) do
    warn(
      gettext("The malware scanner doesn't answer, so every file would be refused."),
      opts(%{configured: true, reachable: false, reason: Atom.to_string(reason)})
    )
  end

  def assess({:ok, %{version: version, signatures_at: nil}}, _now, _file_fields?) do
    warn(
      gettext("The malware scanner answers, but doesn't say how old its signatures are."),
      opts(%{configured: true, reachable: true, version: version}, [version])
    )
  end

  def assess({:ok, %{version: version, signatures_at: at}}, now, _file_fields?) do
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
