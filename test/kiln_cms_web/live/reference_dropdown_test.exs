defmodule KilnCMSWeb.ReferenceDropdownTest do
  @moduledoc """
  The reference picker's dropdown widget (#2284): a single reference whose
  widget is `"dropdown"` lists its candidates in a `<select>` in place of the
  search. The value still lives in the picker's hidden input and picked row,
  a choice is a pick, and the list holds only what the editor could have
  found by searching — never a record of another site.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role, attrs \\ %{}) do
    email = "ref-dropdown-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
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

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp uniq, do: System.unique_integer([:positive])

  defp page!(title, admin, opts \\ []) do
    page = CMS.create_page!(%{title: "#{title} #{uniq()}", slug: "rd-#{uniq()}"}, actor: admin)
    if opts[:publish], do: CMS.publish_page!(page, %{}, actor: admin), else: page
  end

  defp field!(admin, name, extra \\ %{}) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :post,
          name: name,
          label: String.capitalize(String.replace_prefix(name, "rd_", "")),
          field_type: :reference,
          target_type: "page",
          widget: "dropdown"
        },
        extra
      ),
      actor: admin
    )
  end

  setup do
    admin = authed_user(:admin)
    field!(admin, "rd_hero")

    word = "Dahlia#{uniq()}"
    published = page!("#{word} Alpha", admin, publish: true)
    draft = page!("#{word} Bravo", admin)
    post = CMS.create_post!(%{title: "Spring", slug: "rd-#{uniq()}"}, actor: admin)

    %{admin: admin, word: word, published: published, draft: draft, post: post}
  end

  defp open_editor(conn, user, post) do
    {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/post/#{post.id}")
    lv
  end

  defp select(field), do: "#custom-field-#{field}-select"

  defp choose(lv, field, id),
    do: lv |> element(select(field)) |> render_change(%{"_kiln_ref_pick" => %{field => id}})

  defp option_values(lv, field) do
    lv
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#{select(field)} option")
    |> LazyHTML.attribute("value")
  end

  defp single_value(lv, field) do
    lv
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#custom-field-#{field} > input[type=hidden]")
    |> LazyHTML.attribute("value")
  end

  # The select takes focus: the browser's `phx-focus`.
  defp refresh(lv, field), do: lv |> element(select(field)) |> render_focus()

  defp index(list, value), do: Enum.find_index(list, &(&1 == value))

  defp type_of(KilnCMS.CMS.Page), do: "page"
  defp type_of(KilnCMS.CMS.Post), do: "post"

  defp save(lv), do: lv |> form("#post-editor") |> render_submit()

  defp stored(post, admin),
    do: CMS.get_post!(post.id, actor: admin, tenant: post.org_id).custom_fields

  test "a select of the candidates replaces the search; a choice is a pick", ctx do
    lv = open_editor(ctx.conn, ctx.admin, ctx.post)

    assert has_element?(
             lv,
             ~s(select#{select("rd_hero")}[name="_kiln_ref_pick[rd_hero]"][aria-labelledby="custom-field-rd_hero-label"])
           )

    refute has_element?(lv, "#custom-field-rd_hero-search")
    # The value input is the picker's own, as with the search.
    assert single_value(lv, "rd_hero") == [""]

    values = option_values(lv, "rd_hero")
    assert List.first(values) == ""
    assert ctx.published.id in values
    assert ctx.draft.id in values
    # Title order.
    assert Enum.find_index(values, &(&1 == ctx.published.id)) <
             Enum.find_index(values, &(&1 == ctx.draft.id))

    choose(lv, "rd_hero", ctx.draft.id)

    assert single_value(lv, "rd_hero") == [ctx.draft.id]
    assert has_element?(lv, "#cf-ref-rd_hero-#{ctx.draft.id}", "Draft")
    assert has_element?(lv, "#{select("rd_hero")} option[value='#{ctx.draft.id}'][selected]")

    save(lv)
    assert stored(ctx.post, ctx.admin)["rd_hero"]["id"] == ctx.draft.id

    # Another choice replaces it; "— None —" clears it.
    choose(lv, "rd_hero", ctx.published.id)
    assert single_value(lv, "rd_hero") == [ctx.published.id]
    save(lv)
    assert stored(ctx.post, ctx.admin)["rd_hero"]["id"] == ctx.published.id

    choose(lv, "rd_hero", "")
    assert single_value(lv, "rd_hero") == [""]
    save(lv)
    refute stored(ctx.post, ctx.admin)["rd_hero"]
  end

  test "lists only what the editor can read, and a hand-sent id changes nothing", ctx do
    restricted = authed_user(:editor, %{readable_types: ["post"]})
    lv = open_editor(ctx.conn, restricted, ctx.post)

    values = option_values(lv, "rd_hero")
    assert ctx.published.id in values
    refute ctx.draft.id in values

    choose(lv, "rd_hero", ctx.draft.id)
    assert single_value(lv, "rd_hero") == [""]
  end

  test "never lists a record of another site", ctx do
    org =
      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "Other site",
        slug: "rd-other-#{uniq()}",
        status: :active
      })

    elsewhere =
      CMS.create_page!(%{title: "#{ctx.word} Elsewhere", slug: "rd-#{uniq()}"},
        actor: ctx.admin,
        tenant: org
      )

    {:ok, _} = CMS.publish_page(elsewhere, %{}, actor: ctx.admin, tenant: org)

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)
    values = option_values(lv, "rd_hero")

    assert ctx.published.id in values
    refute elsewhere.id in values

    choose(lv, "rd_hero", elsewhere.id)
    assert single_value(lv, "rd_hero") == [""]
  end

  test "keeps the current pick as an option, even one the editor can't read", ctx do
    post =
      CMS.update_post!(ctx.post, %{custom_fields: %{"rd_hero" => ctx.draft.id}}, actor: ctx.admin)

    lv = open_editor(ctx.conn, ctx.admin, post)
    assert has_element?(lv, "#{select("rd_hero")} option[value='#{ctx.draft.id}'][selected]")

    restricted = authed_user(:editor, %{readable_types: ["post"]})
    lv = open_editor(ctx.conn, restricted, post)

    assert single_value(lv, "rd_hero") == [ctx.draft.id]

    assert has_element?(
             lv,
             "#{select("rd_hero")} option[value='#{ctx.draft.id}'][selected]",
             "Unavailable"
           )

    # Saving untouched keeps it.
    save(lv)
    assert stored(post, ctx.admin)["rd_hero"]["id"] == ctx.draft.id
  end

  test "a target full under max_sources is listed, disabled, and can't be chosen", ctx do
    field!(ctx.admin, "seat", %{max_sources: 1})
    full = page!("#{ctx.word} Full", ctx.admin, publish: true)

    CMS.create_post!(
      %{title: "Holder", slug: "rd-#{uniq()}", custom_fields: %{"seat" => full.id}},
      actor: ctx.admin
    )

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)

    assert has_element?(
             lv,
             "#{select("seat")} option[value='#{full.id}'][disabled]",
             "Full — 1 of 1 connected"
           )

    refute has_element?(lv, "#{select("seat")} option[value='#{ctx.published.id}'][disabled]")

    choose(lv, "seat", full.id)
    assert single_value(lv, "seat") == [""]
  end

  describe "a refused choice says why under the select (#4033)" do
    defp refusal(field), do: "#custom-field-#{field}-refusal"

    defp assert_refused(lv, field, reason) do
      assert has_element?(lv, "#{refusal(field)}[role=status] p", reason)
      # What tells the hook to put the browser's select back.
      assert has_element?(lv, ~s(#{select(field)}[data-refusals="1"]))
    end

    test "the record is full", ctx do
      field!(ctx.admin, "seat", %{max_sources: 1})

      CMS.create_post!(
        %{
          title: "Holder",
          slug: "rd-#{uniq()}",
          custom_fields: %{"seat" => ctx.published.id}
        },
        actor: ctx.admin
      )

      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      choose(lv, "seat", ctx.published.id)
      assert_refused(lv, "seat", "That record is full: 1 of 1 connected.")
      assert single_value(lv, "seat") == [""]

      choose(lv, "seat", ctx.draft.id)
      assert single_value(lv, "seat") == [ctx.draft.id]
      refute has_element?(lv, "#{refusal("seat")} p")
    end

    test "the record went away since the list was read", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      CMS.destroy_page!(ctx.draft, actor: ctx.admin)
      refresh(lv, "rd_hero")

      choose(lv, "rd_hero", ctx.draft.id)
      assert_refused(lv, "rd_hero", "That record is no longer one you can choose here.")
    end

    test "the list grew past the limit since", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      batch = "Batch#{uniq()}"
      for n <- 1..101, do: page!("#{batch} #{n}", ctx.admin)
      refresh(lv, "rd_hero")

      lv
      |> element("#custom-field-rd_hero")
      |> render_hook("ref_select", %{"_kiln_ref_pick" => %{"rd_hero" => ctx.draft.id}})

      assert has_element?(lv, refusal("rd_hero"), "There are now too many records to list")
    end

    test "the person may not change the field", ctx do
      post =
        CMS.update_post!(ctx.post, %{custom_fields: %{"rd_hero" => ctx.published.id}},
          actor: ctx.admin
        )

      editor = authed_user(:editor, %{field_grants: %{"post" => ["title"]}})
      lv = open_editor(ctx.conn, editor, post)

      # The browser's select is disabled; the event is what a page rendered
      # before the grant changed would send.
      choose(lv, "rd_hero", ctx.draft.id)
      render(lv)
      assert_refused(lv, "rd_hero", "Your role can see this field but not change it.")
      assert single_value(lv, "rd_hero") == [ctx.published.id]
    end

    test "the field is shared and this is a translation", ctx do
      field!(ctx.admin, "rd_shared", %{content_type: :page, localization: :shared})
      en = page!("#{ctx.word} Source", ctx.admin, publish: true)
      fr = KilnCMS.CMS.Translations.create_translation!(:page, en, "fr", actor: ctx.admin)
      {:ok, lv, _html} = ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/content/page/#{fr.id}")

      # A locked field draws no select; the event is a stale page's.
      lv
      |> element("#custom-field-rd_shared")
      |> render_hook("ref_select", %{"_kiln_ref_pick" => %{"rd_shared" => ctx.draft.id}})

      assert has_element?(lv, refusal("rd_shared"), "This field is shared between translations")
    end
  end

  test "over the limit, the picker searches instead and says why", ctx do
    batch = "Batch#{uniq()}"
    for n <- 1..101, do: page!("#{batch} #{n}", ctx.admin)

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)

    refute has_element?(lv, select("rd_hero"))
    assert has_element?(lv, "#custom-field-rd_hero-search[role=combobox]")

    assert has_element?(
             lv,
             "#custom-field-rd_hero-too-many",
             "Too many to list — search instead."
           )
  end

  test "Add new leaves the new record picked, and shown in the select", ctx do
    lv = open_editor(ctx.conn, ctx.admin, ctx.post)

    lv |> element("#custom-field-rd_hero-new-page") |> render_click()

    lv
    |> element("#custom-field-rd_hero-new-form-title")
    |> render_change(%{"_kiln_ref_new" => %{"rd_hero" => %{"title" => "#{ctx.word} Fresh"}}})

    lv |> element("#custom-field-rd_hero-new-form-submit") |> render_click()

    [created] = CMS.list_pages!(actor: ctx.admin, query: [filter: [title: "#{ctx.word} Fresh"]])
    assert single_value(lv, "rd_hero") == [created.id]

    assert has_element?(
             lv,
             "#{select("rd_hero")} option[value='#{created.id}'][selected]",
             "#{ctx.word} Fresh"
           )

    save(lv)
    assert stored(ctx.post, ctx.admin)["rd_hero"]["id"] == created.id
  end

  test "a row picked from the dropdown keeps its link inputs", ctx do
    field = field!(ctx.admin, "lead")

    CMS.create_field_definition!(
      %{link_of_id: field.id, name: "role", label: "Role", field_type: :string},
      actor: ctx.admin
    )

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)
    choose(lv, "lead", ctx.published.id)

    link = "#cf-ref-lead-#{ctx.published.id}-link-role"

    assert has_element?(
             lv,
             ~s(input#{link}[name="form[_kiln_ref_link][lead][#{ctx.published.id}][role]"])
           )

    lv
    |> form("#post-editor")
    |> render_submit(%{
      "form" => %{"_kiln_ref_link" => %{"lead" => %{ctx.published.id => %{"role" => "cover"}}}}
    })

    assert %{"id" => id, "link" => %{"role" => "cover"}} = stored(ctx.post, ctx.admin)["lead"]
    assert id == ctx.published.id
  end

  test "several target types: one group per type, keyed by type", ctx do
    field!(ctx.admin, "feature", %{target_type: nil, target_types: ["page", "post"]})
    other = CMS.create_post!(%{title: "#{ctx.word} Post", slug: "rd-#{uniq()}"}, actor: ctx.admin)

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)

    assert has_element?(
             lv,
             ~s(#{select("feature")} optgroup[label="Page"] option[value="page:#{ctx.published.id}"])
           )

    assert has_element?(
             lv,
             ~s(#{select("feature")} optgroup[label="Post"] option[value="post:#{other.id}"])
           )

    choose(lv, "feature", "post:#{other.id}")
    assert single_value(lv, "feature") == ["post:#{other.id}"]

    save(lv)
    assert %{"type" => "post", "id" => id} = stored(ctx.post, ctx.admin)["feature"]
    assert id == other.id
  end

  describe "the list is read again when the select takes focus (#2675)" do
    test "a record made after the editor opened shows up; a deleted one drops out", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      gone = ctx.published

      made = page!("#{ctx.word} Later", ctx.admin)
      CMS.destroy_page!(gone, actor: ctx.admin)

      # Not before the select is opened: nothing pushes the change.
      refute made.id in option_values(lv, "rd_hero")
      assert gone.id in option_values(lv, "rd_hero")

      refresh(lv, "rd_hero")

      values = option_values(lv, "rd_hero")
      assert made.id in values
      refute gone.id in values
      assert ctx.draft.id in values
    end

    test "a second focus right after the first reads nothing", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      refresh(lv, "rd_hero")

      made = page!("#{ctx.word} Later", ctx.admin)
      refresh(lv, "rd_hero")

      refute made.id in option_values(lv, "rd_hero")
    end

    test "the pick stays selected, and stays an option when its record is gone", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      choose(lv, "rd_hero", ctx.draft.id)

      page!("#{ctx.word} Later", ctx.admin)
      refresh(lv, "rd_hero")
      assert has_element?(lv, "#{select("rd_hero")} option[value='#{ctx.draft.id}'][selected]")

      # Gone from the list, the pick is still the value and still shown.
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      choose(lv, "rd_hero", ctx.draft.id)
      CMS.destroy_page!(ctx.draft, actor: ctx.admin)
      refresh(lv, "rd_hero")

      assert single_value(lv, "rd_hero") == [ctx.draft.id]
      assert has_element?(lv, "#{select("rd_hero")} option[value='#{ctx.draft.id}'][selected]")
      assert Enum.count(option_values(lv, "rd_hero"), &(&1 == ctx.draft.id)) == 1
    end

    test "past the limit on a re-read, the select becomes the search", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)
      assert has_element?(lv, select("rd_hero"))

      batch = "Batch#{uniq()}"
      for n <- 1..101, do: page!("#{batch} #{n}", ctx.admin)

      refresh(lv, "rd_hero")

      refute has_element?(lv, select("rd_hero"))
      assert has_element?(lv, "#custom-field-rd_hero-search[role=combobox]")
      assert has_element?(lv, "#custom-field-rd_hero-too-many", "Too many to list")
    end

    test "a malformed payload changes nothing", ctx do
      lv = open_editor(ctx.conn, ctx.admin, ctx.post)

      lv
      |> element("#custom-field-rd_hero")
      |> render_hook("ref_refresh", %{"junk" => [1, 2]})

      lv
      |> element("#custom-field-rd_hero")
      |> render_hook("ref_select", %{"_kiln_ref_pick" => %{"rd_hero" => %{"x" => "y"}}})

      assert has_element?(lv, select("rd_hero"))
    end
  end

  test "titles sort with case ignored, in the select and a merged search", ctx do
    lower =
      CMS.create_page!(%{title: "#{ctx.word} apple", slug: "rd-#{uniq()}"}, actor: ctx.admin)

    upper =
      CMS.create_page!(%{title: "#{ctx.word} Banana", slug: "rd-#{uniq()}"}, actor: ctx.admin)

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)
    values = option_values(lv, "rd_hero")
    assert index(values, lower.id) < index(values, upper.id)

    # Several target types merge in Elixir: the same order, by the same key.
    CMS.create_field_definition!(
      %{
        content_type: :post,
        name: "rd_any",
        label: "Any",
        field_type: :reference,
        target_types: ["page", "post"]
      },
      actor: ctx.admin
    )

    other =
      CMS.create_post!(%{title: "#{ctx.word} cherry", slug: "rd-#{uniq()}"}, actor: ctx.admin)

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)

    lv
    |> element("#custom-field-rd_any-search")
    |> render_change(%{"_kiln_ref_q" => %{"rd_any" => ctx.word}})

    ids =
      lv
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#custom-field-rd_any-listbox li[role=option]")
      |> LazyHTML.attribute("id")

    order =
      for record <- [lower, upper, other],
          do: index(ids, "custom-field-rd_any-opt-#{record.__struct__ |> type_of()}-#{record.id}")

    assert order == Enum.sort(order)
    refute nil in order
  end

  test "a field with no widget keeps the search", ctx do
    CMS.create_field_definition!(
      %{
        content_type: :post,
        name: "rd_plain",
        label: "Plain",
        field_type: :reference,
        target_type: "page"
      },
      actor: ctx.admin
    )

    lv = open_editor(ctx.conn, ctx.admin, ctx.post)
    assert has_element?(lv, "#custom-field-rd_plain-search")
    refute has_element?(lv, select("rd_plain"))
  end
end
