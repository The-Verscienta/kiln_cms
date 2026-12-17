defmodule KilnCMS.Accounts.Registrations do
  @moduledoc """
  Registration approval (#2251): the queue a site admin works through, and the
  two decisions.

  A self-registration on a site with `KilnCMS.CMS.SiteRegistration`
  `approval_required` on creates the account and a `:pending`
  `KilnCMS.Accounts.OrgMembership` on that site
  (`KilnCMS.Accounts.Changes.QueueRegistration`). `KilnCMS.Accounts.Scoping`
  grants nothing through a row that is not `:active`, so until it is approved
  the account can sign in and read only what anyone can. Approving makes the row
  an ordinary `:viewer` membership; rejecting keeps the account and marks the
  row `:rejected`, unless the site erases unconfirmed rejected accounts and
  this one qualifies (`Registrations.Erasure`, #2514).

  ## Who sees whom

  The queue is an admin of the org the rows belong to — the
  `:registration_queue` read's policy (`Checks.AdminOfMembershipOrg`) — and a
  standing platform admin. Each row carries the applicant's email address,
  name, whether they have confirmed the address and whether the account was
  since erased, and nothing else about the account: `queue/2` reads those
  columns for the queue's own users only.
  This is the one place a site admin sees an account they do not administer —
  and only someone who asked to join their site.

  ## Who decides

  Approving and rejecting take a **standing** admin of the row's site
  (`standing_admin?/2`, #2515): a standing platform admin, or an `:active`
  membership there whose own `role` is `:admin`. An admin by a temporary grant,
  on the account or on the membership, may read the queue but not decide it,
  and is not told about it (`KilnCMS.Notifications.Registrations`): a decision
  outlasts the grant that would have allowed it, as an erasure or a tier would.
  """

  require Ash.Expr
  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.ErasureRefused
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.Scoping

  @typedoc "One row of the queue: the membership, and what an admin needs to decide it."
  @type entry :: %{
          membership: Accounts.OrgMembership.t(),
          email: String.t() | nil,
          name: String.t() | nil,
          confirmed?: boolean(),
          erased?: boolean(),
          registered_at: DateTime.t()
        }

  @page_size 50
  @count_cap 100
  @bulk_cap 100
  @bulk_max_days 365

  @doc "How many rows one page of the queue holds."
  @spec page_size() :: pos_integer()
  def page_size, do: @page_size

  @doc "The most `pending_count/2` counts; at the cap, \"this many or more\"."
  @spec count_cap() :: pos_integer()
  def count_cap, do: @count_cap

  @doc """
  One page of `org`'s registrations in `status` (`:pending`, the default, or
  `:rejected`), oldest first, each with the applicant's address, name and
  confirmation, and whether more follow.

  Options: `:actor` (required), `:status`, `:confirmed` (`true` or `false`: only
  applicants who have, or have not, confirmed their address; omitted: both),
  `:limit` (default `page_size/0`) and `:after` — the last entry of the
  previous page, to continue from it (a keyset on `inserted_at, id`, so rows
  decided between pages shift nothing).

  The console pages confirmed and unconfirmed applicants separately, so a wave
  of unconfirmed sign-ups cannot push the ones an admin can approve off the
  first page. A caller
  who is not an admin of `org` gets `{:error, %Ash.Error.Forbidden{}}`, never an
  empty queue.
  """
  @spec page(Accounts.Organization.t() | Ash.UUID.t() | nil, keyword()) ::
          {:ok, %{entries: [entry()], more?: boolean()}} | {:error, term()}
  def page(org, opts) do
    {status, opts} = Keyword.pop(opts, :status, :pending)
    {limit, opts} = Keyword.pop(opts, :limit, @page_size)
    {after_entry, opts} = Keyword.pop(opts, :after)
    {confirmed, opts} = Keyword.pop(opts, :confirmed)

    query = [
      filter: Ash.Expr.expr(^after_filter(after_entry) and ^confirmed_filter(confirmed)),
      limit: limit + 1
    ]

    with {:ok, memberships} <-
           Accounts.list_registration_queue(
             Accounts.org_id(org),
             status,
             Keyword.merge(opts, authorize_with: :error, query: query)
           ) do
      {page, rest} = Enum.split(memberships, limit)
      applicants = applicants(Enum.map(page, & &1.user_id))

      {:ok,
       %{
         entries: Enum.map(page, &entry(&1, Map.get(applicants, &1.user_id))),
         more?: rest != []
       }}
    end
  end

  @doc "The first page of `page/2`, as a list."
  @spec queue(Accounts.Organization.t() | Ash.UUID.t() | nil, keyword()) ::
          {:ok, [entry()]} | {:error, term()}
  def queue(org, opts) do
    with {:ok, %{entries: entries}} <- page(org, opts), do: {:ok, entries}
  end

  @doc """
  How many registrations on `org` await a decision, for `opts[:actor]`, up to
  `count_cap/0` (a bounded read of ids, not the queue); 0 when refused.
  `:confirmed` narrows it as in `page/2`.
  """
  @spec pending_count(Accounts.Organization.t() | Ash.UUID.t() | nil, keyword()) ::
          non_neg_integer()
  def pending_count(org, opts) do
    {confirmed, opts} = Keyword.pop(opts, :confirmed)

    case Accounts.list_registration_queue(
           Accounts.org_id(org),
           :pending,
           Keyword.merge(opts,
             authorize_with: :error,
             query: [filter: confirmed_filter(confirmed), select: [:id], limit: @count_cap]
           )
         ) do
      {:ok, rows} -> length(rows)
      {:error, _refused} -> 0
    end
  end

  @typedoc """
  What a bulk rejection did (`bulk_reject/3`): rows `rejected`, of which
  `erased` had their account erased and `kept` kept it (every rejected row
  is one or the other); rows `skipped` (decided meanwhile, not in the queue, confirmed
  since an unconfirmed-only run read them, or refused by the erasure guard,
  `erasure_refused`); and whether the run stopped at `bulk_cap/0` with more
  rows waiting (`more?`).
  """
  @type bulk_result :: %{
          rejected: non_neg_integer(),
          erased: non_neg_integer(),
          kept: non_neg_integer(),
          skipped: non_neg_integer(),
          erasure_refused: non_neg_integer(),
          more?: boolean()
        }

  @doc "The most rows one `bulk_reject/3` run rejects."
  @spec bulk_cap() :: pos_integer()
  def bulk_cap, do: @bulk_cap

  @doc "The largest N of \"unconfirmed, older than N days\"."
  @spec bulk_max_days() :: pos_integer()
  def bulk_max_days, do: @bulk_max_days

  @doc """
  Reject many of `org`'s waiting registrations at once (#2515), one row at a
  time through `OrgMembership.:reject_registration`, so each keeps its own
  transaction, lock order, erasure guard, decision mail and
  `registration_rejected` event (with `bulk: true`). `mode` is

    * `{:ids, ids}` — the rows a site admin selected, confirmed or not; ids
      not in this site's waiting queue are skipped;
    * `{:unconfirmed_older_than, days}` — every applicant who has not
      confirmed their address and registered more than `days` days ago
      (1..`bulk_max_days/0`). A confirmed applicant is never rejected this
      way: each row is re-checked under the account's lock
      (`Changes.RequireUnconfirmedApplicant`) and skipped when the applicant
      confirmed since.

  At most `bulk_cap/0` rows, oldest first; `more?` says whether more were
  left for another run.

  Options: `:actor` (required), `:context` (the request's Ash context, for
  the events), `:erase?` — whether the confirmation the admin saw said that
  unconfirmed accounts may be erased (`erase: true` on each unconfirmed row;
  `Changes.EraseRejectedAccount` still decides).

  Only a standing admin of `org` (`standing_admin?/2`) whom the rejection's
  policy admits may run it: anyone else gets `{:error, %Ash.Error.Forbidden{}}`
  and nothing is touched. Each row's action authorizes again; a policy
  refusal part-way stops the run.
  """
  @spec bulk_reject(
          Accounts.Organization.t() | Ash.UUID.t() | nil,
          {:ids, [Ash.UUID.t()]} | {:unconfirmed_older_than, pos_integer()},
          keyword()
        ) :: {:ok, bulk_result()} | {:error, term()}
  def bulk_reject(org, mode, opts) do
    actor = Keyword.fetch!(opts, :actor)
    org_id = Accounts.org_id(org)

    with :ok <- check_mode(mode),
         :ok <- may_bulk_reject(actor, org_id),
         {:ok, rows, requested, more?} <- bulk_rows(org_id, mode, actor) do
      applicants = applicants(Enum.map(rows, & &1.user_id))
      unconfirmed_only? = match?({:unconfirmed_older_than, _days}, mode)

      context =
        opts
        |> Keyword.get(:context, %{})
        |> Map.merge(%{registration_bulk: true})
        |> Map.merge(if unconfirmed_only?, do: %{require_unconfirmed: true}, else: %{})

      erase? = Keyword.get(opts, :erase?, false) == true

      initial = %{
        rejected: 0,
        erased: 0,
        kept: 0,
        skipped: requested - length(rows),
        erasure_refused: 0,
        more?: more?,
        # Rows whose action has run, for a run a policy refusal stops.
        reached: 0
      }

      rows
      |> Enum.reduce_while({:ok, initial}, fn row, {:ok, acc} ->
        confirmed? = match?(%{confirmed_at: %DateTime{}}, Map.get(applicants, row.user_id))
        erase_row? = erase? and not confirmed?

        row
        |> Accounts.reject_registration(%{erase: erase_row?}, actor: actor, context: context)
        |> tally(%{acc | reached: acc.reached + 1})
      end)
      |> finish(length(rows))
    end
  end

  defp check_mode({:ids, ids}) when is_list(ids), do: :ok

  defp check_mode({:unconfirmed_older_than, days})
       when is_integer(days) and days >= 1 and days <= @bulk_max_days,
       do: :ok

  defp check_mode(mode), do: raise(ArgumentError, "unknown bulk mode: #{inspect(mode)}")

  # The rejection's own policy, asked of a placeholder row of this org (it
  # reads only the org), and the standing rule the action's validation adds.
  defp may_bulk_reject(actor, org_id) do
    placeholder = %Accounts.OrgMembership{organization_id: org_id, status: :pending}

    if standing_admin?(actor, org_id) and
         Accounts.can_reject_registration?(actor, placeholder, %{}) do
      :ok
    else
      {:error, Ash.Error.Forbidden.exception([])}
    end
  end

  # Through the actor's own queue read, waiting rows only, oldest first.
  defp bulk_rows(org_id, {:ids, ids}, actor) do
    ids = ids |> Enum.filter(&match?({:ok, _uuid}, Ecto.UUID.cast(&1))) |> Enum.uniq()
    {wanted, beyond} = Enum.split(ids, @bulk_cap)

    with {:ok, rows} <-
           read_bulk(org_id, actor, Ash.Expr.expr(id in ^wanted), length(wanted)) do
      {:ok, rows, length(wanted), beyond != []}
    end
  end

  defp bulk_rows(org_id, {:unconfirmed_older_than, days}, actor) do
    cutoff = DateTime.add(DateTime.utc_now(), -days * 86_400, :second)
    filter = Ash.Expr.expr(inserted_at < ^cutoff and ^confirmed_filter(false))

    with {:ok, rows} <- read_bulk(org_id, actor, filter, @bulk_cap + 1) do
      {rows, rest} = Enum.split(rows, @bulk_cap)
      {:ok, rows, length(rows), rest != []}
    end
  end

  defp read_bulk(_org_id, _actor, _filter, 0), do: {:ok, []}

  defp read_bulk(org_id, actor, filter, limit) do
    Accounts.list_registration_queue(org_id, :pending,
      actor: actor,
      authorize_with: :error,
      query: [filter: filter, limit: limit]
    )
  end

  defp tally({:ok, membership}, acc) do
    acc = %{acc | rejected: acc.rejected + 1}

    acc =
      if membership.__metadata__[:registration_outcome] == :erased,
        do: %{acc | erased: acc.erased + 1},
        else: %{acc | kept: acc.kept + 1}

    {:cont, {:ok, acc}}
  end

  defp tally({:error, error}, acc) do
    cond do
      erasure_refused?(error) ->
        {:cont,
         {:ok, %{acc | skipped: acc.skipped + 1, erasure_refused: acc.erasure_refused + 1}}}

      RegistrationRefused.reason(error) != nil ->
        {:cont, {:ok, %{acc | skipped: acc.skipped + 1}}}

      # A policy refusal (a grant ended, a demotion) is everyone's after it.
      match?(%Ash.Error.Forbidden{}, error) ->
        {:halt, {:forbidden, error, %{acc | skipped: acc.skipped + 1}}}

      true ->
        Logger.warning(
          "bulk registration rejection: a row was not rejected: " <> Exception.message(error)
        )

        {:cont, {:ok, %{acc | skipped: acc.skipped + 1}}}
    end
  end

  defp finish({:ok, acc}, _rows), do: {:ok, Map.delete(acc, :reached)}

  # Refused before rejecting anything: the refusal. After some: what was done,
  # with the refused row and those not reached counted as skipped.
  defp finish({:forbidden, error, %{rejected: 0}}, _rows), do: {:error, error}

  defp finish({:forbidden, _error, acc}, rows),
    do: {:ok, acc |> Map.update!(:skipped, &(&1 + rows - acc.reached)) |> Map.delete(:reached)}

  @doc """
  Whether `error` is the erasure guard's refusal (#2514,
  `GuardRegistrationErasure`, `KilnCMS.Accounts.Errors.ErasureRefused`):
  forbidden-class, but not a policy refusal of the actor, so neither the
  console nor a bulk run reports it as one.
  """
  @spec erasure_refused?(term()) :: boolean()
  def erasure_refused?(%ErasureRefused{}), do: true
  def erasure_refused?(%{errors: errors}) when is_list(errors), do: erasure_refused?(errors)
  def erasure_refused?(errors) when is_list(errors), do: Enum.any?(errors, &erasure_refused?/1)
  def erasure_refused?(_error), do: false

  @doc """
  Which of `emails` have a **rejected** registration on `org` (#2515), as
  downcased addresses: for the "this address was rejected here" hint on
  inviting and resending. Asked through `opts[:actor]`'s own queue read, so
  it tells an inviter only what the Rejected list already shows them; a
  refused read, or an empty list, answers `MapSet.new()`. One query for any
  number of addresses.
  """
  @spec rejected_among(Accounts.Organization.t() | Ash.UUID.t() | nil, [String.t()], keyword()) ::
          MapSet.t(String.t())
  def rejected_among(org, emails, opts) do
    emails =
      emails
      |> Enum.map(&(&1 |> to_string() |> String.trim() |> String.downcase()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    filter =
      Ash.Expr.expr(
        fragment(
          "EXISTS (SELECT 1 FROM users u WHERE u.id = ? AND lower(u.email::text) = ANY(?))",
          user_id,
          ^emails
        )
      )

    with [_ | _] <- emails,
         org_id when is_binary(org_id) <- Accounts.org_id(org),
         {:ok, rows} <-
           Accounts.list_registration_queue(
             org_id,
             :rejected,
             Keyword.merge(Keyword.take(opts, [:actor]),
               authorize_with: :error,
               query: [filter: filter, limit: length(emails)]
             )
           ) do
      rows
      |> Enum.map(& &1.user_id)
      |> applicants()
      |> Map.values()
      |> Enum.flat_map(fn
        %{email: nil} -> []
        %{email: email} -> [email |> to_string() |> String.downcase()]
      end)
      |> MapSet.new()
    else
      _none_or_refused -> MapSet.new()
    end
  end

  defp after_filter(nil), do: true

  defp after_filter(%{membership: %{inserted_at: at, id: id}}),
    do: Ash.Expr.expr(inserted_at > ^at or (inserted_at == ^at and id > ^id))

  # Whether the applicant confirmed their address, asked of the users table in
  # SQL: the deciding admin may not read `User` (self-only), and a filter
  # through the relationship would be authorized as them and match nothing.
  # Only a boolean about the queue's own rows comes out, as `applicants/1`
  # reads for them anyway.
  defp confirmed_filter(nil), do: true

  defp confirmed_filter(confirmed?) when is_boolean(confirmed?) do
    Ash.Expr.expr(
      fragment(
        "EXISTS (SELECT 1 FROM users u WHERE u.id = ? AND u.confirmed_at IS NOT NULL)",
        user_id
      ) == ^confirmed?
    )
  end

  @doc """
  The applicant of a registration `membership` just approved, with only the
  columns the two-step sign-in requirement reads (#2247), or `nil`. For the
  warning the approval gives: a registration may have waited past the grace
  period of a site that requires a second factor of everyone, which holds the
  new member at their first page (`KilnCMSWeb.PromotionWarning`).

  Call it only with the membership an authorized approval returned: it reads
  the one applicant unauthorized, as `page/2` reads the queue's, and the queue
  entries themselves stay as narrow as they are.
  """
  @spec approved_applicant(Accounts.OrgMembership.t()) :: Accounts.User.t() | nil
  def approved_applicant(%{user_id: user_id}) do
    case Accounts.list_users!(
           # authorize?: false — one applicant of a registration an authorized
           # approval just decided; `User` reads are self-only (see `applicants/1`)
           authorize?: false,
           query: [
             filter: [id: user_id],
             select: [
               :id,
               :email,
               :inserted_at,
               :anonymized_at,
               :totp_confirmed_at,
               :role,
               :granted_role,
               :granted_role_expires_at
             ]
           ]
         ) do
      [applicant] -> applicant
      [] -> nil
    end
  end

  defp applicants([]), do: %{}

  defp applicants(user_ids) do
    # authorize?: false — the queue's own applicants only, five columns; `User`
    # reads are self-only and a site-admin grant there would read every account
    # (the queue read above already required an admin of this org)
    Accounts.list_users!(
      authorize?: false,
      query: [
        filter: [id: [in: user_ids]],
        select: [:id, :email, :name, :confirmed_at, :anonymized_at]
      ]
    )
    |> Map.new(&{&1.id, &1})
  end

  @doc """
  Whether `actor` is a **standing** admin of `org`: not erased, and either a
  standing platform admin (`User.role` is `:admin`) or a member whose `:active`
  membership there has the standing `role` `:admin`
  (`Scoping.standing_membership_tier/2`). A live temporary grant, on the
  account or on the membership, never counts.

  Who may decide registrations (`Checks.AdminOfMembershipOrg` with
  `standing?: true`), erase a rejected applicant (`Erasure.standing_admin?/2`),
  and hear about the queue (`KilnCMS.Notifications.Registrations`). It does not
  ask `KilnCMS.Accounts.ConsoleOrigin`: the policy check does that itself, and
  the others are display and notices.
  """
  @spec standing_admin?(map() | nil, Accounts.Organization.t() | Ash.UUID.t() | nil) ::
          boolean()
  def standing_admin?(%{anonymized_at: %DateTime{}}, _org), do: false

  def standing_admin?(%{} = actor, org),
    do: Map.get(actor, :role) == :admin or Scoping.standing_membership_tier(actor, org) == :admin

  def standing_admin?(_actor, _org), do: false

  defp entry(membership, user) do
    %{
      membership: membership,
      email: user && to_string(user.email),
      name: user && user.name,
      confirmed?: match?(%{confirmed_at: %DateTime{}}, user),
      # Erased since registering (#2251): approving is refused, and a
      # rejection mails nobody, so the console says so.
      erased?: match?(%{anonymized_at: %DateTime{}}, user),
      registered_at: membership.inserted_at
    }
  end
end
