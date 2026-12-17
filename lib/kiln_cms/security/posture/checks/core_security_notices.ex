defmodule KilnCMS.Security.Posture.Checks.CoreSecurityNotices do
  @moduledoc """
  `core.security_notices` (#2522): whether a security notice kilncms.dev
  publishes covers the running Kiln (`Kiln.SecurityNotices.Core`) or the
  plugin SDK it bundles (#2626, `Kiln.SecurityNotices.Sdk`, against
  `Kiln.Plugins.Health.sdk_version/0`), read from
  `Kiln.SecurityNotices`' cache only, so the check never waits on the network.
  On a cold cache it asks `Kiln.SecurityNotices.warm/0` to fetch in the
  background and answers `:unknown` until the answer is cached. The fetch is
  the one the plugin health check shares, so both checks on one page make at
  most one request.

    * a notice whose affected range covers this version, or the bundled SDK's
      — `:fail`, at any severity: the issue's rule, and a known hole in the
      running core, or in the SDK every plugin runs on, is a way into the
      whole installation (plugins keep low and medium as warn);
    * a notice naming the core or the SDK that can't be placed against its
      version (its range is unreadable, it names several packages, or the
      version can't be read) — `:unknown`;
    * otherwise `:pass`.

  The affected range alone decides; `patched_versions` is only displayed
  (ADR 0116).

  The update check turned off (`KILN_UPDATE_CHECK=false`) is `:n_a` with no
  request, even if the plugin health check filled the cache; so is a notices
  feed that is turned off or that a fork or mirror does not name.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Kiln.Plugins.Health
  alias Kiln.Plugins.Health.Notice
  alias Kiln.SecurityNotices
  alias Kiln.SecurityNotices.Core
  alias Kiln.SecurityNotices.Sdk
  alias KilnCMS.Security.Posture

  @max_details 10

  @impl Kiln.Security.Check
  def id, do: "core.security_notices"

  @impl Kiln.Security.Check
  def title, do: gettext("Security notices for Kiln")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "A published security notice for the running Kiln is a known way into the whole installation until it is updated."
      )

  @impl Kiln.Security.Check
  def scope, do: :deployment

  @impl Kiln.Security.Check
  def run(_context) do
    if Kiln.Updates.enabled?(), do: run_enabled(), else: off()
  end

  defp run_enabled do
    case SecurityNotices.cached() do
      nil ->
        SecurityNotices.warm()

        unknown(
          gettext("Checking security notices; reopen this page in a minute."),
          opts(facts: %{pending: true})
        )

      :disabled ->
        n_a(
          gettext(
            "The security notices feed is turned off (KILN_SECURITY_NOTICES_URL=false, or a fork or mirror of the update feed)."
          ),
          opts()
        )

      {:error, :invalid_notices_url} ->
        unknown(
          gettext(
            "KILN_SECURITY_NOTICES_URL is not an absolute http(s) URL, so no notice was checked."
          ),
          opts()
        )

      {:error, _reason} ->
        unknown(
          gettext("Could not reach the security notices feed. Open System to check."),
          opts()
        )

      {:ok, notices} ->
        result(
          Core.status(notices, Kiln.Version.version()),
          Sdk.status(notices, Health.sdk_version())
        )
    end
  end

  defp off do
    n_a(
      gettext("Security notice checks are turned off (KILN_UPDATE_CHECK=false)."),
      opts()
    )
  end

  @typedoc "Where the notices place against the core's or the SDK's version."
  @type placed :: {:ok, Core.status() | Sdk.status()} | {:error, :unknown_version}

  @doc """
  The posture answer for `Kiln.SecurityNotices.Core.status/2` and
  `Kiln.SecurityNotices.Sdk.status/2`. Pure; `run/1` calls it with the cached
  notices, System's Updates card and tests with their own.

  A match on either fails. Short of that, a notice that can't be placed, or a
  version that can't be read while a notice names its package, is unknown.
  """
  @spec result(placed(), placed()) :: Kiln.Security.Check.Result.t()
  def result(core, sdk) do
    core = parts(core)
    sdk = parts(sdk)

    facts = %{
      version: core.version,
      affected: length(core.affected),
      unplaceable: length(core.unplaceable),
      notices: Enum.map_join(core.affected, ", ", & &1.id),
      sdk_version: sdk.version,
      sdk_affected: length(sdk.affected),
      sdk_unplaceable: length(sdk.unplaceable),
      sdk_notices: Enum.map_join(sdk.affected, ", ", & &1.id)
    }

    unknown_versions =
      if(core.unknown_version?, do: [core_version_line()], else: []) ++
        if sdk.unknown_version?, do: [sdk_version_line()], else: []

    # A few lines are kept for the SDK's matches, so many on the core can't
    # push out the ones the summary names.
    sdk_affected = Enum.map(sdk.affected, &sdk_affected_detail/1)
    core_room = @max_details - min(length(sdk_affected), 3)

    found =
      Enum.take(Enum.map(core.affected, &affected_detail/1), core_room) ++
        sdk_affected ++
        Enum.map(core.unplaceable, &unplaceable_detail/1) ++
        Enum.map(sdk.unplaceable, &sdk_unplaceable_detail/1)

    {status, summary} = verdict(core, sdk)
    details = Enum.take(found ++ (unknown_versions -- [summary]), @max_details)
    details = if status == :pass, do: [], else: details

    apply_status(status, summary, opts(details: details, facts: facts))
  end

  defp parts({:ok, %{version: version, affected: affected, unplaceable: unplaceable}}),
    do: %{version: version, affected: affected, unplaceable: unplaceable, unknown_version?: false}

  defp parts({:error, :unknown_version}),
    do: %{version: nil, affected: [], unplaceable: [], unknown_version?: true}

  defp verdict(%{affected: [_ | _]} = core, %{affected: [_ | _]} = sdk) do
    {:fail,
     gettext(
       "Security notices cover Kiln %{version} and the plugin SDK it bundles (kiln_plugin %{sdk_version}).",
       version: core.version,
       sdk_version: sdk.version
     )}
  end

  defp verdict(%{affected: [_ | _] = affected} = core, _sdk) do
    {:fail,
     ngettext(
       "A security notice covers Kiln %{version}.",
       "%{count} security notices cover Kiln %{version}.",
       length(affected),
       version: core.version
     )}
  end

  defp verdict(_core, %{affected: [_ | _] = affected} = sdk) do
    {:fail,
     ngettext(
       "A security notice covers the plugin SDK this Kiln bundles (kiln_plugin %{version}).",
       "%{count} security notices cover the plugin SDK this Kiln bundles (kiln_plugin %{version}).",
       length(affected),
       version: sdk.version
     )}
  end

  defp verdict(%{unknown_version?: true}, _sdk), do: {:unknown, core_version_line()}

  defp verdict(%{unplaceable: [_ | _]}, _sdk),
    do: {:unknown, gettext("A security notice names Kiln but can't be matched to this version.")}

  defp verdict(_core, %{unknown_version?: true}), do: {:unknown, sdk_version_line()}

  defp verdict(_core, %{unplaceable: [_ | _]}),
    do:
      {:unknown,
       gettext(
         "A security notice names the plugin SDK (kiln_plugin) but can't be matched to its version."
       )}

  defp verdict(core, _sdk) do
    {:pass,
     gettext("No published security notice covers Kiln %{version} or the plugin SDK it bundles.",
       version: core.version
     )}
  end

  defp apply_status(:fail, summary, opts), do: fail(summary, opts)
  defp apply_status(:unknown, summary, opts), do: unknown(summary, opts)
  defp apply_status(:pass, summary, opts), do: pass(summary, opts)

  defp core_version_line, do: gettext("Could not read this Kiln's version.")

  defp sdk_version_line,
    do:
      gettext(
        "A security notice names the plugin SDK (kiln_plugin), but the version this Kiln bundles can't be read."
      )

  @doc """
  One translated line for a notice that covers the running version: its id,
  severity and the release that fixes it, if one is listed. System's Updates
  card shows the same words.
  """
  @spec affected_detail(Notice.t()) :: String.t()
  def affected_detail(%Notice{} = notice) do
    case fixed_in(notice.patched) do
      nil ->
        gettext("%{id} (%{severity}): no fixed release is listed yet.",
          id: notice.id,
          severity: severity(notice.severity)
        )

      patched ->
        gettext("%{id} (%{severity}): fixed in %{patched}.",
          id: notice.id,
          severity: severity(notice.severity),
          patched: patched
        )
    end
  end

  defp unplaceable_detail(%Notice{} = notice) do
    case Kiln.Plugins.Health.Evaluate.parse_affected(notice.affected) do
      :error ->
        gettext("%{id}: its affected versions can't be read.", id: notice.id)

      {:ok, _requirements} ->
        gettext("%{id} names several packages; whether it covers Kiln can't be told.",
          id: notice.id
        )
    end
  end

  @doc """
  One translated line for a notice that covers the bundled plugin SDK, as
  `affected_detail/1` words one for the core.
  """
  @spec sdk_affected_detail(Notice.t()) :: String.t()
  def sdk_affected_detail(%Notice{} = notice) do
    case fixed_in(notice.patched) do
      nil ->
        gettext("%{id} (%{severity}, plugin SDK): no fixed release is listed yet.",
          id: notice.id,
          severity: severity(notice.severity)
        )

      patched ->
        gettext("%{id} (%{severity}, plugin SDK): fixed in %{patched}.",
          id: notice.id,
          severity: severity(notice.severity),
          patched: patched
        )
    end
  end

  defp sdk_unplaceable_detail(%Notice{} = notice) do
    case Sdk.unplaceable_reason(notice) do
      :unreadable ->
        gettext("%{id}: its affected versions of the plugin SDK can't be read.", id: notice.id)

      :shared ->
        gettext(
          "%{id} names several packages; whether it covers the plugin SDK can't be told.",
          id: notice.id
        )
    end
  end

  # The published text as is, for the reader only: it never decides the
  # verdict (`Kiln.SecurityNotices.Core`). Blank and `unknown` say nothing.
  defp fixed_in(patched) when is_binary(patched) do
    trimmed = String.trim(patched)
    if trimmed == "" or String.downcase(trimmed) == "unknown", do: nil, else: trimmed
  end

  defp fixed_in(_patched), do: nil

  defp severity(:low), do: gettext("low")
  defp severity(:medium), do: gettext("medium")
  defp severity(:high), do: gettext("high")
  defp severity(:critical), do: gettext("critical")
  defp severity(_unknown), do: gettext("severity unknown")

  defp opts(extra \\ []) do
    Keyword.merge(
      [fix_path: "/editor/system", docs_url: Posture.docs_url("security-notices-for-kiln")],
      extra
    )
  end
end
