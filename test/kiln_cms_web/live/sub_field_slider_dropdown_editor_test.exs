defmodule KilnCMSWeb.SubFieldSliderDropdownEditorTest do
  @moduledoc """
  The two sub-field inputs whose controls are events of the editor (#3944): a
  number in a group's row or a flexible item drawn as a slider, whose "Set a
  value" and "Clear" name one cell, and an item's reference drawn as a dropdown.

  A cell is named by the group, the row's index and the sub-field, or by the
  item's `_id` address and the sub-field. The server resolves each against the
  live form, so a stale or forged one changes nothing, and a field this person
  may not change changes nothing either.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.ContentEditor.ReferencePicker

  @password "password123456"

  @hero "11111111-1111-4111-8111-111111111111"
  @hero2 "22222222-2222-4222-8222-222222222222"
  @columns "33333333-3333-4333-8333-333333333333"
  @cell "44444444-4444-4444-8444-444444444444"

  @slider %{field_type: :integer, validation: %{"min" => 10, "max" => 90}, widget: "slider"}

  defp authed_user(role, extra \\ %{}) do
    email = "sfs-#{uniq()}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp uniq, do: System.unique_integer([:positive])

  defp open(user, page) do
    Phoenix.ConnTest.build_conn()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
    |> live(~p"/editor/content/page/#{page.id}")
  end

  defp def!(admin, attrs),
    do: CMS.create_field_definition!(Map.put_new(attrs, :label, "Field"), actor: admin)

  defp sub!(admin, parent, name, attrs),
    do: def!(admin, Map.merge(%{name: name, group_of_id: parent.id}, attrs))

  defp item_type!(admin, flexible, name),
    do: def!(admin, %{name: name, field_type: :group, flex_of_id: flexible.id})

  setup do
    admin = authed_user(:admin)

    # A top-level slider sharing a sub-field's name: a badly named cell must
    # never be read as this one.
    def!(admin, Map.merge(@slider, %{content_type: :page, name: "level"}))

    rows =
      def!(admin, %{content_type: :page, name: "sfs_rows", field_type: :group, multiple: true})

    sub!(admin, rows, "level", Map.put(@slider, :required, true))
    sub!(admin, rows, "count", %{field_type: :integer})
    sub!(admin, rows, "note", %{field_type: :string})

    one = def!(admin, %{content_type: :page, name: "sfs_one", field_type: :group})
    sub!(admin, one, "level", @slider)
    sub!(admin, one, "note", %{field_type: :string})

    sections = def!(admin, %{content_type: :page, name: "sfs_sections", field_type: :flexible})
    hero = item_type!(admin, sections, "hero")
    sub!(admin, hero, "headline", %{field_type: :string})
    sub!(admin, hero, "level", @slider)
    sub!(admin, hero, "shade", Map.put(@slider, :item_setting, true))

    sub!(admin, hero, "link", %{
      field_type: :reference,
      target_type: "post",
      widget: "dropdown"
    })

    columns = item_type!(admin, sections, "columns")
    cells = sub!(admin, columns, "cells", %{field_type: :flexible})
    cell = item_type!(admin, cells, "cell")
    sub!(admin, cell, "level", @slider)

    sub!(admin, cell, "link", %{
      field_type: :reference,
      target_type: "post",
      widget: "dropdown"
    })

    page =
      CMS.create_page!(
        %{
          title: "Sliders in rows",
          slug: "sfs-#{uniq()}",
          custom_fields: %{
            "sfs_rows" => [
              %{"note" => "first", "level" => 40},
              %{"note" => "second", "level" => 50}
            ],
            "sfs_one" => %{"note" => "only"},
            "sfs_sections" => [
              %{"_id" => @hero, "_type" => "hero", "headline" => "One"},
              %{"_id" => @hero2, "_type" => "hero", "headline" => "Two"},
              %{
                "_id" => @columns,
                "_type" => "columns",
                "cells" => [%{"_id" => @cell, "_type" => "cell", "level" => 60}]
              }
            ]
          }
        },
        actor: admin
      )

    {:ok, lv, _html} = open(admin, page)
    %{admin: admin, page: page, lv: lv}
  end

  defp stored(ctx), do: CMS.get_page!(ctx.page.id, actor: ctx.admin).custom_fields
  defp save(lv), do: lv |> form("#page-editor") |> render_submit()

  defp item(ctx, id), do: Enum.find(stored(ctx)["sfs_sections"], &(&1["_id"] == id))

  defp id(cell), do: "#custom-field-#{cell}"
  defp blank?(lv, cell), do: has_element?(lv, "button#{id(cell)}[phx-click=number_field_set]")

  defp at?(lv, cell, value),
    do: has_element?(lv, ~s(input#{id(cell)}[type=range][value="#{value}"]))

  describe "a slider in a repeating group" do
    test "draws per row, with its bounds and ids of its own", %{lv: lv} do
      assert has_element?(lv, ~s(#{id("sfs_rows-0-level")}[type=range][min="10"][max="90"]))
      assert at?(lv, "sfs_rows-0-level", 40)
      assert at?(lv, "sfs_rows-1-level", 50)
      # An unbounded number stays a number box.
      assert has_element?(lv, "#{id("sfs_rows-0-count")}[type=number]")
    end

    test "Clear and Set change that row's cell alone, and save", ctx do
      ctx.lv |> element("#{id("sfs_rows-1-level")}-clear") |> render_click()
      assert blank?(ctx.lv, "sfs_rows-1-level")
      assert at?(ctx.lv, "sfs_rows-0-level", 40)

      ctx.lv |> element(id("sfs_rows-1-level")) |> render_click()
      assert at?(ctx.lv, "sfs_rows-1-level", 10)

      save(ctx.lv)

      assert [%{"note" => "first", "level" => 40}, %{"note" => "second", "level" => 10}] =
               stored(ctx)["sfs_rows"]

      refute Map.has_key?(stored(ctx), "level")
    end

    test "a new row is blank, and still dropped on save", ctx do
      ctx.lv |> element("#{id("sfs_rows")}-add") |> render_click()
      assert blank?(ctx.lv, "sfs_rows-2-level")
      save(ctx.lv)
      assert length(stored(ctx)["sfs_rows"]) == 2
    end

    test "a required cell can be emptied, and the save says so", ctx do
      ctx.lv |> element("#{id("sfs_rows-0-level")}-clear") |> render_click()
      assert save(ctx.lv) =~ "is required"
      assert [%{"level" => 40}, _second] = stored(ctx)["sfs_rows"]
    end
  end

  test "a slider in a single group sets and clears its one object", ctx do
    assert blank?(ctx.lv, "sfs_one-level")
    ctx.lv |> element(id("sfs_one-level")) |> render_click()
    assert at?(ctx.lv, "sfs_one-level", 10)
    save(ctx.lv)
    assert stored(ctx)["sfs_one"] == %{"note" => "only", "level" => 10}

    ctx.lv |> element("#{id("sfs_one-level")}-clear") |> render_click()
    save(ctx.lv)
    assert stored(ctx)["sfs_one"] == %{"note" => "only"}
  end

  describe "a slider in a flexible item" do
    test "sets one item's value, content and setting alike", ctx do
      ctx.lv |> element(id("sfs_sections-#{@hero2}-level")) |> render_click()
      ctx.lv |> element(id("sfs_sections-#{@hero2}-shade")) |> render_click()
      assert blank?(ctx.lv, "sfs_sections-#{@hero}-level")
      save(ctx.lv)

      assert %{"level" => 10, "_settings" => %{"shade" => 10}} = item(ctx, @hero2)
      refute Map.has_key?(item(ctx, @hero), "level")
    end

    test "works in a nested item", ctx do
      cell = "sfs_sections-#{@columns}-cells-#{@cell}-level"
      assert at?(ctx.lv, cell, 60)
      ctx.lv |> element("#{id(cell)}-clear") |> render_click()
      assert blank?(ctx.lv, cell)
      ctx.lv |> element(id(cell)) |> render_click()
      save(ctx.lv)
      assert [%{"_id" => @cell, "level" => 10}] = item(ctx, @columns)["cells"]
    end

    test "follows the item after a reorder", ctx do
      render_hook(ctx.lv, "flex_reorder", %{
        "field" => "sfs_sections",
        "order" => [@columns, @hero2, @hero]
      })

      render_hook(ctx.lv, "number_field_set", %{
        "at" => "sfs_sections/#{@hero}",
        "field" => "level"
      })

      assert at?(ctx.lv, "sfs_sections-#{@hero}-level", 10)
      assert blank?(ctx.lv, "sfs_sections-#{@hero2}-level")
    end
  end

  @bad_shapes [[], ["x"], %{"a" => "1"}, 1, nil, true]

  test "a stale, forged or malformed address changes nothing", ctx do
    gone = Ecto.UUID.generate()

    cells = [
      %{"field" => "sfs_rows", "sub" => "level", "index" => "2"},
      %{"field" => "sfs_rows", "sub" => "level", "index" => "-1"},
      %{"field" => "sfs_rows", "sub" => "level", "index" => "1x"},
      %{"field" => "sfs_rows", "sub" => "level", "index" => "99999999999999999999"},
      %{"field" => "sfs_rows", "sub" => "level"},
      %{"field" => "sfs_rows", "sub" => "count", "index" => "0"},
      %{"field" => "sfs_rows", "sub" => "note", "index" => "0"},
      %{"field" => "sfs_rows", "sub" => "nope", "index" => "0"},
      %{"field" => "sfs_rows"},
      %{"field" => "sfs_one", "sub" => "level", "index" => "0"},
      %{"field" => "sfs_sections", "sub" => "level", "index" => "0"},
      %{"field" => "level", "sub" => "level", "index" => "0"},
      %{"field" => "level", "index" => "0"},
      %{"at" => "sfs_sections/#{gone}", "field" => "level"},
      %{"at" => "sfs_sections/#{@hero}", "field" => "headline"},
      %{"at" => "sfs_sections/#{@hero}", "field" => "nope"},
      %{"at" => "sfs_sections/#{@hero}", "field" => "link"},
      %{"at" => "sfs_sections/#{@hero}/cells/#{@cell}", "field" => "level"},
      %{"at" => "sfs_sections/#{@columns}", "field" => "level"},
      %{"at" => "sfs_sections", "field" => "level"},
      %{"at" => "sfs_rows/0", "field" => "level"},
      %{"at" => "", "field" => "level"},
      %{"at" => "sfs_sections/#{@hero}"},
      %{}
    ]

    shapes =
      for bad <- @bad_shapes,
          params <- [
            %{"field" => bad},
            %{"field" => "sfs_rows", "sub" => bad, "index" => "0"},
            %{"field" => "sfs_rows", "sub" => "level", "index" => bad},
            %{"field" => "level", "sub" => bad},
            %{"at" => bad, "field" => "level"},
            %{"at" => "sfs_sections/#{@hero}", "field" => bad}
          ],
          do: params

    for params <- cells ++ shapes, event <- ["number_field_set", "number_field_clear"] do
      render_hook(ctx.lv, event, params)
    end

    before = stored(ctx)
    assert blank?(ctx.lv, "level")
    assert at?(ctx.lv, "sfs_rows-0-level", 40)
    save(ctx.lv)
    assert stored(ctx) == before
  end

  @events [
    %{"field" => "sfs_rows", "sub" => "level", "index" => "0"},
    %{"field" => "sfs_one", "sub" => "level"},
    %{"at" => "sfs_sections/#{@hero}", "field" => "level"},
    %{"at" => "sfs_sections/#{@columns}/cells/#{@cell}", "field" => "level"}
  ]

  defp send_every_event(lv) do
    for params <- @events, event <- ["number_field_set", "number_field_clear"] do
      render_hook(lv, event, params)
    end
  end

  defp assert_untouched(lv) do
    assert at?(lv, "sfs_rows-0-level", 40)
    assert blank?(lv, "sfs_one-level")
    assert blank?(lv, "sfs_sections-#{@hero}-level")
    assert at?(lv, "sfs_sections-#{@columns}-cells-#{@cell}-level", 60)
  end

  describe "someone who may not change the field" do
    test "its write grant leaves the fields out", ctx do
      editor = authed_user(:editor, %{field_grants: %{"page" => ["title"]}})
      {:ok, lv, _html} = open(editor, ctx.page)

      assert has_element?(lv, "fieldset[disabled] #{id("sfs_rows-0-level")}")
      send_every_event(lv)
      assert_untouched(lv)

      send(
        lv.pid,
        {ReferencePicker, {:item, "sfs_sections/#{@hero}", "link", :put, Ecto.UUID.generate()}}
      )

      assert has_element?(lv, "fieldset[disabled] #{id("sfs_sections-#{@hero}-link")}")
      refute has_element?(lv, "#{id("sfs_sections-#{@hero}-link")}-items")
    end

    test "an editor who may only read the type", ctx do
      editor = authed_user(:editor, %{readable_types: ["page", "post"], editable_types: ["post"]})

      case open(editor, ctx.page) do
        {:ok, lv, _html} ->
          send_every_event(lv)
          assert_untouched(lv)

        {:error, {kind, _to}} ->
          assert kind in [:redirect, :live_redirect]
      end
    end

    test "a viewer never reaches the editor", ctx do
      assert {:error, {kind, _to}} = open(authed_user(:viewer), ctx.page)
      assert kind in [:redirect, :live_redirect]
    end

    test "the field is shared and this is a translation", ctx do
      rows =
        def!(ctx.admin, %{
          content_type: :page,
          name: "sfs_shared",
          field_type: :group,
          multiple: true,
          localization: :shared
        })

      sub!(ctx.admin, rows, "level", @slider)

      en =
        CMS.create_page!(
          %{
            title: "Source",
            slug: "sfs-en-#{uniq()}",
            custom_fields: %{"sfs_shared" => [%{"level" => 30}]}
          },
          actor: ctx.admin
        )

      en = CMS.publish_page!(en, %{}, actor: ctx.admin)
      fr = KilnCMS.CMS.Translations.create_translation!(:page, en, "fr", actor: ctx.admin)
      {:ok, lv, _html} = open(ctx.admin, fr)
      assert at?(lv, "sfs_shared-0-level", 30)

      render_hook(lv, "number_field_clear", %{
        "field" => "sfs_shared",
        "sub" => "level",
        "index" => "0"
      })

      assert at?(lv, "sfs_shared-0-level", 30)
    end
  end

  describe "an item's reference as a dropdown" do
    setup ctx do
      word = "Dahlia#{uniq()}"

      [alpha, bravo] =
        for name <- ["Alpha", "Bravo"] do
          CMS.create_post!(%{title: "#{word} #{name}", slug: "sfs-#{uniq()}"}, actor: ctx.admin)
        end

      alpha = CMS.publish_post!(alpha, %{}, actor: ctx.admin)
      {:ok, lv, _html} = open(ctx.admin, ctx.page)
      %{alpha: alpha, bravo: bravo, lv: lv, word: word}
    end

    defp hero_link, do: "sfs_sections-#{@hero}-link"
    defp cell_link, do: "sfs_sections-#{@columns}-cells-#{@cell}-link"

    defp option_ids(lv, key) do
      lv
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{id(key)}-select option")
      |> LazyHTML.attribute("value")
    end

    defp choose(lv, key, value) do
      lv
      |> element("#{id(key)}-select")
      |> render_change(%{"_kiln_ref_pick" => %{key => value}})

      render(lv)
    end

    test "lists the candidates; a choice is that item's pick and saves", ctx do
      refute has_element?(ctx.lv, "#{id(hero_link())}-search")
      assert ctx.alpha.id in option_ids(ctx.lv, hero_link())

      choose(ctx.lv, hero_link(), ctx.bravo.id)
      assert has_element?(ctx.lv, "#{id(hero_link())}-items", ctx.word)
      refute has_element?(ctx.lv, "#{id("sfs_sections-#{@hero2}-link")}-items")

      choose(ctx.lv, cell_link(), ctx.alpha.id)
      save(ctx.lv)

      assert item(ctx, @hero)["link"]["id"] == ctx.bravo.id
      refute Map.has_key?(item(ctx, @hero2), "link")
      assert [%{"link" => %{"id" => nested}}] = item(ctx, @columns)["cells"]
      assert nested == ctx.alpha.id

      choose(ctx.lv, hero_link(), "")
      save(ctx.lv)
      refute Map.has_key?(item(ctx, @hero), "link")
    end

    test "lists only what this editor may read, and refuses a hand-sent id", ctx do
      hidden = "Hidden#{uniq()}"
      other = CMS.create_page!(%{title: hidden, slug: "sfs-#{uniq()}"}, actor: ctx.admin)

      editor = authed_user(:editor, %{readable_types: ["page"], editable_types: ["page"]})
      {:ok, lv, html} = open(editor, ctx.page)
      refute html =~ "#{ctx.word} Bravo"
      refute ctx.bravo.id in option_ids(lv, hero_link())

      for forged <- [ctx.bravo.id, other.id] do
        choose(lv, hero_link(), forged)
        refute has_element?(lv, "#{id(hero_link())}-items")
      end
    end

    test "over the limit, the item's picker searches instead", ctx do
      for n <- 1..101,
          do: CMS.create_post!(%{title: "B #{n}", slug: "b-#{uniq()}"}, actor: ctx.admin)

      {:ok, lv, _html} = open(ctx.admin, ctx.page)

      refute has_element?(lv, "#{id(hero_link())}-select")
      assert has_element?(lv, "#{id(hero_link())}-search[role=combobox]")
      assert has_element?(lv, "#{id(hero_link())}-too-many")
    end
  end
end
