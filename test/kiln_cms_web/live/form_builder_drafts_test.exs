defmodule KilnCMSWeb.FormBuilderDraftsTest do
  @moduledoc """
  What the admin types into the form builder's settings tabs and hasn't saved
  yet (#3552). A re-render (dismissing a message, switching tabs, a refused
  save) shows the typed value rather than the stored one, so the next save
  stores what was typed. Each tab still saves only what it shows, a save drops
  only the values it submitted, and a field rename drops only the values that
  can hold its old tokens.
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

    test "discards only the unsaved subject and body, which hold its old token", %{
      lv: lv,
      fields: [field],
      form: form
    } do
      tab(lv, "confirmations")
      type(lv, "#form-confirmations", "success_message", "Typed thanks")
      type(lv, "#form-confirmations", "redirect_url", "/typed")
      type(lv, "#form-confirmations", "autoresponder_subject", "Typed, [field:email]")
      type(lv, "#form-confirmations", "autoresponder_body", "Typed body, [field:email]")

      tab(lv, "fields")

      lv
      |> element(~s(button[phx-click="select_field"][phx-value-id="#{field.id}"]))
      |> render_click()

      lv
      |> form("#field-settings-#{field.id}", %{
        field: %{"label" => "Email", "name" => "address", "field_type" => "email"}
      })
      |> render_change(%{"_target" => ["field", "name"]})

      tab(lv, "confirmations")
      assert has_element?(lv, ~s(#cf-success[value="Typed thanks"]))
      assert has_element?(lv, ~s(#cf-redirect[value="/typed"]))
      assert has_element?(lv, ~s(#cf-ar-subject[value="Thanks, [field:address]!"]))
      body = lv |> element("#cf-ar-body") |> render()
      assert body =~ "[field:address]"
      refute body =~ "Typed body"

      assert save(lv, "#form-confirmations") =~ "Saved."
      saved = stored(form)
      assert saved.success_message == "Typed thanks"
      assert saved.redirect_url == "/typed"
      assert saved.autoresponder_subject == "Thanks, [field:address]!"
    end
  end
end
