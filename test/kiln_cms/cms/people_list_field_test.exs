defmodule KilnCMS.CMS.PeopleListFieldTest do
  @moduledoc """
  A `:user` field that holds several people (#2681, `KilnCMS.CMS.PeopleLists`):
  each person the write adds is checked against the site's roster, one who
  has left is kept, a repeat is dropped, and only a reader who may see the
  (always private) field can filter by it.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "people-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp slug, do: "people-#{System.unique_integer([:positive])}"

  defp post!(admin, people) do
    CMS.create_post!(%{title: "Herb", slug: slug(), custom_fields: %{"owners" => people}},
      actor: admin
    )
  end

  defp ids(result), do: result |> Enum.map(& &1.id) |> Enum.sort()

  setup do
    admin = user(:admin)

    field =
      CMS.create_field_definition!(
        %{
          content_type: :post,
          name: "owners",
          label: "Owners",
          field_type: :user,
          multiple: true,
          max_items: 3
        },
        actor: admin
      )

    %{admin: admin, field: field, a: user(:editor), b: user(:editor)}
  end

  # Both ways someone leaves a site, whoever is named: never which one applied.
  @gone_hint " (they may have been removed from it, or their account erased)"

  describe "the definition" do
    test "a :user field may hold several people, and stays private", ctx do
      assert ctx.field.multiple
      assert ctx.field.max_items == 3
      assert ctx.field.private
    end
  end

  describe "a write" do
    test "keeps the people in order, each once", ctx do
      post = post!(ctx.admin, [ctx.b.id, "", ctx.a.id, ctx.b.id])
      assert post.custom_fields["owners"] == [ctx.b.id, ctx.a.id]
    end

    test "refuses an id that is not one of the site's people, by its position", ctx do
      assert {:error, error} =
               CMS.create_post(
                 %{
                   title: "Nobody",
                   slug: slug(),
                   custom_fields: %{"owners" => [ctx.a.id, Ash.UUID.generate()]}
                 },
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "item 2 must be a person on this site" <> @gone_hint

      assert {:error, error} =
               CMS.create_post(
                 %{title: "Shape", slug: slug(), custom_fields: %{"owners" => [%{"x" => 1}]}},
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "item 1 must be a person on this site" <> @gone_hint
    end

    test "holds at most max_items people", ctx do
      people = [ctx.a.id, ctx.b.id, user(:viewer).id, user(:viewer).id]

      assert {:error, error} =
               CMS.create_post(
                 %{title: "Crowd", slug: slug(), custom_fields: %{"owners" => people}},
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "can have at most 3 items"
    end

    test "keeps a person who has left the site, and refuses adding them again", ctx do
      post = post!(ctx.admin, [ctx.a.id, ctx.b.id])
      KilnCMS.Accounts.anonymize_user!(ctx.b, actor: ctx.admin)

      # A form save resubmits the list with a new person in it: the one who
      # left stays, the new one is checked.
      viewer = user(:viewer)

      assert {:ok, updated} =
               CMS.update_post(
                 post,
                 %{custom_fields: %{"owners" => [ctx.a.id, ctx.b.id, viewer.id]}},
                 actor: ctx.admin
               )

      assert updated.custom_fields["owners"] == [ctx.a.id, ctx.b.id, viewer.id]

      # Removing them is a plain edit; naming them again is adding someone
      # who is not on the site.
      {:ok, removed} =
        CMS.update_post(updated, %{custom_fields: %{"owners" => [ctx.a.id]}}, actor: ctx.admin)

      assert {:error, error} =
               CMS.update_post(removed, %{custom_fields: %{"owners" => [ctx.a.id, ctx.b.id]}},
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "item 2 must be a person on this site" <> @gone_hint
    end

    test "text is removed by a retype to people, and checked when it is sent again", ctx do
      field =
        CMS.create_field_definition!(
          %{content_type: :post, name: "reviewers", label: "Reviewers", field_type: :string},
          actor: ctx.admin
        )

      post =
        CMS.create_post!(
          %{title: "Retyped", slug: slug(), custom_fields: %{"reviewers" => "Jane"}},
          actor: ctx.admin
        )

      CMS.update_field_definition!(
        field,
        %{field_type: :user, multiple: true, remove_at_most: 1},
        actor: ctx.admin
      )

      post = CMS.get_post!(post.id, actor: ctx.admin)
      refute Map.has_key?(post.custom_fields, "reviewers")

      assert {:error, error} =
               CMS.update_post(
                 post,
                 %{custom_fields: %{"reviewers" => ["Jane", ctx.a.id]}},
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "item 1 must be a person on this site" <> @gone_hint
    end

    test "a single person field sent an empty list refuses it, as before", ctx do
      CMS.create_field_definition!(
        %{content_type: :post, name: "lead", label: "Lead", field_type: :user},
        actor: ctx.admin
      )

      post =
        CMS.create_post!(
          %{title: "Led", slug: slug(), custom_fields: %{"lead" => ctx.a.id}},
          actor: ctx.admin
        )

      assert {:error, _error} =
               CMS.update_post(post, %{custom_fields: %{"lead" => []}}, actor: ctx.admin)
    end

    test "an emptied list clears the field", ctx do
      post = post!(ctx.admin, [ctx.a.id])

      {:ok, cleared} =
        CMS.update_post(post, %{custom_fields: %{"owners" => [""]}}, actor: ctx.admin)

      refute Map.has_key?(cleared.custom_fields, "owners")
    end

    test "narrowing the field to one person keeps each record's first", ctx do
      post = post!(ctx.admin, [ctx.b.id, ctx.a.id])
      CMS.update_field_definition!(ctx.field, %{multiple: false}, actor: ctx.admin)

      assert CMS.get_post!(post.id, actor: ctx.admin).custom_fields["owners"] == ctx.b.id
    end
  end

  describe "filtering" do
    setup ctx do
      both = post!(ctx.admin, [ctx.a.id, ctx.b.id])
      only_a = post!(ctx.admin, [ctx.a.id])
      none = CMS.create_post!(%{title: "None", slug: slug()}, actor: ctx.admin)
      %{both: both, only_a: only_a, none: none}
    end

    defp filter(actor, condition),
      do: CMS.list_posts(%{custom_filter: %{"owners" => condition}}, actor: actor)

    test "has, has_all, has_none and count, for an editor", ctx do
      editor = user(:editor)

      assert {:ok, found} = filter(editor, %{"has" => ctx.b.id})
      assert ids(found) == [ctx.both.id]

      assert {:ok, found} = filter(editor, %{"has_all" => [ctx.a.id, ctx.b.id]})
      assert ids(found) == [ctx.both.id]

      assert {:ok, found} = filter(editor, %{"has_none" => ctx.b.id})
      assert ids(found) == Enum.sort([ctx.only_a.id, ctx.none.id])

      assert {:ok, found} = filter(editor, %{"count" => %{"gte" => 1}})
      assert ids(found) == Enum.sort([ctx.both.id, ctx.only_a.id])

      assert {:error, error} =
               CMS.list_posts(%{custom_sort: "owners"}, actor: editor)

      assert Exception.message(error) =~ "not sortable"
    end

    test "is refused for a reader below editor, as an unknown field", ctx do
      assert {:error, error} = filter(user(:viewer), %{"has" => ctx.a.id})
      assert Exception.message(error) =~ "owners"

      assert {:error, _error} = filter(nil, %{"count" => 1})
    end

    test "is refused for an editor whose read grant hides the field", ctx do
      restricted = user(:editor, %{field_read_grants: %{"post" => []}})

      assert {:error, error} = filter(restricted, %{"has" => ctx.a.id})
      assert Exception.message(error) =~ "owners"

      allowed = user(:editor, %{field_read_grants: %{"post" => ["custom_fields.owners"]}})
      assert {:ok, found} = filter(allowed, %{"has" => ctx.a.id})
      assert ids(found) == Enum.sort([ctx.both.id, ctx.only_a.id])
    end
  end

  describe "a reader" do
    test "below editor never sees the people", ctx do
      post = post!(ctx.admin, [ctx.a.id])
      CMS.publish_post!(post, actor: ctx.admin)

      viewer = user(:viewer)
      refute Map.has_key?(CMS.get_post!(post.id, actor: viewer).custom_fields, "owners")
    end

    test "under a read restriction does not see them either", ctx do
      post = post!(ctx.admin, [ctx.a.id])
      restricted = user(:editor, %{field_read_grants: %{"post" => []}})

      refute Map.has_key?(CMS.get_post!(post.id, actor: restricted).custom_fields, "owners")
      assert CMS.get_post!(post.id, actor: user(:editor)).custom_fields["owners"] == [ctx.a.id]
    end
  end
end
