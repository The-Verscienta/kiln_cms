defmodule KilnCMS.Accounts.Bootstrap do
  @moduledoc """
  First-run bootstrap: creates the instance's first admin account (#1317).

  Until now the only production path to a first admin was `bin/kiln_cms remote`
  and pasting Elixir with `authorize?: false` (README). The `/setup` wizard
  replaces that, and this module is its write side — the wizard itself holds no
  privilege.

  ## Why this is safe to expose unauthenticated

  An exposed installer on a deployed-but-unconfigured instance is a classic
  takeover surface (the WordPress install page), so the gate is layered:

    * **Policy** — `User.:bootstrap_admin` authorizes only while
      `Checks.NoAdminExists` holds, so every path to the action — not just this
      module — dies with `Forbidden` the moment an admin exists. No
      `authorize?: false` anywhere in the flow.
    * **Serialization** — the check is a plain read, so two concurrent callers
      could both see "no admin" (check-then-act, the shape #742 documents).
      `create_first_admin/1` takes a transaction-scoped Postgres advisory lock
      and re-reads under it, so exactly one of a race's callers creates the
      account and the rest get `:already_bootstrapped`.
    * **Scope** — the action creates one confirmed admin from typed
      credentials. It mints no session token; the caller signs in through the
      normal password flow, second factors and all.

  Seeds remain the dev/CI path (`priv/repo/seeds.exs` creates a pre-confirmed
  admin, which makes `bootstrapped?/0` true and the wizard disappear).
  """

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.CheckBreachedPassword
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo

  # Identifies this lock across the cluster. Advisory locks are keyed by
  # bigint; this one is arbitrary but must stay stable and collide with no
  # other advisory lock the app takes.
  @lock_key 131_700_000_001

  @doc """
  Whether the instance already has an admin account — the wizard's gate,
  inverted by `Checks.NoAdminExists` for the policy.

  A system read: this runs for anonymous visitors (deciding whether `/setup`
  renders) and inside the policy check itself, where there is no actor to
  authorize as. It reads only existence, never rows.
  """
  @spec bootstrapped?() :: boolean()
  def bootstrapped? do
    # A role this release does not know counts as an admin (#3508): after a
    # rollback every admin may hold one, and "no admin yet" would open the
    # wizard to whoever asks first. Such an account has no access here, so
    # the way back in is a role chosen from `bin/kiln_cms remote`.
    tiers = KilnCMS.Accounts.RoleGrant.tiers()

    # authorize?: false — pre-auth, and it also runs inside the policy check
    # that gates `/setup`, where there is no actor. It must never be refused:
    # a filtered read would answer "no admin yet" and re-open the wizard.
    User
    |> Ash.Query.filter(role == :admin or role not in ^tiers)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:id])
    |> Ash.read!(authorize?: false)
    |> Enum.any?()
  end

  @doc """
  Create the first admin from the wizard's typed credentials —
  `{:ok, user, notices}`, `{:error, :already_bootstrapped}`, or
  `{:error, changeset_error}` for invalid input.

  `notices` is a list the caller may turn into messages for the operator:
  `[:password_breach]` when the password is in a known breach and the site's
  policy allowed it with a warning (#2240), `[]` otherwise. (It cannot ride on
  the user: the post-create reload below drops the action's metadata.)

  Runs the `:bootstrap_admin` action **with authorization on** (the policy is
  the outer gate), inside an advisory-locked transaction that re-checks the
  condition (the race gate). The lock is transaction-scoped, so it cannot leak
  on a crashed caller.

  The breached-password lookup (a call to a third party, up to
  `BreachedPassword.deadline/0`) happens **before** the transaction, so the
  advisory lock and a database connection are never held while waiting on it.
  The changeset is built first — an invalid one is never looked up — and the
  verdict travels into the action in its context.
  """
  @spec create_first_admin(map()) ::
          {:ok, User.t(), [:password_breach]} | {:error, :already_bootstrapped | term()}
  def create_first_admin(attrs) when is_map(attrs) do
    changeset = attrs |> build_changeset() |> with_breach_verdict()

    case Repo.transaction(fn -> locked_create(changeset) end) do
      {:ok, user} ->
        {:ok, user |> reload!() |> ensure_provenance_key(), notices(user)}

      {:error, :already_bootstrapped} ->
        {:error, :already_bootstrapped}

      {:error, error} ->
        {:error, error}
    end
  end

  # `warn_on_transaction_hooks?: false`: the action runs inside the advisory-
  # locked transaction below on purpose, and its `before_transaction` hook only
  # applies the verdict taken before it (it makes no call from in there).
  defp build_changeset(attrs) do
    User
    |> Ash.Changeset.for_create(:bootstrap_admin, attrs)
    |> Ash.Changeset.set_context(%{warn_on_transaction_hooks?: false})
  end

  # Only a changeset that passed its own validations is looked up. The first
  # admin lands on the default org.
  defp with_breach_verdict(%{valid?: true} = changeset) do
    case Ash.Changeset.get_argument(changeset, :password) do
      password when is_binary(password) and password != "" ->
        verdict =
          CheckBreachedPassword.lookup(
            password,
            :bootstrap,
            Accounts.default_org_id(),
            :admin
          )

        if verdict,
          do:
            Ash.Changeset.set_context(changeset, %{CheckBreachedPassword.verdict_key() => verdict}),
          else: changeset

      _none ->
        changeset
    end
  end

  defp with_breach_verdict(changeset), do: changeset

  defp notices(user) do
    case user.__metadata__ do
      %{password_breach: %{status: :breached}} -> [:password_breach]
      _none -> []
    end
  end

  @doc """
  Take the bootstrap advisory lock for the current transaction. Everything that
  decides on "is there an admin?" and then writes takes it: the first-run
  create here, and a demotion of a standing admin
  (`KilnCMS.Accounts.Changes.GuardLastAdmin`).
  """
  @spec lock!() :: :ok
  def lock! do
    Repo.query!("SELECT pg_advisory_xact_lock($1)", [@lock_key])
    :ok
  end

  defp locked_create(changeset) do
    lock!()

    if bootstrapped?() do
      Repo.rollback(:already_bootstrapped)
    else
      create_admin!(changeset)
    end
  end

  defp create_admin!(changeset) do
    case Ash.create(changeset) do
      {:ok, user} -> user
      {:error, error} -> Repo.rollback(error)
    end
  end

  # Provenance is on by default (#1929): a new install signs from its first
  # publish, with a key generated here as the admin just created, unless the
  # operator mounted one. After the transaction, and never fatal: an install
  # whose key could not be made still works, serving `unsigned` artifacts with
  # a console banner, which is exactly what an upgraded install without a key
  # does.
  defp ensure_provenance_key(admin) do
    case KilnCMS.Provenance.ensure_key(admin) do
      {:ok, _done} ->
        admin

      {:error, error} ->
        require Logger
        Logger.warning("Setup could not generate a provenance signing key: #{inspect(error)}")
        admin
    end
  end

  # The create ran with no actor, so the User field policies scrubbed `:role`
  # (and `:email`) on the returned struct — and a struct whose role is a
  # forbidden-field marker fails `Scoping.effective_tier/2`'s admin clause, so
  # the wizard's follow-up branding save would be refused for the very admin it
  # just created. Re-read as a system call: this is the record the caller is
  # about to act AS, not data served to an untrusted reader.
  defp reload!(user) do
    # authorize?: false — the one account just created by this call, re-read
    # unscrubbed so it can act as itself; nothing here reaches another reader.
    Ash.get!(User, user.id, authorize?: false)
  end
end
