defmodule KilnCMS.CMS.AttributesUnchangedSinceReadTest do
  @moduledoc """
  An edit of a content type's pattern, or of a field's formula, copied default
  or selection, from a struct whose stored value has moved since it was read is
  refused as `StaleRecord` (#4027, `Changes.AttributesUnchangedSinceRead`).
  An edit of anything else goes through and leaves the moved value alone.

  The value moves here by a field rename
  (`Changes.RenameFieldReferences`), which bumps no timestamp.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS

  setup do
    n = System.unique_integer([:positive])

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "ausr-#{n}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    type =
      CMS.create_type_definition!(
        %{name: "ausr_#{n}", label: "Type", slug_pattern: "[field:town]"},
        actor: admin
      )

    town = field!(admin, type, %{name: "town"})
    %{admin: admin, type: type, town: town}
  end

  defp field!(admin, type, attrs),
    do:
      CMS.create_field_definition!(
        Map.merge(%{type_definition_id: type.id, label: "Field", field_type: :string}, attrs),
        actor: admin
      )

  defp rename!(ctx, to),
    do: CMS.update_field_definition!(ctx.town, %{name: to}, actor: ctx.admin)

  defp assert_stale(result) do
    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} = result
  end

  defp stored_type(ctx), do: CMS.get_type_definition!(ctx.type.id, actor: ctx.admin)
  defp stored(definition), do: CMS.get_field_definition!(definition.id, authorize?: false)

  describe "a content type" do
    test "each pattern edited from a stale struct is refused", ctx do
      stored = %{
        slug_pattern: "[field:town]",
        alias_pattern: "/in/[field:town]",
        seo_title_pattern: "[title] [field:town]",
        seo_description_pattern: "[field:town]",
        title_template: "{{ field.town }}"
      }

      stale = CMS.update_type_definition!(ctx.type, stored, actor: ctx.admin)
      rename!(ctx, "city")

      # Values that name no field, so no validation refuses them first.
      edits = %{
        slug_pattern: "[title]",
        alias_pattern: "/in/[slug]",
        seo_title_pattern: "[title]",
        seo_description_pattern: "[title]",
        title_template: nil
      }

      for {attribute, value} <- edits do
        assert_stale(CMS.update_type_definition(stale, %{attribute => value}, actor: ctx.admin))

        assert Map.get(stored_type(ctx), attribute) =~ "city"
      end
    end

    test "the label alone still saves from a stale struct", ctx do
      rename!(ctx, "city")

      saved = CMS.update_type_definition!(ctx.type, %{label: "Relabeled"}, actor: ctx.admin)

      assert saved.label == "Relabeled"
      assert stored_type(ctx).slug_pattern == "[field:city]"
    end

    test "a pattern read as empty is refused once one is stored", ctx do
      CMS.update_type_definition!(ctx.type, %{alias_pattern: "/a/[slug]"}, actor: ctx.admin)

      assert_stale(
        CMS.update_type_definition(ctx.type, %{alias_pattern: "/b/[slug]"}, actor: ctx.admin)
      )

      assert stored_type(ctx).alias_pattern == "/a/[slug]"
    end
  end

  describe "a field" do
    test "a formula edited from a stale struct is refused, its label is not", ctx do
      shout =
        field!(ctx.admin, ctx.type, %{
          name: "shout",
          field_type: :computed,
          compute: "{{ upcase(town) }}"
        })

      rename!(ctx, "city")

      assert_stale(
        CMS.update_field_definition(shout, %{compute: "{{ downcase(town) }}"}, actor: ctx.admin)
      )

      assert CMS.update_field_definition!(shout, %{label: "Loud"}, actor: ctx.admin).label ==
               "Loud"

      assert stored(shout).compute == "{{ upcase(city) }}"
    end

    test "a copied default edited from a stale struct is refused", ctx do
      field!(ctx.admin, ctx.type, %{name: "county"})

      copy =
        field!(ctx.admin, ctx.type, %{
          name: "copy",
          default_source: :copy_of,
          default_field: "town"
        })

      rename!(ctx, "city")

      assert_stale(
        CMS.update_field_definition(copy, %{default_field: "county"}, actor: ctx.admin)
      )

      assert stored(copy).default_field == "city"
    end

    # While no field has the old name, validation refuses the selection. Once
    # another field has taken it, only the comparison does.
    test "a selection edited from a stale struct is refused, the old name reused", ctx do
      condition = fn name, value ->
        %{"by_type" => %{ctx.type.name => %{"fields" => %{name => value}}}}
      end

      linked =
        CMS.create_field_definition!(
          %{
            content_type: :post,
            name: "linked_#{System.unique_integer([:positive])}",
            label: "Linked",
            field_type: :reference,
            target_type: ctx.type.name,
            selection: condition.("town", "Leeds")
          },
          actor: ctx.admin
        )

      rename!(ctx, "city")
      field!(ctx.admin, ctx.type, %{name: "town"})

      assert_stale(
        CMS.update_field_definition(linked, %{selection: condition.("town", "York")},
          actor: ctx.admin
        )
      )

      assert stored(linked).selection == condition.("city", "Leeds")
    end
  end
end
