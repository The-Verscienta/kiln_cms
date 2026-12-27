defmodule KilnCMSWeb.WebhookReadbackTargetsTest do
  @moduledoc """
  Approving a page address for read-back checks on `/editor/webhooks` (#3951):
  the form, its warnings and messages, and who is refused.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.ReadbackFixtures, only: [endpoint!: 2, endpoint!: 3, target!: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.{OrgMembership, User}
  alias KilnCMS.CMS
  alias KilnCMSWeb.WebhookLive.ReadbackTargets

  @password "password123456"
  @address "https://www.example.com/blog/{slug}"

  setup %{conn: conn} do
    admin = authed_user(:admin)
    endpoint = endpoint!(admin, %{events: KilnCMS.CMS.WebhookEndpoint.default_events()})
    %{admin: admin, endpoint: endpoint, conn: log_in(conn, admin)}
  end

  defp authed_user(role) do
    email = "readback-live-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp member!(role, org_id) do
    user = authed_user(:viewer)

    membership =
      Ash.Seed.seed!(OrgMembership, %{user_id: user.id, organization_id: org_id, role: role})

    {user, membership}
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp on_host(conn, org), do: %{conn | host: "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"}

  defp open!(conn) do
    {:ok, lv, _html} = live(conn, ~p"/editor/webhooks")
    lv
  end

  defp open_form(lv, endpoint) do
    lv |> element("#readback-add-#{endpoint.id}") |> render_click()
    lv
  end

  defp new_form(lv, endpoint, params),
    do: form(lv, "#new-readback-#{endpoint.id}", readback: params)

  defp targets, do: CMS.list_readback_targets!(authorize?: false)

  describe "an admin of the site" do
    test "approves an address, changes it, switches it off and on, and removes it", ctx do
      lv = open!(ctx.conn)
      assert targets() == []

      html =
        lv
        |> open_form(ctx.endpoint)
        |> new_form(ctx.endpoint, %{document_type: "page", url_template: @address})
        |> render_submit()

      assert html =~ "Page address saved."
      refute has_element?(lv, "#new-readback-#{ctx.endpoint.id}")
      assert [target] = targets()

      assert %{document_type: "page", url_template: @address, withdrawal_condition: :gone} =
               target

      assert target.active and target.endpoint_id == ctx.endpoint.id

      row = "#readback-target-#{target.id}"
      assert has_element?(lv, row, @address)
      assert has_element?(lv, row, "On")

      lv |> element("#readback-edit-#{target.id}") |> render_click()
      # The content type is the approval's subject, so it is not up for change.
      refute has_element?(lv, "#edit-readback-#{target.id} [name='readback[document_type]']")

      lv
      |> form("#edit-readback-#{target.id}",
        readback: %{
          url_template: "https://www.example.com/{locale}/{slug}",
          withdrawal_condition: "marker"
        }
      )
      |> render_submit()

      assert [%{withdrawal_condition: :marker, url_template: url}] = targets()
      assert url == "https://www.example.com/{locale}/{slug}"
      assert has_element?(lv, row, "carries the withdrawn marker")

      lv |> element("#readback-toggle-#{target.id}") |> render_click()
      assert [%{active: false}] = targets()
      assert has_element?(lv, "#{row} #readback-toggle-#{target.id}", "Switch on")
      lv |> element("#readback-toggle-#{target.id}") |> render_click()
      assert [%{active: true}] = targets()

      assert has_element?(lv, "#readback-remove-#{target.id}[data-confirm]")
      assert lv |> element("#readback-remove-#{target.id}") |> render_click() =~ "removed"
      assert targets() == []
      refute has_element?(lv, row)
    end

    test "gets the focus at the heading after a removal, and only then", ctx do
      target = target!(ctx.endpoint, ctx.admin)
      gone = target!(endpoint!(ctx.admin, %{url: "https://gone.test/hook"}), ctx.admin)
      lv = open!(ctx.conn)
      marker = "[id^='readback-removed-']"
      refute has_element?(lv, marker)

      # Removed elsewhere meanwhile: this admin removed nothing.
      CMS.destroy_readback_target!(gone, actor: ctx.admin)
      render_click(lv, "remove_readback", %{"id" => gone.id})
      refute has_element?(lv, marker)

      lv |> element("#readback-remove-#{target.id}") |> render_click()
      assert has_element?(lv, marker <> "[phx-mounted*='#readback-#{ctx.endpoint.id}-title']")
    end

    test "keeps another address's form open through a removal, not the removed one's", ctx do
      target = target!(ctx.endpoint, ctx.admin)
      other = target!(endpoint!(ctx.admin, %{url: "https://other.test/hook"}), ctx.admin)
      lv = open!(ctx.conn)

      lv |> element("#readback-edit-#{other.id}") |> render_click()
      lv |> element("#readback-remove-#{target.id}") |> render_click()
      assert has_element?(lv, "#edit-readback-#{other.id}")

      lv |> element("#readback-remove-#{other.id}") |> render_click()
      refute has_element?(lv, "[data-readback-form]")
    end

    test "is linked to the guide", ctx do
      guide = "webhooks.md#check-that-the-page-really-changed"
      assert has_element?(open!(ctx.conn), "#readback-#{ctx.endpoint.id} a[href$='#{guide}']")
    end

    test "is told what is wrong with an address, in their own language", ctx do
      lv = ctx.conn |> open!() |> open_form(ctx.endpoint)

      for {address, message} <- [
            {"http://www.example.com/{slug}", "must start with https://"},
            {"https://www.example.com/", "must contain {slug} or {id}"},
            {"https://127.0.0.1/{slug}", "must not target private or link-local addresses"}
          ] do
        html =
          lv
          |> new_form(ctx.endpoint, %{document_type: "page", url_template: address})
          |> render_submit()

        assert html =~ message, address

        # In the catalogs, so the form can show it in the admin's language.
        for locale <- ["es", "fr"] do
          translated =
            Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
              KilnCMSWeb.CoreComponents.translate_error({message, []})
            end)

          refute translated == message, "#{locale}: #{message}"
        end
      end

      assert targets() == []

      # What was typed is kept, and the field is marked.
      field = "#new-readback-#{ctx.endpoint.id} [name='readback[url_template]']"
      assert has_element?(lv, field <> "[aria-invalid='true']")
      assert has_element?(lv, field <> "[value='https://127.0.0.1/{slug}']")
    end

    test "is offered each content type once per endpoint", ctx do
      lv = ctx.conn |> open!() |> open_form(ctx.endpoint)

      # Approved from another tab while this form is open.
      target!(ctx.endpoint, ctx.admin)

      html =
        lv
        |> new_form(ctx.endpoint, %{document_type: "page", url_template: @address})
        |> render_submit()

      assert html =~ "already has a page address for this endpoint"
      assert length(targets()) == 1

      lv = ctx.conn |> open!() |> open_form(ctx.endpoint)
      refute has_element?(lv, "#new-readback-#{ctx.endpoint.id} option[value='page']")
      assert has_element?(lv, "#new-readback-#{ctx.endpoint.id} option[value='post']")
    end

    test "is warned of the changes the endpoint is not told about", ctx do
      partial =
        endpoint!(ctx.admin, %{
          url: "https://partial.test/hook",
          events: ["page.published", "page.deleted", "page.restored", "post.unpublished"]
        })

      covered = target!(ctx.endpoint, ctx.admin)
      lacking = target!(partial, ctx.admin)
      lv = open!(ctx.conn)

      refute has_element?(lv, "#readback-events-#{covered.id}")
      warning = lv |> element("#readback-events-#{lacking.id}") |> render()
      assert warning =~ "page.updated, page.unpublished"
      refute warning =~ "page.published"

      # And while choosing, before it is saved.
      open_form(lv, partial)
      warning = "#new-readback-#{partial.id}-events"
      lv |> new_form(partial, %{document_type: "post"}) |> render_change()

      assert lv |> element(warning) |> render() =~
               "post.published, post.updated, post.deleted, post.restored"
    end

    test "gets the controls named, and the focus moved in and back", ctx do
      target = target!(ctx.endpoint, ctx.admin)
      lv = open!(ctx.conn)

      for action <- ["toggle", "edit", "remove"] do
        label = lv |> element("#readback-#{action}-#{target.id}") |> render()
        assert label =~ ~r/aria-label="[^"]*Page[^"]*consumer\.test/, action
      end

      # Back to the button, or to the heading once that is gone. That the focus
      # goes there is `e2e/tests/readback_targets.spec.js`'s to show.
      form = "#new-readback-#{ctx.endpoint.id}"
      open_form(lv, ctx.endpoint)
      assert has_element?(lv, form <> " [phx-mounted*='focus_first']")
      assert has_element?(lv, form <> "[phx-remove*='#readback-add-#{ctx.endpoint.id}']")
      assert has_element?(lv, form <> "[phx-remove*='#readback-#{ctx.endpoint.id}-title']")
      assert has_element?(lv, "#readback-#{ctx.endpoint.id}-title[tabindex='-1']")

      lv |> element("#new-readback-#{ctx.endpoint.id} button", "Cancel") |> render_click()
      refute has_element?(lv, "#new-readback-#{ctx.endpoint.id}")
    end

    test "is not offered it on a Slack endpoint, nor by a forged event", ctx do
      slack =
        endpoint!(ctx.admin, %{url: "https://hooks.slack.com/services/T/B/x", format: :slack})

      lv = open!(ctx.conn)
      refute has_element?(lv, "#readback-#{slack.id}")

      render_click(lv, "add_readback", %{"id" => slack.id})

      render_submit(lv, "save_readback", %{
        "readback" => %{"document_type" => "page", "url_template" => @address}
      })

      assert targets() == []
    end

    test "with a page older than the change is told, not shown an error page", ctx do
      target = target!(ctx.endpoint, ctx.admin)
      lv = open!(ctx.conn)
      CMS.destroy_readback_target!(target, actor: ctx.admin)

      assert lv |> element("#readback-edit-#{target.id}") |> render_click() =~
               "That page address no longer exists."

      refute has_element?(lv, "#readback-target-#{target.id}")
      render_change(lv, "validate_readback", %{"readback" => %{}})
      render_submit(lv, "save_readback", %{"readback" => %{}})
      assert targets() == []
    end
  end

  describe "a page older than what is stored" do
    setup ctx, do: %{target: target!(ctx.endpoint, ctx.admin)}

    defp open_edit(lv, target) do
      lv |> element("#readback-edit-#{target.id}") |> render_click()
      lv
    end

    defp edit_form(lv, target, params \\ %{}),
      do: form(lv, "#edit-readback-#{target.id}", readback: params)

    for {what, change} <- [
          address: %{url_template: "https://other.example.com/{slug}"},
          condition: %{withdrawal_condition: :marker},
          switch: %{active: false}
        ] do
      test "refuses a save once the #{what} changed, and shows what is stored", ctx do
        lv = ctx.conn |> open!() |> open_edit(ctx.target)

        stored =
          CMS.update_readback_target!(ctx.target, unquote(Macro.escape(change)), actor: ctx.admin)

        html = lv |> edit_form(ctx.target, %{withdrawal_condition: "marker"}) |> render_submit()
        refute html =~ "Page address saved."
        assert html =~ "changed since you opened it"
        assert [now] = targets()
        assert Map.take(now, fields()) == Map.take(stored, fields())

        address = "#edit-readback-#{now.id} [name='readback[url_template]']"
        assert has_element?(lv, address <> "[value='#{now.url_template}']")

        # What is shown now is what is stored, so it can be approved.
        assert lv |> edit_form(now, %{withdrawal_condition: "marker"}) |> render_submit() =~
                 "Page address saved."

        assert [%{withdrawal_condition: :marker, url_template: url}] = targets()
        assert url == stored.url_template
      end
    end

    defp fields, do: [:url_template, :withdrawal_condition, :active]

    test "refuses a save of nothing, too: saving approves what is shown", ctx do
      lv = ctx.conn |> open!() |> open_edit(ctx.target)
      other = "https://other.example.com/{slug}"
      CMS.update_readback_target!(ctx.target, %{url_template: other}, actor: ctx.admin)

      html = lv |> edit_form(ctx.target) |> render_submit()
      refute html =~ "Page address saved."
      assert html =~ "changed since you opened it"
    end

    test "is refused where it cannot race: in the write itself", ctx do
      CMS.update_readback_target!(
        ctx.target,
        %{url_template: "https://other.example.com/{slug}"},
        actor: ctx.admin
      )

      for change <- [%{withdrawal_condition: :marker}, %{active: true}, %{}] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                 CMS.update_readback_target(ctx.target, change, actor: ctx.admin)
      end

      # Switching off approves nothing, so nothing holds it up.
      assert {:ok, %{active: false}} =
               CMS.update_readback_target(ctx.target, %{active: false}, actor: ctx.admin)

      assert [%{active: false, url_template: "https://other.example.com/{slug}"}] = targets()
    end

    test "never switches on by the Switch off button", ctx do
      lv = open!(ctx.conn)

      CMS.update_readback_target!(
        ctx.target,
        %{active: false, url_template: "https://other.example.com/{slug}"},
        actor: ctx.admin
      )

      lv |> element("#readback-toggle-#{ctx.target.id}", "Switch off") |> render_click()
      assert [%{active: false}] = targets()
      assert has_element?(lv, "#readback-toggle-#{ctx.target.id}", "Switch on")
    end

    test "switches off whatever the address is by now", ctx do
      lv = open!(ctx.conn)
      other = "https://other.example.com/{slug}"
      CMS.update_readback_target!(ctx.target, %{url_template: other}, actor: ctx.admin)

      lv |> element("#readback-toggle-#{ctx.target.id}", "Switch off") |> render_click()
      assert [%{active: false, url_template: ^other}] = targets()
    end

    test "does not switch on an address it did not show", ctx do
      off = CMS.update_readback_target!(ctx.target, %{active: false}, actor: ctx.admin)
      lv = open!(ctx.conn)
      other = "https://other.example.com/{slug}"
      CMS.update_readback_target!(off, %{url_template: other}, actor: ctx.admin)

      button = element(lv, "#readback-toggle-#{ctx.target.id}", "Switch on")
      assert render_click(button) =~ "changed since this page was loaded"
      assert [%{active: false}] = targets()

      # The page shows it now, so the same press is an answer about it.
      assert has_element?(lv, "#readback-target-#{ctx.target.id}", other)
      render_click(button)
      assert [%{active: true, url_template: ^other}] = targets()
    end
  end

  describe "refused" do
    test "an editor never reaches the page" do
      conn = log_in(build_conn(), authed_user(:editor))
      assert {:error, {_kind, %{to: to}}} = live(conn, ~p"/editor/webhooks")
      refute to =~ "webhooks"
    end

    test "an admin made an editor after the page was drawn", ctx do
      target = target!(ctx.endpoint, ctx.admin)
      {user, membership} = member!(:admin, ctx.endpoint.org_id)
      lv = build_conn() |> log_in(user) |> open!() |> open_form(ctx.endpoint)
      Ash.Seed.update!(membership, %{role: :editor})

      lv
      |> new_form(ctx.endpoint, %{document_type: "post", url_template: @address})
      |> render_submit()

      for event <- ["switch_readback", "edit_readback", "remove_readback", "add_readback"],
          do: render_click(lv, event, %{"id" => target.id, "to" => "off"})

      assert [%{active: true, document_type: "page"}] = targets()
    end

    test "a member of another site, and that site's admin, on this site" do
      other = org("readback-live")

      for role <- [:viewer, :editor, :admin] do
        {user, _membership} = member!(role, other.id)
        conn = log_in(build_conn(), user)
        assert {:error, {_kind, %{to: _elsewhere}}} = live(conn, ~p"/editor/webhooks")
      end

      assert targets() == []
    end

    test "an admin of another site, on their own, with this site's ids", ctx do
      target = target!(ctx.endpoint, ctx.admin)
      other = org("readback-live")
      {theirs, _membership} = member!(:admin, other.id)
      own = endpoint!(theirs, %{}, tenant: other)
      lv = build_conn() |> on_host(other) |> log_in(theirs) |> open!()

      assert has_element?(lv, "#readback-#{own.id}")
      refute render(lv) =~ target.id
      refute render(lv) =~ ctx.endpoint.id

      for event <- ["switch_readback", "edit_readback", "remove_readback"] do
        html = render_click(lv, event, %{"id" => target.id, "to" => "off"})
        assert html =~ "That page address no longer exists."
      end

      assert render_click(lv, "add_readback", %{"id" => ctx.endpoint.id}) =~
               "That webhook no longer exists."

      # Nor by naming this site's endpoint in their own form.
      open_form(lv, own)

      render_submit(lv, "save_readback", %{
        "readback" => %{
          "endpoint_id" => ctx.endpoint.id,
          "document_type" => "page",
          "url_template" => @address
        }
      })

      assert [theirs_now] = Enum.reject(targets(), &(&1.id == target.id))
      assert theirs_now.endpoint_id == own.id and theirs_now.org_id == other.id
      assert CMS.get_readback_target!(target.id, authorize?: false).active
    end
  end

  test "missing_events/2 names what would go unchecked, and nothing without a type" do
    all = ~w(page.published page.updated page.unpublished page.deleted page.restored)
    assert ReadbackTargets.missing_events(%{events: all}, "page") == []
    assert ReadbackTargets.missing_events(%{events: nil}, "page") == all
    assert ReadbackTargets.missing_events(%{events: []}, nil) == []
  end
end
