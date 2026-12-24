defmodule KilnCMS.Accounts.SeededAccount do
  @moduledoc """
  A pre-confirmed account made by operator tooling, with its role granted on the
  record (#2641, #3320).

  `KilnCMS.Beta.Round` (new beta seats) and `priv/repo/seeds.exs` (the
  `ADMIN_EMAIL` and `EDITOR_EMAIL` accounts, on an instance that already has an
  admin) both need an account that no sign-up action can make: confirmed, with
  a password already hashed, at a tier above `:viewer`. Seeding it with the role
  written in runs no action, so nobody is told. `create!/2` seeds it at the
  default `:viewer` and raises it through `User.:manage_access`, the action the
  **Accounts** page uses, so the grant is recorded as `role_granted` (#2241) and
  a new admin raises the platform `new_admin` alert (#2245).

  The event reads as a raise from `viewer`, with no person and no address:
  nobody signed in did it.

  > #### Unguarded {: .warning}
  >
  > Nothing here checks who is calling or which database it is pointed at.
  > Callers bring their own guards.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.AfterCommit
  alias KilnCMS.Repo
  alias KilnCMS.Security.Recorder

  @doc """
  Create the account `attrs` describes and raise it to `role`.

  `attrs` are `User` attributes for `Ash.Seed`: the email, the
  `hashed_password`, `confirmed_at`, and a `name` if any. A `role` among them is
  refused, since writing it there is what this module exists to avoid.

  One transaction: a grant that fails leaves no account behind, and its error is
  raised. What the grant leaves for after the commit is held until then.
  """
  @spec create!(map(), :admin | :editor | :viewer) :: User.t()
  def create!(attrs, role)
      when is_map(attrs) and not is_map_key(attrs, :role) and role in [:admin, :editor, :viewer] do
    result =
      AfterCommit.deferring(fn ->
        Repo.transaction(fn -> User |> Ash.Seed.seed!(attrs) |> grant!(role) end)
      end)

    # A failed `:manage_access` inside a transaction it did not open rolls the
    # whole transaction back with its error rather than raising, so the error
    # is raised here, as the bang call would have outside one.
    case result do
      {:ok, user} -> user
      {:error, error} -> raise Ash.Error.to_error_class(error)
    end
  end

  @doc """
  The Ash context a role change made by operator tooling is written with. The
  role is installation-wide, so its event needs a site to land in: the default
  org's, where the operator reads it and where the security alerts look for a
  platform role change. Held effects go through `KilnCMS.AfterCommit`.
  """
  @spec grant_context() :: map()
  def grant_context,
    do: Map.put(AfterCommit.context(), Recorder.tenant_key(), Accounts.default_org_id())

  defp grant!(%{role: role} = user, role), do: user

  defp grant!(user, role) do
    # authorize?: false — `:manage_access` is a platform admin's, and operator
    # tooling has no signed-in actor. The action itself still runs, with its
    # audit event and its alert.
    Accounts.manage_user_access!(user, %{role: role},
      authorize?: false,
      context: grant_context()
    )
  end
end
