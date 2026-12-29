defmodule KilnCMS.CMS.NativeInValuesTest do
  @moduledoc """
  The `in` values a `custom_filter` holds are capped in all (#2678), and the
  ones under `_native` count towards that cap as a custom field's do: a
  built-in column's `in` list is bound into the same statement.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS

  @max 1000

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "niv-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slugs(count), do: Enum.map(1..count, &"niv-#{&1}")

  defp message(filter, actor) do
    assert {:error, %Ash.Error.Invalid{} = error} =
             CMS.list_pages(%{custom_filter: filter}, actor: actor)

    Exception.message(error)
  end

  defp too_many(got),
    do: "in takes at most #{@max} values in all, across every condition and group (got #{got})"

  setup do
    %{admin: admin()}
  end

  test "an in list under _native is counted", %{admin: admin} do
    filter = fn count -> %{"_native" => %{"slug" => %{"in" => slugs(count)}}} end

    assert message(filter.(@max + 1), admin) =~ too_many(@max + 1)
    assert {:ok, []} = CMS.list_pages(%{custom_filter: filter.(@max)}, actor: admin)
  end

  test "it is counted with a custom field's in list", %{admin: admin} do
    CMS.create_field_definition!(
      %{content_type: :page, label: "Colour", name: "colour", field_type: :string},
      actor: admin
    )

    filter = fn native ->
      %{
        "colour" => %{"in" => Enum.map(1..600, &"c#{&1}")},
        "_native" => %{"slug" => %{"in" => slugs(native)}}
      }
    end

    assert message(filter.(401), admin) =~ too_many(1001)
    assert {:ok, []} = CMS.list_pages(%{custom_filter: filter.(400)}, actor: admin)
  end

  test "it is counted inside groups, and / or / not and a relationship", %{admin: admin} do
    filter = %{
      "_or" => [
        %{"_native" => %{"or" => [%{"slug" => %{"in" => slugs(300)}}]}},
        %{"_not" => %{"_native" => %{"not" => %{"title" => %{"in" => slugs(300)}}}}},
        %{"_native" => %{"category" => %{"slug" => %{"in" => slugs(401)}}}}
      ]
    }

    assert message(filter, admin) =~ too_many(1001)
  end

  test "a _native with no in list adds nothing", %{admin: admin} do
    CMS.create_field_definition!(
      %{content_type: :page, label: "Colour", name: "colour", field_type: :string},
      actor: admin
    )

    filter = %{
      "colour" => %{"in" => Enum.map(1..@max, &"c#{&1}")},
      "_native" => %{"title" => %{"eq" => "in"}, "slug" => %{"is_nil" => false}}
    }

    assert {:ok, []} = CMS.list_pages(%{custom_filter: filter}, actor: admin)
  end

  test "a position is a whole number however long, and nothing else" do
    alias KilnCMS.CMS.Preparations.CustomFieldQuery

    for key <- ["0", "12", "007", "-1", "+3", :"4", 5, String.duplicate("9", 100_000)],
        do: assert(CustomFieldQuery.position?(key))

    for key <- ["", "-", "+", "1a", "a1", "1 ", "1.0", "--1", "title", :eq],
        do: refute(CustomFieldQuery.position?(key))
  end
end
