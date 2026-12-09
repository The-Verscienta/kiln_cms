defmodule KilnCMS.Accounts.CustomDomainAudit do
  @moduledoc """
  Find the organizations whose stored `custom_domain` is not in the form tenant
  resolution looks it up in (#3281), and downcase the ones where that is all it
  takes.

  Tenant resolution downcases the request host and matches `custom_domain`
  exactly. Before #3281 the domain was stored as written, so an org saved with
  `WWW.Acme.com` was unreachable on its own domain. New writes are normalized
  (`KilnCMS.Accounts.Changes.NormalizeCustomDomain`); rows written before that
  are left for the operator, like slugs (`KilnCMS.Accounts.OrgSlugAudit`).

  `report/0` sorts each such org into one of two lists:

    * **fixable** — no other org's domain normalizes to the same host. That
      domain never resolved (the lookup is downcased), so normalizing it breaks
      nothing that worked: it makes the domain start working. `fix/0` does this.
    * **manual** — another org already holds the normalized host (`www.acme.com`
      beside `WWW.Acme.com`, or `WWW.Acme.com` beside `www.ACME.com`). The one
      requests reach today, if any, is the lowercase one; the operator decides
      which org keeps the domain.

  `mix kiln.org_domains [--fix]` prints it; in a release,
  `bin/kiln_cms eval 'KilnCMS.Release.org_domains()'`. The application warns
  at boot while the report is not empty.
  """

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.NormalizeCustomDomain
  alias KilnCMS.Accounts.Organization

  @typedoc """
  One org whose stored domain is not normalized: `fix` is the domain `fix/0`
  would store (`nil` when there is none), and `collision` the other orgs'
  stored domains that normalize to the same host.
  """
  @type finding :: %{
          org: %Organization{},
          fix: String.t() | nil,
          collision: [String.t()]
        }

  @doc """
  Every org whose `custom_domain` differs from its normalized form, split into
  `:fixable` and `:manual` findings (see the module doc).
  """
  @spec report() :: %{fixable: [finding()], manual: [finding()]}
  def report do
    # authorize?: false — operator tooling and a boot advisory, with no actor.
    # Nothing here is reachable from a web surface.
    orgs =
      [authorize?: false, query: [sort: [custom_domain: :asc]]]
      |> Accounts.list_organizations!()
      |> Enum.filter(&is_binary(&1.custom_domain))

    by_normalized =
      Enum.group_by(orgs, &NormalizeCustomDomain.normalize(&1.custom_domain), & &1.custom_domain)

    orgs
    |> Enum.flat_map(fn org ->
      normalized = NormalizeCustomDomain.normalize(org.custom_domain)

      if normalized == org.custom_domain do
        []
      else
        others = List.delete(Map.get(by_normalized, normalized, []), org.custom_domain)
        [%{org: org, fix: if(others == [], do: normalized), collision: others}]
      end
    end)
    |> Enum.split_with(&is_binary(&1.fix))
    |> then(fn {fixable, manual} -> %{fixable: fixable, manual: manual} end)
  end

  @doc """
  Normalize the domain of every `:fixable` org in `report/0`, logging each one.
  Returns the updated orgs, or the first org that could not be written.
  """
  @spec fix() :: {:ok, [Organization.t()]} | {:error, {Organization.t(), term()}}
  def fix do
    report().fixable
    |> Enum.reduce_while({:ok, []}, fn %{org: org, fix: domain}, {:ok, done} ->
      # authorize?: false — operator tooling with no actor, like `report/0`.
      case Accounts.update_organization(org, %{custom_domain: domain}, authorize?: false) do
        {:ok, updated} ->
          # A warning, not info: a tenant's host just changed, and that belongs
          # in the log a production deployment actually keeps.
          Logger.warning(
            "Organization #{org.id} custom domain normalized from " <>
              "#{inspect(org.custom_domain)} to #{inspect(domain)} (#3281)"
          )

          {:cont, {:ok, [updated | done]}}

        {:error, error} ->
          {:halt, {:error, {org, error}}}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  @doc """
  The boot warning's text, or `nil` when every stored domain is normalized.
  """
  @spec warning(%{fixable: [finding()], manual: [finding()]}) :: String.t() | nil
  def warning(%{fixable: [], manual: []}), do: nil

  def warning(%{fixable: fixable, manual: manual}) do
    domains = Enum.map_join(fixable ++ manual, ", ", &inspect(&1.org.custom_domain))

    "#{length(fixable) + length(manual)} organization custom domain(s) are stored with " <>
      "capitals or a trailing dot, so those sites are unreachable on their own domain: " <>
      "#{domains}. Run `mix kiln.org_domains` (in a release: bin/kiln_cms eval " <>
      "'KilnCMS.Release.org_domains()') to see which can simply be downcased (`--fix`) " <>
      "and which clash with another org."
  end

  @doc """
  What `mix kiln.org_domains` and `KilnCMS.Release.org_domains/1` run: `fix/0`
  first when `fix: true`, then `report/0`, printed through `shell`. `:ok` when
  every stored domain is normalized, `{:error, message}` otherwise.
  """
  @spec run_and_report(keyword(), (String.t() -> any())) :: :ok | {:error, String.t()}
  def run_and_report(opts, shell) do
    with :ok <- maybe_fix(opts[:fix], shell) do
      case print_report(shell) do
        :ok ->
          shell.("Every organization's custom domain is stored as requests name it.")
          :ok

        {:pending, count} ->
          {:error, "#{count} organization custom domain(s) are not normalized; see above."}
      end
    end
  end

  defp maybe_fix(true, shell) do
    case fix() do
      {:ok, orgs} ->
        shell.("Normalized #{length(orgs)} organization custom domain(s).")
        :ok

      {:error, {org, error}} ->
        message = if is_exception(error), do: Exception.message(error), else: inspect(error)

        {:error,
         "Could not normalize the custom domain #{inspect(org.custom_domain)}: #{message}"}
    end
  end

  defp maybe_fix(_flag, _shell), do: :ok

  defp print_report(shell) do
    %{fixable: fixable, manual: manual} = report()

    shell.(
      "Organizations whose custom domain is not normalized: #{length(fixable) + length(manual)}"
    )

    Enum.each(fixable, fn %{org: org, fix: domain} ->
      shell.(
        "  #{inspect(org.custom_domain)} (#{org.name}, #{org.id}) -> #{inspect(domain)} with --fix"
      )
    end)

    Enum.each(manual, fn %{org: org, collision: others} ->
      shell.(
        "  #{inspect(org.custom_domain)} (#{org.name}, #{org.id}): downcased it would clash " <>
          "with #{Enum.map_join(others, ", ", &inspect/1)}"
      )
    end)

    if fixable != [] do
      shell.("  Normalize the ones marked --fix: mix kiln.org_domains --fix")
    end

    if manual != [] do
      shell.(
        "  Decide which org keeps each clashing domain, and clear or change the others' " <>
          "custom domain yourself."
      )
    end

    case length(fixable) + length(manual) do
      0 -> :ok
      count -> {:pending, count}
    end
  end
end
