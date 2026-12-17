defmodule KilnCMS.CMS.Changes.RecordSecurityLogRetentionChange do
  @moduledoc """
  The audit event, and the notices, of a write to a site's security log
  retention window (`KilnCMS.CMS.SiteSecurityLog`).

  ## The event

  `security_log_retention_changed`, in the transaction, for every write:
  `:save`, the primary `:update` and the `:destroy` that resets the window to
  the default. A person's write is attributed to them (`via: "admin"`); one
  with no actor is recorded too (`via: "server"`). Metadata: `days` and `previous_days` as stored
  (the default with no row, and after a reset), `effective_days` and
  `previous_effective_days` once the floor applied
  (`KilnCMS.CMS.SiteSecurityLog.effective_days/1`), `change` and `via`.

  `change` compares the **effective** windows, `0` being forever: `"lowered"`
  when events are now kept for less time (365 → 90, forever → 400, a reset
  from 400 to the default), `"raised"` when for longer, else `"unchanged"`.
  A stored value below the floor counts as the floor, so saving 120 over a
  stored 7 (kept 90 days) is raised.

  The row as it stood is read **before** the write, filtered to the org and
  locked (`FOR UPDATE`), as `KilnCMS.OrgSettings.system(:security)` with
  `authorize_with: :error`: an upsert `:save` lands on the existing row
  without loading it, so `changeset.data` cannot say. A transaction-scoped
  advisory lock on the org is taken first, so two writes (two first saves
  included, when there is no row to lock) are compared one after the other.
  A read that fails, or finds more than one row, fails the write; it is never
  taken as "no row".

  Declared through `KilnCMS.CMS.OrgSettings`' `audit:` option in place of the
  generic `org_setting_changed`, which named the setting and not the value,
  so a write is still one event.

  ## The notices

  Only a lowering raises them, in the same transaction, written here rather
  than derived from the event: the event is skipped when the actor is being
  erased or there is no tenant (`KilnCMS.Security.Recorder`), and the notice
  must not depend on it.

    * a site notice, `security_log_retention_lowered`
      (`KilnCMS.Security.AlertGate.insert_notice!/2`), with `days` and
      `previous_days` (the effective windows, `0` being forever) and the
      `actor_id`. It goes to the site-alert recipients, muted or not, and to
      the site's webhooks subscribed to `security.alerts_silenced`.
    * a platform notice, `site_security_log_retention_lowered`
      (`KilnCMS.Security.AlertGate.insert_platform_notice!/1`), with the
      `site_id` as well, when the site has member admins of its own
      (`KilnCMS.Security.Alerts.member_admins?/1`). Without them the site
      notice already goes to the platform admins.

  Both fail closed: a notice that cannot be written, or a member-admin
  lookup that fails, fails the write with `{:error, _}` and rolls it back,
  its event with it. The record's metadata
  `:retention_notice?` says whether this write sent them, judged from the
  locked row, so the page can say so.
  """
  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.SiteSecurityLog
  alias KilnCMS.Repo
  alias KilnCMS.Security.AlertGate
  alias KilnCMS.Security.Alerts
  alias KilnCMS.Security.Changes.Record

  @previous :security_log_retention_previous

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(&capture_previous/1)
    |> Record.change(
      [
        type: :security_log_retention_changed,
        target: fn record, _changeset -> {"site_security_log", Map.get(record, :id)} end,
        metadata: &metadata/2
      ],
      context
    )
    |> Ash.Changeset.after_action(&notify/2)
  end

  # The stored window before this write: the row's value, or `nil` with no
  # row. A refused or failed read fails the write, and so does more than one
  # row for the org: the comparison must not guess.
  #
  # The org's advisory lock is taken first, in the transaction: with no row
  # there is nothing for `FOR UPDATE` to lock, and two first saves must still
  # be compared one after the other.
  defp capture_previous(changeset) do
    org_id = org_id(changeset)

    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "site_security_log:" <> org_id
    ])

    query =
      SiteSecurityLog
      |> Ash.Query.filter(org_id == ^org_id)
      |> Ash.Query.lock(:for_update)

    case KilnCMS.CMS.list_site_security_log(
           query: query,
           tenant: org_id,
           actor: KilnCMS.OrgSettings.system(:security),
           authorize_with: :error
         ) do
      {:ok, []} ->
        Ash.Changeset.set_context(changeset, %{@previous => {:read, nil}})

      {:ok, [row]} ->
        previous = row.security_log_retention_days
        Ash.Changeset.set_context(changeset, %{@previous => {:read, previous}})

      {:ok, _rows} ->
        Ash.Changeset.add_error(changeset, "more than one security log retention row for the org")

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # The org the row belongs to: the existing row's for an update or a reset,
  # else the tenant's.
  defp org_id(%{action_type: :create} = changeset),
    do: KilnCMS.Accounts.org_id(changeset.tenant)

  defp org_id(changeset), do: changeset.data.org_id

  @doc false
  # What a write did: the stored and effective windows before and after it,
  # and its direction. Public for the tests' sake only.
  @spec outcome(non_neg_integer() | nil, non_neg_integer()) :: map()
  def outcome(previous, after_write) do
    previous = previous || SiteSecurityLog.default_days()
    before_effective = SiteSecurityLog.effective_days(previous)
    after_effective = SiteSecurityLog.effective_days(after_write)

    %{
      days: after_write,
      previous_days: previous,
      effective_days: after_effective,
      previous_effective_days: before_effective,
      change: direction(before_effective, after_effective)
    }
  end

  # `0` is forever, longer than any number of days.
  defp direction(same, same), do: "unchanged"
  defp direction(0, _after), do: "lowered"
  defp direction(_before, 0), do: "raised"
  defp direction(before, after_write) when after_write < before, do: "lowered"
  defp direction(_before, _after), do: "raised"

  defp outcome_of(record, changeset) do
    {:read, previous} = Map.fetch!(changeset.context, @previous)

    after_write =
      if changeset.action_type == :destroy,
        do: SiteSecurityLog.default_days(),
        else: record.security_log_retention_days

    outcome(previous, after_write)
  end

  defp metadata(record, changeset) do
    outcome = outcome_of(record, changeset)

    %{
      "days" => outcome.days,
      "previous_days" => outcome.previous_days,
      "effective_days" => outcome.effective_days,
      "previous_effective_days" => outcome.previous_effective_days,
      "change" => outcome.change,
      "via" => if(person(changeset), do: "admin", else: "server")
    }
  end

  defp notify(changeset, record) do
    case outcome_of(record, changeset) do
      %{change: "lowered"} = outcome -> notice(record, outcome, actor_id(changeset))
      _raised_or_unchanged -> {:ok, Ash.Resource.put_metadata(record, :retention_notice?, false)}
    end
  end

  # A database error writing a notice, or an Ash error looking up the site's
  # member admins, is returned rather than raised: the write fails and rolls
  # back all the same, and its caller (the security log page) gets
  # `{:error, _}` to say so instead of a crash. Anything else raises, which
  # rolls it back too.
  defp notice(record, outcome, actor_id) do
    org_id = record.org_id

    AlertGate.insert_notice!(org_id, %{
      change: "security_log_retention_lowered",
      days: outcome.effective_days,
      previous_days: outcome.previous_effective_days,
      actor_id: actor_id
    })

    if Alerts.member_admins?(org_id) do
      AlertGate.insert_platform_notice!(%{
        change: "site_security_log_retention_lowered",
        site_id: org_id,
        days: outcome.effective_days,
        previous_days: outcome.previous_effective_days,
        actor_id: actor_id
      })
    end

    {:ok, Ash.Resource.put_metadata(record, :retention_notice?, true)}
  rescue
    error in [
      Postgrex.Error,
      DBConnection.ConnectionError,
      Ash.Error.Forbidden,
      Ash.Error.Invalid,
      Ash.Error.Unknown,
      Ash.Error.Framework
    ] ->
      Logger.error(
        "Security log retention not saved: its notice could not be written: " <>
          Exception.message(error)
      )

      {:error, error}
  end

  defp person(changeset) do
    case changeset.context[:private][:actor] do
      %User{} = user -> user
      _other -> nil
    end
  end

  defp actor_id(changeset) do
    case person(changeset) do
      %User{id: id} -> id
      nil -> nil
    end
  end
end
