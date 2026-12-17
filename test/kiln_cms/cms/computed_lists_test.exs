defmodule KilnCMS.CMS.ComputedListsTest do
  @moduledoc """
  Formulas, title templates and slug patterns that read list fields (#2682),
  through a real write: each item counts, and text joins the items.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "clists-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp uniq, do: System.unique_integer([:positive])

  defp field!(actor, type, name, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{type_definition_id: type.id, name: name, label: name}, attrs),
      actor: actor
    )
  end

  setup do
    actor = admin()
    type = CMS.create_type_definition!(%{name: "blend#{uniq()}", label: "Blend"}, actor: actor)

    field!(actor, type, "herbs", %{field_type: :string, multiple: true})
    field!(actor, type, "scores", %{field_type: :integer, multiple: true})
    field!(actor, type, "harvests", %{field_type: :date, multiple: true})
    field!(actor, type, "total", %{field_type: :computed, compute: "{{ sum(field.scores) }}"})
    field!(actor, type, "rated", %{field_type: :computed, compute: "{{ count(field.scores) }}"})
    field!(actor, type, "latest", %{field_type: :computed, compute: "{{ max(field.harvests) }}"})

    type =
      CMS.update_type_definition!(
        type,
        %{title_template: "{{ field.herbs }} blend", slug_pattern: "[field:herbs]"},
        actor: actor
      )

    %{actor: actor, type: type}
  end

  test "a save derives the title, slug and computed values from the lists", ctx do
    entry =
      ContentTypes.create!(
        ctx.type.name,
        %{
          custom_fields: %{
            "herbs" => ["Mint", "Sage"],
            "scores" => [3, 4, 3],
            "harvests" => ["2026-05-01", "2026-09-14", "2026-07-02"]
          }
        },
        actor: ctx.actor
      )

    assert entry.title == "Mint, Sage blend"
    assert entry.slug == "mint-sage"
    assert entry.custom_fields["total"] == 10
    assert entry.custom_fields["rated"] == 3
    assert entry.custom_fields["latest"] == "2026-09-14"
  end
end
