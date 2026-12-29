defmodule KilnCMSWeb.ReferenceInlineGuardsTest do
  @moduledoc """
  What the parent editor does around record cards with unsaved edits beyond
  Save (#2283 follow-ups):

    * the draft autosave writes the parent only and leaves the cards dirty,
      and a stopped cascade gives a parent with text waiting its autosave
      back (#3251);
    * a version restore and the lost-update "Reload latest" go ahead when
      every dirty card's row survives them, and are refused, naming the
      fields, when one would go (#3254, #3770);
    * a Save stopped by a card in a hidden field names the field and offers
      to discard that card's edits (#3770);
    * a lock takeover, a publish by a peer, and this session's own writes that
      do not take the lock keep a dirty card too (#3771);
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
  defp settle(lv) do
    KilnCMS.Test.Eventually.eventually(fn -> is_nil(assigns(lv).cascade) end,
      message: "inline save cascade did not finish"
    )

    render(lv)
  end

  defp assigns(lv), do: :sys.get_state(lv.pid).socket.assigns

  defp refs(pages), do: Enum.map(pages, &%{"id" => &1.id, "type" => "page"})

  # A peer's save of the reference field, over the row as it is now.
  defp set_refs!(post, field, pages, admin) do
    CMS.update_post!(
      CMS.get_post!(post.id, actor: admin),
      %{custom_fields: %{field => refs(pages)}},
      actor: admin
    )
  end

  defp ref_ids(post, field, admin),
    do: Enum.map(CMS.get_post!(post.id, actor: admin).custom_fields[field], & &1["id"])

  # The cards answer through their picker, so the strip follows a message or
  # two later.
  defp discard_notice(lv) do
    lv |> element("#card-notice button", "Discard those changes") |> render_click()
    render(lv)
  end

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

    # A post whose first version lists only `b`, and which lists both now.
    defp post_gaining_row!(admin, field, a, b) do
      post = post_with!(admin, %{field => [b]})
      first = first_version(post, admin)
      {set_refs!(post, field, [b, a], admin), first}
    end

    test "goes ahead when the card's row survives, and the card keeps its edits", ctx do
      field!(ctx.admin, "rgd_rst")
      a = page!(ctx.admin)
      {post, first} = post_with_history!(ctx.admin, "rgd_rst", [a])
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_rst", a)
      edit(lv, "rgd_rst", a, %{"title" => "Typed in the card"})

      lv |> element(restore_button(first.id)) |> render_click()
      html = lv |> element("#confirm-restore") |> render_click()

      assert html =~ "Restored that version."
      refute has_element?(lv, "#card-notice")
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host"
      assert card_title(lv, "rgd_rst", a) == ["Typed in the card"]
      assert Map.has_key?(assigns(lv).inline_dirty, "rgd_rst")
    end

    test "is refused when the row would go, and goes ahead after Discard", ctx do
      field!(ctx.admin, "rgd_rst_gone")
      {a, b} = {page!(ctx.admin), page!(ctx.admin)}
      {post, first} = post_gaining_row!(ctx.admin, "rgd_rst_gone", a, b)
      lv = open_editor(build_conn(), ctx.admin, post)

      for page <- [a, b] do
        toggle(lv, "rgd_rst_gone", page)
        edit(lv, "rgd_rst_gone", page, %{"title" => "Typed in #{page.id}"})
      end

      html = lv |> element(restore_button(first.id)) |> render_click()

      assert html =~ @cards_first
      refute has_element?(lv, "#restore-preview-dialog")
      assert has_element?(lv, ~s(#card-notice[role="alert"]), "Linked rgd_rst_gone")
      assert card_title(lv, "rgd_rst_gone", a) == ["Typed in #{a.id}"]

      discard_notice(lv)

      # Only the card that would have gone is discarded.
      refute has_element?(lv, "#card-notice")
      assert card_title(lv, "rgd_rst_gone", a) == [a.title]
      assert card_title(lv, "rgd_rst_gone", b) == ["Typed in #{b.id}"]

      lv |> element(restore_button(first.id)) |> render_click()
      assert lv |> element("#confirm-restore") |> render_click() =~ "Restored that version."
      refute has_element?(lv, "#cf-ref-rgd_rst_gone-#{a.id}")
      assert card_title(lv, "rgd_rst_gone", b) == ["Typed in #{b.id}"]
    end

    test "a card edited after the preview stops the confirm", ctx do
      field!(ctx.admin, "rgd_rst_late")
      {a, b} = {page!(ctx.admin), page!(ctx.admin)}
      {post, first} = post_gaining_row!(ctx.admin, "rgd_rst_late", a, b)
      lv = open_editor(build_conn(), ctx.admin, post)
      toggle(lv, "rgd_rst_late", a)

      lv |> element(restore_button(first.id)) |> render_click()
      assert has_element?(lv, "#restore-preview-dialog")
      edit(lv, "rgd_rst_late", a, %{"title" => "Typed late"})

      html = render_click(lv, "confirm_restore", %{"version_id" => first.id})

      assert html =~ @cards_first
      refute has_element?(lv, "#restore-preview-dialog")
      assert has_element?(lv, "#card-notice", "Linked rgd_rst_late")
      assert ref_ids(post, "rgd_rst_late", ctx.admin) == [b.id, a.id]
      assert card_title(lv, "rgd_rst_late", a) == ["Typed late"]
    end

    test "is refused while a Save cascade runs", ctx do
      field!(ctx.admin, "rgd_rst_casc")
      a = page!(ctx.admin)
      {post, first} = post_with_history!(ctx.admin, "rgd_rst_casc", [a])
      lv = open_editor(build_conn(), ctx.admin, post)
      running_cascade!(lv, {:save, %{}})

      html = render_click(lv, "restore", %{"version_id" => first.id})

      assert html =~ "Still saving the related records."
      refute has_element?(lv, "#restore-preview-dialog")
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

    test "goes ahead when the card's row survives, and the card keeps its edits", ctx do
      field!(ctx.admin, "rgd_rl")
      a = page!(ctx.admin)
      {_post, lv} = conflicted!(ctx, "rgd_rl", [a])

      toggle(lv, "rgd_rl", a)
      edit(lv, "rgd_rl", a, %{"title" => "Typed in the card"})

      assert reload_latest(lv) =~ "Reloaded the latest version."
      refute assigns(lv).conflict
      assert has_element?(lv, ~s(input[name="form[title]"][value="Theirs"]))
      assert card_title(lv, "rgd_rl", a) == ["Typed in the card"]
      assert Map.has_key?(assigns(lv).inline_dirty, "rgd_rl")
    end

    test "is refused when the row went, and goes ahead after Discard", ctx do
      field!(ctx.admin, "rgd_rl_gone")
      a = page!(ctx.admin)
      {post, lv} = conflicted!(ctx, "rgd_rl_gone", [a])
      set_refs!(post, "rgd_rl_gone", [], ctx.admin)

      toggle(lv, "rgd_rl_gone", a)
      edit(lv, "rgd_rl_gone", a, %{"title" => "Typed in the card"})

      assert reload_latest(lv) =~ @cards_first
      assert assigns(lv).conflict
      assert has_element?(lv, "#card-notice", "Linked rgd_rl_gone")
      assert card_title(lv, "rgd_rl_gone", a) == ["Typed in the card"]

      discard_notice(lv)
      assert reload_latest(lv) =~ "Reloaded the latest version."
      refute has_element?(lv, "#cf-ref-rgd_rl_gone-#{a.id}")
      assert title_of(a, ctx.admin) == a.title
    end

    test "is refused while a Save cascade runs", ctx do
      field!(ctx.admin, "rgd_rl_casc")
      a = page!(ctx.admin)
      {_post, lv} = conflicted!(ctx, "rgd_rl_casc", [a])
      running_cascade!(lv, {:save, %{}})

      assert reload_latest(lv) =~ "Still saving the related records."
      assert assigns(lv).conflict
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

  # ── #3770: a card nobody can see ───────────────────────────────────────────

  describe "a dirty card in a field its condition hides (#3770)" do
    # `field` shows only while `switch` is "on".
    defp hideable!(admin, field) do
      switch = "#{field}_sw"

      CMS.create_field_definition!(
        %{content_type: :post, name: switch, label: "Switch", field_type: :string},
        actor: admin
      )

      field!(admin, field, %{
        visible_when: %{"field" => switch, "op" => "eq", "value" => "on"}
      })

      switch
    end

    defp hideable_post!(admin, field, pages) do
      switch = hideable!(admin, field)

      post =
        CMS.create_post!(
          %{
            title: "Host",
            slug: "rgd-#{uniq()}",
            custom_fields: %{field => refs(pages), switch => "on"}
          },
          actor: admin
        )

      {post, switch}
    end

    defp hide(lv, switch) do
      lv
      |> form("#post-editor")
      |> render_change(%{"form" => %{"custom_fields" => %{switch => "off"}}})
    end

    defp hidden?(lv, field), do: has_element?(lv, ~s(#cf-cond-#{field}[aria-hidden="true"]))

    test "does not stop a restore that keeps its row", ctx do
      a = page!(ctx.admin)
      {post, switch} = hideable_post!(ctx.admin, "rgd_hid", [a])
      first = first_version(post, ctx.admin)
      post = CMS.update_post!(post, %{title: "Host revised"}, actor: ctx.admin)
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_hid", a)
      edit(lv, "rgd_hid", a, %{"title" => "Typed, then hidden"})
      hide(lv, switch)
      assert hidden?(lv, "rgd_hid")

      lv |> element(restore_button(first.id)) |> render_click()
      assert lv |> element("#confirm-restore") |> render_click() =~ "Restored that version."

      refute hidden?(lv, "rgd_hid")
      assert card_title(lv, "rgd_hid", a) == ["Typed, then hidden"]
    end

    test "stops a restore that drops its row, by the field's name", ctx do
      a = page!(ctx.admin)
      {post, switch} = hideable_post!(ctx.admin, "rgd_hid_gone", [])
      first = first_version(post, ctx.admin)
      post = set_refs!(post, "rgd_hid_gone", [a], ctx.admin)
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_hid_gone", a)
      edit(lv, "rgd_hid_gone", a, %{"title" => "Typed, then hidden"})
      hide(lv, switch)
      assert hidden?(lv, "rgd_hid_gone")

      lv |> element(restore_button(first.id)) |> render_click()
      assert has_element?(lv, "#card-notice", "Linked rgd_hid_gone")

      discard_notice(lv)
      lv |> element(restore_button(first.id)) |> render_click()
      assert lv |> element("#confirm-restore") |> render_click() =~ "Restored that version."
    end

    test "an invalid one: Save names the field, and Discard lets it through", ctx do
      a = page!(ctx.admin, %{title: "Child before"})
      {post, switch} = hideable_post!(ctx.admin, "rgd_hid_bad", [a])
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_hid_bad", a)
      edit(lv, "rgd_hid_bad", a, %{"title" => ""})
      hide(lv, switch)

      lv |> form("#post-editor", form: %{title: "Host saved"}) |> render_submit()
      settle(lv)

      assert error_flash(lv) =~ "“Linked rgd_hid_bad”, which is hidden right now"
      refute error_flash(lv) =~ "below"
      assert has_element?(lv, "#card-notice", "Linked rgd_hid_bad")
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host"

      discard_notice(lv)
      refute has_element?(lv, "#card-notice")

      lv |> form("#post-editor", form: %{title: "Host saved"}) |> render_submit()
      settle(lv)
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host saved"
      assert title_of(a, ctx.admin) == "Child before"
    end

    test "one changed elsewhere is read again by Discard", ctx do
      a = page!(ctx.admin)
      {post, switch} = hideable_post!(ctx.admin, "rgd_hid_old", [a])
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_hid_old", a)
      edit(lv, "rgd_hid_old", a, %{"title" => "Mine"})
      CMS.update_page!(a, %{title: "Theirs"}, actor: ctx.admin)
      hide(lv, switch)

      render_click(lv, "workflow", %{"action" => "publish"})
      settle(lv)
      assert error_flash(lv) =~ "couldn't save" or error_flash(lv) =~ "Couldn't save"
      assert has_element?(lv, "#card-notice", "Linked rgd_hid_old")

      discard_notice(lv)
      refute has_element?(lv, "#card-notice")
      assert card_title(lv, "rgd_hid_old", a) == ["Theirs"]
      assert assigns(lv).inline_dirty == %{}
    end

    test "a card in sight still says to fix it below, with no strip", ctx do
      a = page!(ctx.admin)
      {post, _switch} = hideable_post!(ctx.admin, "rgd_hid_seen", [a])
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_hid_seen", a)
      edit(lv, "rgd_hid_seen", a, %{"title" => ""})
      lv |> form("#post-editor", form: %{title: "Mine"}) |> render_submit()
      settle(lv)

      assert error_flash(lv) =~ "Fix it below"
      assert error_flash(lv) =~ "It is in “"
      refute has_element?(lv, "#card-notice")
    end
  end

  describe "the card notice (#3770)" do
    test "forged discard and dismiss events with no notice do nothing", ctx do
      field!(ctx.admin, "rgd_forge")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_forge" => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)

      toggle(lv, "rgd_forge", a)
      edit(lv, "rgd_forge", a, %{"title" => "Kept"})

      render_click(lv, "discard_notice_cards", %{
        "id" => "reference-picker-rgd_forge",
        "key" => a.id
      })

      render_click(lv, "dismiss_card_notice", %{})
      render(lv)

      assert card_title(lv, "rgd_forge", a) == ["Kept"]
      assert Map.has_key?(assigns(lv).inline_dirty, "rgd_forge")
    end

    test "goes when its card is saved, and can be dismissed", ctx do
      field!(ctx.admin, "rgd_strip")
      a = page!(ctx.admin)
      {post, lv} = conflicted!(ctx, "rgd_strip", [a])
      set_refs!(post, "rgd_strip", [], ctx.admin)
      toggle(lv, "rgd_strip", a)
      edit(lv, "rgd_strip", a, %{"title" => "Card saved"})

      reload_latest(lv)
      lv |> element("#card-notice button", "Dismiss") |> render_click()
      refute has_element?(lv, "#card-notice")
      assert card_title(lv, "rgd_strip", a) == ["Card saved"]

      reload_latest(lv)
      assert has_element?(lv, "#card-notice")
      lv |> element("#cf-ref-rgd_strip-#{a.id}-inline-save") |> render_click()
      render(lv)
      refute has_element?(lv, "#card-notice")
      assert title_of(a, ctx.admin) == "Card saved"
    end
  end

  # ── #3771: data this session did not ask for ───────────────────────────────

  describe "a lock takeover with a dirty card (#3771)" do
    defp grant(lv, post) do
      send(lv.pid, {:lock_granted, "editing:post:#{post.id}", "title"})
      render(lv)
      assert_push_event(lv, "lock_granted", %{field: "title"}, 0)
    end

    defp carded!(ctx, field) do
      field!(ctx.admin, field)
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{field => [a]})
      lv = open_editor(build_conn(), ctx.admin, post)
      toggle(lv, field, a)
      edit(lv, field, a, %{"title" => "Typed in the card"})
      {post, a, lv}
    end

    test "reloads when the row survives, and the card keeps its edits", ctx do
      {post, a, lv} = carded!(ctx, "rgd_tk")

      CMS.update_post!(CMS.get_post!(post.id, actor: ctx.admin), %{title: "Flushed"},
        actor: ctx.admin
      )

      grant(lv, post)

      assert has_element?(lv, ~s(input[name="form[title]"][value="Flushed"]))
      refute assigns(lv).conflict
      assert card_title(lv, "rgd_tk", a) == ["Typed in the card"]
    end

    test "keeps the form and says so when the row went; Reload works after", ctx do
      {post, a, lv} = carded!(ctx, "rgd_tk_gone")
      set_refs!(post, "rgd_tk_gone", [], ctx.admin)

      grant(lv, post)

      assert card_title(lv, "rgd_tk_gone", a) == ["Typed in the card"]
      assert has_element?(lv, "#edit-conflict")
      assert has_element?(lv, "#card-notice", "Linked rgd_tk_gone")

      discard_notice(lv)
      assert reload_latest(lv) =~ "Reloaded the latest version."
      refute has_element?(lv, "#edit-conflict")
      refute has_element?(lv, "#cf-ref-rgd_tk_gone-#{a.id}")
    end

    test "during a cascade the record is not reloaded, and its write is refused", ctx do
      {post, a, lv} = carded!(ctx, "rgd_tk_casc")
      ref = running_cascade!(lv, {:save, %{"title" => "Clicked"}})

      CMS.update_post!(CMS.get_post!(post.id, actor: ctx.admin), %{title: "Flushed"},
        actor: ctx.admin
      )

      grant(lv, post)
      assert has_element?(lv, "#edit-conflict")

      answer(lv, ref, a)
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Flushed"
      assert has_element?(lv, "#edit-conflict")
    end

    test "a live document keeps a row only its unsaved Settings list", ctx do
      field!(ctx.admin, "rgd_tk_own")
      a = page!(ctx.admin)

      post =
        ctx.admin
        |> post_with!(%{"rgd_tk_own" => []})
        |> then(&CMS.publish_post!(&1, %{}, actor: ctx.admin))

      lv = open_editor(build_conn(), ctx.admin, post)
      send(lv.pid, {KilnCMSWeb.ContentEditor.ReferencePicker, {:add, "rgd_tk_own", a.id}})
      render(lv)
      toggle(lv, "rgd_tk_own", a)
      edit(lv, "rgd_tk_own", a, %{"title" => "Typed in the card"})
      assert assigns(lv).settings_dirty?

      CMS.save_post_working_copy!(
        CMS.get_post!(post.id, actor: ctx.admin),
        %{working_title: "Flushed"},
        actor: ctx.admin
      )

      grant(lv, post)

      refute has_element?(lv, "#edit-conflict")
      assert has_element?(lv, ~s(input[name="form[title]"][value="Flushed"]))
      assert card_title(lv, "rgd_tk_own", a) == ["Typed in the card"]
      assert assigns(lv).settings_dirty?
    end
  end

  describe "a publish by a collaborator with a dirty card (#3771)" do
    test "keeps the form and the card when the row went", ctx do
      {post, a, lv} = carded!(ctx, "rgd_pub")
      post = set_refs!(post, "rgd_pub", [], ctx.admin)
      CMS.publish_post!(post, %{}, actor: ctx.admin)

      # Once per rich-text block.
      for _ <- 1..2, do: render_hook(lv, "collab_published", %{})

      assert card_title(lv, "rgd_pub", a) == ["Typed in the card"]
      assert has_element?(lv, "#edit-conflict")
      assert has_element?(lv, "#card-notice", "Linked rgd_pub")

      discard_notice(lv)
      assert reload_latest(lv) =~ "Reloaded the latest version."
      assert assigns(lv).record.state == :published
    end

    test "takes the published record in when the row survives", ctx do
      {post, a, lv} = carded!(ctx, "rgd_pub_ok")
      CMS.publish_post!(post, %{}, actor: ctx.admin)

      assert render_hook(lv, "collab_published", %{}) =~ "This was published."
      refute has_element?(lv, "#edit-conflict")
      assert card_title(lv, "rgd_pub_ok", a) == ["Typed in the card"]
    end

    test "a Save sent while the form is held writes nothing", ctx do
      field!(ctx.admin, "rgd_pub_sv")
      a = page!(ctx.admin)
      post = post_with!(ctx.admin, %{"rgd_pub_sv" => []})
      lv = open_editor(build_conn(), ctx.admin, post)

      # The row is this session's own and unsaved, so the publish does not have
      # it.
      send(lv.pid, {KilnCMSWeb.ContentEditor.ReferencePicker, {:add, "rgd_pub_sv", a.id}})
      render(lv)
      toggle(lv, "rgd_pub_sv", a)
      edit(lv, "rgd_pub_sv", a, %{"title" => "Typed in the card"})
      CMS.publish_post!(post, %{}, actor: ctx.admin)
      render_hook(lv, "collab_published", %{})
      assert has_element?(lv, "#card-notice", "Linked rgd_pub_sv")
      discard_notice(lv)

      lv |> form("#post-editor", form: %{title: "Typed while held"}) |> render_submit()
      settle(lv)

      assert error_flash(lv) =~ "This content changed elsewhere."
      row = CMS.get_post!(post.id, actor: ctx.admin)
      assert {row.title, row.working_title} == {"Host", nil}

      assert reload_latest(lv) =~ "Reloaded the latest version."
      lv |> form("#post-editor", form: %{title: "Next"}) |> render_change()
      lv |> form("#post-editor", form: %{title: "Next"}) |> render_submit()
      assert CMS.get_post!(post.id, actor: ctx.admin).working_title == "Next"
    end

    test "during a Save cascade the form is held, and the cascade is let go", ctx do
      {post, a, lv} = carded!(ctx, "rgd_pub_cs")
      lv |> form("#post-editor", form: %{title: "Clicked"}) |> render_change()
      ref = running_cascade!(lv, {:save, %{"title" => "Clicked"}})
      CMS.publish_post!(post, %{}, actor: ctx.admin)

      # Once per rich-text block.
      for _ <- 1..2, do: render_hook(lv, "collab_published", %{})

      assert assigns(lv).cascade == nil
      assert has_element?(lv, "#edit-conflict")
      # What the Save was about to write is still on screen.
      assert has_element?(lv, ~s(input[name="form[title]"][value="Clicked"]))

      answer(lv, ref, a)
      row = CMS.get_post!(post.id, actor: ctx.admin)
      assert {row.title, row.working_title} == {"Host", nil}
    end
  end

  describe "this session's own write over a peer's save (#3771)" do
    test "Mark reviewed keeps a dirty card whose row the peer removed", ctx do
      {post, a, lv} = carded!(ctx, "rgd_rev")
      set_refs!(post, "rgd_rev", [], ctx.admin)

      html = render_click(lv, "mark_reviewed", %{})

      assert html =~ "Marked reviewed"
      assert CMS.get_post!(post.id, actor: ctx.admin).last_reviewed_at
      assert card_title(lv, "rgd_rev", a) == ["Typed in the card"]
      assert has_element?(lv, "#edit-conflict")
      assert has_element?(lv, "#card-notice", "Linked rgd_rev")
    end

    test "so does a move", ctx do
      {post, a, lv} = carded!(ctx, "rgd_mv")
      set_refs!(post, "rgd_mv", [], ctx.admin)

      html = render_click(lv, "move_parent", %{"parent_id" => ""})

      assert html =~ "Moved."
      assert card_title(lv, "rgd_mv", a) == ["Typed in the card"]
      assert has_element?(lv, "#card-notice", "Linked rgd_mv")
    end

    # Unpublish folds the working copy as it is on the row into the text.
    test "and Unpublish, under a card edited again during the cascade", ctx do
      field!(ctx.admin, "rgd_tr")
      a = page!(ctx.admin)

      post =
        ctx.admin
        |> post_with!(%{"rgd_tr" => [a]})
        |> then(&CMS.publish_post!(&1, %{}, actor: ctx.admin))

      lv = open_editor(build_conn(), ctx.admin, post)
      toggle(lv, "rgd_tr", a)
      edit(lv, "rgd_tr", a, %{"title" => "Typed in the card"})
      ref = running_cascade!(lv, {:workflow, "unpublish"})

      CMS.save_post_working_copy!(
        CMS.get_post!(post.id, actor: ctx.admin),
        %{fields: %{"custom_fields" => %{"rgd_tr" => []}}},
        actor: ctx.admin
      )

      answer(lv, ref, a)

      assert CMS.get_post!(post.id, actor: ctx.admin).state == :draft
      assert card_title(lv, "rgd_tr", a) == ["Typed in the card"]
      assert has_element?(lv, "#card-notice", "Linked rgd_tr")
    end
  end

  # A card the cascade just saved is not at risk any more, though its picker's
  # report that it is clean arrives only after the step it held has run.
  describe "a step that drops the row of a card its cascade just saved (#3771)" do
    # A live post whose rows are only in its working copy.
    defp held_rows!(ctx, field, pages) do
      field!(ctx.admin, field)

      post =
        ctx.admin
        |> post_with!(%{field => []})
        |> then(&CMS.publish_post!(&1, %{}, actor: ctx.admin))

      hold_refs!(post, field, pages, ctx.admin)
      lv = open_editor(build_conn(), ctx.admin, post)

      for page <- pages do
        toggle(lv, field, page)
        edit(lv, field, page, %{"title" => "Saved #{page.id}"})
      end

      {post, lv}
    end

    defp hold_refs!(post, field, pages, admin) do
      CMS.save_post_working_copy!(
        CMS.get_post!(post.id, actor: admin),
        %{fields: %{"custom_fields" => %{field => refs(pages)}}},
        actor: admin
      )
    end

    defp assert_no_conflict(lv) do
      refute has_element?(lv, "#card-notice")
      refute has_element?(lv, "#edit-conflict")
      assert assigns(lv).inline_dirty == %{}
    end

    test "Discard the changes goes ahead, and the next save is no conflict", ctx do
      pages = pages!(ctx.admin, 2)
      {post, lv} = held_rows!(ctx, "rgd_dsc", pages)

      render_click(lv, "workflow", %{"action" => "discard_changes"})
      html = settle(lv)

      assert html =~ "Discarded the changes"
      assert_no_conflict(lv)
      for page <- pages, do: assert(title_of(page, ctx.admin) == "Saved #{page.id}")
      refute has_element?(lv, "#cf-ref-rgd_dsc-#{hd(pages).id}")

      lv |> form("#post-editor", form: %{title: "Typed next"}) |> render_change()
      lv |> form("#post-editor", form: %{title: "Typed next"}) |> render_submit()
      assert_no_conflict(lv)
      assert CMS.get_post!(post.id, actor: ctx.admin).working_title == "Typed next"
    end

    test "another card of the field, edited again meanwhile, still holds the form", ctx do
      [a, b] = pages!(ctx.admin, 2)
      {_post, lv} = held_rows!(ctx, "rgd_two", [a, b])
      ref = running_cascade!(lv, {:workflow, "discard_changes"})

      # `b` is the card that answers; `a` has edits its save did not take.
      :sys.replace_state(lv.pid, fn state ->
        put_in(
          state,
          [Access.key(:socket), Access.key(:assigns), :cascade, :card],
          {"rgd_two", "reference-picker-rgd_two", b.id}
        )
      end)

      answer(lv, ref, b)

      assert has_element?(lv, "#edit-conflict")
      assert [{"rgd_two", _picker, [held]}] = assigns(lv).card_notice.cards
      assert held == a.id
      assert card_title(lv, "rgd_two", a) == ["Saved #{a.id}"]
    end

    test "so does the lost-update panel's Publish that keeps the live fields", ctx do
      [a] = pages!(ctx.admin, 1)
      {post, lv} = held_rows!(ctx, "rgd_cpt", [a])

      CMS.create_field_definition!(
        %{content_type: :post, name: "rgd_live", label: "Live", field_type: :string},
        actor: ctx.admin
      )

      CMS.update_post!(
        CMS.get_post!(post.id, actor: ctx.admin),
        %{custom_fields: %{"rgd_live" => "moved"}},
        actor: ctx.admin
      )

      discard(lv, "rgd_cpt", a)
      # The session is on the row as it is now; the panel is what is left.
      send(lv.pid, {:record_saved, self()})
      render(lv)
      render_click(lv, "workflow", %{"action" => "publish_changes"})
      assert assigns(lv).publish_conflicts == ["custom_fields"]

      edit(lv, "rgd_cpt", a, %{"title" => "Saved in the panel"})
      render_click(lv, "conflict_choose", %{"key" => "custom_fields", "choice" => "theirs"})
      render_click(lv, "conflict_publish", %{})
      html = settle(lv)

      assert html =~ "Published your changes."
      assert_no_conflict(lv)
      assert title_of(a, ctx.admin) == "Saved in the panel"
    end

    test "so does Unpublish over a peer's removal of the row", ctx do
      [a] = pages!(ctx.admin, 1)
      {post, lv} = held_rows!(ctx, "rgd_unp", [a])
      hold_refs!(post, "rgd_unp", [], ctx.admin)

      render_click(lv, "workflow", %{"action" => "unpublish"})
      settle(lv)

      assert CMS.get_post!(post.id, actor: ctx.admin).state == :draft
      assert_no_conflict(lv)
      assert title_of(a, ctx.admin) == "Saved #{a.id}"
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

    # ── #4033, #4044: the reason, seen and announced once ──

    @refusal "#custom-field-rgd_pick-refusal"

    defp choose(lv, page) do
      lv
      |> element(@pick_select)
      |> render_change(%{"_kiln_ref_pick" => %{"rgd_pick" => page.id}})
    end

    defp save_card(lv, page),
      do: lv |> element("#cf-ref-rgd_pick-#{page.id}-inline-save") |> render_click()

    # Refused with `reason` in the one status region, and nowhere else.
    defp assert_refused(lv, reason) do
      assert has_element?(lv, "#{@refusal}[role=status] p", reason)
      refute has_element?(lv, "#{@refusal}.sr-only")
      html = render(lv)
      assert length(String.split(html, reason)) == 2
    end

    defp refute_refused(lv) do
      # The region itself stays, so filling it is announced.
      assert has_element?(lv, "#{@refusal}[role=status]")
      refute has_element?(lv, "#{@refusal} p")
    end

    defp opened_and_typed(ctx, typed) do
      lv = open_editor(build_conn(), ctx.admin, ctx.post)
      refute_refused(lv)
      toggle(lv, "rgd_pick", ctx.a)
      edit(lv, "rgd_pick", ctx.a, %{"title" => typed})
      lv
    end

    test "unsaved edits: says so, and the next choice that goes through clears it", ctx do
      lv = opened_and_typed(ctx, "Unsaved")
      choose(lv, ctx.b)
      assert_refused(lv, "Save or discard the changes to this record before removing it.")

      # The same refusal again is a new node, so it is announced again.
      assert has_element?(lv, "#{@refusal}-1")
      choose(lv, ctx.b)
      assert has_element?(lv, "#{@refusal}-2")
      refute has_element?(lv, "#{@refusal}-1")

      discard(lv, "rgd_pick", ctx.a)
      choose(lv, ctx.b)
      render(lv)
      assert has_element?(lv, ~s(#{@pick_select}[data-current="#{ctx.b.id}"]))
      refute_refused(lv)
    end

    test "the reason goes once the card no longer holds the record", ctx do
      lv = opened_and_typed(ctx, "Unsaved")
      choose(lv, ctx.b)
      save_card(lv, ctx.a)
      render(lv)
      refute_refused(lv)
    end

    test "a failed check: asks to fix it", ctx do
      lv = opened_and_typed(ctx, " ")
      save_card(lv, ctx.a)
      choose(lv, ctx.b)
      assert_refused(lv, "This record has problems and was not saved.")
    end

    test "changed since it was opened: asks to reload it", ctx do
      lv = opened_and_typed(ctx, "Mine")
      CMS.update_page!(ctx.a, %{title: "Theirs"}, actor: ctx.admin)
      save_card(lv, ctx.a)
      choose(lv, ctx.b)

      assert_refused(
        lv,
        "This record changed since you opened it, so your changes were not saved."
      )

      lv |> element("#cf-ref-rgd_pick-#{ctx.a.id} [data-inline-reload]") |> render_click()
      render(lv)
      refute_refused(lv)
    end

    test "no permission: says the record can't be changed", ctx do
      lv = opened_and_typed(ctx, "Mine")

      # What the card reports when its write is refused by a policy, which
      # takes a permission that goes between its own check and the write.
      Phoenix.LiveView.send_update(lv.pid, KilnCMSWeb.ContentEditor.ReferencePicker,
        id: "reference-picker-rgd_pick",
        inline_event: {:dirty, ctx.a.id, :forbidden}
      )

      choose(lv, ctx.b)
      assert_refused(lv, "Discard the changes before removing it.")
    end

    test "a save that failed for another reason says that, not that a check failed", ctx do
      lv = opened_and_typed(ctx, "Mine")

      # A database error or a crash in a hook, as the card reports it.
      Phoenix.LiveView.send_update(lv.pid, KilnCMSWeb.ContentEditor.ReferencePicker,
        id: "reference-picker-rgd_pick",
        inline_event: {:dirty, ctx.a.id, :failed}
      )

      choose(lv, ctx.b)
      assert_refused(lv, "This record could not be saved.")
    end

    test "the reason is in the page's language", ctx do
      {:ok, lv, _html} =
        build_conn()
        |> log_in(ctx.admin)
        |> Plug.Conn.put_session("locale", "es")
        |> live(~p"/editor/content/post/#{ctx.post.id}")

      toggle(lv, "rgd_pick", ctx.a)
      edit(lv, "rgd_pick", ctx.a, %{"title" => "Unsaved"})
      choose(lv, ctx.b)

      assert_refused(lv, "Guarde o descarte los cambios de este registro antes de quitarlo.")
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
