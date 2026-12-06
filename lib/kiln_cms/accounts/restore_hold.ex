defmodule KilnCMS.Accounts.RestoreHold do
  @moduledoc """
  Staff accounts held after a database restore, until a platform admin
  approves each one (GHSA-pqfq follow-up).

  A restored database brings back every account as it stood when the backup
  was taken: the editor who was removed since, the admin whose password leaked
  since. So `scripts/restore.sh db` holds every staff account but the one admin
  the operator names (`RESTORE_KEEP_ADMIN`), and a platform admin approves the
  rest one by one from the accounts console (`User.:approve_restore_hold`).

  ## Where the hold lives: `users.hashed_password`

  restore.sh writes a sentinel, `!kiln-restore-held:YYYYMMDDTHHMMSSZ`, into
  the held account's `hashed_password` and deletes its passkeys, with plain
  SQL. That column exists, `NOT NULL`, in every dump the script restores, so
  the hold needs no schema of its own: no migration, no boot step, nothing an
  older dump lacks (option F in the plan, recorded in an ADR).

  The sentinel is no bcrypt hash and is at most 60 bytes, so bcrypt refuses it
  as a password on any release, without raising. The timestamp in it is when
  the hold was taken (`held_since/1`).

  ## What enforces it

  The app treats the sentinel as "held" wherever a credential becomes a
  session: the token-minting sign-in reads (`Preparations.RefuseRestoreHeld`),
  the stored-token write itself (`Changes.RefuseRestoreHeldToken`), the
  OIDC upsert, a site's single sign-on, the anonymous password-reset and
  magic-link requests (their lookup, `User.:get_unheld_by_email`, finds no
  held account) and the reset mail, an invitation's accept, the second-factor step-up, the socket loads,
  and `:get_by_subject`, which every token-borne request reads through. Every
  update that could write a new password onto the row refuses a held one
  (`Changes.RefuseRestoreHeld`), so nothing but the approval and an erasure
  lifts it.

  Roles, memberships, grants and second factors are untouched: `/setup` stays
  closed (`KilnCMS.Accounts.Bootstrap.bootstrapped?/0` asks only whether an
  admin row exists, and must never ask whether it is held), and an approved
  account keeps its authenticator app.

  A held account keeps its tier, so background work that restored jobs or
  rows bring back checks the hold where the account is a recipient or the
  one acting: the notice and alert rosters
  (`KilnCMS.Accounts.Scoping.recipients_with_tier/2`, `platform_admins/0`,
  `site_member_admins/1`), the mention roster, queued mail
  (`KilnCMS.Accounts.mail_recipient/1`), queued pushes, a rule's task
  assignee, and a queued slug regeneration, which runs as the admin who
  queued it. A release's `triggered_by` is attribution only, so a release a
  held admin started still goes live.

  ## Older releases

  An older release refuses the held password (bcrypt) and finds no passkey
  (deleted), but knows nothing else of the hold: it accepts magic links, reset
  mail and SSO for a held account. A held database must not be served by an
  older release.
  """

  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Accounts.User

  @prefix "!kiln-restore-held:"

  # bcrypt_elixir's `checkpass_nif` raises on a stored value longer than this
  # (`BCRYPT_HASHSPACE`); anything at or under it that is no bcrypt hash simply
  # fails to verify.
  @max_bytes 60

  @doc "The prefix restore.sh writes into a held account's `hashed_password`."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc "The most bytes a sentinel may take, so bcrypt never raises on one."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Whether an account is held: a `User`, a row map carrying `hashed_password`,
  or the stored hash itself. Anything else is `false`.
  """
  @spec held?(User.t() | map() | String.t() | term()) :: boolean()
  # A map match, not `%User{}`: `User` reads `prefix/0` at compile time, and a
  # struct match here would make each module wait on the other to compile.
  def held?(%{hashed_password: hash}), do: held?(hash)
  def held?(@prefix <> _stamp), do: true
  def held?(_other), do: false

  @doc """
  When the hold was taken, from the sentinel's timestamp; `nil` for an account
  that is not held or a sentinel whose timestamp does not parse.
  """
  @spec held_since(User.t() | map() | String.t() | term()) :: DateTime.t() | nil
  def held_since(%{hashed_password: hash}), do: held_since(hash)

  def held_since(@prefix <> stamp) do
    with <<y::binary-4, mo::binary-2, d::binary-2, "T", h::binary-2, mi::binary-2, s::binary-2,
           "Z">> <- stamp,
         {:ok, at, 0} <- DateTime.from_iso8601("#{y}-#{mo}-#{d}T#{h}:#{mi}:#{s}Z") do
      at
    else
      _garbage -> nil
    end
  end

  def held_since(_other), do: nil

  @doc """
  The sentinel for a hold taken at `at`, in the shape restore.sh writes. For
  tests and the drift check against the script; the app never holds an account
  itself.
  """
  @spec sentinel(DateTime.t()) :: String.t()
  def sentinel(%DateTime{} = at) do
    @prefix <> Calendar.strftime(DateTime.shift_zone!(at, "Etc/UTC"), "%Y%m%dT%H%M%SZ")
  end

  @doc """
  Whether the account with this id is held, read from the row now. `false`
  for no such account. For the paths that hold an id rather than a row
  (`KilnCMS.Accounts.Token.Changes.RefuseRestoreHeld`).
  """
  @spec held_id?(Ash.UUID.t()) :: boolean()
  def held_id?(user_id) when is_binary(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, id} ->
        KilnCMS.Repo.exists?(
          from(u in "users",
            where:
              u.id == type(^id, Ecto.UUID) and
                fragment("starts_with(?, ?)", u.hashed_password, ^@prefix)
          )
        )

      :error ->
        false
    end
  end

  @doc """
  A bcrypt hash of 32 random bytes nobody is told: a valid `hashed_password`
  (the column is `NOT NULL`) that no password matches. What an approval, a
  magic-link or SSO takeover of an unconfirmed account, and an erasure leave
  on the row; the owner sets a password with a reset.
  """
  @spec unusable_hash() :: String.t()
  def unusable_hash do
    32 |> :crypto.strong_rand_bytes() |> Base.encode64() |> Bcrypt.hash_pwd_salt()
  end
end
