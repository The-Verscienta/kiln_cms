defmodule KilnCMS.Newsletter.SubscriberRowActionsAuthorizationTest do
  @moduledoc """
  Who may use the subscriber buttons on `/editor/newsletter` (#2993), remove
  and confirm. Admins only.

  Tested on the domain, with a row an admin loaded: below admin the console's
  own lookup already finds nothing, so a refusal seen through the page would
  not show that the action itself refuses. Each refusal is paired with its
  `can_*?` helper, which is what the page shows the button by.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Newsletter

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "nl-rows-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp actor(:nobody), do: nil
  defp actor(:newsletter_system), do: Newsletter.system()
  defp actor(role), do: user(role)

  setup do
    admin = user(:admin)
    opts = [actor: admin, tenant: KilnCMS.Accounts.default_org_id()]
    subscriber = Newsletter.subscribe!(%{email: "listed@example.com"}, opts)

    %{
      admin: admin,
      opts: opts,
      tenant: opts[:tenant],
      subscriber: Newsletter.get_subscriber!(subscriber.id, opts)
    }
  end

  for who <- [:editor, :viewer, :nobody, :newsletter_system] do
    test "#{who} is refused, and the row survives",
         %{subscriber: subscriber, tenant: tenant, opts: admin_opts} do
      actor = actor(unquote(who))
      opts = [actor: actor, tenant: tenant]

      refute Newsletter.can_destroy_subscriber?(actor, subscriber, tenant: tenant)
      refute Newsletter.can_confirm_subscriber?(actor, subscriber, tenant: tenant)

      assert {:error, %Ash.Error.Forbidden{}} = Newsletter.destroy_subscriber(subscriber, opts)
      assert {:error, %Ash.Error.Forbidden{}} = Newsletter.confirm_subscriber(subscriber, opts)

      assert Newsletter.get_subscriber!(subscriber.id, admin_opts).status == :pending
    end
  end

  test "an admin is allowed",
       %{admin: admin, subscriber: subscriber, tenant: tenant, opts: opts} do
    assert Newsletter.can_destroy_subscriber?(admin, subscriber, tenant: tenant)
    assert Newsletter.can_confirm_subscriber?(admin, subscriber, tenant: tenant)

    assert {:ok, confirmed} = Newsletter.confirm_subscriber(subscriber, opts)
    assert :ok = Newsletter.destroy_subscriber(confirmed, opts)

    assert Newsletter.list_subscribers!(opts) == []
  end
end
