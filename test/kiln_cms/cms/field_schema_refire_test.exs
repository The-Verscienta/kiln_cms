defmodule KilnCMS.CMS.FieldSchemaRefireTest do
  @moduledoc """
  Deleting or retyping a custom field re-fires its type (#3416), flagged or
  not: an already-fired artifact otherwise kept serving the deleted key, or
  the value under its old type, until each document happened to fire again.
  `SyncFieldValues` purges the stored key in SQL, but it never touches the
  artifacts.

  A retype leaves the stored value as it was (nothing coerces "five" into an
  integer), so the retype case here is one whose new type the fire itself
  changes: a plain field turned `:computed`.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, type, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{type_definition_id: type.id, label: "Field", field_type: :string}, attrs),
      actor: admin
    )
  end

  defp entry!(admin, type, custom_fields) do
    %{
      title: "Doc #{uniq()}",
      slug: "refire-#{uniq()}",
      type_definition_id: type.id,
      custom_fields: custom_fields
    }
    |> CMS.create_entry!(actor: admin)
    |> CMS.publish_entry!(actor: admin)
  end

  defp served(type, entry) do
    build_conn()
    |> get("/api/content/#{type.name}/#{entry.slug}")
    |> json_response(200)
    |> Map.fetch!("custom_fields")
  end

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "refire-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    type =
      CMS.create_type_definition!(%{name: "refire#{uniq()}", label: "Refire"}, actor: admin)

    %{admin: admin, type: type}
  end

  test "deleting and retyping an unflagged field drops the old values from the artifact",
       %{admin: admin, type: type} do
    gone = field!(admin, type, %{name: "gone", label: "Gone"})
    count = field!(admin, type, %{name: "count", label: "Count"})
    field!(admin, type, %{name: "kept", label: "Kept"})

    entry = entry!(admin, type, %{"gone" => "stale-gone", "count" => "five", "kept" => "here"})
    KilnCMS.DataCase.drain_oban()

    assert %{"gone" => "stale-gone", "count" => "five", "kept" => "here"} = served(type, entry)

    CMS.destroy_field_definition!(gone, actor: admin)

    CMS.update_field_definition!(count, %{field_type: :computed, compute: "[{{ kept }}]"},
      actor: admin
    )

    KilnCMS.DataCase.drain_oban()

    fields = served(type, entry)
    refute Map.has_key?(fields, "gone")
    assert fields["count"] == "[here]"
    assert fields["kept"] == "here"
  end

  test "deleting an unflagged group sub-field drops its value from the artifact",
       %{admin: admin, type: type} do
    group = field!(admin, type, %{name: "spec", label: "Spec", field_type: :group})

    sub =
      CMS.create_field_definition!(
        %{group_of_id: group.id, name: "colour", label: "Colour", field_type: :string},
        actor: admin
      )

    CMS.create_field_definition!(
      %{group_of_id: group.id, name: "size", label: "Size", field_type: :string},
      actor: admin
    )

    entry = entry!(admin, type, %{"spec" => %{"colour" => "stale-red", "size" => "L"}})
    KilnCMS.DataCase.drain_oban()
    assert served(type, entry)["spec"]["colour"] == "stale-red"

    CMS.destroy_field_definition!(sub, actor: admin)
    KilnCMS.DataCase.drain_oban()

    spec = served(type, entry)["spec"]
    refute inspect(spec) =~ "stale-red"
    assert spec["size"] == "L"
  end
end
