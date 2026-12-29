defmodule KilnCMS.Forms.WrongHostHold do
  @moduledoc """
  The security signal for a form's first entry held as `:wrong_host` (#2503).

  An entry whose human-verification check was completed on a host this
  deployment does not serve, or with a site's own keys (#2505) one the site does
  not, is held in Spam (`KilnCMS.Challenge.Gate.form/3`),
  and Spam is pruned after the form's `spam_retention_days`. Almost always
  that is a headless site missing from `CHALLENGE_HOSTNAMES`, and without a
  signal its entries would go unread until they were deleted.

  `record/1` writes one `:form_entry_held_wrong_host` security event per form,
  on the first such hold, which raises the site's `form_held_wrong_host`
  alert (`KilnCMS.Security.Alerts`). Every later hold on that form records
  nothing: the form's Entries tab already says how many are held.

  ## Once per form, without a table of its own

  The event itself is the stamp: a hold first reads whether the form has one
  (`KilnCMS.Security.form_wrong_host_hold_events/2`, on the log's
  `(org_id, target_id)` index), and only a form that has none goes on to a
  transaction that takes a per-form advisory lock, reads again and records.
  Two first holds at once, on any nodes, record one event.

  Once retention prunes the event, the form's next wrong-host hold records a
  new one: a reminder at most once per retention window. A form held while
  the site had the alert turned off has its event all the same, so turning
  the alert back on does not alert for it.

  The alert is debounced like every other kind: one per site every 15
  minutes. Another form's first hold in the same window is counted in the
  window's summary, which does not name it; the security log does.

  ## What the event holds

  No person and no address: no actor, a `nil` ip, and metadata limited to
  the form's id and slug (`KilnCMS.Security.Event.metadata_keys/1`). Not the
  entry's values, and not the host the provider reported, which anyone can
  choose by solving a check on a site of their own.

  ## When it fails

  The event is written only together with its alert: when the alert can't be
  claimed (a database error), neither is kept, and the form's next wrong-host
  hold tries again. An event without its alert would keep that form silent
  until retention pruned it.

  Best effort: called after the entry is stored, and a failure is logged and
  never reaches the visitor, whose entry stays held as it was. That holds only
  for a caller outside a transaction, as `KilnCMS.Forms.submit/3` is: inside
  one, a failure here would roll back the caller's work with it.
  """

  require Logger

  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Recorder

  @type_name :form_entry_held_wrong_host

  @doc """
  Record `form`'s `:form_entry_held_wrong_host` event unless it has one.
  `:recorded`, `:already_recorded`, or `:error` (logged).
  """
  @spec record(map()) :: :recorded | :already_recorded | :error
  def record(%{id: form_id, org_id: org_id} = form)
      when is_binary(form_id) and is_binary(org_id) do
    if recorded?(form) do
      :already_recorded
    else
      record_once(form)
    end
  rescue
    error -> failed(error)
  catch
    # A connection that can't be had exits rather than raises. The visitor's
    # entry is stored, so nothing here may fail the request. Only the checkout's
    # inner reason is logged: its arguments carry the query's parameters (#3314).
    :exit, {reason, {DBConnection.Holder, :checkout, _args}} -> failed(exit_text(reason))
    :exit, reason -> failed(exit_text(reason))
  end

  def record(_form), do: failed(ArgumentError.exception("a form without an id and an org_id"))

  defp record_once(form) do
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_key(form)])

      if recorded?(form), do: :already_recorded, else: record_event!(form)
    end)
    |> case do
      {:ok, result} -> result
      {:error, error} -> failed(error)
    end
  end

  # `alert_required`: the event is what keeps later holds quiet, so one whose
  # alert could not be claimed must not be written.
  defp record_event!(form) do
    case Recorder.record(@type_name,
           tenant: form.org_id,
           target_type: "form",
           target_id: form.id,
           alert_required: true,
           metadata: %{form_id: form.id, form_slug: form.slug}
         ) do
      {:ok, _event} -> :recorded
      other -> Repo.rollback(other)
    end
  end

  defp lock_key(form), do: "kiln:form_wrong_host_hold:#{form.id}"

  # `authorize_with: :error`: a refused read must not look like "no event
  # yet" and record one on every hold.
  defp recorded?(form) do
    Security.form_wrong_host_hold_events!(form.id,
      actor: Security.system(),
      tenant: form.org_id,
      authorize_with: :error
    ) != []
  end

  defp exit_text(reason), do: Exception.format_exit(reason)

  defp failed(error) do
    Logger.warning(
      "Could not record a form's first wrong-host hold as a security event: " <>
        Exception.format_banner(:error, error_term(error))
    )

    :error
  end

  defp error_term(%{__exception__: true} = error), do: error
  defp error_term(text) when is_binary(text), do: RuntimeError.exception(text)
  defp error_term(other), do: RuntimeError.exception(inspect(other))
end
