defmodule KilnCMSWeb.FormBuilderDraftsTest do
  @moduledoc """
  What the admin types into the form builder's settings tabs and hasn't saved
  yet (#3552). A re-render (dismissing a message, switching tabs, a refused
  save) shows the typed value rather than the stored one, so the next save
  stores what was typed. Each tab still saves only what it shows, a save drops
  only the values it submitted, and a field rename rewrites the unsaved values
  that hold its old tokens (#3590). A tab with unsaved text is marked, and a
  save refuses a setting someone else changed since the page read it.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "fbd-#{System.unique_integer([:positive])}@example.com"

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

  defp builder(conn, form_attrs \\ %{}, fields \\ []) do
    admin = authed_user(:admin)
    slug = "fbd-#{System.unique_integer([:positive])}"
    form = CMS.create_form!(Map.merge(%{name: "Contact", slug: slug}, form_attrs), actor: admin)

    created =
      for field_attrs <- fields,
          do: CMS.create_form_field!(Map.put(field_attrs, :form_id, form.id), actor: admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/forms/#{form.id}")
    %{form: form, fields: created, lv: lv, admin: admin}
  end

  defp tab(lv, name),
    do: lv |> element(~s(#form-builder-tabs button[phx-value-tab="#{name}"])) |> render_click()

  # A browser's change event: the tab's values as the page shows them, with
  # one typed over, named in `_target`.
  defp type(lv, form_id, key, value) do
    lv
    |> form(form_id, form: %{key => value})
    |> render_change(%{"_target" => ["form", key]})
  end

  # A browser's submit: whatever the page shows, nothing added.
  defp save(lv, form_id), do: lv |> form(form_id) |> render_submit()

  defp dismiss(lv, kind), do: lv |> element("#flash-#{kind}") |> render_click()

  defp stored(form), do: CMS.get_form!(form.id, authorize?: false)

  describe "every settings tab" do
    # {tab, form id, input, key, typed value, the stored attribute}
    @tabs [
      {"general", "#form-general", "#gf-name", "name", "Typed name", :name},
      {"notifications", "#form-notifications", "#nf-email", "notify_email", "typed@example.com",
       :notify_email},
      {"confirmations", "#form-confirmations", "#cf-success", "success_message", "Typed thanks",
       :success_message}
    ]

    for {name, form_id, input, key, value, read} <- @tabs do
      @name name
      @form_id form_id
      @input input
      @key key
      @value value
      @read read

      test "#{name}: a dismissed message keeps what was typed, and the save stores it", %{
        conn: conn
      } do
        %{form: form, lv: lv} = builder(conn)
        tab(lv, @name)

        assert save(lv, @form_id) =~ "Saved."
        type(lv, @form_id, @key, @value)
        # Typing saves nothing.
        refute Map.fetch!(stored(form), @read) == @value

        dismiss(lv, "info")
        refute has_element?(lv, "#flash-info")
        assert has_element?(lv, ~s(#{@input}[value="#{@value}"]))

        assert save(lv, @form_id) =~ "Saved."
        assert Map.fetch!(stored(form), @read) == @value
      end
    end

    test "embed: the mode and the list survive a dismissed message", %{conn: conn} do
      %{form: form, lv: lv} = builder(conn)
      tab(lv, "embed")

      assert save(lv, "#form-embed") =~ "Saved."
      type(lv, "#form-embed", "embed_mode", "list")
      type(lv, "#form-embed", "embed_origins", "https://a.example, https://b.example")
      dismiss(lv, "info")

      assert has_element?(lv, ~s(input[name="form[embed_mode]"][value="list"][checked]))
      refute has_element?(lv, ~s(input[name="form[embed_mode]"][value="inherit"][checked]))

      assert has_element?(
               lv,
               ~s(#cf-embed-origins[value="https://a.example, https://b.example"])
             )

      assert save(lv, "#form-embed") =~ "Saved."
      assert stored(form).embed_origins == ["https://a.example", "https://b.example"]
    end

    test "an unchecked box stays unchecked, and is saved unchecked", %{conn: conn} do
      %{form: form, lv: lv} = builder(conn, %{active: true})
      tab(lv, "general")

      type(lv, "#form-general", "active", "false")
      tab(lv, "notifications")
      tab(lv, "general")

      refute has_element?(lv, ~s(input[type="checkbox"][name="form[active]"][checked]))
      assert save(lv, "#form-general") =~ "Saved."
      refute stored(form).active
    end
  end

  test "switching tabs keeps every tab's draft", %{conn: conn} do
    %{lv: lv} = builder(conn)

    tab(lv, "general")
    type(lv, "#form-general", "description", "Typed description")
    tab(lv, "confirmations")
    type(lv, "#form-confirmations", "redirect_url", "/typed")
    tab(lv, "fields")

    tab(lv, "general")
    assert lv |> element("#gf-description") |> render() =~ "Typed description"
    tab(lv, "confirmations")
    assert has_element?(lv, ~s(#cf-redirect[value="/typed"]))
  end

  test "a save drops only what it submitted; other tabs keep their drafts", %{conn: conn} do
    %{form: form, lv: lv} = builder(conn, %{notify_email: "old@example.com"})

    tab(lv, "general")
    type(lv, "#form-general", "submit_label", "Typed label")
    tab(lv, "notifications")
    type(lv, "#form-notifications", "notify_email", "new@example.com")
    assert save(lv, "#form-notifications") =~ "Saved."
    assert stored(form).notify_email == "new@example.com"

    # The notifications save didn't write the general tab's draft, which is
    # still on screen.
    assert stored(form).submit_label != "Typed label"
    tab(lv, "general")
    assert has_element?(lv, ~s(#gf-submit-label[value="Typed label"]))
  end

  test "a refused save keeps everything the tab submitted", %{conn: conn} do
    %{form: form, lv: lv} = builder(conn)
    taken = CMS.create_form!(%{name: "Other", slug: "fbd-taken"}, authorize?: false)

    tab(lv, "general")
    type(lv, "#form-general", "name", "Typed name")
    type(lv, "#form-general", "slug", taken.slug)
    html = save(lv, "#form-general")
    refute html =~ "Saved."

    dismiss(lv, "error")
    assert has_element?(lv, ~s(#gf-name[value="Typed name"]))
    assert has_element?(lv, ~s(#gf-slug[value="#{taken.slug}"]))
    assert stored(form).name == "Contact"

    # Fixing the slug saves the name typed before the refusal too.
    type(lv, "#form-general", "slug", "fbd-free-#{System.unique_integer([:positive])}")
    assert save(lv, "#form-general") =~ "Saved."
    assert stored(form).name == "Typed name"
  end

  test "a change event without a target, or for no setting, keeps nothing", %{conn: conn} do
    %{lv: lv} = builder(conn)
    tab(lv, "general")

    render_change(lv, "draft_form", %{"form" => %{"name" => "Sneaky"}})
    render_change(lv, "draft_form", %{"_target" => ["form", "nope"], "form" => %{"name" => "x"}})
    tab(lv, "notifications")
    tab(lv, "general")

    assert has_element?(lv, ~s(#gf-name[value="Contact"]))
  end

  describe "renaming a field" do
    setup %{conn: conn} do
      ctx =
        builder(conn, %{}, [%{name: "email", label: "Email", field_type: :email, position: 0}])

      CMS.update_form!(
        stored(ctx.form),
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks, [field:email]!",
          autoresponder_body: "<p>Sent to [field:email].</p>"
        },
        authorize?: false
      )

      # The page reads the template it shows when it renames, so it has to
      # start from the stored one.
      {:ok, lv, _html} = conn |> log_in(ctx.admin) |> live(~p"/editor/forms/#{ctx.form.id}")
      Map.put(ctx, :lv, lv)
    end

    test "rewrites the unsaved subject and body to its new token, and says so", %{
      lv: lv,
      fields: [field],
      form: form
    } do
      tab(lv, "confirmations")
      type(lv, "#form-confirmations", "success_message", "Typed thanks")
      type(lv, "#form-confirmations", "redirect_url", "/typed")
      type(lv, "#form-confirmations", "autoresponder_subject", "Typed, [field:email]")

      type(
        lv,
        "#form-confirmations",
        "autoresponder_body",
        "Typed body, [field:email]"
      )

      html = rename(lv, field, "address")
      assert html =~ "Your unsaved autoresponder text now uses [field:address]."

      tab(lv, "confirmations")
      assert has_element?(lv, ~s(#cf-success[value="Typed thanks"]))
      assert has_element?(lv, ~s(#cf-redirect[value="/typed"]))
      assert has_element?(lv, ~s(#cf-ar-subject[value="Typed, [field:address]"]))
      body = lv |> element("#cf-ar-body") |> render()
      assert body =~ "Typed body, [field:address]"

      # The rename's own rewrite of the stored template is not someone else's
      # change: the save goes through.
      assert save(lv, "#form-confirmations") =~ "Saved."
      saved = stored(form)
      assert saved.success_message == "Typed thanks"
      assert saved.redirect_url == "/typed"
      assert saved.autoresponder_subject == "Typed, [field:address]"
      assert saved.autoresponder_body == "Typed body, [field:address]"
    end

    test "says nothing about unsaved text when none holds a token", %{lv: lv, fields: [field]} do
      tab(lv, "confirmations")
      type(lv, "#form-confirmations", "success_message", "Typed thanks")

      html = rename(lv, field, "address")
      assert html =~ "The autoresponder now uses [field:address]"
      refute html =~ "Your unsaved autoresponder text"
    end
  end

  defp rename(lv, field, name) do
    tab(lv, "fields")

    lv
    |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
    |> render_click()

    lv
    |> form("#field-settings-#{field.id}", %{
      field: %{"label" => field.label, "name" => name, "field_type" => "email"}
    })
    |> render_change(%{"_target" => ["field", "name"]})
  end

  describe "the unsaved cue (#3590)" do
    test "a tab with unsaved text is marked until it is saved", %{conn: conn} do
      %{lv: lv} = builder(conn)
      refute has_element?(lv, "#form-builder-tab-notifications-unsaved")
      assert has_element?(lv, ~s(#form-builder[phx-hook="UnsavedGuard"][data-dirty="false"]))

      tab(lv, "notifications")
      type(lv, "#form-notifications", "notify_email", "typed@example.com")

      assert lv |> element("#form-builder-tab-notifications-unsaved") |> render() =~
               "Unsaved changes"

      refute has_element?(lv, "#form-builder-tab-general-unsaved")
      assert has_element?(lv, ~s(#form-builder[data-dirty="true"]))

      assert save(lv, "#form-notifications") =~ "Saved."
      refute has_element?(lv, "#form-builder-tab-notifications-unsaved")
      assert has_element?(lv, ~s(#form-builder[data-dirty="false"]))
    end

    test "typing the stored value back is not an unsaved change", %{conn: conn} do
      %{lv: lv} = builder(conn)
      tab(lv, "general")

      type(lv, "#form-general", "name", "Typed name")
      assert has_element?(lv, "#form-builder-tab-general-unsaved")

      type(lv, "#form-general", "name", "Contact")
      refute has_element?(lv, "#form-builder-tab-general-unsaved")
      assert has_element?(lv, ~s(#form-builder[data-dirty="false"]))
    end
  end

  describe "a setting another admin changed meanwhile (#3590)" do
    test "the save is refused, the typed value stays, and a second save writes it", %{
      conn: conn
    } do
      %{form: form, lv: lv} = builder(conn, %{notify_email: "old@example.com"})
      other = authed_user(:admin)

      tab(lv, "notifications")
      type(lv, "#form-notifications", "notify_email", "mine@example.com")
      CMS.update_form!(stored(form), %{notify_email: "theirs@example.com"}, actor: other)

      html = save(lv, "#form-notifications")
      refute html =~ "Saved."

      assert lv |> element("#form-notifications-conflict") |> render() =~
               "Another admin changed “Notify email” after you started editing."

      assert stored(form).notify_email == "theirs@example.com"
      assert has_element?(lv, ~s(#nf-email[value="mine@example.com"]))

      assert save(lv, "#form-notifications") =~ "Saved."
      assert stored(form).notify_email == "mine@example.com"
      refute has_element?(lv, "#form-notifications-conflict")
    end

    test "an input not typed in shows their value rather than writing over it", %{conn: conn} do
      %{form: form, lv: lv} = builder(conn, %{success_message: "Old thanks"})
      other = authed_user(:admin)

      tab(lv, "confirmations")
      type(lv, "#form-confirmations", "redirect_url", "/typed")
      CMS.update_form!(stored(form), %{success_message: "Their thanks"}, actor: other)

      refute save(lv, "#form-confirmations") =~ "Saved."
      assert has_element?(lv, "#form-confirmations-conflict")
      assert has_element?(lv, ~s(#cf-success[value="Their thanks"]))
      assert has_element?(lv, ~s(#cf-redirect[value="/typed"]))

      assert save(lv, "#form-confirmations") =~ "Saved."
      saved = stored(form)
      assert saved.success_message == "Their thanks"
      assert saved.redirect_url == "/typed"
    end

    test "a change to another tab's setting does not refuse this tab's save", %{conn: conn} do
      %{form: form, lv: lv} = builder(conn)
      other = authed_user(:admin)

      tab(lv, "general")
      type(lv, "#form-general", "submit_label", "Typed label")
      CMS.update_form!(stored(form), %{notify_email: "theirs@example.com"}, actor: other)

      assert save(lv, "#form-general") =~ "Saved."
      saved = stored(form)
      assert saved.submit_label == "Typed label"
      assert saved.notify_email == "theirs@example.com"
    end
  end
end
