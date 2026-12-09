defmodule KilnCMS.Security.Posture.Checks.BreachedPasswords do
  @moduledoc """
  `core.breached_passwords` (#2252): what happens when an administrator sets a
  password that is in a known breach (`KilnCMS.Accounts.PasswordPolicy`,
  #2240). Only `:block` passes; `:warn` warns; `:off`, or the deployment's
  switch off (`BREACHED_PASSWORD_CHECK=false`), fails.

  Asks `PasswordPolicy.read/2` for an administrator: the ladder enforcement
  climbs, but able to say the site's row could not be read, which
  enforcement answers as `:warn` and this as `:unknown`.

  The `sign_in_check` fact says whether the site also checks its
  administrators' passwords when they sign in (#2407,
  `PasswordPolicy.read_sign_in_check/1`). It describes what happens, not the
  box: false while the deployment's switch is off, and false under Off, where
  nothing is looked up at sign-in even with the box ticked (#3692). It does not
  change the status; when true (under Block or Warn) it adds a sentence to the
  summary (#3439).
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Accounts.BreachedPassword
  alias KilnCMS.Accounts.PasswordPolicy
  alias KilnCMS.Security.Posture

  @impl Kiln.Security.Check
  def id, do: "core.breached_passwords"

  @impl Kiln.Security.Check
  def title, do: gettext("Breached passwords")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "A password that has appeared in a breach is among the first an attacker tries. Refusing one for administrators closes that door."
      )

  @impl Kiln.Security.Check
  def scope, do: :site

  @impl Kiln.Security.Check
  def run(%{org_id: org_id}) do
    enabled? = BreachedPassword.enabled?()

    opts = [
      fix_path: "/editor/password-policy",
      docs_url: Posture.docs_url("breached-passwords")
    ]

    case PasswordPolicy.read(org_id, :admin) do
      {:ok, :off} when not enabled? ->
        fail(
          gettext(
            "Breached-password checks are off for this installation (BREACHED_PASSWORD_CHECK=false)."
          ),
          Keyword.put(
            opts,
            :facts,
            Map.merge(
              %{deployment_enabled: false, admin_policy: "off"},
              sign_in_check(org_id, false)
            )
          )
        )

      {:ok, :block} ->
        sign_in_check = sign_in_check(org_id, true)

        pass(
          with_sign_in(
            gettext("A breached password is refused for administrators."),
            sign_in_check
          ),
          Keyword.put(
            opts,
            :facts,
            Map.merge(%{deployment_enabled: true, admin_policy: "block"}, sign_in_check)
          )
        )

      {:ok, :warn} ->
        sign_in_check = sign_in_check(org_id, true)

        warn(
          with_sign_in(
            gettext("A breached password is allowed with a warning, administrators included."),
            sign_in_check
          ),
          Keyword.put(
            opts,
            :facts,
            Map.merge(%{deployment_enabled: true, admin_policy: "warn"}, sign_in_check)
          )
        )

      {:ok, :off} ->
        fail(
          gettext("New passwords are not checked against known breaches."),
          Keyword.put(
            opts,
            :facts,
            Map.merge(
              %{deployment_enabled: true, admin_policy: "off"},
              sign_in_check(org_id, false)
            )
          )
        )

      :error ->
        unknown(gettext("The site's password policy could not be read."), opts)
    end
  end

  defp with_sign_in(summary, %{sign_in_check: true}),
    do: summary <> " " <> gettext("Administrators are also checked at sign-in.")

  defp with_sign_in(summary, _sign_in_check), do: summary

  # `checks?` is whether the policy looks anything up at all: false with the
  # deployment's switch off and under Off (#3692), where the box changes
  # nothing at sign-in. Omitted when the row cannot be read: a fact the check
  # cannot see is not reported as false.
  defp sign_in_check(org_id, checks?) do
    case PasswordPolicy.read_sign_in_check(org_id) do
      {:ok, check?} -> %{sign_in_check: checks? and check?}
      :error -> %{}
    end
  end
end
