defmodule KilnCMS.Accounts.ErasureBackfill do
  @moduledoc """
  Applies to accounts erased by an earlier release what erasure does now.

  Erasure (`KilnCMS.Accounts.Changes.AnonymizeUser`) gains steps over time,
  and an account erased before a step existed keeps whatever that step would
  have removed. This pass finds those accounts and runs the missing steps on
  them. Today there are five:

    * **Site memberships that still grant (#2774).** Erasure left the
      account's memberships as they were, so a tombstone kept its site tier,
      a live temporary tier and its audiences: it stayed on the admin and
      assignee rosters and could read gated content. Every membership of an
      erased account that still grants something (`AnonymizeUser.granting/0`)
      is demoted with `OrgMembership.:erase`, as erasure now does. The rows
      stay, as erasure keeps them.
    * **Newsletter subscriptions (#2991).** Erasure did not delete the
      subscriber rows linked to the account, so a confirmed subscription kept
      mailing the person's real address after they asked to be forgotten. For
      every erased account (`anonymized_at` set) that still has a linked row,
      `KilnCMS.Newsletter.forget_member/1` deletes them, on every site.
      Only linked rows (`newsletter_subscribers.user_id`), as erasure itself:
      a row added by hand at the same address was never the account's.
    * **Paid memberships (#3991).** Erasure did not notice when canceling the
      account's paid memberships was refused, so a tombstone could keep an
      active membership and the payment provider's identifiers. Every
      membership of an erased account that is not canceled, or still holds a
      provider customer id, a provider subscription id or an operator's note,
      is anonymized with `KilnCMS.Billing.anonymize_membership/1`, as erasure
      does: locally only, never at the provider. The rows stay. One that was
      not canceled and had a subscription is logged at warning with its site
      and id, since the provider may still be charging for it.
    * **What erasure deletes since #2514.** An account erased before then
      kept its Web Push subscriptions (a way to reach the person's device),
      its private saved views, the notifications addressed to it, and the
      audiences on its own row (`users.audiences`). The pass deletes the
      first three, as erasure does (shared saved views are the team's and
      stay), and clears the audiences. Left in place, those audiences would
      also put the tombstone in the legacy-audiences report
      (`User.:legacy_audience_accounts`, which now leaves erased accounts out
      as well).
    * **API keys.** Erasure did not always revoke the account's API keys,
      so an account erased before it did can still hold unrevoked ones.
      Every unrevoked key of an erased account is revoked with
      `ApiKey.:revoke`, as erasure does, across every site in one pass (keys
      are not tenant-scoped). Such a key is refused at sign-in either way
      (`User.valid_api_keys` leaves erased owners out) and shows as invalid
      (`ApiKey.valid`); revoking it makes that permanent, whatever later
      changes the owner's row. It runs first, so a step above that fails
      cannot keep it from running.

  **Adding a step? Bump `@steps_version`.** It is part of the job's
  uniqueness. Without a new one, a job the previous release ran within the
  last day stops this release's first boot from queuing its own, and the new
  step waits for some later boot.

  ## When it runs

  `KilnCMS.Application` enqueues it on boot, ten minutes out, so migrations
  and a rolling deploy are normally over first. Deduplicated for a day at the
  database level, among jobs with the same version of the step list (a job
  from another release, or one queued before versions existed, does not
  count), and idempotent: what it fixes stops matching, so a second
  run finds nothing to do. `config :kiln_cms, :erasure_backfill_on_boot,
  false` turns the boot enqueue off (the test and e2e builds do); `run/0`
  runs it by hand:

      bin/kiln_cms rpc "KilnCMS.Accounts.ErasureBackfill.run()"

  Only the orgs where an account still has rows are visited, not every org
  for every account.

  An account whose memberships could not be demoted or anonymized, whose
  rows could not be deleted, or whose audiences or API keys could not be
  cleared or revoked, is logged (at warning) and counted under `:failed`, and the pass goes on to the next one. A run with
  any failure ends the job in error, so Oban retries it with backoff, up to
  three attempts; the uniqueness window covers the job's own retries, not
  just new inserts, so a boot meanwhile does not queue a second one. A retry
  finds only what is still left. After the last attempt the job is
  discarded, and the next boot queues a fresh one.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [
      period: 86_400,
      fields: [:worker, :args],
      keys: [:steps_version],
      states: [:scheduled, :available, :executing, :retryable, :suspended, :completed]
    ]

  import Ecto.Query, only: [from: 2]

  require Ash.Query
  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ApiKey
  alias KilnCMS.Accounts.Changes.AnonymizeUser
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.PushSubscription
  alias KilnCMS.Accounts.User
  alias KilnCMS.ErrorSummary

  # Bumped whenever a step is added (see the moduledoc). Jobs from before it
  # existed have empty args and count as version 1; they run every step the
  # release performing them has, as any job does.
  @steps_version 2

  @typedoc """
  What a run changed: how many site memberships of erased accounts were
  demoted; how many paid memberships were anonymized (`billing_memberships`);
  how many erased accounts had their newsletter rows deleted and how many
  rows that was; how many erased accounts had their audiences cleared; how
  many push subscriptions, private saved views and notifications were
  deleted; how many API keys were revoked (counted from what the revoke
  wrote, not from what the read found); and how many failures there were (an account counts once for
  each step that failed for it).
  """
  @type result :: %{
          memberships: non_neg_integer(),
          billing_memberships: non_neg_integer(),
          newsletter_accounts: non_neg_integer(),
          newsletter_subscribers: non_neg_integer(),
          audiences: non_neg_integer(),
          push_subscriptions: non_neg_integer(),
          saved_views: non_neg_integer(),
          notifications: non_neg_integer(),
          api_keys: non_neg_integer(),
          failed: non_neg_integer()
        }

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    result = run()

    cond do
      result.failed > 0 ->
        Logger.warning("erasure backfill: #{inspect(result)}; retrying")
        {:error, "erasure backfill failed for #{result.failed} account(s)"}

      Enum.any?(result, fn {_step, count} -> count > 0 end) ->
        Logger.info("erasure backfill: #{inspect(result)}")
        :ok

      true ->
        :ok
    end
  end

  @doc "Run the pass over every erased account. See the moduledoc."
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    repo = Keyword.get(opts, :repo, KilnCMS.Repo)

    empty = %{
      memberships: 0,
      billing_memberships: 0,
      newsletter_accounts: 0,
      newsletter_subscribers: 0,
      audiences: 0,
      push_subscriptions: 0,
      saved_views: 0,
      notifications: 0,
      api_keys: 0,
      failed: 0
    }

    # First: a live credential is the most urgent leftover, and the steps
    # below read without a rescue, so one that raises would skip it.
    empty = revoke_api_keys(empty)

    demoted =
      granting_memberships()
      |> Enum.group_by(& &1.user_id, & &1.id)
      |> Enum.sort_by(fn {user_id, _ids} -> user_id end)
      |> Enum.reduce(empty, &demote_memberships/2)

    repo
    |> erased_with_subscribers()
    |> Enum.group_by(fn {user_id, _org_id, _count} -> user_id end)
    |> Enum.sort_by(fn {user_id, _rows} -> user_id end)
    |> Enum.reduce(demoted, &forget_newsletter/2)
    |> clear_audiences(repo)
    |> remove_push_subscriptions(repo)
    |> forget_per_org(erased_with_rows(repo, :saved_views), :saved_views)
    |> forget_per_org(erased_with_rows(repo, :notifications), :notifications)
    |> anonymize_billing_memberships(repo)
  end

  # The memberships of erased accounts that still grant something. Global
  # (memberships are not tenant-scoped), so one read covers every site.
  defp granting_memberships do
    query =
      OrgMembership
      |> Ash.Query.filter(not is_nil(user.anonymized_at) and ^AnonymizeUser.granting())
      |> Ash.Query.select([:id, :user_id])

    # authorize?: false — a sweep over every account's memberships; the read
    # policy is self-only, and `:erase` below is refused to every actor.
    Accounts.list_org_memberships!(authorize?: false, query: query)
  end

  defp demote_memberships({user_id, ids}, acc) do
    # authorize?: false — as `granting_memberships/0`; the filter pins the
    # write to the rows that read found.
    OrgMembership
    |> Ash.Query.filter(id in ^ids and ^AnonymizeUser.granting())
    |> Ash.bulk_update!(:erase, %{},
      authorize?: false,
      strategy: [:atomic, :atomic_batches, :stream],
      return_records?: false,
      return_errors?: true
    )

    %{acc | memberships: acc.memberships + length(ids)}
  rescue
    # One account's failure must not stop the rest of the pass, as below.
    error ->
      Logger.warning(
        "erasure backfill could not demote the memberships of #{user_id}: " <>
          ErrorSummary.describe(error)
      )

      %{acc | failed: acc.failed + 1}
  end

  defp anonymize_billing_memberships(acc, repo) do
    repo
    |> erased_with_billing_memberships()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.sort_by(fn {user_id, _ids} -> user_id end)
    |> Enum.reduce(acc, &anonymize_billing/2)
  end

  # The paid memberships of erased accounts that still hold something
  # `Billing.Membership.:anonymize` takes away. Read through Ecto across every
  # org, as `erased_with_subscribers/1` below; each write goes through the Ash
  # action, in its own row's org.
  defp erased_with_billing_memberships(repo) do
    repo.all(
      from(m in "billing_memberships",
        join: u in "users",
        on: u.id == m.user_id,
        where:
          not is_nil(u.anonymized_at) and
            (m.status != "canceled" or not is_nil(m.provider_customer_id) or
               not is_nil(m.provider_subscription_id) or not is_nil(m.note)),
        select: {type(m.user_id, Ecto.UUID), type(m.id, Ecto.UUID)}
      )
    )
  end

  # Every row is read and written on its own, unlike in the erasure's
  # transaction: one that keeps failing, on the read or the write, must not
  # keep the person's other sites from being repaired.
  defp anonymize_billing({user_id, ids}, acc) do
    failed = Enum.count(ids, &(not billing_membership_anonymized?(user_id, &1)))
    acc = %{acc | billing_memberships: acc.billing_memberships + length(ids) - failed}

    if failed == 0, do: acc, else: billing_failed(acc, user_id, failed)
  end

  # `Billing` has logged a failure, an update's with its site.
  defp billing_membership_anonymized?(user_id, id) do
    query = Ash.Query.filter(KilnCMS.Billing.Membership, id == ^id)

    user_id
    |> KilnCMS.Billing.memberships_to_anonymize!(query: query)
    |> Enum.each(fn membership ->
      :ok = KilnCMS.Billing.anonymize_membership(membership)
      warn_maybe_billed(membership)
    end)

    true
  rescue
    _error -> false
  end

  # The row was the last link to a subscription the provider may still charge
  # for, and the account's address is long gone. Its own id is not: checkout
  # stamped it on the subscription (`membership_id` in the metadata), so an
  # operator can find the subscription by it.
  defp warn_maybe_billed(%{status: status, provider_subscription_id: id} = membership)
       when status != :canceled and is_binary(id) do
    Logger.warning(
      "erasure backfill canceled paid membership #{membership.id} of org " <>
        "#{membership.org_id} locally; its subscription may still be billed: find it at " <>
        "the payment provider by the membership_id in its metadata and cancel it there"
    )
  end

  defp warn_maybe_billed(_membership), do: :ok

  defp billing_failed(acc, user_id, failed) do
    Logger.warning(
      "erasure backfill could not anonymize the paid memberships of #{user_id}: " <>
        "#{failed} failed"
    )

    %{acc | failed: acc.failed + 1}
  end

  # Each erased account's linked subscriber rows, counted per org. Read
  # through Ecto across every org: this is a sweep over the whole instance,
  # and the delete itself goes through the Ash action, one org at a time,
  # in just the orgs listed here.
  defp erased_with_subscribers(repo) do
    repo.all(
      from(s in "newsletter_subscribers",
        join: u in "users",
        on: u.id == s.user_id,
        where: not is_nil(u.anonymized_at),
        group_by: [s.user_id, s.org_id],
        select: {type(s.user_id, Ecto.UUID), type(s.org_id, Ecto.UUID), count(s.id)}
      )
    )
  end

  defp forget_newsletter({user_id, rows}, acc) do
    org_ids = Enum.map(rows, fn {_user_id, org_id, _count} -> org_id end)
    :ok = KilnCMS.Newsletter.forget_member(user_id, org_ids)

    %{
      acc
      | newsletter_accounts: acc.newsletter_accounts + 1,
        newsletter_subscribers:
          acc.newsletter_subscribers + Enum.sum_by(rows, fn {_user_id, _org_id, n} -> n end)
    }
  rescue
    # `forget_member/2` raises once every listed org was tried and one
    # failed (logging each, with its org). One account's failure must not
    # stop the rest of the pass; it is counted, and fails the job.
    error ->
      Logger.warning(
        "erasure backfill could not forget newsletter rows for #{user_id}: " <>
          ErrorSummary.describe(error)
      )

      %{acc | failed: acc.failed + 1}
  end

  # The erased accounts whose own row still holds audiences. Erasure has
  # cleared them since #2514, in SQL (see `AnonymizeUser`), for the reason it
  # gives there.
  defp clear_audiences(acc, repo) do
    ids =
      repo.all(
        from(u in "users",
          where:
            not is_nil(u.anonymized_at) and
              fragment("coalesce(cardinality(?), 0) > 0", u.audiences),
          select: type(u.id, Ecto.UUID)
        )
      )

    clear_audiences(acc, ids, length(ids))
  end

  defp clear_audiences(acc, [], 0), do: acc

  defp clear_audiences(acc, ids, count) do
    # authorize?: false — `:sync_billing_audiences` refuses any actor-carrying
    # call by design (as in `AnonymizeUser.clear_audiences/1`), and the
    # filter pins the write to erased accounts the read above found.
    User
    |> Ash.Query.filter(
      id in ^ids and not is_nil(anonymized_at) and
        fragment("coalesce(cardinality(?), 0) > 0", audiences)
    )
    |> Ash.bulk_update!(:sync_billing_audiences, %{audiences: []},
      authorize?: false,
      strategy: [:atomic, :atomic_batches, :stream],
      return_records?: false,
      return_errors?: true
    )

    %{acc | audiences: acc.audiences + count}
  rescue
    # Counted once for each account in the statement, and fails the job.
    error ->
      Logger.warning(
        "erasure backfill could not clear the audiences of #{count} erased account(s): " <>
          ErrorSummary.describe(error)
      )

      %{acc | failed: acc.failed + count}
  end

  # One statement for every erased account's devices: push subscriptions are
  # not tenant-scoped (their `org_id` is the site that minted the key).
  defp remove_push_subscriptions(acc, repo) do
    rows =
      repo.all(
        from(p in "push_subscriptions",
          join: u in "users",
          on: u.id == p.user_id,
          where: not is_nil(u.anonymized_at),
          select: {type(p.user_id, Ecto.UUID), type(p.id, Ecto.UUID)}
        )
      )

    remove_push_subscriptions(acc, rows, Enum.map(rows, &elem(&1, 1)))
  end

  defp remove_push_subscriptions(acc, [], []), do: acc

  defp remove_push_subscriptions(acc, rows, ids) do
    # As `KilnCMS.Push.system/0`, which the destroy policy admits: each id came
    # from the read above, of an erased account's devices.
    PushSubscription
    |> Ash.Query.filter(id in ^ids)
    |> Accounts.remove_push_subscription!(
      actor: KilnCMS.Push.system(),
      bulk_options: [
        authorize_with: :error,
        strategy: [:atomic, :atomic_batches, :stream],
        return_records?: false,
        return_errors?: true
      ]
    )

    %{acc | push_subscriptions: acc.push_subscriptions + length(ids)}
  rescue
    error ->
      accounts = rows |> Enum.uniq_by(&elem(&1, 0)) |> length()

      Logger.warning(
        "erasure backfill could not delete the push subscriptions of #{accounts} " <>
          "erased account(s): " <> ErrorSummary.describe(error)
      )

      %{acc | failed: acc.failed + accounts}
  end

  # Every unrevoked API key of an erased account, across every site in one
  # bulk: keys are not tenant-scoped. `:revoke` is not atomic (it evicts the
  # owner's sockets after commit), so the bulk streams the keys found rather
  # than updating them in one statement.
  defp revoke_api_keys(acc) do
    query =
      ApiKey
      |> Ash.Query.filter(is_nil(revoked_at) and not is_nil(user.anonymized_at))
      |> Ash.Query.select([:id, :user_id])

    # authorize?: false — a sweep over every account's keys, as
    # `AnonymizeUser.revoke_api_keys/1` revokes them: the owner is erased, so
    # no actor is admitted to these rows, and the filter pins the read to
    # unrevoked keys of erased accounts.
    keys = Accounts.list_all_api_keys!(authorize?: false, query: query)
    revoke_api_keys(acc, keys, Enum.map(keys, & &1.id))
  end

  defp revoke_api_keys(acc, [], []), do: acc

  defp revoke_api_keys(acc, keys, ids) do
    # authorize?: false — as the read above; the filter pins the write to the
    # keys it found, still unrevoked and still an erased account's.
    ApiKey
    |> Ash.Query.filter(id in ^ids and is_nil(revoked_at) and not is_nil(user.anonymized_at))
    |> Accounts.revoke_api_key!(
      authorize?: false,
      bulk_options: [
        strategy: [:atomic, :atomic_batches, :stream],
        return_records?: true,
        return_errors?: true
      ]
    )
    |> then(&%{acc | api_keys: acc.api_keys + length(&1.records)})
  rescue
    error ->
      accounts = keys |> Enum.uniq_by(& &1.user_id) |> length()

      Logger.warning(
        "erasure backfill could not revoke the API keys of #{accounts} erased account(s): " <>
          ErrorSummary.describe(error)
      )

      %{acc | failed: acc.failed + accounts}
  end

  # Each erased account's private saved views or own notifications, counted
  # per org, for the per-org deletes below. Both are tenant-scoped with no
  # tenant-bypassing action, so this read is what keeps the delete to the
  # orgs where the account has rows.
  defp erased_with_rows(repo, :saved_views) do
    repo.all(
      from(v in "saved_views",
        join: u in "users",
        on: u.id == v.owner_id,
        where: not is_nil(u.anonymized_at) and v.shared == false,
        group_by: [v.owner_id, v.org_id],
        select: {type(v.owner_id, Ecto.UUID), type(v.org_id, Ecto.UUID), count(v.id)}
      )
    )
  end

  defp erased_with_rows(repo, :notifications) do
    repo.all(
      from(n in "notifications",
        join: u in "users",
        on: u.id == n.user_id,
        where: not is_nil(u.anonymized_at),
        group_by: [n.user_id, n.org_id],
        select: {type(n.user_id, Ecto.UUID), type(n.org_id, Ecto.UUID), count(n.id)}
      )
    )
  end

  defp forget_per_org(acc, rows, step) do
    rows
    |> Enum.group_by(fn {user_id, _org_id, _count} -> user_id end)
    |> Enum.sort_by(fn {user_id, _rows} -> user_id end)
    |> Enum.reduce(acc, &forget_in_orgs(&1, &2, step))
  end

  defp forget_in_orgs({user_id, rows}, acc, step) do
    org_ids = Enum.map(rows, fn {_user_id, org_id, _count} -> org_id end)
    :ok = forget(step, user_id, org_ids)

    Map.update!(acc, step, &(&1 + Enum.sum_by(rows, fn {_user_id, _org_id, n} -> n end)))
  rescue
    # Both raise once every listed org was tried and one failed (logging
    # each, with its org), as `forget_newsletter/2` above.
    error ->
      Logger.warning(
        "erasure backfill could not delete the #{step} of #{user_id}: " <>
          ErrorSummary.describe(error)
      )

      %{acc | failed: acc.failed + 1}
  end

  defp forget(:saved_views, user_id, org_ids),
    do: KilnCMS.CMS.SavedViews.forget_private_views(user_id, org_ids)

  defp forget(:notifications, user_id, org_ids),
    do: KilnCMS.Notifications.forget_recipient(user_id, org_ids)

  @doc """
  Queue the pass ten minutes out, unless one with the same steps is already
  queued or ran in the last day.
  Never raises: a node must not fail to start because this could not be queued.
  """
  @spec enqueue() :: :ok
  def enqueue do
    case %{steps_version: @steps_version} |> new(schedule_in: 600) |> Oban.insert() do
      {:ok, _job} -> :ok
      {:error, reason} -> log_failure(reason)
    end
  rescue
    error -> log_failure(error)
  end

  defp log_failure(reason) do
    Logger.warning("erasure backfill not queued: #{inspect(reason)}")
    :ok
  end
end
