defmodule KilnCMS.CMS.PromotionTest do
  @moduledoc """
  Phase 6 (decision D17): promoting a dynamic type's data into a compiled
  type's tables. `:page` stands in as the compiled target — same table shape
  the generator produces — so the move is exercised without compiling a new
  module in tests.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Promotion

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "promo-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp define_type!(actor) do
    CMS.create_type_definition!(
      %{name: "pr#{System.unique_integer([:positive])}", label: "Promotable"},
      actor: actor
    )
  end

  defp slug, do: "pr-#{System.unique_integer([:positive])}"

  test "promote!/2 moves entries, versions, tags and fields, then archives the type" do
    actor = admin()
    definition = define_type!(actor)
    bystander = define_type!(actor)

    CMS.create_field_definition!(
      %{
        type_definition_id: definition.id,
        name: "servings",
        label: "Servings",
        field_type: :integer,
        section: "Kitchen"
      },
      actor: actor
    )

    # Its section layout (#2280) is keyed by the same owner as the field.
    CMS.create_field_section!(
      %{type_definition_id: definition.id, name: "Kitchen", display: :tab},
      actor: actor
    )

    tag = CMS.create_tag!(%{name: "Kept", slug: slug()}, actor: actor)

    # A published entry with edit history, custom fields, a tag, and a fired
    # artifact — the full battery.
    entry =
      ContentTypes.create!(
        definition.name,
        %{title: "First", slug: slug(), custom_fields: %{"servings" => "4"}},
        actor: actor
      )

    {:ok, entry} = CMS.update_entry(entry, %{title: "Pancakes", tag_ids: [tag.id]}, actor: actor)
    {:ok, entry} = ContentTypes.transition(definition.name, "publish", entry, actor: actor)
    KilnCMS.DataCase.drain_oban()

    assert {:ok, _artifact} =
             KilnCMS.Firing.get_artifact(:entry, entry.id, :json, authorize?: false)

    draft = ContentTypes.create!(definition.name, %{title: "Draft", slug: slug()}, actor: actor)

    # Another dynamic type's entry must stay put.
    unrelated =
      ContentTypes.create!(bystander.name, %{title: "Stays", slug: slug()}, actor: actor)

    assert {:ok, %{entries: 2, versions: versions_moved}} =
             Promotion.promote!(definition.name, into: :page)

    assert versions_moved >= 2

    # Rows moved with ids, state, and custom fields intact.
    page = CMS.get_page!(entry.id, actor: actor, load: [:tags])
    assert page.title == "Pancakes"
    assert page.state == :published
    assert page.custom_fields == %{"servings" => 4}
    # Taggings are polymorphic by UUID, so the tag survived untouched.
    assert Enum.map(page.tags, & &1.id) == [tag.id]

    assert CMS.get_page!(draft.id, actor: actor).state == :draft

    # The entry tier no longer holds them; the bystander type is untouched.
    assert CMS.list_entries!(
             authorize?: false,
             query: [filter: [type_definition_id: definition.id]]
           ) == []

    assert [%{id: unrelated_id}] = ContentTypes.list!(bystander.name, actor: actor)
    assert unrelated_id == unrelated.id

    # Version history came along and left the entry versions table.
    page_versions =
      CMS.list_page_versions!(actor: actor, query: [filter: [version_source_id: entry.id]])

    assert length(page_versions) >= 2

    assert CMS.list_entry_versions!(
             actor: actor,
             query: [filter: [version_source_id: entry.id]]
           ) == []

    # Stale :entry artifacts were purged (they re-fire under :page on demand).
    assert {:error, _} = KilnCMS.Firing.get_artifact(:entry, entry.id, :json, authorize?: false)

    # Custom-field definitions now belong to the compiled type.
    assert Enum.any?(
             CMS.field_definitions_for!(:page, authorize?: false),
             &(&1.name == "servings")
           )

    # ...and so does the section layout, not left on the archived definition.
    assert [%{name: "Kitchen", display: :tab, type_definition_id: nil}] =
             CMS.field_sections_for!(:page, authorize?: false)

    assert CMS.field_sections_for_definition!(definition.id, authorize?: false) == []

    # The TypeDefinition is archived: gone from the registry, present in trash.
    assert is_nil(ContentTypes.get_dynamic(definition.name))

    assert Enum.any?(
             CMS.list_archived_type_definitions!(actor: actor),
             &(&1.id == definition.id)
           )
  end

  test "promote!/2 re-files the moved entries' block events under the compiled type" do
    actor = admin()
    definition = define_type!(actor)
    bystander = define_type!(actor)
    heading = fn text -> %{"_type" => "heading", "text" => text, "level" => 2} end

    events =
      &KilnCMS.History.events_for!(&1, &2.id,
        actor: KilnCMS.History.system(),
        tenant: definition.org_id
      )

    entry =
      ContentTypes.create!(
        definition.name,
        %{title: "Logged", slug: slug(), blocks: [heading.("One")]},
        actor: actor
      )

    [one] = KilnCMS.History.replay(:entry, entry.id)
    {:ok, entry} = CMS.update_entry(entry, %{blocks: [one, heading.("Two")]}, actor: actor)
    before = KilnCMS.History.replay(:entry, entry.id)
    assert [%{kind: :snapshot}, %{kind: :block_added}] = events.(:entry, entry)

    unrelated =
      ContentTypes.create!(
        bystander.name,
        %{title: "Stays", slug: slug(), blocks: [heading.("Mine")]},
        actor: actor
      )

    # Another site's event that names the same id is not this promotion's.
    other_org = KilnCMS.OrgFixtures.org("promotion-events-other")

    Ash.Seed.seed!(KilnCMS.History.DocumentEvent, %{
      org_id: other_org.id,
      document_type: :entry,
      document_id: entry.id,
      seq: 1,
      kind: :snapshot,
      payload: %{"blocks" => []}
    })

    assert {:ok, %{entries: 1}} = Promotion.promote!(definition.name, into: :page)

    assert [%{document_type: :entry}] =
             KilnCMS.History.events_for!(:entry, entry.id,
               actor: KilnCMS.History.system(),
               tenant: other_org.id
             )

    # The same events, under the type the document is now saved and purged as.
    assert events.(:entry, entry) == []
    assert [%{kind: :snapshot, seq: 1}, %{kind: :block_added, seq: 2}] = events.(:page, entry)
    assert KilnCMS.History.replay(:page, entry.id) == before

    # An entry that did not move keeps its log where it was.
    assert [%{kind: :snapshot}] = events.(:entry, unrelated)
    assert events.(:page, unrelated) == []

    # The log is at the moved row: its next save is a diff, not a new baseline.
    page = CMS.get_page!(entry.id, actor: actor)
    [one, _two] = before
    CMS.update_page!(page, %{blocks: [one]}, actor: actor)

    assert [%{kind: :snapshot}, %{kind: :block_added}, %{kind: :block_removed, seq: 3}] =
             events.(:page, entry)

    assert KilnCMS.History.replay(:page, entry.id) == [one]
  end

  test "promote! demands a compiled target and guides toward the generator" do
    actor = admin()
    definition = define_type!(actor)

    assert_raise ArgumentError, ~r/mix kiln\.gen\.content --from/, fn ->
      Promotion.promote!(definition.name)
    end

    # Nothing changed: the definition is still live.
    assert ContentTypes.get_dynamic(definition.name)
  end

  test "the generator derives promotion options from the definition" do
    actor = admin()

    plain =
      CMS.create_type_definition!(
        %{name: "recipe#{System.unique_integer([:positive])}", label: "Recipe"},
        actor: actor
      )

    # Default path_segment ("<name>s") is identifier-safe → used as the plural.
    opts = Mix.Tasks.Kiln.Gen.Content.promotion_opts(plain)
    assert opts[:plural] == plain.path_segment
    assert opts[:excerpt] == false

    fancy =
      CMS.create_type_definition!(
        %{
          name: "cook#{System.unique_integer([:positive])}",
          label: "Cookbook",
          path_segment: "cook-book-#{System.unique_integer([:positive])}",
          has_excerpt: true,
          has_published_feed: true
        },
        actor: actor
      )

    # A hyphenated segment can't name functions — no plural override.
    opts = Mix.Tasks.Kiln.Gen.Content.promotion_opts(fancy)
    refute opts[:plural]
    assert opts[:excerpt] == true
    assert opts[:published] == true
  end

  # A promoted document's old versions keep the dynamic type's id; its fields
  # are the compiled type's own now.
  test "a version from before the promotion restores as one of the type's own" do
    actor = admin()
    editor = Ash.Seed.update!(admin(), %{role: :editor})
    definition = define_type!(actor)

    [old, new, code] =
      for name <- ~w(old new code), do: "#{name}#{slug()}" |> String.replace("-", "")

    field = fn attrs ->
      %{type_definition_id: definition.id, label: "F", field_type: :string}
      |> Map.merge(attrs)
      |> CMS.create_field_definition!(actor: actor)
    end

    renamed = field.(%{name: old})
    field.(%{name: code, private: true})

    entry =
      ContentTypes.create!(
        definition.name,
        %{title: "First", slug: slug(), custom_fields: %{old => "OLD", code => "PRIVATE"}},
        actor: actor
      )

    {:ok, entry} = ContentTypes.transition(definition.name, "publish", entry, actor: actor)
    then_at = DateTime.utc_now()
    CMS.update_field_definition!(renamed, %{name: new}, actor: actor)
    {:ok, _counts} = Promotion.promote!(definition.name, into: :page)

    [first | _] =
      CMS.list_page_versions!(
        actor: actor,
        query: [filter: [version_source_id: entry.id], sort: [version_inserted_at: :asc]]
      )

    page =
      entry.id
      |> CMS.get_page!(actor: actor)
      |> CMS.update_page!(%{custom_fields: %{new => "NEW", code => "CHANGED"}}, actor: actor)

    for restorer <- [actor, editor] do
      plan =
        KilnCMS.CMS.Changes.RestoreVersion.preview(page, first.id,
          actor: restorer,
          tenant: page.org_id
        )

      assert plan.custom_fields == %{new => "OLD", code => "PRIVATE"}
      assert plan.dropped == []
    end

    assert CMS.restore_page_version!(page, %{version_id: first.id}, actor: editor).custom_fields ==
             %{new => "OLD", code => "PRIVATE"}

    {:ok, body, _at} =
      KilnCMS.Firing.PointInTime.read(page.org_id, KilnCMS.CMS.Page, page.id, :json, then_at)

    assert body["custom_fields"] == %{old => "OLD"}
  end

  # The names of an earlier type's day mean what that type declared, and only
  # history says which type that was.
  test "a promoted document's versions of another type are judged by that type" do
    actor = admin()
    editor = Ash.Seed.update!(admin(), %{role: :editor})
    [earlier, promoted] = [define_type!(actor), define_type!(actor)]
    [code, note] = for name <- ~w(code note), do: String.replace("#{name}#{slug()}", "-", "")

    for {type, name, private} <- [
          {earlier, code, true},
          {earlier, note, false},
          {promoted, code, false},
          {promoted, note, false}
        ] do
      CMS.create_field_definition!(
        %{
          type_definition_id: type.id,
          label: "F",
          field_type: :string,
          name: name,
          private: private
        },
        actor: actor
      )
    end

    entry =
      ContentTypes.create!(
        earlier.name,
        %{title: "First", slug: slug(), custom_fields: %{code => "PRIVATE", note => "ONE"}},
        actor: actor
      )

    {:ok, entry} = ContentTypes.transition(earlier.name, "publish", entry, actor: actor)
    in_earlier = DateTime.utc_now()
    Process.sleep(5)

    input = %{type_definition_id: promoted.id, custom_fields: %{code => "OWN"}}
    entry = CMS.update_entry!(entry, input, actor: actor)

    {:ok, entry} = ContentTypes.transition(promoted.name, "unpublish", entry, actor: actor)
    {:ok, entry} = ContentTypes.transition(promoted.name, "publish", entry, actor: actor)
    {:ok, _counts} = Promotion.promote!(promoted.name, into: :page)
    page = CMS.get_page!(entry.id, actor: actor)
    page = CMS.update_page!(page, %{custom_fields: %{note => "THREE"}}, actor: actor)

    [first, _publish, moved | _] =
      CMS.list_page_versions!(
        actor: actor,
        query: [filter: [version_source_id: entry.id], sort: [version_inserted_at: :asc]]
      )

    preview =
      &KilnCMS.CMS.Changes.RestoreVersion.preview(page, &1.id,
        actor: editor,
        tenant: page.org_id
      )

    assert %{custom_fields: %{^note => "ONE"} = fields, dropped: [^code]} = preview.(first)
    refute Map.has_key?(fields, code)

    # The promoted type's own come back in full.
    assert %{custom_fields: fields, dropped: []} = preview.(moved)
    assert fields == %{code => "OWN", note => "ONE"}

    for {as_of, shown} <- [
          {in_earlier, %{note => "ONE"}},
          {DateTime.utc_now(), %{code => "OWN", note => "THREE"}}
        ] do
      {:ok, body, _at} =
        KilnCMS.Firing.PointInTime.read(page.org_id, KilnCMS.CMS.Page, page.id, :json, as_of)

      refute inspect(body) =~ "PRIVATE"
      assert body["custom_fields"][code] == shown[code]
      assert body["custom_fields"][note]
    end
  end

  test "a promoted document's history is masked by the type each version had" do
    actor = admin()
    [earlier, promoted] = [define_type!(actor), define_type!(actor)]
    code = String.replace("code#{slug()}", "-", "")

    for {type, private} <- [{earlier, true}, {promoted, false}] do
      CMS.create_field_definition!(
        %{
          type_definition_id: type.id,
          label: "F",
          field_type: :string,
          name: code,
          private: private
        },
        actor: actor
      )
    end

    owner = Ash.Seed.update!(admin(), %{role: :viewer})
    fields = %{title: "First", slug: slug(), custom_fields: %{code => "PRIVATE"}}
    entry = ContentTypes.create!(earlier.name, fields, actor: actor)
    moved = %{type_definition_id: promoted.id, custom_fields: %{code => "OWN"}}
    CMS.update_entry!(entry, moved, actor: actor)
    {:ok, _counts} = Promotion.promote!(promoted.name, into: :page)

    page = CMS.get_page!(entry.id, actor: actor)
    CMS.update_page!(page, %{custom_fields: %{code => "LATER"}}, actor: actor)

    editor = &Ash.Seed.update!(admin(), %{role: :editor, field_read_grants: &1})

    shown = fn reader ->
      [actor: reader, query: [filter: [version_source_id: entry.id]]]
      |> CMS.list_page_versions!()
      |> Enum.flat_map(&List.wrap(&1.changes["custom_fields"][code]))
      |> Enum.sort()
    end

    assert shown.(editor.(%{})) == ["LATER", "OWN", "PRIVATE"]
    assert shown.(editor.(%{earlier.name => []})) == ["LATER", "OWN"]
    # Below editor nobody but a draft-write key gets here: its reader's view.
    context = %Ash.Resource.Preparation.Context{actor: owner, authorize?: true}

    {:ok, versions} =
      KilnCMS.CMS.Page.Version
      |> Ash.Query.new(tenant: page.org_id)
      |> KilnCMS.CMS.Preparations.MaskVersionFields.prepare([], context)
      |> Ash.read(authorize?: false)

    mine =
      for v <- versions, v.version_source_id == entry.id, do: v.changes["custom_fields"][code]

    assert mine |> Enum.reject(&is_nil/1) |> Enum.sort() == ["LATER", "OWN"]
  end
end
