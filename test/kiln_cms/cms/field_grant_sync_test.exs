defmodule KilnCMS.CMS.FieldGrantSyncTest do
  @moduledoc """
  Role field grants sync (#2439, `KilnCMS.CMS.FieldGrantSync`): a document of
  its own, roles matched by name, the two grant maps replaced whole, a
  removed type key (a widening) blocked without a flag, unknown names stored
  with a warning, a dry run that ends nobody's session, platform admin only.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FieldGrantSync
  alias KilnCMS.CMS.FieldSync

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "grants-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  setup do
    admin = user(:admin)

    for {name, private} <- [{"summary", false}, {"secret", true}] do
      CMS.create_field_definition!(
        %{content_type: :post, name: name, label: name, field_type: :string, private: private},
        actor: admin
      )
    end

    role =
      Accounts.create_role!(
        %{
          name: "Blog editor",
          field_grants: %{"post" => ["title", "custom_fields.summary"]},
          field_read_grants: %{"post" => ["custom_fields.secret"]}
        },
        actor: admin
      )

    Accounts.create_role!(%{name: "Other"}, actor: admin)

    {:ok, admin: admin, role: role}
  end

  defp export!(admin) do
    {:ok, doc} = FieldGrantSync.export(actor: admin)
    doc
  end

  defp entry(doc, name), do: Enum.find(doc["roles"], &(&1["name"] == name))

  defp put_role(doc, name, fun),
    do:
      update_in(doc["roles"], fn roles ->
        Enum.map(roles, &if(&1["name"] == name, do: fun.(&1), else: &1))
      end)

  defp reload(role), do: Accounts.get_role!(role.id, authorize?: false)

  test "exports every role's two grant maps, by name", %{admin: admin} do
    doc = export!(admin)
    assert doc["format"] == "kiln-role-field-grants"
    assert doc["version"] == 1
    assert Enum.map(doc["roles"], & &1["name"]) == ["Blog editor", "Other"]

    assert entry(doc, "Blog editor") == %{
             "name" => "Blog editor",
             "field_grants" => %{"post" => ["title", "custom_fields.summary"]},
             "field_read_grants" => %{"post" => ["custom_fields.secret"]}
           }

    assert entry(doc, "Other") == %{
             "name" => "Other",
             "field_grants" => %{},
             "field_read_grants" => %{}
           }
  end

  test "re-importing the export changes nothing", %{admin: admin} do
    assert {:ok, report} = FieldGrantSync.import_doc(export!(admin), actor: admin, apply?: true)
    assert report.counts == %{unchanged: 2}
    assert report.warnings == []
  end

  test "a changed grant is planned, rolled back in a dry run, written by an apply", %{
    admin: admin,
    role: role
  } do
    doc =
      put_role(export!(admin), "Blog editor", fn r ->
        put_in(r, ["field_grants", "page"], ["title"])
      end)

    assert {:ok, dry} = FieldGrantSync.import_doc(doc, actor: admin)
    assert dry.dry_run?

    assert [%{path: "role/Blog editor", changes: ["field_grants.page"]}] =
             Enum.filter(dry.ops, &(&1.op == :update))

    assert FieldGrantSync.describe(dry) =~ "~ role/Blog editor: field_grants.page"
    refute Map.has_key?(reload(role).field_grants, "page")

    assert {:ok, applied} = FieldGrantSync.import_doc(doc, actor: admin, apply?: true)
    assert applied.applied?
    assert reload(role).field_grants["page"] == ["title"]
  end

  test "an apply leaves one security event, a dry run none (#3800)", %{admin: admin, role: role} do
    events = fn ->
      KilnCMS.Security.list_events!(%{type: :role_field_grants_changed},
        actor: admin,
        tenant: Accounts.default_org_id()
      )
      |> Enum.filter(&(&1.target_id == role.id and &1.metadata["change"] == "updated"))
    end

    doc =
      put_role(export!(admin), "Blog editor", fn r ->
        put_in(r, ["field_grants", "page"], ["title"])
      end)

    assert {:ok, %{applied?: false}} = FieldGrantSync.import_doc(doc, actor: admin)
    assert events.() == []

    assert {:ok, %{applied?: true}} =
             FieldGrantSync.import_doc(doc, actor: admin, apply?: true)

    assert [event] = events.()
    assert event.actor_id == admin.id

    assert event.metadata == %{
             "change" => "updated",
             "added" => 1,
             "removed" => 0,
             "write_types" => 1,
             "read_types" => 0,
             "widened" => false
           }
  end

  test "removing a type key lifts a restriction, so it is blocked without allow_widening?", %{
    admin: admin,
    role: role
  } do
    doc =
      put_role(export!(admin), "Blog editor", fn r ->
        Map.update!(r, "field_read_grants", &Map.delete(&1, "post"))
      end)

    assert {:error, report} = FieldGrantSync.import_doc(doc, actor: admin, apply?: true)
    assert [%{path: "role/Blog editor", reason: reason}] = report.blocked
    assert reason =~ "field_read_grants.post"
    assert FieldGrantSync.describe(report) =~ "BLOCKED role/Blog editor"
    assert reload(role).field_read_grants == %{"post" => ["custom_fields.secret"]}

    assert {:ok, _} =
             FieldGrantSync.import_doc(doc, actor: admin, apply?: true, allow_widening?: true)

    assert reload(role).field_read_grants == %{}
  end

  test "a role entry missing a map is refused, not read as no restriction", %{admin: admin} do
    doc = put_role(export!(admin), "Blog editor", &Map.delete(&1, "field_read_grants"))

    assert {:error, %{errors: [%{messages: [message]}]}} =
             FieldGrantSync.import_doc(doc, actor: admin)

    assert message =~ ~s("field_read_grants" is missing)
  end

  test "refuses a role the target lacks, a duplicate, an unknown key and a bad shape", %{
    admin: admin,
    role: role
  } do
    doc = export!(admin)
    ghost = %{"name" => "Ghost", "field_grants" => %{}, "field_read_grants" => %{}}

    assert {:error, report} =
             FieldGrantSync.import_doc(%{doc | "roles" => doc["roles"] ++ [ghost]},
               actor: admin,
               apply?: true
             )

    assert [%{path: "role/Ghost", messages: [message]}] = report.errors
    assert message =~ "add it under Team first"

    dup = %{doc | "roles" => doc["roles"] ++ [entry(doc, "Other")]}
    assert {:error, %{errors: [%{messages: [m]}]}} = FieldGrantSync.import_doc(dup, actor: admin)
    assert m =~ "listed 2 times"

    odd = put_role(doc, "Other", &Map.put(&1, "editable_types", []))
    assert {:error, %{errors: [%{messages: [m]}]}} = FieldGrantSync.import_doc(odd, actor: admin)
    assert m =~ "unknown key(s) editable_types"

    bad = put_role(doc, "Other", &put_in(&1, ["field_grants", "post"], "title"))
    assert {:error, %{errors: [%{messages: [m]}]}} = FieldGrantSync.import_doc(bad, actor: admin)
    assert m =~ "must be a list of strings"

    assert {:error, %{errors: [%{messages: [m]}]}} =
             FieldGrantSync.import_doc(%{doc | "format" => "kiln-field-definitions"},
               actor: admin
             )

    assert m =~ "not a kiln-role-field-grants document"
    assert reload(role).field_grants == %{"post" => ["title", "custom_fields.summary"]}
  end

  test "a role the file leaves out is kept and listed", %{admin: admin} do
    doc = export!(admin)
    doc = %{doc | "roles" => [entry(doc, "Blog editor")]}

    assert {:ok, report} = FieldGrantSync.import_doc(doc, actor: admin, apply?: true)
    assert report.untouched == ["role/Other"]
    assert FieldGrantSync.describe(report) =~ "? role/Other (not in the file)"
  end

  test "a grant naming a field or type the site lacks is stored, with a warning", %{
    admin: admin,
    role: role
  } do
    doc =
      put_role(export!(admin), "Blog editor", fn r ->
        r
        |> put_in(["field_grants", "post"], ["custom_fields.summary", "custom_fields.nope.sub"])
        |> put_in(["field_grants", "zzz"], ["title"])
      end)

    assert {:ok, report} = FieldGrantSync.import_doc(doc, actor: admin, apply?: true)
    text = FieldGrantSync.describe(report)
    assert text =~ ~s(WARNING role/Blog editor: field_grants.post: no custom field "nope")
    assert text =~ ~s(WARNING role/Blog editor: field_grants.zzz: this site has no type "zzz")
    assert reload(role).field_grants["zzz"] == ["title"]
  end

  test "a read grant on a field that is not private is refused by the role, nothing written",
       %{admin: admin, role: role} do
    doc =
      export!(admin)
      |> put_role("Blog editor", &put_in(&1, ["field_grants", "page"], ["title"]))
      |> put_role("Other", &put_in(&1, ["field_read_grants", "post"], ["custom_fields.summary"]))

    assert {:error, report} = FieldGrantSync.import_doc(doc, actor: admin, apply?: true)
    assert [%{path: "role/Other", messages: [message]}] = report.errors
    assert message =~ "is not a private custom field"
    refute Map.has_key?(reload(role).field_grants, "page")
  end

  test "a dry run ends no member's session; an apply ends them after commit", %{
    admin: admin,
    role: role
  } do
    member = user(:editor)

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      user_id: member.id,
      organization_id: Accounts.default_org_id(),
      role_id: role.id
    })

    topic = SessionEviction.topic(member.id)
    KilnCMSWeb.Endpoint.subscribe(topic)

    doc =
      put_role(export!(admin), "Blog editor", &put_in(&1, ["field_grants", "post"], ["title"]))

    assert {:ok, _} = FieldGrantSync.import_doc(doc, actor: admin)
    refute_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 100

    assert {:ok, _} = FieldGrantSync.import_doc(doc, actor: admin, apply?: true)
    assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}
  end

  test "only a platform admin may export or import", %{admin: admin} do
    editor = user(:editor)
    assert {:error, :forbidden} = FieldGrantSync.export(actor: editor)
    assert {:error, :forbidden} = FieldGrantSync.import_doc(export!(admin), actor: editor)
  end

  describe "command line glue" do
    @tag :tmp_dir
    test "export --grants writes the document, import tells it apart by format", %{
      admin: admin,
      tmp_dir: dir
    } do
      path = Path.join(dir, "grants.json")
      quiet = fn _ -> :ok end

      assert {:ok, doc} = FieldSync.export_file(path, [actor: admin.email, grants: true], quiet)
      assert doc["format"] == "kiln-role-field-grants"

      assert {:ok, report} = FieldSync.import_file(path, [actor: admin.email], quiet)
      assert report.counts == %{unchanged: 2}

      assert {:error, message} =
               FieldSync.import_file(path, [actor: admin.email, prune: true], quiet)

      assert message =~ "--prune does not apply to a role field grants document"

      fields = Path.join(dir, "fields.json")
      assert {:ok, _} = FieldSync.export_file(fields, [actor: admin.email], quiet)

      assert {:error, message} =
               FieldSync.import_file(fields, [actor: admin.email, allow_widening: true], quiet)

      assert message =~ "--allow-widening does not apply to a field definitions document"

      editor = user(:editor)

      assert {:error, message} =
               FieldSync.export_file(path, [actor: editor.email, grants: true], quiet)

      assert message =~ "platform admin only"
    end
  end
end
