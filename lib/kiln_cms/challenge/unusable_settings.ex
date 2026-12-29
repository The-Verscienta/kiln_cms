defmodule KilnCMS.Challenge.UnusableSettings do
  @moduledoc """
  The security signal for a site whose own human-verification settings can't be
  used (#4017).

  While they can't, every entry to a form of that site that asks for the check
  is held in Spam, whatever the visitor did, and a submission with a file is
  refused (`KilnCMS.Challenge.Gate.form/3`). Spam is pruned after each form's
  `spam_retention_days`, so without a signal real entries would be deleted
  before anyone looked.

  `record/3` writes one `:form_check_unusable` security event, which raises the
  site's `form_check_unusable` alert (`KilnCMS.Security.Alerts`).

  ## What counts

    * `:secret_unreadable`: the stored secret does not decrypt
      (`SECRET_KEY_BASE` was rotated);
    * `:secret_refused`: the provider refuses the secret;
    * `:provider_gone`: the provider the site chose is no longer one it may use.

  Each lasts until someone changes something. What passes by itself does not
  count: a provider that is down, a check this node could not run, a settings
  row that could not be read, keys saved while the check was running. Nor do the
  operator's own keys, which a site's admins can't fix.

  Google answers a wrong reCAPTCHA secret exactly as it answers a bad token, so
  that one is not seen here: those visitors are refused, not held.

  ## Once per site, until the settings are saved

  The event itself is the stamp, as in `KilnCMS.Forms.WrongHostHold`: the first
  submission since the settings were last saved
  (`KilnCMS.Challenge.SiteSettings.unusable_since/3`) records one, under a
  per-site advisory lock, and every later one, on any form, finds it. A save
  that changes something and doesn't fix it gets an event of its own on the next
  submission; one that changes nothing does not count as a save. Once
  retention prunes the event, the next submission records a new one: a reminder
  at most once per retention window.

  A check that began before the settings were saved says nothing about the new
  ones, and records nothing. Both times come from the application's clocks, so
  a save that commits while a check of the old settings is being recorded, or
  nodes whose clocks disagree, can leave one event dated just after the save.
  The new settings' first failure is then taken for reported, until the next
  save or prune.

  Settings that work again without a save (the old `SECRET_KEY_BASE` put back,
  or `mix kiln.vault.reencrypt`)
  and then stop working are not reported a second time either.

  ## What the event holds

  No person and no address: the reason, and the id and slug of the form it was
  noticed on. Never a key, the provider's answer, or anything of the submission.

  ## What the alert misses

  The event is written only together with its alert: when the alert can't be
  claimed, neither is kept and the next submission tries again. But like every
  kind, a site gets one alert per 15 minutes: a second event in that time (a
  first fix that didn't work) is told by the window's summary.

  An event recorded while the site had the alert turned off, or whose alert a
  node of an older release picked up during a rolling deploy, still counts:
  nothing more is sent until the next save or prune.

  Only a submission is noticed. While the provider is gone, a form that
  requires a file is drawn closed, so a site with no other form that asks for
  the check is alerted only when something is posted to it all the same.

  Best effort: a failure is logged and never reaches the visitor.
  That holds only for a caller outside a transaction, as `KilnCMS.Forms.submit/3`
  is: inside one, a failure here would roll back the caller's work with it.

  ## Without a submission

  `status/1` answers for the site's security posture page
  (`KilnCMS.Security.Posture.Checks.SiteHumanVerification`, #4097): it reads
  the settings when asked, records nothing and asks no provider. That a secret
  is refused only the provider can say, so for that it goes by the event the
  site has since its settings were last saved. A refusal nobody has run into
  yet, or one found after another reason's event, is not seen; one the provider
  has since taken back is, until the settings are saved with a change.
  """

  require Logger

  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Recorder

  @type_name :form_check_unusable

  @doc """
  Whether the site's own settings can be used, without asking the provider
  (see "Without a submission" above): `{:usable, provider}`,
  `{:unusable, provider, reason}`, or `:not_in_force` when no form is checked
  with keys of the site's own. `{:error, :settings}` or `{:error, :log}` when
  the settings or the security log can't be read, which says nothing either way.

  At most two reads, and nothing is written.
  """
  @spec status(Ash.UUID.t()) ::
          {:usable, String.t()}
          | {:unusable, String.t(), SiteSettings.unusable()}
          | :not_in_force
          | {:error, :settings | :log}
  def status(org_id) when is_binary(org_id) do
    case SiteSettings.own_settings(org_id) do
      {:ok, provider, saved_at} -> refused_since(org_id, provider, saved_at)
      :error -> {:error, :settings}
      unusable_or_not_in_force -> unusable_or_not_in_force
    end
  end

  defp refused_since(org_id, provider, saved_at) do
    case Security.form_check_unusable_events(saved_at, read_opts(org_id)) do
      {:ok, [%{metadata: %{"reason" => "secret_refused"}} | _]} ->
        {:unusable, provider, :secret_refused}

      {:ok, _none_or_another_reason} ->
        {:usable, provider}

      {:error, _unreadable} ->
        {:error, :log}
    end
  end

  @doc """
  Record that a check of `form`, begun at `checked_at`, found its site's settings
  unusable for `reason`, unless the site has an event since they were last saved.

  `:recorded`, `:already_recorded` (or being recorded now), `:changed` when those
  are no longer the settings in force, or `:error` (logged).
  """
  @spec record(map(), SiteSettings.unusable(), DateTime.t()) ::
          :recorded | :already_recorded | :changed | :error
  def record(%{id: form_id, org_id: org_id} = form, reason, %DateTime{} = checked_at)
      when is_binary(form_id) and is_binary(org_id) do
    with :unreported <- reported(org_id, reason, checked_at),
         do: record_once(form, reason, checked_at)
  rescue
    error -> failed(error)
  catch
    # A connection that can't be had exits rather than raises. The visitor's
    # entry is not stored yet, so nothing here may take the request with it.
    # Only the checkout's inner reason is logged: its arguments carry the query's
    # parameters (#3314).
    :exit, {reason, {DBConnection.Holder, :checkout, _args}} -> failed(exit_text(reason))
    :exit, reason -> failed(exit_text(reason))
  end

  def record(_form, _reason, _checked_at),
    do: failed(ArgumentError.exception("a form without an id and an org_id"))

  defp record_once(form, reason, checked_at) do
    Repo.transaction(fn ->
      with true <- locked?(form.org_id),
           :unreported <- reported(form.org_id, reason, checked_at) do
        record_event!(form, reason)
      else
        false -> :already_recorded
        settled -> settled
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, error} -> failed(error)
    end
  end

  # Tried, not waited for: whoever holds it is recording this very event, and a
  # burst of submissions must not queue behind it with a connection each. Should
  # that one fail, the next submission tries again.
  defp locked?(org_id) do
    %{rows: [[locked?]]} =
      Repo.query!("SELECT pg_try_advisory_xact_lock(hashtextextended($1, 0))", [
        "kiln:form_check_unusable:#{org_id}"
      ])

    locked?
  end

  # `alert_required`: the event is what keeps later submissions quiet, so one
  # whose alert could not be claimed must not be written.
  defp record_event!(form, reason) do
    case Recorder.record(@type_name,
           tenant: form.org_id,
           target_type: "form",
           target_id: form.id,
           alert_required: true,
           metadata: %{reason: Atom.to_string(reason), form_id: form.id, form_slug: form.slug}
         ) do
      {:ok, _event} -> :recorded
      other -> Repo.rollback(other)
    end
  end

  defp reported(org_id, reason, checked_at) do
    case SiteSettings.unusable_since(org_id, reason, checked_at) do
      {:ok, saved_at} ->
        events = Security.form_check_unusable_events!(saved_at, read_opts(org_id))

        if events == [], do: :unreported, else: :already_recorded

      # An unreadable row is logged where it is read.
      not_in_force ->
        not_in_force
    end
  end

  # `authorize_with: :error`: a refused read must not look like "no event yet",
  # which would record one for every submission, and pass `status/1`.
  defp read_opts(org_id),
    do: [actor: Security.system(), tenant: org_id, authorize_with: :error]

  defp exit_text(reason), do: Exception.format_exit(reason)

  defp failed(error) do
    Logger.warning(
      "Could not record a site's unusable human-verification settings as a security event: " <>
        Exception.format_banner(:error, error_term(error))
    )

    :error
  end

  defp error_term(%{__exception__: true} = error), do: error
  defp error_term(text) when is_binary(text), do: RuntimeError.exception(text)
  defp error_term(other), do: RuntimeError.exception(inspect(other))
end
