defmodule KilnCMSWeb.EditorLivePersonFilterTest do
  @moduledoc """
  The content list's person picker (#3937): a condition on a `:user` field
  takes a person picked from the site's people, its chip shows the name, and
  nobody outside the site is offered, accepted through the form, or named.
  """
  use KilnCMSWeb.ConnCase, async: true
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page

  @password "password123456"
  @picker "#field-filter-person"
  @search "#field-filter-person-input"
  @value "#field-filter-person-value"
  @options "#field-filter-person-listbox [role=option]"

  defp uniq, do: System.unique_integer([:positive])

  # An account that can sign in.
  defp signed_in(role, attrs \\ %{}) do
    email = "pfl-#{uniq()}@example.com"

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

  # Someone on the site's roster (the default site lists an account with no
  # memberships by its role). A viewer, so the name is nowhere else on the
  # page: the list's Author filter names editors and admins.
  defp person(name, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{name: name, email: "pfl-#{uniq()}@example.com", hashed_password: "x", role: :viewer},
        attrs
      )
    )
  end

  defp other_org,
    do: Ash.Seed.seed!(Organization, %{name: "Other #{uniq()}", slug: "pfl-other-#{uniq()}"})

  defp membership(user, org, role \\ :editor) do
    Ash.Seed.seed!(OrgMembership, %{user_id: user.id, organization_id: org.id, role: role})
  end

  # A member of another site only: not one of this site's people.
  defp outsider(name) do
    user = person(name)
    membership(user, other_org())
    user
  end

  defp define!(admin, name, attrs) do
    CMS.create_field_definition!(
      Map.merge(
        %{content_type: :page, name: name, label: String.capitalize(name), field_type: :string},
        attrs
      ),
      actor: admin
    )
  end

  defp a_page(prefix, custom_fields) do
    Ash.Seed.seed!(Page, %{
      title: "#{prefix} page #{uniq()}",
      slug: "pfl-#{uniq()}",
      state: :draft,
      custom_fields: custom_fields
    })
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp open(conn, prefix, params \\ %{}) do
    query = URI.encode_query(Map.merge(%{"type" => "page", "q" => prefix}, params))
    {:ok, lv, _html} = live(conn, "/editor?" <> query)
    lv |> element("#toggle-filters") |> render_click()
    lv
  end

  defp ids(html) do
    ~r/id="page-([0-9a-f-]{36})"/ |> Regex.scan(html) |> Enum.map(&List.last/1) |> Enum.uniq()
  end

  # The form changing to `field` / `op`, as the browser sends it.
  defp choose(lv, field, op, value \\ "") do
    lv
    |> element("#field-filter-form")
    |> render_change(%{"field" => field, "op" => op, "value" => value})
  end

  defp type(lv, text), do: lv |> element(@search) |> render_change(%{"person_q" => text})

  defp pick(lv, user),
    do: lv |> element("#field-filter-person-opt-#{user.id}") |> render_click()

  defp add(lv, field, op, value) do
    lv
    |> element("#field-filter-form")
    |> render_submit(%{"field" => field, "op" => op, "value" => value})
  end

  defp offered(lv) do
    lv
    |> render()
    |> Floki.parse_document!()
    |> Floki.find(@options)
    |> Enum.map(&(&1 |> Floki.text() |> String.trim()))
  end

  defp draft(lv), do: :sys.get_state(lv.pid).socket.assigns.ff_draft
  defp people(lv), do: :sys.get_state(lv.pid).socket.assigns.filter_people

  setup %{conn: conn} do
    admin = signed_in(:admin, %{name: "Site Admin"})
    %{conn: log_in(conn, admin), admin: admin, prefix: "PFL#{uniq()}"}
  end

  describe "the value control" do
    setup %{admin: admin} do
      define!(admin, "owner", %{field_type: :user})
      define!(admin, "owners", %{field_type: :user, multiple: true})
      define!(admin, "related", %{field_type: :reference, target_type: "post"})
      define!(admin, "cover", %{field_type: :media})
      define!(admin, "note", %{})
      :ok
    end

    test "a person field gets the picker for its value ops", %{conn: conn, prefix: prefix} do
      lv = open(conn, prefix)

      for {field, op} <- [{"owner", "eq"}, {"owners", "has"}, {"owners", "has_none"}] do
        choose(lv, field, op)

        assert has_element?(
                 lv,
                 "#{@search}[role=combobox][name=person_q][form=field-filter-form][required]" <>
                   "[aria-expanded=false][aria-autocomplete=list]"
               )

        assert has_element?(lv, "#{@value}[type=hidden][name=value][form=field-filter-form]")
        assert has_element?(lv, "label[for=field-filter-person-input]", "Value")
        # The plain control is replaced, not patched into.
        refute has_element?(lv, "#field-filter-value")
      end
    end

    test "the item count and the emptiness test keep their own controls", %{
      conn: conn,
      prefix: prefix
    } do
      lv = open(conn, prefix)

      choose(lv, "owners", "count")
      assert has_element?(lv, "#field-filter-value[type=number][min='0']")
      refute has_element?(lv, @picker)

      choose(lv, "owners", "null")
      assert has_element?(lv, "select#field-filter-value option[value=true]")
      refute has_element?(lv, @picker)

      choose(lv, "owner", "null")
      assert has_element?(lv, "select#field-filter-value option[value=true]")
      refute has_element?(lv, @picker)
    end

    test "a reference and a media field still take an id", %{conn: conn, prefix: prefix} do
      lv = open(conn, prefix)

      for field <- ~w(related cover) do
        choose(lv, field, "eq")
        assert has_element?(lv, "#field-filter-value[type=text][placeholder]")
        refute has_element?(lv, @picker)
      end

      choose(lv, "note", "contains")
      assert has_element?(lv, "#field-filter-value[type=text]")
      refute has_element?(lv, @picker)
    end

    test "going to the emptiness test and back forgets the pick", %{conn: conn, prefix: prefix} do
      alex = person("Alex Kim")
      lv = open(conn, prefix)

      choose(lv, "owner", "eq")
      lv |> element(@search) |> render_focus()
      pick(lv, alex)
      assert has_element?(lv, ~s(#{@value}[value="#{alex.id}"]))

      # The browser posts the hidden id with the op change; it is not a value
      # of the emptiness test.
      choose(lv, "owner", "null", alex.id)
      refute has_element?(lv, ~s(#field-filter-value option[value="#{alex.id}"]))
      assert draft(lv).value == ""

      choose(lv, "owner", "null", "true")
      choose(lv, "owner", "eq", "true")
      assert has_element?(lv, ~s(#{@value}[value=""]))
      assert has_element?(lv, ~s(#{@search}[value=""]))
    end

    test "a pick survives a change between the list's two person ops", %{
      conn: conn,
      prefix: prefix
    } do
      alex = person("Alex Kim")
      lv = open(conn, prefix)

      choose(lv, "owners", "has")
      lv |> element(@search) |> render_focus()
      pick(lv, alex)

      choose(lv, "owners", "has_none", alex.id)
      assert has_element?(lv, ~s(#{@value}[value="#{alex.id}"]))

      # Another field forgets it.
      choose(lv, "owner", "eq", alex.id)
      assert has_element?(lv, ~s(#{@value}[value=""]))
    end

    test "the form's own value never sets a person", %{conn: conn, prefix: prefix} do
      alex = person("Alex Kim")
      lv = open(conn, prefix)

      choose(lv, "owner", "eq")
      choose(lv, "owner", "eq", alex.id)
      assert has_element?(lv, ~s(#{@value}[value=""]))
      assert draft(lv).value == ""
    end
  end

  describe "searching" do
    setup %{admin: admin} do
      define!(admin, "owner", %{field_type: :user})
      :ok
    end

    test "focus lists the site's people; typing narrows by name", %{conn: conn, prefix: prefix} do
      person("Alex Kim")
      person("Robin Vale")
      lv = open(conn, prefix)

      assert offered(lv) == []
      lv |> element(@search) |> render_focus()

      assert has_element?(lv, "#{@search}[aria-expanded=true]")
      assert has_element?(lv, "#field-filter-person-listbox[role=listbox][aria-label]")
      assert offered(lv) == ["Alex Kim", "Robin Vale", "Site Admin"]
      assert has_element?(lv, "#field-filter-person-status[aria-live=polite]", "3 people match")
      refute has_element?(lv, "#{@options}[aria-selected=true]")

      type(lv, "rob")
      assert offered(lv) == ["Robin Vale"]
      assert has_element?(lv, "#field-filter-person-status", "1 person matches")

      type(lv, "nobody at all")
      assert offered(lv) == []
      assert has_element?(lv, "#field-filter-person-empty[role=presentation]", "No one matches")
      assert has_element?(lv, "#field-filter-person-status", "No one matches")

      render_hook(lv, "person_filter_close", %{})
      assert has_element?(lv, "#{@search}[aria-expanded=false]")
      refute has_element?(lv, "#field-filter-person-listbox")
    end

    test "a named person is found by a whole email, never by part of it, and it is never drawn",
         %{conn: conn, prefix: prefix} do
      # A third person: the signed-in admin's own address may be on the page.
      alex = person("Alex Kim", %{email: "alex-#{uniq()}@pfl-hidden.example"})
      email = to_string(alex.email)
      lv = open(conn, prefix)
      refute render(lv) =~ "pfl-hidden.example"

      lv |> element(@search) |> render_focus()
      assert "Alex Kim" in offered(lv)
      refute render(lv) =~ "pfl-hidden.example"

      type(lv, "pfl-hidden")
      assert offered(lv) == []

      type(lv, String.slice(email, 0..-2//1))
      assert offered(lv) == []

      type(lv, "  " <> String.upcase(email) <> " ")
      assert offered(lv) == ["Alex Kim"]

      pick(lv, alex)
      # The search text is now the name; the address the editor typed is gone.
      assert has_element?(lv, ~s(#{@search}[value="Alex Kim"]))
      refute render(lv) =~ "pfl-hidden.example"
    end

    test "a person without a name is listed, and found, by their email", %{
      conn: conn,
      prefix: prefix
    } do
      unnamed = person(nil, %{email: "nameless-#{uniq()}@example.com"})
      lv = open(conn, prefix)

      type(lv, "nameless")
      assert offered(lv) == [to_string(unnamed.email)]
    end

    test "people of one name get distinct labels with no email", %{conn: conn, prefix: prefix} do
      a = person("Sam Doe")
      b = person("Sam Doe")
      lv = open(conn, prefix)

      type(lv, "sam doe")
      labels = offered(lv)

      assert length(labels) == 2
      assert length(Enum.uniq(labels)) == 2
      assert Enum.all?(labels, &(&1 =~ ~r/\ASam Doe \([0-9a-f]{4,}\)\z/))
      refute Enum.any?(labels, &(&1 =~ "@"))

      pick(lv, a)
      a_label = Enum.find(labels, &String.contains?(&1, String.slice(a.id, 0, 4)))
      assert has_element?(lv, ~s(#{@search}[value="#{a_label}"]))
      refute a_label == Enum.find(labels, &String.contains?(&1, String.slice(b.id, 0, 4)))
    end

    test "twenty are listed and the rest counted", %{conn: conn, prefix: prefix} do
      for n <- 1..24, do: person("Crowd #{String.pad_leading("#{n}", 2, "0")}")
      lv = open(conn, prefix)

      type(lv, "crowd")
      assert length(offered(lv)) == 20
      assert has_element?(lv, "#field-filter-person-more[role=presentation]", "4 more")
      assert has_element?(lv, "#field-filter-person-status", "4 more")

      type(lv, "crowd 24")
      assert offered(lv) == ["Crowd 24"]
      refute has_element?(lv, "#field-filter-person-more")
    end

    test "an over-long query is cut, not refused", %{conn: conn, prefix: prefix} do
      lv = open(conn, prefix)
      max = KilnCMS.CMS.ListFieldQuery.max_value_length()

      type(lv, String.duplicate("x", max + 50))
      assert String.length(draft(lv).query) == max
    end
  end

  describe "picking" do
    test "a pick before any change event belongs to the field on screen, and filters the list",
         %{conn: conn, admin: admin, prefix: prefix} do
      # The type's first field is the person field: the draft starts with no
      # field, and the form draws this one.
      define!(admin, "owner", %{field_type: :user})
      alex = person("Alex Kim")
      robin = person("Robin Vale")
      hers = a_page(prefix, %{"owner" => alex.id})
      _his = a_page(prefix, %{"owner" => robin.id})
      _nobodys = a_page(prefix, %{})

      lv = open(conn, prefix)
      assert has_element?(lv, @picker)
      assert draft(lv).field == nil

      lv |> element(@search) |> render_focus()
      pick(lv, alex)

      assert draft(lv).field == "owner"
      assert has_element?(lv, ~s(#{@value}[value="#{alex.id}"]))
      assert has_element?(lv, ~s(#{@search}[value="Alex Kim"][aria-expanded=false]))
      refute has_element?(lv, "#field-filter-person-listbox")
      assert has_element?(lv, "#field-filter-person-status", "Alex Kim picked")
      assert has_element?(lv, ~s(#{@picker}[data-picked="Alex Kim"][data-query="Alex Kim"]))

      add(lv, "owner", "eq", alex.id)
      assert assert_patch(lv) =~ "cf="

      assert ids(render(lv)) == [hers.id]
      assert has_element?(lv, "#field-filter-chip-0", "Owner is Alex Kim")
      # The form is ready for the next condition.
      assert has_element?(lv, ~s(#{@value}[value=""]))
      assert has_element?(lv, ~s(#{@search}[value=""]))
    end

    test "a people list: has and doesn't have", %{conn: conn, admin: admin, prefix: prefix} do
      define!(admin, "owners", %{field_type: :user, multiple: true})
      alex = person("Alex Kim")
      robin = person("Robin Vale")
      both = a_page(prefix, %{"owners" => [alex.id, robin.id]})
      one = a_page(prefix, %{"owners" => [robin.id]})

      lv = open(conn, prefix)
      lv |> element(@search) |> render_focus()
      pick(lv, alex)
      add(lv, "owners", "has", alex.id)
      assert_patch(lv)

      assert ids(render(lv)) == [both.id]
      assert has_element?(lv, "#field-filter-chip-0", "Owners has Alex Kim")

      lv |> element("#field-filter-chip-0") |> render_click()
      assert_patch(lv)
      add(lv, "owners", "has_none", alex.id)
      assert_patch(lv)

      assert ids(render(lv)) == [one.id]
      assert has_element?(lv, "#field-filter-chip-0", "Owners doesn't have Alex Kim")
    end

    test "typing after a pick drops it; the pick's own label keeps it", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "owner", %{field_type: :user})
      alex = person("Alex Kim")
      lv = open(conn, prefix)

      type(lv, "al")
      pick(lv, alex)
      sync = draft(lv).sync

      # A debounced change that carries the label (the hook wrote it in as it
      # picked) leaves the pick alone, and the list closed.
      type(lv, "Alex Kim")
      assert has_element?(lv, ~s(#{@value}[value="#{alex.id}"]))
      assert has_element?(lv, "#{@search}[aria-expanded=false]")
      assert draft(lv).sync == sync

      # The half-typed text arriving late is other text: the pick is dropped
      # and the list is open again, so the editor sees they must pick.
      type(lv, "al")
      assert has_element?(lv, ~s(#{@value}[value=""]))
      assert has_element?(lv, "#{@search}[aria-expanded=true]")
      assert has_element?(lv, ~s(#{@picker}[data-picked=""]))
      assert "Alex Kim" in offered(lv)
    end

    test "a person outside the site, or erased, is not offered and cannot be picked", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "owner", %{field_type: :user})
      _alex = person("Alex Kim")
      elsewhere = outsider("Elsewhere Person")
      erased = person("Erased Person", %{anonymized_at: DateTime.utc_now()})

      lv = open(conn, prefix)
      lv |> element(@search) |> render_focus()
      assert offered(lv) == ["Alex Kim", "Site Admin"]

      for {hidden, name} <- [{elsewhere, "Elsewhere"}, {erased, "Erased"}] do
        type(lv, name)
        assert offered(lv) == []
        type(lv, to_string(hidden.email))
        assert offered(lv) == []
        refute has_element?(lv, "#field-filter-person-opt-#{hidden.id}")
      end

      # A forged pick of either, of an id nobody has, and of nonsense: the
      # same nothing each time.
      before = draft(lv)

      for id <- [elsewhere.id, erased.id, Ecto.UUID.generate(), "nope", ""] do
        render_hook(lv, "person_filter_pick", %{"id" => id})
        assert draft(lv) == before
        assert has_element?(lv, ~s(#{@value}[value=""]))
      end

      refute render(lv) =~ "Elsewhere Person"
      refute render(lv) =~ "Erased Person"
    end
  end

  describe "a person submitted through the form" do
    setup %{admin: admin} do
      define!(admin, "owner", %{field_type: :user})
      define!(admin, "owners", %{field_type: :user, multiple: true})
      :ok
    end

    test "an id that is not one of the site's people is refused, in one voice", %{
      conn: conn,
      prefix: prefix
    } do
      page = a_page(prefix, %{})
      elsewhere = outsider("Elsewhere Person")
      erased = person("Erased Person", %{anonymized_at: DateTime.utc_now()})
      lv = open(conn, prefix)

      flashes =
        for id <- [elsewhere.id, erased.id, Ecto.UUID.generate()],
            {field, op} <- [{"owner", "eq"}, {"owners", "has"}, {"owners", "has_none"}] do
          html = add(lv, field, op, id)

          refute has_element?(lv, "#field-filter-chip-0")
          assert ids(html) == [page.id]
          assert html =~ "not valid here"

          lv |> element("#flash-error") |> render() |> Floki.parse_fragment!() |> Floki.text()
        end

      assert length(Enum.uniq(flashes)) == 1
      # Nothing was patched: the URL carries no condition.
      refute render(lv) =~ "cf="
      assert Process.alive?(lv.pid)
    end

    test "someone who left the site between the page load and the submit is refused", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      a_page(prefix, %{})
      leaver = person("Leaving Person")
      here = membership(leaver, Accounts.default_org(), :viewer)
      membership(leaver, other_org())

      lv = open(conn, prefix)
      lv |> element(@search) |> render_focus()
      pick(lv, leaver)
      assert has_element?(lv, ~s(#{@value}[value="#{leaver.id}"]))

      Accounts.remove_org_membership!(here, actor: admin)

      html = add(lv, "owner", "eq", leaver.id)
      assert html =~ "not valid here"
      refute has_element?(lv, "#field-filter-chip-0")
    end

    test "the count and the emptiness test are not people", %{conn: conn, prefix: prefix} do
      a_page(prefix, %{})
      lv = open(conn, prefix)

      add(lv, "owners", "count", "2")
      assert_patch(lv)
      assert has_element?(lv, "#field-filter-chip-0", "item count = 2")

      add(lv, "owner", "null", "true")
      assert_patch(lv)
      assert has_element?(lv, "#field-filter-chip-0", "Owner is empty")
    end
  end

  describe "chips" do
    setup %{admin: admin} do
      define!(admin, "owner", %{field_type: :user})
      :ok
    end

    test "a URL naming one of the site's people shows their name", %{conn: conn, prefix: prefix} do
      alex = person("Alex Kim")
      hers = a_page(prefix, %{"owner" => alex.id})
      a_page(prefix, %{})

      lv = open(conn, prefix, %{"cf" => "owner:eq:#{alex.id}"})

      assert has_element?(lv, "#field-filter-chip-0", "Owner is Alex Kim")
      assert ids(render(lv)) == [hers.id]
    end

    test "a hidden, a departed and a missing id all read \"Unknown person\", and still filter",
         %{conn: conn, admin: admin, prefix: prefix} do
      elsewhere = outsider("Elsewhere Person")
      erased = person("Erased Person", %{anonymized_at: DateTime.utc_now()})

      leaver = person("Leaving Person")
      here = membership(leaver, Accounts.default_org(), :viewer)
      membership(leaver, other_org())
      Accounts.remove_org_membership!(here, actor: admin)

      missing = Ecto.UUID.generate()
      theirs = a_page(prefix, %{"owner" => leaver.id})
      a_page(prefix, %{})

      chips =
        for id <- [elsewhere.id, erased.id, leaver.id, missing] do
          lv = open(conn, prefix, %{"cf" => "owner:eq:#{id}"})

          # An old URL with an id still loads and still filters.
          assert ids(render(lv)) == if(id == leaver.id, do: [theirs.id], else: [])
          refute render(lv) =~ "Elsewhere Person"
          refute render(lv) =~ "Leaving Person"

          lv |> element("#field-filter-chip-0") |> render()
        end

      assert Enum.all?(chips, &(&1 =~ "Owner is Unknown person"))

      # The four chips differ in nothing.
      assert chips |> Enum.uniq() |> length() == 1
    end

    test "a saved view carrying a person condition shows the name", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      alex = person("Alex Kim")

      view =
        CMS.create_saved_view!(
          %{name: "Alex's", params: %{"type" => "page", "cf" => "owner:eq:#{alex.id}"}},
          actor: admin
        )

      {:ok, lv, _html} = live(conn, "/editor?type=page&q=#{prefix}")
      lv |> element("#view-#{view.id}") |> render_click()
      assert_patch(lv)

      assert has_element?(lv, "#field-filter-chip-0", "Owner is Alex Kim")
      refute has_element?(lv, "#view-stale-#{view.id}")
    end

    test "a long name is cut; the suffix that tells two people apart is not", %{
      conn: conn,
      prefix: prefix
    } do
      name = String.duplicate("Alexandria ", 6) |> String.trim()
      a = person(name)
      _b = person(name)

      lv = open(conn, prefix, %{"cf" => "owner:eq:#{a.id}"})
      chip = lv |> element("#field-filter-chip-0") |> render()

      assert chip =~ ~r/Owner is Alexandria .*\(#{String.slice(a.id, 0, 4)}[0-9a-f]*\)/
      refute chip =~ name
    end
  end

  describe "where there is no picker" do
    test "an editor whose read restriction hides the person field", %{
      conn: _conn,
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "owner", %{field_type: :user, private: true})
      define!(admin, "note", %{})
      alex = person("Alex Kim")
      a_page(prefix, %{"owner" => alex.id})

      restricted = signed_in(:editor, %{field_read_grants: %{"page" => []}})
      lv = open(log_in(build_conn(), restricted), prefix)

      assert has_element?(lv, "#field-filter-field option[value=note]")
      refute has_element?(lv, "#field-filter-field option[value=owner]")
      refute has_element?(lv, @picker)
      # No roster was read for them.
      assert people(lv) == nil

      before = draft(lv)

      for {event, params} <- [
            {"person_filter_open", %{}},
            {"person_filter_search", %{"person_q" => "alex"}},
            {"person_filter_pick", %{"id" => alex.id}},
            {"person_filter_close", %{}}
          ] do
        html = render_hook(lv, event, params)
        assert draft(lv) == before
        refute html =~ "Alex Kim"
      end

      # Nor can they filter by it, by form or by URL.
      assert add(lv, "owner", "eq", alex.id) =~ "not valid here"
      refute has_element?(lv, "#field-filter-chip-0")

      lv = open(log_in(build_conn(), restricted), prefix, %{"cf" => "owner:eq:#{alex.id}"})
      refute has_element?(lv, "#field-filter-chip-0")
      refute render(lv) =~ "Alex Kim"
    end

    test "an unrestricted editor gets the picker for the same private field", %{
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "owner", %{field_type: :user, private: true})
      alex = person("Alex Kim")

      lv = open(log_in(build_conn(), signed_in(:editor)), prefix)
      lv |> element(@search) |> render_focus()
      assert "Alex Kim" in offered(lv)
      pick(lv, alex)
      assert has_element?(lv, ~s(#{@value}[value="#{alex.id}"]))
    end

    test "a list of several types", %{conn: conn, admin: admin, prefix: prefix} do
      define!(admin, "owner", %{field_type: :user})
      alex = person("Alex Kim")

      {:ok, lv, _html} = live(conn, "/editor?q=#{prefix}")
      lv |> element("#toggle-filters") |> render_click()

      refute has_element?(lv, @picker)
      assert people(lv) == nil
      before = draft(lv)

      for {event, params} <- [
            {"person_filter_open", %{}},
            {"person_filter_search", %{"person_q" => "alex"}},
            {"person_filter_pick", %{"id" => alex.id}},
            {"person_filter_close", %{}}
          ] do
        render_hook(lv, event, params)
        assert draft(lv) == before
      end

      assert Process.alive?(lv.pid)
    end

    test "a type with no person field reads no roster, and the events do nothing", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "note", %{})
      alex = person("Alex Kim")
      lv = open(conn, prefix)

      assert has_element?(lv, "#field-filter-value[type=text]")
      assert people(lv) == nil
      before = draft(lv)

      render_hook(lv, "person_filter_pick", %{"id" => alex.id})
      render_hook(lv, "person_filter_search", %{"person_q" => "alex"})
      assert draft(lv) == before
      refute render(lv) =~ "Alex Kim"
    end

    test "a picker event of the wrong shape changes nothing", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "owner", %{field_type: :user})
      lv = open(conn, prefix)
      before = draft(lv)

      render_hook(lv, "person_filter_pick", %{"id" => ["x"]})
      render_hook(lv, "person_filter_pick", %{})
      render_hook(lv, "person_filter_search", %{"person_q" => %{"a" => "b"}})

      assert draft(lv) == before
      assert Process.alive?(lv.pid)
    end
  end
end
