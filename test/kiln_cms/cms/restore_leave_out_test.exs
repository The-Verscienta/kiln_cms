defmodule KilnCMS.CMS.RestoreLeaveOutTest do
  @moduledoc """
  A restore brings back every value today's fields can hold and lists the rest
  (#3995, `KilnCMS.CMS.RestoredValues`). The same values still refuse Publish
  changes.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.RestoreVersion

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "rlo-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp uniq(name), do: "#{name}_#{System.unique_integer([:positive])}"

  defp field!(admin, attrs) do
    top? = Enum.all?([:group_of_id, :flex_of_id, :link_of_id], &(not is_map_key(attrs, &1)))
    base = if top?, do: %{content_type: :page}, else: %{}
    attrs = base |> Map.merge(%{name: uniq("rlo"), label: "Rlo"}) |> Map.merge(attrs)
    CMS.create_field_definition!(attrs, actor: admin)
  end

  defp group!(admin, attrs, subs) do
    group = field!(admin, Map.merge(%{field_type: :group}, attrs))
    for sub <- subs, do: field!(admin, Map.put(sub, :group_of_id, group.id))
    group
  end

  defp page!(admin, attrs),
    do:
      CMS.create_page!(
        Map.merge(%{title: "One", slug: "rlo-#{System.unique_integer([:positive])}"}, attrs),
        actor: admin
      )

  defp raw(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp versions(page) do
    CMS.list_page_versions!(authorize?: false, tenant: page.org_id)
    |> Enum.filter(&(&1.version_source_id == page.id))
    |> Enum.sort_by(& &1.version_inserted_at, DateTime)
  end

  # What history holds is what was stored, whatever the fields said: written
  # into the create version itself, since only the fields change afterwards.
  defp versioned!(admin, fields, attrs \\ %{}) do
    page = page!(admin, attrs)
    [version] = versions(page)

    KilnCMS.Repo.query!(
      "UPDATE pages_versions SET changes = jsonb_set(changes, '{custom_fields}', $1) WHERE id = $2",
      [fields, Ecto.UUID.dump!(version.id)]
    )

    {CMS.update_page!(page, %{title: "Two"}, actor: admin), version}
  end

  defp restore!(page, version, admin) do
    plan = RestoreVersion.preview(raw(page), version.id, actor: admin, tenant: page.org_id)
    restored = CMS.restore_page_version!(raw(page), %{version_id: version.id}, actor: admin)

    assert plan.errors == []
    left_out = RestoreVersion.left_out(restored)
    assert plan.left_out == Enum.reject(left_out, &(&1.field in plan.dropped))
    assert plan.custom_fields == raw(page).custom_fields
    assert restored.title == "One"
    {raw(page).custom_fields, left_out}
  end

  defp reasons(left_out), do: Map.new(left_out, &{&1.field, &1.reason})

  defp media! do
    Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
      filename: "#{uniq("m")}.png",
      url: "/uploads/m.png",
      alt: "An image"
    })
  end

  describe "a value its field can't hold" do
    test "is left out among the good ones, and never quoted", %{admin: admin} do
      size = field!(admin, %{label: "Size", field_type: :integer})
      kept = field!(admin, %{})
      {page, version} = versioned!(admin, %{size.name => "sentinel", kept.name => "yes"})

      {fields, [entry]} = restore!(page, version, admin)

      assert fields == %{kept.name => "yes"}
      assert %{reason: :invalid, field: field, message: message} = entry
      assert field == size.name
      assert message =~ "Size (#{size.name})"
      refute message =~ "sentinel"
    end

    test "is converted where a change of type would convert it", %{admin: admin} do
      number = field!(admin, %{field_type: :integer})
      day = field!(admin, %{field_type: :date})
      list = field!(admin, %{field_type: :integer, multiple: true})

      {page, version} =
        versioned!(admin, %{
          number.name => "<p>5</p>",
          day.name => "2026-01-02T10:00:00",
          list.name => "1\n2"
        })

      assert {fields, []} = restore!(page, version, admin)

      assert fields == %{
               number.name => 5,
               day.name => "2026-01-02",
               list.name => [1, 2]
             }
    end

    test "is not replaced by the default, but a missing value is", %{admin: admin} do
      bad = field!(admin, %{field_type: :integer, default: "7"})
      absent = field!(admin, %{field_type: :integer, default: "8"})
      {page, version} = versioned!(admin, %{bad.name => "five"})

      {fields, left_out} = restore!(page, version, admin)
      assert fields == %{absent.name => 8}
      assert reasons(left_out) == %{bad.name => :invalid}
    end

    test "in a required field leaves it blank; so does having none", %{admin: admin} do
      {page, version} = versioned!(admin, %{})
      bad = field!(admin, %{field_type: :integer, required: true})
      none = field!(admin, %{required: true})

      KilnCMS.Repo.query!(
        "UPDATE pages_versions SET changes = jsonb_set(changes, '{custom_fields}', $1) WHERE id = $2",
        [%{bad.name => "five"}, Ecto.UUID.dump!(version.id)]
      )

      {fields, left_out} = restore!(page, version, admin)
      assert fields == %{}
      assert reasons(left_out) == %{bad.name => :invalid, none.name => :missing}

      # The next save asks for them.
      assert {:error, _} =
               CMS.update_page(raw(page), %{custom_fields: %{bad.name => ""}}, actor: admin)
    end
  end

  describe "part of a value" do
    test "a list keeps its good items, below the fewest it may have", %{admin: admin} do
      scores =
        field!(admin, %{label: "Scores", field_type: :integer, multiple: true, min_items: 3})

      {page, version} = versioned!(admin, %{scores.name => [1, "two", 3]})

      {fields, [entry]} = restore!(page, version, admin)
      assert fields == %{scores.name => [1, 3]}
      assert entry.message =~ "item 2"
      refute entry.message =~ "two"
    end

    test "a list in a field that holds one value now names the others", %{admin: admin} do
      number = field!(admin, %{field_type: :integer})
      hero = field!(admin, %{field_type: :media})
      [first, second] = [media!(), media!()]

      {page, version} =
        versioned!(admin, %{
          number.name => [4, 5, 6],
          hero.name => [%{"id" => first.id}, %{"id" => second.id}]
        })

      {fields, left_out} = restore!(page, version, admin)
      assert fields[number.name] == 4
      assert fields[hero.name]["id"] == first.id
      assert reasons(left_out) == %{number.name => :invalid, hero.name => :invalid}
      assert Enum.find(left_out, &(&1.field == number.name)).message =~ "item 2, item 3"
    end

    test "a gallery and a list of references lose only what is gone", %{admin: admin} do
      gallery = field!(admin, %{field_type: :media, multiple: true})
      links = field!(admin, %{field_type: :reference, multiple: true, target_type: "page"})
      [kept, trashed] = [media!(), media!()]
      [here, gone] = [page!(admin, %{}), page!(admin, %{})]

      {page, version} =
        versioned!(admin, %{
          gallery.name => [%{"id" => trashed.id}, %{"id" => kept.id}],
          links.name => [%{"id" => here.id}, %{"id" => gone.id}, %{"id" => here.id}]
        })

      CMS.destroy_media_item!(trashed, actor: admin)
      CMS.destroy_page!(gone, actor: admin)

      {fields, left_out} = restore!(page, version, admin)
      assert Enum.map(fields[gallery.name], & &1["id"]) == [kept.id]
      assert Enum.map(fields[links.name], & &1["id"]) == [here.id]
      assert reasons(left_out) == %{gallery.name => :gone, links.name => :gone}
      assert Enum.find(left_out, &(&1.field == gallery.name)).message =~ "item 1"
    end

    test "a record of a kind the field no longer names is not reported as gone", ctx do
      %{admin: admin} = ctx
      hero = field!(admin, %{field_type: :media})
      page_ref = field!(admin, %{field_type: :reference, target_type: "page"})
      was_media = field!(admin, %{field_type: :reference, target_type: "page"})
      blob = field!(admin, %{field_type: :media})
      id = Ecto.UUID.generate()

      {page, version} =
        versioned!(admin, %{
          hero.name => %{"id" => id, "type" => "post"},
          page_ref.name => %{"id" => id, "type" => "post"},
          was_media.name => %{"id" => id, "url" => "/uploads/a.png"},
          blob.name => %{}
        })

      {_fields, left_out} = restore!(page, version, admin)

      assert reasons(left_out) ==
               Map.new([hero, page_ref, was_media, blob], &{&1.name, :invalid})
    end

    test "a group loses a sub-value, and a row only without a required one", %{admin: admin} do
      group =
        group!(admin, %{label: "Doses", multiple: true}, [
          %{name: "amount", label: "Amount", field_type: :integer, required: true},
          %{name: "days", label: "Days", field_type: :integer}
        ])

      {page, version} =
        versioned!(admin, %{
          group.name => [
            %{"amount" => 1, "days" => "many"},
            %{"amount" => "lots", "days" => 2},
            %{"days" => 3},
            %{"amount" => 4, "retired" => "x"}
          ]
        })

      {fields, [entry]} = restore!(page, version, admin)
      assert fields[group.name] == [%{"amount" => 1}, %{"days" => 3}, %{"amount" => 4}]
      assert entry.field == group.name
      assert entry.message =~ "Days (#{group.name}[0].days)"
      assert entry.message =~ "#{group.name}[1]"
      assert entry.message =~ "Amount (#{group.name}[2].amount)"
      assert entry.message =~ "#{group.name}[3].retired"
    end

    test "a group that holds one row now names the others", %{admin: admin} do
      group = group!(admin, %{}, [%{name: "note", label: "Note"}])
      {page, version} = versioned!(admin, %{group.name => [%{"note" => "a"}, %{"note" => "b"}]})

      {fields, [entry]} = restore!(page, version, admin)
      assert fields[group.name] == %{"note" => "a"}
      assert entry.message =~ "#{group.name}[1]"
    end

    test "flexible content loses a sub-value and an item of a retired type", %{admin: admin} do
      flexible = field!(admin, %{field_type: :flexible})

      hero =
        field!(admin, %{name: "hero", label: "Hero", field_type: :group, flex_of_id: flexible.id})

      field!(admin, %{name: "headline", label: "Headline", group_of_id: hero.id})
      field!(admin, %{name: "size", label: "Size", field_type: :integer, group_of_id: hero.id})
      id = Ash.UUID.generate()

      {page, version} =
        versioned!(admin, %{
          flexible.name => [
            %{"_id" => id, "_type" => "hero", "headline" => "Hi", "size" => "big"},
            %{"_id" => Ash.UUID.generate(), "_type" => "retired", "x" => "y"}
          ]
        })

      {fields, [entry]} = restore!(page, version, admin)
      assert fields[flexible.name] == [%{"_id" => id, "_type" => "hero", "headline" => "Hi"}]
      assert entry.message =~ "#{flexible.name}[0].size"
      assert entry.message =~ "#{flexible.name}[1]"
    end

    test "a reference stays without a link detail it can't hold", %{admin: admin} do
      target = page!(admin, %{})
      ref = field!(admin, %{field_type: :reference, target_type: "page"})
      link = %{name: "rank", label: "Rank", field_type: :integer, link_of_id: ref.id}
      field!(admin, link)

      {page, version} =
        versioned!(admin, %{ref.name => %{"id" => target.id, "link" => %{"rank" => "top"}}})

      {fields, [entry]} = restore!(page, version, admin)
      assert fields[ref.name]["id"] == target.id
      refute Map.has_key?(fields[ref.name], "link")
      assert entry.message =~ "Rank"
    end
  end

  test "a unique value another record took since is left out of what formulas read", %{
    admin: admin
  } do
    sku = field!(admin, %{validation: %{"unique" => true}})
    echo = field!(admin, %{field_type: :computed, compute: "[{{ #{sku.name} }}]"})
    {page, version} = versioned!(admin, %{sku.name => "A1"})
    page!(admin, %{custom_fields: %{sku.name => "A1"}})

    {fields, left_out} = restore!(page, version, admin)
    assert reasons(left_out) == %{sku.name => :taken}
    refute Map.has_key?(fields, sku.name)
    refute to_string(fields[echo.name]) =~ "A1"
  end

  test "a key no field declares is listed as undeclared", %{admin: admin} do
    {page, version} = versioned!(admin, %{"rlo_retired" => "x"})
    assert {%{}, [%{field: "rlo_retired", reason: :undeclared}]} = restore!(page, version, admin)
  end

  test "a clean restore leaves nothing out", %{admin: admin} do
    kept = field!(admin, %{})
    {page, version} = versioned!(admin, %{kept.name => "yes"})
    assert {_fields, []} = restore!(page, version, admin)
  end

  test "Publish changes still refuses the value a restore leaves out", %{admin: admin} do
    size = field!(admin, %{field_type: :select, options: ["s", "l"]})
    page = page!(admin, %{custom_fields: %{size.name => "s"}})
    page = CMS.publish_page!(page, %{}, actor: admin)

    KilnCMS.Repo.query!(
      "UPDATE pages SET working_title = 'Held', working_copy_at = now(), " <>
        "custom_fields = $1, working_fields = $2 WHERE id = $3",
      [
        %{size.name => "s"},
        %{"custom_fields" => %{size.name => "l"}},
        Ecto.UUID.dump!(page.id)
      ]
    )

    CMS.update_field_definition!(size, %{options: ["s"]}, actor: admin)

    assert {:error, error} = CMS.publish_page_changes(raw(page), %{}, actor: admin)
    assert Exception.message(error) =~ size.name
    assert raw(page).custom_fields == %{size.name => "s"}
  end

  # Reporting it as gone would delete what the person was never shown.
  test "a reference the restoring person may not read stops the restore", %{admin: admin} do
    ref = field!(admin, %{field_type: :reference, target_type: "post"})

    post =
      CMS.create_post!(
        %{title: "Hidden post", slug: "rlo-#{System.unique_integer([:positive])}"},
        actor: admin
      )

    {page, version} = versioned!(admin, %{ref.name => %{"id" => post.id}})

    editor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "rlo-ed-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :editor,
        editable_types: ["page"],
        readable_types: ["page"]
      })

    result = CMS.restore_page_version(raw(page), %{version_id: version.id}, actor: editor)
    assert {:error, %Ash.Error.Forbidden{} = error} = result
    refute Exception.message(error) =~ "Hidden post"
    assert raw(page).title == "Two"

    # Nor does one beside a trashed page in a list.
    links =
      field!(admin, %{field_type: :reference, multiple: true, target_types: ["page", "post"]})

    gone = page!(admin, %{})

    {page, version} =
      versioned!(admin, %{
        links.name => [
          %{"id" => gone.id, "type" => "page"},
          %{"id" => post.id, "type" => "post"}
        ]
      })

    CMS.destroy_page!(gone, actor: admin)

    assert {:error, %Ash.Error.Forbidden{}} =
             CMS.restore_page_version(raw(page), %{version_id: version.id}, actor: editor)
  end

  # The approved values the held ones are compared with go through the same
  # pass, so leaving one out is no edit made elsewhere.
  test "a value left out of the live page is no conflict for the copy held over it", %{
    admin: admin
  } do
    size = field!(admin, %{field_type: :select, options: ["s", "l"]})
    note = field!(admin, %{})
    values = %{size.name => "l", note.name => "first"}
    page = page!(admin, %{custom_fields: values})
    page = CMS.publish_page!(page, %{}, actor: admin)

    page =
      CMS.save_page_working_copy!(
        page,
        %{
          working_title: "Held",
          fields: %{"custom_fields" => %{size.name => "s", note.name => "second"}}
        },
        actor: admin
      )

    version = List.last(versions(page))
    CMS.update_field_definition!(size, %{options: ["s"]}, actor: admin)

    restored = CMS.restore_page_version!(raw(page), %{version_id: version.id}, actor: admin)
    assert [%{reason: :invalid}] = RestoreVersion.left_out(restored)

    published = CMS.publish_page_changes!(raw(page), %{}, actor: admin)
    assert published.title == "Held"
    assert published.custom_fields[note.name] == "second"
    assert published.custom_fields[size.name] == "s"
  end

  describe "rolling a release back" do
    setup %{admin: admin} do
      size = field!(admin, %{field_type: :select, options: ["s", "l"]})
      %{size: size, release: CMS.create_release!(%{name: "Rlo"}, actor: admin)}
    end

    defp live_page!(admin, size) do
      admin
      |> page!(%{custom_fields: %{size.name => "l"}})
      |> CMS.publish_page!(%{}, actor: admin)
    end

    defp go_live!(release, page, action, admin) do
      CMS.add_release_item!(
        %{release_id: release.id, content_type: "page", content_id: page.id, action: action},
        actor: admin
      )

      CMS.start_release!(release, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()
      release = CMS.get_release!(release.id, authorize?: false)
      assert release.state == :published
      release
    end

    defp roll_back!(release, admin) do
      ExUnit.CaptureLog.with_log(fn ->
        CMS.start_release_rollback!(release, %{}, actor: admin)
        KilnCMS.DataCase.drain_oban()
        CMS.get_release!(release.id, authorize?: false)
      end)
    end

    test "lands without the value, and logs its field, not the value", ctx do
      %{admin: admin, size: size} = ctx
      page = live_page!(admin, size)

      CMS.save_page_working_copy!(
        page,
        %{working_title: "Changed", fields: %{"custom_fields" => %{size.name => "s"}}},
        actor: admin
      )

      release = go_live!(ctx.release, page, :publish, admin)
      assert %{title: "Changed"} = raw(page)
      CMS.update_field_definition!(size, %{options: ["s", "huge"]}, actor: admin)

      {release, log} = roll_back!(release, admin)
      assert release.state == :rolled_back
      assert %{title: "One", custom_fields: fields} = raw(page)
      refute Map.has_key?(fields, size.name)

      assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "left out"))
      assert line =~ size.name
      assert line =~ page.id
      refute line =~ ~s("l")
    end

    # Publishing it again asks for the required value, so the whole rollback
    # stops, as it does for any other refused publish.
    test "stops when an item to publish again would have a required field blank", ctx do
      %{admin: admin, size: size} = ctx
      page = live_page!(admin, size)
      release = go_live!(ctx.release, page, :unpublish, admin)
      # Changed since, so its earlier version is restored first.
      CMS.update_page!(raw(page), %{title: "Later"}, actor: admin)
      CMS.update_field_definition!(size, %{options: ["s"], required: true}, actor: admin)

      {release, log} = roll_back!(release, admin)
      assert release.state == :published
      assert release.failure_reason
      assert raw(page).state == :draft
      refute log =~ "left out"
    end
  end
end
