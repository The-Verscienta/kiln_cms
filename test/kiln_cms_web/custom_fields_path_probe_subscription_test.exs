defmodule KilnCMSWeb.CustomFieldsPathProbeSubscriptionTest do
  @moduledoc """
  A subscription cannot be given a filter on `custom_fields` by a subscriber the
  push hides custom fields from. AshGraphql decides whether a changed record is
  pushed by evaluating the subscription's filter in memory against the whole
  record, so a filter on a hidden key would say what it holds by whether the
  push arrives.
  """
  # async: false — subscriptions register on the global endpoint registry, and
  # the batcher is off in test, so a push is resolved in the writing process.
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.ChannelTest

  use Absinthe.Phoenix.SubscriptionTest, schema: KilnCMSWeb.GraphqlSchema

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.GraphqlSocket

  @endpoint KilnCMSWeb.Endpoint
  @password "password123456"
  @org KilnCMS.Accounts.default_org_id()

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "sub-probe-#{uniq()}@example.com",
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

  # The reply to the subscribe, and nothing else. `how` is `:custom_filter`,
  # `:filter` (the derived filter input) or `:unfiltered`.
  defp subscribe(user, kind, how, variables \\ %{}) do
    {:ok, socket} = connect(GraphqlSocket, params(user))
    {:ok, socket} = join_absinthe(socket)

    {declared, arguments} =
      case how do
        :custom_filter -> {"($f: JsonString)", "(customFilter: $f)"}
        :filter -> {"($filter: #{Macro.camelize("#{kind}")}FilterInput)", "(filter: $filter)"}
        :unfiltered -> {"", ""}
      end

    ref =
      push_doc(
        socket,
        "subscription #{declared} { #{kind}Changed#{arguments} { updated { id title } destroyed } }",
        variables: variables
      )

    assert_reply(ref, status, reply, 1_000)
    {status, reply}
  end

  # Every push since the last call: the titles of the updates, the ids of the
  # destroys, the errors.
  defp pushes(acc \\ []) do
    receive do
      %Phoenix.Socket.Message{event: "subscription:data", payload: %{result: result}} ->
        pushes([push(result) | acc])
    after
      200 -> Enum.sort(acc)
    end
  end

  defp push(%{errors: errors}), do: {:error, Enum.map(errors, & &1.message)}

  defp push(%{data: data}) do
    case Map.values(data) do
      [%{"updated" => %{"title" => title}}] -> {:pushed, title}
      [%{"destroyed" => id}] when is_binary(id) -> {:destroyed, id}
    end
  end

  defp cms(verb, kind, args), do: apply(CMS, :"#{verb}_#{kind}!", args)

  # A kind's field owner, the attributes that place a record in it, and the
  # name its read grants go by.
  defp owner(:entry, admin) do
    type =
      CMS.create_type_definition!(%{name: "subprobe#{uniq()}", label: "Probe"},
        actor: admin,
        tenant: @org
      )

    {%{type_definition_id: type.id}, %{type_definition_id: type.id}, type.name}
  end

  defp owner(kind, _admin), do: {%{content_type: kind}, %{}, "#{kind}"}

  defp fixture(kind) do
    admin = user(:admin)
    {owner, placed, grant} = owner(kind, admin)

    for attrs <- [%{name: "motto"}, %{name: "secret", private: true}] do
      CMS.create_field_definition!(
        attrs |> Map.merge(%{label: "F", field_type: :string}) |> Map.merge(owner),
        actor: admin,
        tenant: @org
      )
    end

    make = fn secret, motto ->
      attrs =
        Map.merge(placed, %{
          title: "Made",
          slug: "sub-probe-#{uniq()}",
          custom_fields: %{"secret" => secret, "motto" => motto}
        })

      record = cms(:create, kind, [attrs, [actor: admin, tenant: @org]])
      cms(:publish, kind, [record, %{}, [actor: admin, tenant: @org]])
    end

    %{
      kind: kind,
      admin: admin,
      grant: grant,
      make: make,
      a: make.("classified", "alpha"),
      b: make.("other", "beta")
    }
  end

  defp retitle(ctx, record, title) do
    current = cms(:get, ctx.kind, [record.id, [actor: ctx.admin, tenant: @org]])
    cms(:update, ctx.kind, [current, %{title: title}, [actor: ctx.admin, tenant: @org]])
  end

  # One write to each record: `a` holds the guessed value, `b` does not. With
  # what was pushed, and whether anything was logged as an error.
  defp touch_both(ctx) do
    log =
      capture_log(fn ->
        retitle(ctx, ctx.a, "A changed")
        retitle(ctx, ctx.b, "B changed")
      end)

    {pushes(), log =~ "[error]"}
  end

  defp native(condition), do: %{"f" => Jason.encode!(%{"_native" => condition})}

  @path %{"custom_fields" => %{"at_path" => ["secret"], "eq" => "classified"}}
  @whole Jason.encode!(%{"secret" => "classified", "motto" => "alpha"})
  @nothing {[], false}

  for kind <- [:post, :page, :entry] do
    describe "#{kind}Changed" do
      setup do: fixture(unquote(kind))

      for {name, role} <- [{"an anonymous subscriber", nil}, {"a viewer", :viewer}] do
        test "#{name} learns nothing from a path into the map", ctx do
          reader = unquote(role) && user(unquote(role))

          for condition <- [
                @path,
                %{"not" => @path},
                %{"or" => [@path, %{"slug" => "none-such"}]},
                %{"custom_fields" => %{"eq" => @whole}}
              ] do
            subscribe(reader, ctx.kind, :custom_filter, native(condition))
            # The same for the record that holds the value and the one that
            # does not: no push, and no error for the write to be found by.
            assert touch_both(ctx) == @nothing, inspect(condition)
          end
        end

        test "#{name} learns nothing from the derived filter on the whole map", ctx do
          reader = unquote(role) && user(unquote(role))

          for filter <- [
                %{"customFields" => %{"eq" => @whole}},
                %{"not" => [%{"customFields" => %{"eq" => @whole}}]},
                %{"or" => [%{"customFields" => %{"eq" => @whole}}, %{"slug" => %{"eq" => "x"}}]}
              ] do
            subscribe(reader, ctx.kind, :filter, %{"filter" => filter})
            assert touch_both(ctx) == @nothing, inspect(filter)
          end
        end

        test "#{name} is refused at subscribe, and is then pushed no destroy either", ctx do
          reader = unquote(role) && user(unquote(role))
          assert {:error, reply} = subscribe(reader, ctx.kind, :custom_filter, native(@path))
          refute Map.has_key?(reply, :subscriptionId)

          for record <- [ctx.a, ctx.b] do
            doomed = ctx.make.("other", "gamma")

            log =
              capture_log(fn ->
                retitle(ctx, record, "Changed first")
                cms(:destroy, ctx.kind, [doomed, [actor: ctx.admin, tenant: @org]])
              end)

            assert pushes() == []
            refute log =~ "[error]"
          end
        end

        test "#{name} is told the same of a private field, a public one and none", ctx do
          reader = unquote(role) && user(unquote(role))

          replies =
            for field <- ["secret", "motto", "no_such_field"] do
              path = %{"custom_fields" => %{"at_path" => [field], "eq" => "classified"}}
              assert {:error, reply} = subscribe(reader, ctx.kind, :custom_filter, native(path))
              reply
            end

          assert [%{errors: [%{message: message}]}] = Enum.uniq(replies)
          assert message =~ "cannot be filtered or sorted as a whole"
        end

        test "#{name} is still pushed what a filter on a public field matches", ctx do
          reader = unquote(role) && user(unquote(role))

          assert {:ok, _} =
                   subscribe(reader, ctx.kind, :custom_filter, %{
                     "f" => Jason.encode!(%{"motto" => "alpha"})
                   })

          assert touch_both(ctx) == {[{:pushed, "A changed"}], false}
        end
      end

      test "an editor a read restriction hides the field from learns nothing either", ctx do
        restricted = user(:editor, %{field_read_grants: %{ctx.grant => []}})
        subscribe(restricted, ctx.kind, :custom_filter, native(@path))
        assert touch_both(ctx) == @nothing
      end

      test "an admin's subscription filters on a path as before", ctx do
        assert {:ok, _} = subscribe(ctx.admin, ctx.kind, :custom_filter, native(@path))
        assert touch_both(ctx) == {[{:pushed, "A changed"}], false}
      end

      test "a subscription with no filter is pushed both", ctx do
        assert {:ok, _} = subscribe(nil, ctx.kind, :unfiltered)
        assert touch_both(ctx) == {[{:pushed, "A changed"}, {:pushed, "B changed"}], false}
      end
    end
  end
end
