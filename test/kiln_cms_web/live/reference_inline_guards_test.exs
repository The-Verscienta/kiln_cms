defmodule KilnCMSWeb.ReferenceInlineGuardsTest do
  @moduledoc """
  What the parent editor does around record cards with unsaved edits beyond
  Save (#2283 follow-ups):

    * the draft autosave writes the parent only and leaves the cards dirty,
      and a stopped cascade gives a parent with text waiting its autosave
      back (#3251);
    * a version restore and the lost-update "Reload latest" are refused while
      a card is dirty (#3254);
    * the cap of `ReferenceInline.max_open/0` open cards is per form, across
      every `edit_inline` field (#3252);
    * around a running Save cascade: a parent conflict still says how many
      related records were saved (#3247), the autosave waits for it (#3248),
      a dirty row with no mounted card does not stall it (#3249), and the
      parent is written with the form as it is when the cards are done
      (#3250);
    * a refused dropdown change re-renders the select (#3253).
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"
  @cards_first "Save or discard the changes to the related records first."
  @cap "Close a record before opening another."

  defp authed_user(role) do
    email = "ref-grd-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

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

  defp field!(admin, name, extra \\ %{}) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :post,
          name: name,
          label: "Linked #{name}",
          field_type: :reference,
          target_type: "page",
          multiple: true,
          edit_inline: true
        },
        extra
      ),
      actor: admin
    )
  end

  defp post_with!(admin, fields) do
    custom_fields =
      Map.new(fields, fn {field, pages} ->
        {field, Enum.map(pages, &%{"id" => &1.id, "type" => "page"})}
      end)

    CMS.create_post!(
      %{title: "Host", slug: "rgd-#{uniq()}", custom_fields: custom_fields},
      actor: admin
    )
  end

  defp page!(admin, attrs \\ %{}) do
    CMS.create_page!(
      Map.merge(%{title: "Child #{uniq()}", slug: "rgc-#{uniq()}"}, attrs),
      actor: admin
    )
  end

  defp pages!(admin, n), do: for(_ <- 1..n, do: page!(admin))

  defp open_editor(conn, user, post) do
    {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/post/#{post.id}")
    lv
  end

  defp toggle(lv, field, page),
    do: lv |> element("#cf-ref-#{field}-#{page.id}-inline-toggle") |> render_click()

  defp open?(lv, field, page),
    do: has_element?(lv, "#cf-ref-#{field}-#{page.id}-inline-toggle[aria-expanded=true]")

  defp edit(lv, field, page, params) do
    lv
    |> element("#cf-ref-#{field}-#{page.id}-inline-title")
    |> render_change(%{"_kiln_inline" => %{field => %{page.id => params}}})
  end

  defp card_title(lv, field, page) do
    lv
    |> element("#cf-ref-#{field}-#{page.id}-inline-title")
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.attribute("value")
  end

  defp discard(lv, field, page),
    do: lv |> element("#cf-ref-#{field}-#{page.id} [data-inline-discard]") |> render_click()

  defp edit_parent(lv, title) do
    lv
    |> element("form[phx-change=validate]")
    |> render_change(%{"form" => %{"title" => title}})
  end

  # The cascade is a chain of messages (editor -> card -> editor).
  defp settle(lv, tries \\ 50) do
    if tries > 0 and assigns(lv).cascade != nil do
      Process.sleep(10)
      settle(lv, tries - 1)
    else
      render(lv)
    end
  end

  defp assigns(lv), do: :sys.get_state(lv.pid).socket.assigns

  defp title_of(page, admin), do: CMS.get_page!(page.id, actor: admin).title

  setup do
    %{admin: authed_user(:admin)}
  end

  # ── #3251 ──────────────────────────────────────────────────────────────────

  describe "the draft autosave with a dirty card (#3251)" do
    test "writes the parent only; the card stays dirty with its edits", ctx do
      field!(ctx.admin, "rgd_auto")
      a = page!(ctx.admin, %{title: "Child before"})
      post = post_with!(ctx.admin, %{"rgd_auto" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_auto", a)
      edit(lv, "rgd_auto", a, %{"title" => "Child typed"})
      edit_parent(lv, "Host autosaved")
      assert assigns(lv).save_state == :pending

      send(lv.pid, :autosave)
      render(lv)

      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host autosaved"
      assert title_of(a, ctx.admin) == "Child before"
      assert assigns(lv).inline_dirty == %{"rgd_auto" => {"reference-picker-rgd_auto", [a.id]}}
      assert card_title(lv, "rgd_auto", a) == ["Child typed"]
    end
  end

  describe "a stopped cascade and the parent's save state (#3251)" do
    test "text waiting for the autosave gets its timer back", ctx do
      field!(ctx.admin, "rgd_pend")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_pend" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_pend", a)
      edit(lv, "rgd_pend", a, %{"title" => ""})
      edit_parent(lv, "Host waiting")
      assert assigns(lv).save_state == :pending

      lv
      |> element(~s(button[phx-click="workflow"][phx-value-action="publish"]))
      |> render_click()

      assert settle(lv) =~ "this record was not saved"
      assert %{save_state: :pending, autosave_timer: timer, cascade: nil} = assigns(lv)
      assert is_reference(timer)

      # And the timer still saves the parent's text, as a keystroke's would.
      send(lv.pid, :autosave)
      render(lv)
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host waiting"
      assert assigns(lv).save_state == :saved
    end

    test "a parent with nothing waiting stays saved, with no timer", ctx do
      field!(ctx.admin, "rgd_clean")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_clean" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_clean", a)
      edit(lv, "rgd_clean", a, %{"title" => ""})

      lv
      |> element(~s(button[phx-click="workflow"][phx-value-action="publish"]))
      |> render_click()

      assert settle(lv) =~ "this record was not saved"
      assert %{save_state: :saved, autosave_timer: nil} = assigns(lv)
    end
  end

  describe "the live publish paths with a failing card (#3251)" do
    test "a failing card stops Publish changes", ctx do
      field!(ctx.admin, "rgd_pc")
      a = page!(ctx.admin, %{title: "Child kept"})

      post =
        ctx.admin
        |> post_with!(%{"rgd_pc" => [a]})
        |> then(&CMS.publish_post!(&1, %{}, actor: ctx.admin))

      CMS.save_post_working_copy!(post, %{working_title: "Next host"}, actor: ctx.admin)
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_pc", a)
      edit(lv, "rgd_pc", a, %{"title" => ""})

      render_click(lv, "workflow", %{"action" => "publish_changes"})

      assert settle(lv) =~ "this record was not saved"
      row = CMS.get_post!(post.id, actor: ctx.admin)
      assert row.title == "Host"
      assert row.working_title == "Next host"
      assert title_of(a, ctx.admin) == "Child kept"
      assert card_title(lv, "rgd_pc", a) == [""]
    end

    test "a failing card stops the lost-update panel's Publish", ctx do
      field!(ctx.admin, "rgd_cp")
      a = page!(ctx.admin, %{title: "Child kept"})

      post =
        ctx.admin
        |> post_with!(%{"rgd_cp" => [a]})
        |> then(&CMS.publish_post!(&1, %{}, actor: ctx.admin))

      CMS.save_post_working_copy!(post, %{working_title: "Next host"}, actor: ctx.admin)
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_cp", a)
      edit(lv, "rgd_cp", a, %{"title" => ""})

      :sys.replace_state(lv.pid, fn state ->
        state
        |> put_in([Access.key(:socket), Access.key(:assigns), :publish_conflicts], ["title"])
        |> put_in([Access.key(:socket), Access.key(:assigns), :conflict_choices], %{
          "title" => "mine"
        })
      end)

      render_click(lv, "conflict_publish", %{})

      assert settle(lv) =~ "this record was not saved"
      row = CMS.get_post!(post.id, actor: ctx.admin)
      assert row.title == "Host"
      assert row.working_title == "Next host"
      assert assigns(lv).inline_dirty == %{"rgd_cp" => {"reference-picker-rgd_cp", [a.id]}}
    end
  end

  # ── #3254 ──────────────────────────────────────────────────────────────────

  describe "version restore with a dirty card (#3254)" do
    defp restore_button(version_id),
      do: ~s{button[phx-click="restore"][phx-value-version_id="#{version_id}"]}

    defp first_version(post, admin) do
      CMS.list_post_versions!(actor: admin)
      |> Enum.filter(&(&1.version_source_id == post.id))
      |> Enum.min_by(& &1.version_inserted_at, DateTime)
    end

    defp post_with_history!(admin, field, pages) do
      post = post_with!(admin, %{field => pages})
      first = first_version(post, admin)
      post = CMS.update_post!(post, %{title: "Host revised"}, actor: admin)
      {post, first}
    end

    test "is refused, and the card keeps its edits", ctx do
      field!(ctx.admin, "rgd_rst")
      a = page!(ctx.admin)
      {post, first} = post_with_history!(ctx.admin, "rgd_rst", [a])
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_rst", a)
      edit(lv, "rgd_rst", a, %{"title" => "Typed in the card"})

      html = lv |> element(restore_button(first.id)) |> render_click()

      assert html =~ @cards_first
      refute has_element?(lv, "#restore-preview-dialog")

      # A confirm sent anyway (a preview drawn before the card was edited, or a
      # forged event) is refused the same way.
      html = render_click(lv, "confirm_restore", %{"version_id" => first.id})
      assert html =~ @cards_first

      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host revised"
      assert card_title(lv, "rgd_rst", a) == ["Typed in the card"]
      assert Map.has_key?(assigns(lv).inline_dirty, "rgd_rst")
    end

    test "goes ahead once the card is discarded; a clean open card stays open", ctx do
      field!(ctx.admin, "rgd_rst_ok")
      a = page!(ctx.admin)
      {post, first} = post_with_history!(ctx.admin, "rgd_rst_ok", [a])
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_rst_ok", a)
      edit(lv, "rgd_rst_ok", a, %{"title" => "Thrown away"})
      discard(lv, "rgd_rst_ok", a)

      lv |> element(restore_button(first.id)) |> render_click()
      html = lv |> element("#confirm-restore") |> render_click()

      assert html =~ "Restored that version."
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host"
      # The restored version holds the same reference, so its card is kept
      # open, showing the record as stored.
      assert open?(lv, "rgd_rst_ok", a)
      assert card_title(lv, "rgd_rst_ok", a) == [a.title]
    end
  end

  describe "the lost-update reload with a dirty card (#3254)" do
    defp conflicted!(ctx, field, pages) do
      post = post_with!(ctx.admin, %{field => pages})
      lv = open_editor(build_conn(), ctx.admin, post)

      CMS.update_post!(CMS.get_post!(post.id, actor: ctx.admin), %{title: "Theirs"},
        actor: ctx.admin
      )

      lv |> form("#post-editor", form: %{title: "Mine"}) |> render_submit()
      assert assigns(lv).conflict
      {post, lv}
    end

    defp reload_latest(lv),
      do: lv |> element("#edit-conflict button", "Reload latest") |> render_click()

    test "is refused, and the card keeps its edits", ctx do
      field!(ctx.admin, "rgd_rl")
      a = page!(ctx.admin)
      {_post, lv} = conflicted!(ctx, "rgd_rl", [a])

      toggle(lv, "rgd_rl", a)
      edit(lv, "rgd_rl", a, %{"title" => "Typed in the card"})

      assert reload_latest(lv) =~ @cards_first
      assert assigns(lv).conflict
      assert card_title(lv, "rgd_rl", a) == ["Typed in the card"]
    end

    test "goes ahead once the card is saved; a clean open card stays open", ctx do
      field!(ctx.admin, "rgd_rl_ok")
      a = page!(ctx.admin)
      {_post, lv} = conflicted!(ctx, "rgd_rl_ok", [a])

      toggle(lv, "rgd_rl_ok", a)
      edit(lv, "rgd_rl_ok", a, %{"title" => "Card saved"})
      lv |> element("#cf-ref-rgd_rl_ok-#{a.id}-inline-save") |> render_click()
      assert title_of(a, ctx.admin) == "Card saved"

      html = reload_latest(lv)

      assert html =~ "Reloaded the latest version."
      refute assigns(lv).conflict
      assert open?(lv, "rgd_rl_ok", a)
      assert card_title(lv, "rgd_rl_ok", a) == ["Card saved"]
    end
  end

  # ── #3252 ──────────────────────────────────────────────────────────────────

  describe "the open-card cap across fields (#3252)" do
    test "6 open in one field and 4 in another: an 11th in either is refused", ctx do
      field!(ctx.admin, "rgd_cap_a")
      field!(ctx.admin, "rgd_cap_b")
      as = pages!(ctx.admin, 7)
      bs = pages!(ctx.admin, 5)
      post = post_with!(ctx.admin, %{"rgd_cap_a" => as, "rgd_cap_b" => bs})
      lv = open_editor(build_conn(), ctx.admin, post)

      for page <- Enum.take(as, 6), do: toggle(lv, "rgd_cap_a", page)
      for page <- Enum.take(bs, 4), do: toggle(lv, "rgd_cap_b", page)

      assert assigns(lv).inline_open == %{
               "reference-picker-rgd_cap_a" => 6,
               "reference-picker-rgd_cap_b" => 4
             }

      assert toggle(lv, "rgd_cap_a", List.last(as)) =~ @cap
      refute open?(lv, "rgd_cap_a", List.last(as))

      assert toggle(lv, "rgd_cap_b", List.last(bs)) =~ @cap
      refute open?(lv, "rgd_cap_b", List.last(bs))
    end

    test "closing a card in one field lets the other field open one", ctx do
      field!(ctx.admin, "rgd_cls_a")
      field!(ctx.admin, "rgd_cls_b")
      as = pages!(ctx.admin, 6)
      bs = pages!(ctx.admin, 5)
      post = post_with!(ctx.admin, %{"rgd_cls_a" => as, "rgd_cls_b" => bs})
      lv = open_editor(build_conn(), ctx.admin, post)

      for page <- as, do: toggle(lv, "rgd_cls_a", page)
      for page <- Enum.take(bs, 4), do: toggle(lv, "rgd_cls_b", page)
      toggle(lv, "rgd_cls_b", List.last(bs))
      refute open?(lv, "rgd_cls_b", List.last(bs))

      toggle(lv, "rgd_cls_a", hd(as))
      refute open?(lv, "rgd_cls_a", hd(as))

      toggle(lv, "rgd_cls_b", List.last(bs))
      assert open?(lv, "rgd_cls_b", List.last(bs))
    end

    test "a picker no longer on the form stops counting", ctx do
      field!(ctx.admin, "rgd_gone")
      as = pages!(ctx.admin, 2)
      post = post_with!(ctx.admin, %{"rgd_gone" => as})
      lv = open_editor(build_conn(), ctx.admin, post)

      # Ten cards reported by a field that has since left the type.
      send(
        lv.pid,
        {KilnCMSWeb.ContentEditor.ReferencePicker,
         {:inline_open, "reference-picker-rgd_retired", Enum.map(1..10, &"card-#{&1}")}}
      )

      toggle(lv, "rgd_gone", hd(as))
      assert open?(lv, "rgd_gone", hd(as))
    end

    test "a picker whose cards all close drops its count", ctx do
      field!(ctx.admin, "rgd_drop")
      as = pages!(ctx.admin, 2)
      post = post_with!(ctx.admin, %{"rgd_drop" => as})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_drop", hd(as))
      assert assigns(lv).inline_open == %{"reference-picker-rgd_drop" => 1}

      toggle(lv, "rgd_drop", hd(as))
      assert assigns(lv).inline_open == %{}
    end

    test "a record created from a field does not open its card past the cap", ctx do
      field!(ctx.admin, "rgd_full")
      field!(ctx.admin, "rgd_new")
      as = pages!(ctx.admin, 10)
      post = post_with!(ctx.admin, %{"rgd_full" => as, "rgd_new" => []})
      lv = open_editor(build_conn(), ctx.admin, post)

      for page <- as, do: toggle(lv, "rgd_full", page)

      lv |> element("#custom-field-rgd_new") |> render_hook("ref_new", %{"type" => "page"})

      lv
      |> element("#custom-field-rgd_new-new-form-title")
      |> render_change(%{"_kiln_ref_new" => %{"rgd_new" => %{"title" => "Fresh #{uniq()}"}}})

      lv |> element("#custom-field-rgd_new-new-form-submit") |> render_click()

      ids = Enum.map(as, & &1.id)
      [created] = Enum.reject(CMS.list_pages!(actor: ctx.admin), &(&1.id in ids))
      assert has_element?(lv, "#cf-ref-rgd_new-#{created.id}-inline-toggle")
      refute open?(lv, "rgd_new", created)
    end
  end

  # ── #3247 – #3250: around a running cascade ───────────────────────────────

  # A cascade the editor started and whose card has not answered yet: the
  # test answers for it with `answer/3`.
  defp running_cascade!(lv, then) do
    ref = make_ref()

    :sys.replace_state(lv.pid, fn state ->
      put_in(state, [Access.key(:socket), Access.key(:assigns), :cascade], %{
        ref: ref,
        queue: [],
        saved: 0,
        then: then,
        step: 1,
        typed: nil
      })
    end)

    ref
  end

  defp answer(lv, ref, page) do
    send(
      lv.pid,
      {KilnCMSWeb.ContentEditor.ReferenceInline, {:cascade, ref, page.id, :ok, page.title}}
    )

    settle(lv)
  end

  defp error_flash(lv), do: Phoenix.Flash.get(assigns(lv).flash, :error)

  describe "a parent conflict after the cards saved (#3247)" do
    test "the conflict says how many related records were saved", ctx do
      field!(ctx.admin, "rgd_conf")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_conf" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_conf", a)
      edit(lv, "rgd_conf", a, %{"title" => "Kept"})

      CMS.update_post!(CMS.get_post!(post.id, actor: ctx.admin), %{title: "Theirs"},
        actor: ctx.admin
      )

      lv |> form("#post-editor", form: %{title: "Mine"}) |> render_submit()
      html = settle(lv)

      assert title_of(a, ctx.admin) == "Kept"
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Theirs"
      assert assigns(lv).conflict
      assert error_flash(lv) =~ "This content changed elsewhere."
      assert error_flash(lv) =~ "Also saved 1 related record."
      assert html =~ "Also saved 1 related record."
    end

    test "a stop with nothing saved yet adds no note", ctx do
      field!(ctx.admin, "rgd_conf0")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_conf0" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_conf0", a)
      edit(lv, "rgd_conf0", a, %{"title" => ""})
      lv |> form("#post-editor", form: %{title: "Mine"}) |> render_submit()
      settle(lv)

      assert error_flash(lv) =~ "this record was not saved"
      refute error_flash(lv) =~ "Also saved"
    end
  end

  describe "the autosave during a cascade (#3248)" do
    test "waits: the parent is not written, and a stop gives the timer back", ctx do
      field!(ctx.admin, "rgd_wait")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_wait" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_wait", a)
      edit(lv, "rgd_wait", a, %{"title" => "Card typed"})
      ref = running_cascade!(lv, {:workflow, "publish"})

      edit_parent(lv, "Host mid-cascade")
      assert assigns(lv).save_state == :pending

      send(lv.pid, :autosave)
      render(lv)

      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host"
      assert %{save_state: :pending, autosave_timer: nil} = assigns(lv)

      send(lv.pid, {:cascade_timeout, ref, 1})
      render(lv)

      assert %{save_state: :pending, autosave_timer: timer, cascade: nil} = assigns(lv)
      assert is_reference(timer)
    end
  end

  describe "a dirty row with no mounted card (#3249)" do
    test "is dropped, and Save writes the parent at once", ctx do
      field!(ctx.admin, "rgd_ghost")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_ghost" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      # A dirty report for a card that is not open (it went between the
      # report and the Save).
      send(
        lv.pid,
        {KilnCMSWeb.ContentEditor.ReferencePicker,
         {:inline_dirty, "rgd_ghost", "reference-picker-rgd_ghost", [a.id]}}
      )

      render(lv)
      assert assigns(lv).inline_dirty != %{}

      lv |> form("#post-editor", form: %{title: "Host at once"}) |> render_submit()

      assert assigns(lv).cascade == nil
      assert assigns(lv).inline_dirty == %{}
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host at once"
    end

    test "an open dirty card is still saved first", ctx do
      field!(ctx.admin, "rgd_ghost2")
      a = page!(ctx.admin)
      b = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_ghost2" => [a, b]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_ghost2", a)
      edit(lv, "rgd_ghost2", a, %{"title" => "A saved"})

      # And a stray report for b, whose card is closed, alongside it.
      send(
        lv.pid,
        {KilnCMSWeb.ContentEditor.ReferencePicker,
         {:inline_dirty, "rgd_ghost2", "reference-picker-rgd_ghost2", [a.id, b.id]}}
      )

      lv |> form("#post-editor", form: %{title: "Host after A"}) |> render_submit()
      html = settle(lv)

      assert title_of(a, ctx.admin) == "A saved"
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host after A"
      assert html =~ "Also saved 1 related record."
      assert assigns(lv).inline_dirty == %{}
    end
  end

  describe "the parent's write after the cascade (#3250)" do
    test "uses what was typed while the cards saved, not the click's params", ctx do
      field!(ctx.admin, "rgd_late")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_late" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_late", a)
      edit(lv, "rgd_late", a, %{"title" => "Card typed"})
      ref = running_cascade!(lv, {:save, %{}})

      # A Save while the cascade runs is the newer click: it replaces the
      # params the parent will be written with.
      lv |> form("#post-editor", form: %{title: "Clicked"}) |> render_submit()
      assert {:save, %{"title" => "Clicked"}} = assigns(lv).cascade.then

      # Then the person types on while the card saves.
      lv |> form("#post-editor", form: %{title: "Typed after"}) |> render_change()

      html = answer(lv, ref, a)

      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Typed after"
      assert html =~ "Also saved 1 related record."
      assert assigns(lv).cascade == nil
    end

    test "with nothing typed, the click's params are written", ctx do
      field!(ctx.admin, "rgd_late0")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_late0" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      ref = running_cascade!(lv, {:save, %{}})
      lv |> form("#post-editor", form: %{title: "Clicked only"}) |> render_submit()
      answer(lv, ref, a)

      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Clicked only"
    end

    test "a workflow step during a cascade says so instead of doing nothing", ctx do
      field!(ctx.admin, "rgd_busy")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_busy" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      running_cascade!(lv, {:save, %{}})

      html =
        lv
        |> element(~s(button[phx-click="workflow"][phx-value-action="publish"]))
        |> render_click()

      assert html =~ "Still saving the related records."
      assert CMS.get_post!(post.id, actor: ctx.admin).state == :draft
      assert {:save, %{}} = assigns(lv).cascade.then
    end
  end

  # ── #3253 ──────────────────────────────────────────────────────────────────

  @pick_select "#custom-field-rgd_pick-select"

  describe "a refused dropdown change (#3253)" do
    setup ctx do
      field!(ctx.admin, "rgd_pick", %{multiple: false, widget: "dropdown"})
      a = page!(ctx.admin)
      b = page!(ctx.admin)

      post =
        CMS.create_post!(
          %{
            title: "Host",
            slug: "rgd-#{uniq()}",
            custom_fields: %{"rgd_pick" => %{"id" => a.id, "type" => "page"}}
          },
          actor: ctx.admin
        )

      %{a: a, b: b, post: post}
    end

    test "re-renders the select on the option it still holds", ctx do
      lv = open_editor(build_conn(), ctx.admin, ctx.post)
      toggle(lv, "rgd_pick", ctx.a)
      edit(lv, "rgd_pick", ctx.a, %{"title" => "Unsaved"})

      assert has_element?(lv, ~s(#{@pick_select}[data-refusals="0"]))

      html =
        lv
        |> element(@pick_select)
        |> render_change(%{"_kiln_ref_pick" => %{"rgd_pick" => ctx.b.id}})

      assert html =~ "Save or discard the changes to this record before removing it."
      # The changed count is what tells the `ReferencePicker` hook to put the
      # focused select back on `data-current` (#3792); a patch alone doesn't.
      assert has_element?(lv, ~s(#{@pick_select}[data-refusals="1"]))
      assert has_element?(lv, ~s(#{@pick_select}[data-current="#{ctx.a.id}"]))
      assert has_element?(lv, ~s(#{@pick_select} option[value="#{ctx.a.id}"][selected]))
      refute has_element?(lv, ~s(#{@pick_select} option[value="#{ctx.b.id}"][selected]))
    end

    test "the refused option the select posted is ignored by the next change and Save",
         ctx do
      lv = open_editor(build_conn(), ctx.admin, ctx.post)
      toggle(lv, "rgd_pick", ctx.a)
      edit(lv, "rgd_pick", ctx.a, %{"title" => "Unsaved"})

      lv
      |> element(@pick_select)
      |> render_change(%{"_kiln_ref_pick" => %{"rgd_pick" => ctx.b.id}})

      # The editor form's next change carries the select's stray value too.
      lv
      |> form("#post-editor", form: %{title: "Host next"})
      |> render_change(%{"_kiln_ref_pick" => %{"rgd_pick" => ctx.b.id}})

      lv |> form("#post-editor") |> render_submit()
      settle(lv)

      stored = CMS.get_post!(ctx.post.id, actor: ctx.admin).custom_fields["rgd_pick"]
      assert stored["id"] == ctx.a.id
      assert title_of(ctx.a, ctx.admin) == "Unsaved"
    end
  end
end
