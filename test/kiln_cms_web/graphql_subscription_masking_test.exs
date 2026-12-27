defmodule KilnCMSWeb.GraphqlSubscriptionMaskingTest do
  @moduledoc """
  A subscription push carries the custom fields the subscriber's own read of
  the record would: a value hidden on a query is hidden on `postChanged`, for
  an anonymous subscriber, a viewer and an editor under a read restriction.
  """
  # async: false — subscriptions register on the global endpoint registry, and
  # the batcher is off in test, so a push is resolved in the writing process.
  use KilnCMS.DataCase, async: false

  import Phoenix.ChannelTest

  use Absinthe.Phoenix.SubscriptionTest, schema: KilnCMSWeb.GraphqlSchema

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.GraphqlSocket

  @endpoint KilnCMSWeb.Endpoint
  @password "password123456"
  @org KilnCMS.Accounts.default_org_id()
  @canary "CANARY-5b2e"

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "sub-mask-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp params(nil), do: %{}

  defp params(user) do
    {:ok, signed_in} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => user.email, "password" => @password},
        []
      )

    %{"token" => signed_in.__metadata__.token}
  end

  @typed ~s|shown: customString(name: "motto") hidden: customString(name: "secret")|
  @whole "customFields " <> @typed

  defp subscribe!(user, selection) do
    {:ok, socket} = connect(GraphqlSocket, params(user))
    {:ok, socket} = join_absinthe(socket)

    ref =
      push_doc(socket, """
      subscription {
        postChanged { created { id title #{selection} } updated { id title #{selection} } }
      }
      """)

    assert_reply(ref, :ok, %{subscriptionId: _id}, 1_000)
  end

  # The push that names `title`, whichever of the write's pushes it is.
  defp pushed(kind, title) do
    assert_push(
      "subscription:data",
      %{result: %{data: %{"postChanged" => %{^kind => %{"title" => ^title} = post}}}},
      2_000
    )

    post
  end

  defp all_pushed(acc \\ []) do
    receive do
      %Phoenix.Socket.Message{event: "subscription:data", payload: payload} ->
        all_pushed([inspect(payload, limit: :infinity, printable_limit: :infinity) | acc])
    after
      100 -> Enum.join(acc)
    end
  end

  setup do
    admin = user(:admin)

    for attrs <- [%{name: "motto"}, %{name: "secret", private: true}] do
      CMS.create_field_definition!(
        Map.merge(%{content_type: :post, label: "F", field_type: :string}, attrs),
        actor: admin,
        tenant: @org
      )
    end

    %{admin: admin, fields: %{"motto" => "SHOWN", "secret" => @canary}}
  end

  defp create!(ctx, attrs \\ %{}) do
    CMS.create_post!(
      Map.merge(%{title: "Made", slug: "sub-#{uniq()}", custom_fields: ctx.fields}, attrs),
      actor: ctx.admin,
      tenant: @org
    )
  end

  for {name, role} <- [{"an anonymous subscriber", nil}, {"a viewer", :viewer}],
      {what, selection} <- [{"the whole map", @whole}, {"the typed readers", @typed}] do
    test "#{name} gets no private value on an update, through #{what}", ctx do
      post = ctx |> create!() |> CMS.publish_post!(%{}, actor: ctx.admin, tenant: @org)
      subscribe!(unquote(role) && user(unquote(role)), unquote(selection))

      CMS.update_post!(post, %{title: "Changed"}, actor: ctx.admin, tenant: @org)

      assert %{"shown" => "SHOWN", "hidden" => nil} = pushed("updated", "Changed")
      refute all_pushed() =~ @canary
    end
  end

  test "an editor under a read restriction gets no hidden value, created or updated", ctx do
    subscribe!(user(:editor, %{field_read_grants: %{"post" => []}}), @whole)

    post = create!(ctx)
    created = pushed("created", "Made")
    assert %{"shown" => "SHOWN", "hidden" => nil} = created
    refute inspect(created) =~ @canary

    CMS.update_post!(post, %{title: "Changed"}, actor: ctx.admin, tenant: @org)
    updated = pushed("updated", "Changed")
    assert %{"shown" => "SHOWN", "hidden" => nil} = updated
    refute inspect(updated) =~ @canary
    refute all_pushed() =~ @canary
  end

  test "an unrestricted editor gets the whole map", ctx do
    subscribe!(user(:editor), @whole)
    create!(ctx)
    assert %{"hidden" => @canary, "customFields" => whole} = pushed("created", "Made")
    assert whole =~ @canary
  end

  test "a push leaves out a reference to a document the subscriber cannot read", ctx do
    CMS.create_field_definition!(
      %{
        content_type: :post,
        label: "R",
        name: "see",
        field_type: :reference,
        target_type: "post"
      },
      actor: ctx.admin,
      tenant: @org
    )

    draft = create!(ctx, %{title: "DRAFT-TITLE", custom_fields: %{}})

    post =
      ctx
      |> create!(%{custom_fields: %{"motto" => "SHOWN", "see" => draft.id}})
      |> CMS.publish_post!(%{}, actor: ctx.admin, tenant: @org)

    subscribe!(nil, @whole)
    CMS.update_post!(post, %{title: "Changed"}, actor: ctx.admin, tenant: @org)

    pushed = pushed("updated", "Changed")
    assert %{"shown" => "SHOWN"} = pushed
    refute inspect(pushed) =~ "DRAFT-TITLE"
    refute inspect(pushed) =~ draft.id
  end
end
