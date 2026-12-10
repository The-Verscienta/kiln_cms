defmodule KilnCMS.CMS.RestoreRenamedFieldTest do
  @moduledoc """
  Restoring a version saved before a custom field was renamed keeps the
  field's value (#3371).

  Versions keep the key a field had when they were saved and are never
  rewritten (#671). Before the rename ledger (`FieldDefinition.former_names`),
  a restore put the old key back and the registry pass dropped it as
  undeclared, so the value was lost.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FormerNames

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "rrf-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp field!(admin, attrs),
    do:
      CMS.create_field_definition!(
        Map.merge(%{content_type: :post, label: "Field", field_type: :string}, attrs),
        actor: admin
      )

  defp rename!(definition, to, admin),
    do: CMS.update_field_definition!(definition, %{name: to}, actor: admin)

  defp reload_def(definition),
    do: CMS.get_field_definition!(definition.id, authorize?: false)

  defp first_version(post) do
    CMS.list_post_versions!(authorize?: false, tenant: post.org_id)
    |> Enum.filter(&(&1.version_source_id == post.id))
    |> Enum.min_by(& &1.version_inserted_at, DateTime)
  end

  defp post!(admin, fields),
    do:
      CMS.create_post!(
        %{title: "One", slug: "rrf-#{System.unique_integer([:positive])}", custom_fields: fields},
        actor: admin
      )

  defp restore!(post, version, admin),
    do:
      CMS.restore_post_version!(
        CMS.get_post!(post.id, authorize?: false, tenant: post.org_id),
        %{version_id: version.id},
        actor: admin
      )

  describe "the rename ledger" do
    test "a rename records the old name, most recent first" do
      admin = admin()
      [a, b, c] = [unique("a"), unique("b"), unique("c")]
      field = field!(admin, %{name: a})
      assert field.former_names == []

      field = rename!(field, b, admin)
      field = rename!(field, c, admin)
      assert reload_def(field).former_names == [b, a]
    end

    test "renaming back to a former name takes it off the list" do
      admin = admin()
      [a, b] = [unique("a"), unique("b")]
      field = admin |> field!(%{name: a}) |> rename!(b, admin) |> rename!(a, admin)
      assert reload_def(field).former_names == [b]
    end

    test "an update that keeps the name records nothing" do
      admin = admin()
      field = field!(admin, %{name: unique("a")})
      field = CMS.update_field_definition!(field, %{label: "Other"}, actor: admin)
      assert reload_def(field).former_names == []
    end

    test "is not accepted from input" do
      admin = admin()
      field = field!(admin, %{name: unique("a")})

      assert {:error, _error} =
               CMS.update_field_definition(field, %{former_names: ["forged"]}, actor: admin)
    end
  end

  describe "restoring a version from before a rename" do
    test "moves the value to the field's current name" do
      admin = admin()
      [old, new] = [unique("subtitle"), unique("tagline")]
      subtitle = field!(admin, %{name: old})
      post = post!(admin, %{old => "Saved before"})
      version = first_version(post)

      rename!(subtitle, new, admin)

      post =
        post
        |> then(&CMS.get_post!(&1.id, authorize?: false, tenant: &1.org_id))
        |> CMS.update_post!(%{custom_fields: %{new => "After"}}, actor: admin)

      assert post.custom_fields[new] == "After"

      restored = restore!(post, version, admin)
      assert restored.custom_fields[new] == "Saved before"
      refute Map.has_key?(restored.custom_fields, old)
    end

    test "follows a chain of renames" do
      admin = admin()
      [a, b, c] = [unique("a"), unique("b"), unique("c")]
      field = field!(admin, %{name: a})
      post = post!(admin, %{a => "First"})
      version = first_version(post)

      field |> rename!(b, admin) |> rename!(c, admin)

      assert restore!(post, version, admin).custom_fields[c] == "First"
    end

    test "a group's renamed sub-field keeps its value in every row" do
      admin = admin()
      group = field!(admin, %{name: unique("dose"), field_type: :group, multiple: true})
      amount = field!(admin, %{content_type: nil, group_of_id: group.id, name: "amount"})
      field!(admin, %{content_type: nil, group_of_id: group.id, name: "unit"})

      post =
        post!(admin, %{
          group.name => [%{"amount" => "1", "unit" => "g"}, %{"amount" => "2"}]
        })

      version = first_version(post)
      rename!(amount, "qty", admin)

      assert restore!(post, version, admin).custom_fields[group.name] == [
               %{"qty" => "1", "unit" => "g"},
               %{"qty" => "2"}
             ]
    end

    test "a name reused by a new field means the new field" do
      admin = admin()
      [old, new] = [unique("subtitle"), unique("tagline")]
      subtitle = field!(admin, %{name: old})
      post = post!(admin, %{old => "Saved before"})
      version = first_version(post)

      rename!(subtitle, new, admin)
      field!(admin, %{name: old})

      restored = restore!(post, version, admin)
      assert restored.custom_fields[old] == "Saved before"
      refute Map.has_key?(restored.custom_fields, new)
    end

    test "a former name two fields share is dropped, as before" do
      admin = admin()
      [old, x, y] = [unique("subtitle"), unique("x"), unique("y")]
      first = field!(admin, %{name: old})
      post = post!(admin, %{old => "Saved before"})
      version = first_version(post)

      rename!(first, x, admin)
      admin |> field!(%{name: old}) |> rename!(y, admin)

      restored = restore!(post, version, admin)
      refute Map.has_key?(restored.custom_fields, old)
      refute Map.has_key?(restored.custom_fields, x)
      refute Map.has_key?(restored.custom_fields, y)
    end
  end

  describe "FormerNames.translate/2" do
    defp def_(name, former, extra \\ %{}),
      do:
        struct(
          FieldDefinition,
          Map.merge(
            %{id: Ecto.UUID.generate(), name: name, former_names: former, field_type: :string},
            extra
          )
        )

    test "keeps a value already under the current name" do
      defs = [def_("new", ["old"])]
      assert FormerNames.translate(%{"new" => 1, "old" => 2}, defs) == %{"new" => 1, "old" => 2}
    end

    test "moves the most recent former name when a map holds several" do
      defs = [def_("c", ["b", "a"])]
      assert FormerNames.translate(%{"a" => 1, "b" => 2}, defs) == %{"c" => 2, "a" => 1}
    end

    test "translates a flexible item's renamed type and its renamed sub-fields" do
      headline = def_("title", ["headline"])
      hero = def_("banner", ["hero"], %{field_type: :group, group_fields: [headline]})
      sections = def_("sections", [], %{field_type: :flexible, item_types: [hero]})

      stored = %{
        "sections" => [
          %{"_id" => "1", "_type" => "hero", "headline" => "Hi"},
          %{"_id" => "2", "_type" => "gone", "headline" => "Kept as is"}
        ]
      }

      assert FormerNames.translate(stored, [sections]) == %{
               "sections" => [
                 %{"_id" => "1", "_type" => "banner", "title" => "Hi"},
                 %{"_id" => "2", "_type" => "gone", "headline" => "Kept as is"}
               ]
             }
    end

    test "leaves anything that is not a map alone" do
      assert FormerNames.translate(nil, [def_("new", ["old"])]) == nil
    end
  end
end
