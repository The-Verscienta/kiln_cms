defmodule KilnCMS.CMS.FieldSyncPruneTypesTest do
  @moduledoc """
  `prune_types?:` / `--prune-types` (#2440): an import archives the
  admin-defined types its file does not list, only when asked, never a
  compiled type, and a type with entries only with `allow_data_loss?:`.
  `prune?:` alone still never reaches a type.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.FieldSync

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "prune-types-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    keep = CMS.create_type_definition!(%{name: "keepme", label: "Keep"}, actor: admin)
    drop = CMS.create_type_definition!(%{name: "dropme", label: "Drop"}, actor: admin)

    CMS.create_field_definition!(
      %{type_definition_id: drop.id, name: "serves", label: "Serves", field_type: :integer},
      actor: admin
    )

    CMS.create_field_definition!(
      %{content_type: :post, name: "rating", label: "Rating", field_type: :integer},
      actor: admin
    )

    {:ok, doc} = FieldSync.export(actor: admin)

    # The file a target that never had "dropme" would export.
    doc =
      update_in(doc["owners"], fn owners -> Enum.reject(owners, &(&1["type"] == "dropme")) end)

    {:ok, admin: admin, doc: doc, drop: drop}
  end

  defp names(admin),
    do: admin |> then(&CMS.list_type_definitions!(actor: &1)) |> Enum.map(& &1.name)

  defp archived?(admin, type),
    do: Enum.any?(CMS.list_archived_type_definitions!(actor: admin), &(&1.id == type.id))

  test "without the flag an unlisted type is left alone, even with prune?", %{
    admin: admin,
    doc: doc
  } do
    assert {:ok, report} = FieldSync.import_doc(doc, actor: admin, apply?: true, prune?: true)
    refute Enum.any?(report.ops, &(&1.kind == :type and &1.op == :delete))
    assert "dropme" in names(admin)
  end

  test "a dry run plans the archive and writes nothing", %{admin: admin, doc: doc} do
    assert {:ok, report} = FieldSync.import_doc(doc, actor: admin, prune_types?: true)
    assert report.dry_run?
    assert [%{path: "type:dropme"}] = Enum.filter(report.ops, &(&1.op == :delete))
    assert report.counts[:delete] == 1
    assert FieldSync.describe(report) =~ "- type:dropme (archive)"
    assert "dropme" in names(admin)
  end

  test "an empty type is archived, keeps its fields, and a restore brings it back", %{
    admin: admin,
    doc: doc,
    drop: drop
  } do
    assert {:ok, report} =
             FieldSync.import_doc(doc, actor: admin, apply?: true, prune_types?: true)

    assert report.applied?
    assert names(admin) == ["keepme"]
    assert archived?(admin, drop)

    # Soft delete: the type's field definitions are still there.
    assert [%{name: "serves"}] = CMS.field_definitions_for_definition!(drop.id, actor: admin)

    # Idempotent: the archived type is no longer a candidate.
    assert {:ok, again} =
             FieldSync.import_doc(doc, actor: admin, apply?: true, prune_types?: true)

    refute Enum.any?(again.ops, &(&1.op == :delete))

    archived = Enum.find(CMS.list_archived_type_definitions!(actor: admin), &(&1.id == drop.id))
    CMS.restore_type_definition!(archived, actor: admin)
    assert "dropme" in names(admin)
  end

  test "a type with entries is blocked without allow_data_loss?, archived with it", %{
    admin: admin,
    doc: doc,
    drop: drop
  } do
    entry =
      CMS.create_entry!(
        %{
          title: "Soup",
          slug: "soup-#{System.unique_integer([:positive])}",
          type_definition_id: drop.id
        },
        actor: admin
      )

    assert {:error, report} =
             FieldSync.import_doc(doc, actor: admin, apply?: true, prune_types?: true)

    assert [%{path: "type:dropme", reason: reason}] = report.blocked
    assert reason =~ "takes its entries off the site"
    refute report.applied?
    assert "dropme" in names(admin)

    assert {:ok, report} =
             FieldSync.import_doc(doc,
               actor: admin,
               apply?: true,
               prune_types?: true,
               allow_data_loss?: true
             )

    assert report.applied?
    assert archived?(admin, drop)

    # The entry is not deleted.
    assert {:ok, _} = Ash.get(KilnCMS.CMS.Entry, entry.id, authorize?: false)
  end

  test "a compiled type and the types the file lists are never candidates", %{
    admin: admin,
    doc: doc
  } do
    doc = update_in(doc["owners"], fn owners -> Enum.reject(owners, &(&1["type"] == "post")) end)

    assert {:ok, report} = FieldSync.import_doc(doc, actor: admin, prune_types?: true)
    assert ["type:dropme"] = for(op <- report.ops, op.op == :delete, do: op.path)
  end

  test "a file listing a type that is in the trash is refused until it is restored", %{
    admin: admin,
    doc: doc
  } do
    {:ok, full} = FieldSync.import_doc(doc, actor: admin, apply?: true, prune_types?: true)
    assert full.applied?

    # The source still has "dropme": its export lists it again.
    with_drop =
      update_in(doc["owners"], fn owners ->
        owners ++
          [
            %{
              "kind" => "dynamic",
              "type" => "dropme",
              "definition" => %{"name" => "dropme", "label" => "Drop"},
              "fields" => []
            }
          ]
      end)

    assert {:error, report} = FieldSync.import_doc(with_drop, actor: admin, apply?: true)
    assert [%{path: "type:dropme", messages: [message]}] = report.errors
    assert message =~ "in the trash"
  end

  test "the digest tells prune_types? apart", %{admin: admin, doc: doc} do
    {:ok, plain} = FieldSync.import_doc(doc, actor: admin)
    {:ok, pruning} = FieldSync.import_doc(doc, actor: admin, prune_types?: true)
    refute FieldSync.digest(plain) == FieldSync.digest(pruning)
  end

  @tag :tmp_dir
  test "import_file takes prune_types", %{admin: admin, doc: doc, tmp_dir: dir} do
    path = Path.join(dir, "fields.json")
    File.write!(path, Jason.encode!(doc))
    quiet = fn _ -> :ok end

    assert {:ok, report} =
             FieldSync.import_file(path, [actor: admin.email, prune_types: true], quiet)

    assert Enum.any?(report.ops, &(&1.path == "type:dropme" and &1.op == :delete))
  end
end
