defmodule KilnCMS.Security.Posture.Checks.SiteHumanVerification do
  @moduledoc """
  `core.site_human_verification` (#4097): whether the human-verification
  provider and keys the site saved for its own forms
  (`KilnCMS.Challenge.SiteSettings`, #2505) can be used. While they can't, every
  entry to a form that asks for a check is held in Spam or refused, and the
  `form_check_unusable` alert waits for someone to submit one. This says so
  without a submission.

  Reads `KilnCMS.Challenge.UnusableSettings.status/1`: the settings row,
  uncached, and the site's security log. It never asks the provider.

    * **warn** when the provider is no longer one the site may use, when the
      saved secret does not decrypt, or when the provider refused the secret on
      a submission since the settings were last saved.
    * **pass** when none of those holds. That does not prove the provider takes
      the keys: only it can say, and the settings page tests them.
    * **not applicable** when no form is checked with keys of the site's own:
      the site has none, turned the check off, or the operator did for forms.
      The operator's configuration is `core.human_verification`'s.
    * **unknown** when the settings or the log can't be read: the fail-closed
      twin of what the forms do, which is hold.

  Never **fail**: forms with unusable settings hold and refuse, so nothing is
  exposed. Whether any form asks for a check is not looked at; the first one that
  does would be held.

  The facts name the provider and the reason, never a key.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Challenge.UnusableSettings
  alias KilnCMS.Security.Posture

  @impl Kiln.Security.Check
  def id, do: "core.site_human_verification"

  @impl Kiln.Security.Check
  def title, do: gettext("Human verification on this site's forms")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "While a site's own human-verification settings can't be used, what visitors send to forms that ask for a check is held in Spam or refused."
      )

  @impl Kiln.Security.Check
  def scope, do: :site

  @impl Kiln.Security.Check
  def run(%{org_id: org_id}) do
    opts = [
      fix_path: "/editor/human-verification",
      docs_url: Posture.docs_url("site-human-verification")
    ]

    case UnusableSettings.status(org_id) do
      {:usable, provider} ->
        pass(
          gettext(
            "The provider this site chose is available, and its saved secret key can be read."
          ),
          Keyword.put(opts, :facts, %{own_settings: true, provider: provider})
        )

      {:unusable, provider, reason} ->
        warn(
          unusable_summary(reason),
          Keyword.put(opts, :facts, %{
            own_settings: true,
            provider: provider,
            reason: Atom.to_string(reason)
          })
        )

      :not_in_force ->
        n_a(
          gettext("This site's forms don't use human-verification keys of its own."),
          Keyword.put(opts, :facts, %{own_settings: false})
        )

      {:error, :settings} ->
        unknown(gettext("The site's human-verification settings could not be read."), opts)

      {:error, :log} ->
        unknown(
          gettext(
            "The security log could not be read, so it isn't known whether the provider refused this site's secret key."
          ),
          opts
        )
    end
  end

  # A summary is cut at 300 characters, translations included.
  defp unusable_summary(:provider_gone),
    do:
      gettext(
        "The provider this site chose is no longer available, so entries to forms that ask for a check are held in Spam. Choose another provider, or remove the keys."
      )

  defp unusable_summary(:secret_unreadable),
    do:
      gettext(
        "This site's saved secret key can't be read, so entries to forms that ask for a check are held in Spam. Enter the key again."
      )

  defp unusable_summary(:secret_refused),
    do:
      gettext(
        "The provider refused this site's saved secret key when a form was sent, so entries to forms that ask for a check are held in Spam. Enter the key again."
      )
end
