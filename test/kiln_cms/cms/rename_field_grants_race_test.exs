defmodule KilnCMS.CMS.RenameFieldGrantsRaceTest do
  @moduledoc """
  A field rename that copies an account's grants onto its membership (#3903,
  `Changes.RenameFieldReferences`) while the member's custom role changes: the
  copy must not land over a list the role has once both have committed, because
  a membership's list hides its role's.

  Outside the sandbox (`KilnCMS.Test.FieldSyncRace`). Not `async`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Repo

  @moduletag :capture_log

  setup do
    opts = setup_org()
    field = field!(%{name: unique("notes")}, opts)
    old = "custom_fields.#{field.name}"

    {editor, role, membership} =
      unboxed(fn ->
        editor =
          Ash.Seed.seed!(Accounts.User, %{
            email: "#{unique("rfg")}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("password123456"),
            confirmed_at: DateTime.utc_now(),
            role: :editor,
            field_grants: %{"post" => ["title", old]}
          })

        role = Ash.Seed.seed!(Accounts.Role, %{name: unique("Role"), org_id: opts[:tenant]})

        membership =
          Ash.Seed.seed!(Accounts.OrgMembership, %{
            user_id: editor.id,
            organization_id: opts[:tenant],
            role: :editor
          })

        {editor, role, membership}
      end)

    # Runs before `setup_org/0`'s own, which deletes the organization.
    on_exit(fn ->
      unboxed(fn ->
        sql!("DELETE FROM org_memberships WHERE id = $1", [membership.id])
        sql!("DELETE FROM users WHERE id = $1", [editor.id])
      end)
    end)

    %{opts: opts, field: field, to: unique("renamed"), role: role, membership: membership}
  end

  defp sql!(sql, ids), do: Repo.query!(sql, Enum.map(ids, &Ecto.UUID.dump!/1))

  defp rename(ctx), do: CMS.update_field_definition(ctx.field, %{name: ctx.to}, ctx.opts)

  defp narrow!(role) do
    sql!(~s(UPDATE roles SET field_grants = '{"post": ["title"]}'::jsonb WHERE id = $1), [role.id])
  end

  defp assign!(ctx) do
    sql!("UPDATE org_memberships SET role_id = $2 WHERE id = $1", [ctx.membership.id, ctx.role.id])
  end

  defp membership_grants(ctx) do
    unboxed(fn ->
      sql!("SELECT field_grants FROM org_memberships WHERE id = $1", [ctx.membership.id]).rows
    end)
  end

  test "a role assigned while the rename waits for the membership counts", ctx do
    unboxed(fn -> narrow!(ctx.role) end)
    assigning = open(fn -> assign!(ctx) end)
    renaming = waiting(fn -> rename(ctx) end)
    finish(assigning)

    assert {:ok, _field} = Task.await(renaming, 10_000)
    assert membership_grants(ctx) == [[%{}]]
  end

  test "so does a list a member's role gains while the rename waits for it", ctx do
    unboxed(fn -> assign!(ctx) end)
    narrowing = open(fn -> narrow!(ctx.role) end)
    renaming = waiting(fn -> rename(ctx) end)
    finish(narrowing)

    assert {:ok, _field} = Task.await(renaming, 10_000)
    assert membership_grants(ctx) == [[%{}]]
  end

  test "with neither, the list is copied", ctx do
    assert {:ok, _field} = unboxed(fn -> rename(ctx) end)
    assert membership_grants(ctx) == [[%{"post" => ["title", "custom_fields.#{ctx.to}"]}]]
  end
end
