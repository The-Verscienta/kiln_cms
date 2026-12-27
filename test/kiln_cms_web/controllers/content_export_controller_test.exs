defmodule KilnCMSWeb.ContentExportControllerTest do
  @moduledoc """
  The content list as a download (#2293): `GET /editor/content/export.csv|json`.

  Editor-gated; the rows are the list's (same params, same type scope, same
  policies); the columns are the user's saved list columns; limits (rows,
  rate, time) refuse loudly instead of truncating.
  """
  # async: false — the row cap and the time limit are `Application` env
  # (`:content_export`), and the `:export` bucket is lowered through the
  # `RateLimit` env, which is node-wide. Both are put back on exit.
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.Post
  alias KilnCMS.RateLimitHelpers
  alias KilnCMS.Test.BudgetWindow
  alias KilnCMSWeb.ContentExport
  alias KilnCMSWeb.CSV

  @password "password123456"
  @bom <<0xEF, 0xBB, 0xBF>>

  defp uniq, do: System.unique_integer([:positive])

  defp authed_user(role, attrs \\ %{}) do
    email = "export-#{uniq()}@example.com"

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

  defp define!(admin, name, attrs) do
    CMS.create_field_definition!(
      Map.merge(
        %{content_type: :page, name: name, label: String.capitalize(name), field_type: :string},
        attrs
      ),
      actor: admin
    )
  end

  defp a_page(prefix, custom_fields \\ %{}, attrs \\ %{}) do
    Ash.Seed.seed!(
      Page,
      Map.merge(
        %{
          title: "#{prefix} page #{uniq()}",
          slug: "exp-#{uniq()}",
          state: :draft,
          custom_fields: custom_fields
        },
        attrs
      )
    )
  end

  defp save_columns(user, names, type \\ "page"),
    do:
      Accounts.set_content_list_columns!(user, Accounts.default_org_id(), type, names,
        actor: user
      )

  defp csv(conn, params), do: get(conn, "/editor/content/export.csv", params)
  defp json_export(conn, params), do: get(conn, "/editor/content/export.json", params)

  # Rows of a CSV body as maps keyed by header.
  defp table(conn) do
    body = response(conn, 200)
    assert String.starts_with?(body, @bom)
    [header | rows] = CSV.parse(body)
    Enum.map(rows, &(header |> Enum.zip(&1) |> Map.new()))
  end

  defp rows_json(conn), do: conn |> response(200) |> Jason.decode!()

  setup %{conn: conn} do
    RateLimitHelpers.restore_limits_on_exit()
    original = Application.get_env(:kiln_cms, :content_export)

    on_exit(fn ->
      if original,
        do: Application.put_env(:kiln_cms, :content_export, original),
        else: Application.delete_env(:kiln_cms, :content_export)
    end)

    admin = authed_user(:admin)
    prefix = "Exp#{uniq()}"

    define!(admin, "price", %{field_type: :integer})
    define!(admin, "flag", %{field_type: :boolean})
    define!(admin, "note", %{field_type: :string})
    define!(admin, "related", %{field_type: :reference, target_type: "post"})
    define!(admin, "owner", %{field_type: :user})
    define!(admin, "photo", %{field_type: :media})
    define!(admin, "secret", %{field_type: :string, private: true})

    %{conn: log_in(conn, admin), admin: admin, prefix: prefix}
  end

  describe "who may download" do
    test "a viewer and an anonymous visitor are refused", %{conn: conn} do
      viewer = authed_user(:viewer)

      for format <- [:csv, :json], c <- [log_in(build_conn(), viewer), build_conn()] do
        conn = get(c, "/editor/content/export.#{format}")
        assert json_response(conn, 403)["error"] == "editor_required"
      end

      assert conn
    end

    test "an editor scoped to posts cannot ask for pages, and gets only posts otherwise", %{
      prefix: prefix
    } do
      scoped = authed_user(:editor, %{editable_types: ["post"]})
      page = a_page(prefix)

      post =
        Ash.Seed.seed!(Post, %{title: "#{prefix} post", slug: "exp-#{uniq()}", state: :draft})

      conn = log_in(build_conn(), scoped)

      assert conn |> csv(%{"type" => "page"}) |> json_response(403)

      rows = conn |> csv(%{"q" => prefix}) |> table()
      assert Enum.map(rows, & &1["id"]) == [post.id]
      refute post.id == page.id
    end

    test "a custom role with narrowed readable types leaks no rows of the types it cannot read",
         %{prefix: prefix} do
      reader = authed_user(:editor, %{editable_types: ["post"], readable_types: ["post"]})
      a_page(prefix)
      conn = log_in(build_conn(), reader)

      assert [] = conn |> csv(%{"q" => prefix}) |> table()
    end
  end

  describe "the file" do
    test "is a UTF-8 BOM, the fixed header and the list's rows, with safe headers", %{
      conn: conn,
      prefix: prefix
    } do
      page = a_page(prefix)
      _other = a_page("Other#{uniq()}")

      conn = csv(conn, %{"type" => "page", "q" => prefix, "status" => "draft"})

      assert [row] = table(conn)

      assert Map.take(row, ~w(id type title slug status locale)) == %{
               "id" => page.id,
               "type" => "page",
               "title" => page.title,
               "slug" => page.slug,
               "status" => "draft",
               "locale" => page.locale
             }

      assert row["updated_at"] =~ ~r/^\d{4}-\d\d-\d\dT/
      assert [ct] = get_resp_header(conn, "content-type")
      assert ct =~ "text/csv"
      assert [cd] = get_resp_header(conn, "content-disposition")
      assert cd =~ ~r/^attachment; filename="content-page-\d{4}-\d\d-\d\d\.csv"$/
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    test "JSON is an array of objects with the fixed columns and a `fields` object", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      page = a_page(prefix, %{"price" => -5, "flag" => true})
      save_columns(admin, ["price", "flag"])

      conn = json_export(conn, %{"type" => "page", "q" => prefix})

      assert [row] = rows_json(conn)
      assert row["id"] == page.id
      assert row["fields"] == %{"price" => -5, "flag" => true}
      assert [cd] = get_resp_header(conn, "content-disposition")
      assert cd =~ ~r/filename="content-page-[\d-]+\.json"/
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "an empty result is a header only (CSV) or an empty array (JSON)", %{conn: conn} do
      assert [] = conn |> csv(%{"q" => "no-such-#{uniq()}"}) |> table()
      assert [] = conn |> json_export(%{"q" => "no-such-#{uniq()}"}) |> rows_json()
    end

    test "a field named like a fixed column is headed `fields.<name>`", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      define!(admin, "slug", %{field_type: :string})
      a_page(prefix, %{"slug" => "from-field"})
      save_columns(admin, ["slug"])

      assert [row] = conn |> csv(%{"type" => "page", "q" => prefix}) |> table()
      assert row["fields.slug"] == "from-field"
      assert row["slug"] =~ "exp-"
    end
  end

  describe "columns" do
    test "are the saved ones, never the URL's, numbers stay numbers and strings stay guarded",
         %{conn: conn, admin: admin, prefix: prefix} do
      a_page(prefix, %{"price" => -5, "note" => "=1+1"})
      save_columns(admin, ["price", "note"])

      conn = csv(conn, %{"type" => "page", "q" => prefix, "columns" => "flag"})
      [row] = table(conn)

      assert (Map.keys(row) -- ~w(id type title slug status locale updated_at)) |> Enum.sort() ==
               ["note", "price"]

      # `CSV.parse/1` undoes the guard, so look at the raw body for it.
      body = response(conn, 200)
      assert body =~ ",-5,"
      refute body =~ "'-5"
      assert body =~ "'=1+1"
      assert row["price"] == "-5"
      assert row["note"] == "=1+1"
    end

    test "a type=all list on a site with several types has fixed columns only", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      a_page(prefix, %{"price" => 1})
      save_columns(admin, ["price"])

      assert [row] = conn |> csv(%{"q" => prefix}) |> table()
      refute Map.has_key?(row, "price")
    end

    test "references show a readable label; booleans, media and people are typed", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      target =
        Ash.Seed.seed!(Post, %{title: "Target #{uniq()}", slug: "t-#{uniq()}", state: :draft})

      named =
        Ash.Seed.seed!(User, %{
          email: "named-#{uniq()}@example.com",
          name: "Ada Lovelace",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        })

      a_page(prefix, %{
        "related" => %{"id" => target.id, "type" => "post", "slug" => "stale", "title" => "stale"},
        "flag" => false,
        "owner" => named.id,
        "photo" => %{"url" => "/uploads/x/photo.jpg", "alt" => "A photo"}
      })

      save_columns(admin, ["related", "flag", "owner", "photo"])

      # A `:user` field is always private (#2044), so people need the opt-in.
      private = %{"type" => "page", "q" => prefix, "private" => "1"}
      [row] = conn |> csv(private) |> table()

      assert row["related"] == target.title
      assert row["flag"] == "false"
      assert row["owner"] == "Ada Lovelace"
      assert row["photo"] == "photo.jpg"

      body = conn |> json_export(private) |> response(200)
      refute body =~ to_string(named.email)
      refute body =~ "stale"
      assert [%{"fields" => fields}] = Jason.decode!(body)

      assert fields == %{
               "related" => %{"id" => target.id, "label" => target.title},
               "flag" => false,
               "owner" => "Ada Lovelace",
               "photo" => "photo.jpg"
             }
    end

    test "a list field is one cell: items joined with \"; \", each guarded; JSON an array (#2679)",
         %{conn: conn, admin: admin, prefix: prefix} do
      define!(admin, "tags", %{field_type: :string, multiple: true})
      define!(admin, "scores", %{field_type: :integer, multiple: true})
      define!(admin, "owners", %{field_type: :user, multiple: true})

      ada =
        Ash.Seed.seed!(User, %{
          email: "ada-#{uniq()}@example.com",
          name: "Ada",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        })

      gone = Ecto.UUID.generate()

      mint =
        a_page(prefix, %{
          "tags" => ["mint", "=cmd()"],
          "scores" => [3, -5],
          "owners" => [ada.id, gone]
        })

      _sage = a_page(prefix, %{"tags" => ["sage"]})
      save_columns(admin, ["tags", "scores", "owners"])

      params = %{"type" => "page", "q" => prefix, "private" => "1", "cf" => "tags:has:mint"}
      conn_csv = csv(conn, params)
      assert [row] = table(conn_csv)
      assert row["id"] == mint.id
      assert row["tags"] == "mint; '=cmd()"
      assert row["scores"] == "3; -5"
      assert row["owners"] == "Ada; Unavailable"

      # Every text item is guarded where it sits, not just the cell's start.
      assert response(conn_csv, 200) =~ "mint; '=cmd()"

      assert [%{"fields" => fields}] = conn |> json_export(params) |> rows_json()

      assert fields == %{
               "tags" => ["mint", "=cmd()"],
               "scores" => [3, -5],
               "owners" => ["Ada", "Unavailable"]
             }

      # A count condition, and the people column needs the private opt-in.
      counted = %{"type" => "page", "q" => prefix, "cf" => "tags:count:1"}
      assert [only] = conn |> csv(counted) |> table()
      refute Map.has_key?(only, "owners")
      assert only["tags"] == "sage"
    end

    test "a person without a name shows as such, never as their email", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      email = "nameless-#{uniq()}@example.com"

      nameless =
        Ash.Seed.seed!(User, %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        })

      a_page(prefix, %{"owner" => nameless.id})
      save_columns(admin, ["owner"])

      private = %{"type" => "page", "q" => prefix, "private" => "1"}

      for body <- [
            conn |> csv(private) |> response(200),
            conn |> json_export(private) |> response(200)
          ] do
        refute body =~ email
        assert body =~ "Unnamed user"
      end

      # Without the opt-in the person column is not exported at all.
      refute conn |> csv(%{"type" => "page", "q" => prefix}) |> response(200) =~ "Unnamed user"
    end

    test "an unreadable reference is Unavailable and its title and slug appear nowhere", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      other = KilnCMS.OrgFixtures.org("exp-other")

      secret =
        Ash.Seed.seed!(Post, %{
          title: "SECRET-TITLE-#{uniq()}",
          slug: "secret-#{uniq()}",
          state: :draft,
          org_id: other.id
        })

      a_page(prefix, %{
        "related" => %{
          "id" => secret.id,
          "type" => "post",
          "slug" => secret.slug,
          "title" => secret.title
        }
      })

      save_columns(admin, ["related"])

      csv_body = conn |> csv(%{"type" => "page", "q" => prefix}) |> response(200)
      json_body = conn |> json_export(%{"type" => "page", "q" => prefix}) |> response(200)

      for body <- [csv_body, json_body] do
        assert body =~ "Unavailable"
        refute body =~ secret.title
        refute body =~ secret.slug
        refute body =~ secret.id
      end

      assert [%{"fields" => %{"related" => %{"id" => nil, "label" => "Unavailable"}}}] =
               Jason.decode!(json_body)
    end

    test "private fields are exported only with the opt-in", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      a_page(prefix, %{"secret" => "hush", "price" => 3})
      save_columns(admin, ["secret", "price"])

      params = %{"type" => "page", "q" => prefix}

      assert [row] = conn |> csv(params) |> table()
      refute Map.has_key?(row, "secret")
      assert row["price"] == "3"
      refute conn |> json_export(params) |> response(200) |> String.contains?("hush")

      assert [row] = conn |> csv(Map.put(params, "private", "1")) |> table()
      assert row["secret"] == "hush"
    end

    test "private columns need an editor: the opt-in alone does not widen a custom role's view",
         %{admin: admin, prefix: prefix} do
      a_page(prefix, %{"secret" => "hush"})
      editor = authed_user(:editor)
      save_columns(editor, ["secret"])
      assert admin

      assert [row] =
               log_in(build_conn(), editor)
               |> csv(%{"type" => "page", "q" => prefix, "private" => "1"})
               |> table()

      # An editor sees private fields in the content editor, so this is allowed;
      # without the opt-in the same request has no such column.
      assert row["secret"] == "hush"

      assert [row] =
               log_in(build_conn(), editor) |> csv(%{"type" => "page", "q" => prefix}) |> table()

      refute Map.has_key?(row, "secret")
    end
  end

  describe "scope" do
    test "the list's filters apply: a field filter and a field sort", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      cheap = a_page(prefix, %{"price" => 3})
      mid = a_page(prefix, %{"price" => 30})
      high = a_page(prefix, %{"price" => 300})
      save_columns(admin, ["price"])

      params = %{"type" => "page", "q" => prefix, "cf" => "price:gte:10"}
      ids = fn conn -> conn |> table() |> Enum.map(& &1["id"]) end

      assert conn |> csv(params) |> ids.() |> Enum.sort() == Enum.sort([mid.id, high.id])

      sorted = csv(conn, Map.put(params, "sort", "-field:price"))
      assert ids.(sorted) == [high.id, mid.id]

      ascending = csv(conn, %{"type" => "page", "q" => prefix, "sort" => "field:price"})
      assert ids.(ascending) == [cheap.id, mid.id, high.id]
    end

    test "ids export only those rows, ignore the other filters, and drop foreign ids", %{
      conn: conn,
      prefix: prefix
    } do
      mine = a_page(prefix)
      other_org = KilnCMS.OrgFixtures.org("exp-ids")

      foreign =
        a_page(prefix, %{}, %{org_id: other_org.id})

      _unselected = a_page(prefix)

      params = %{"type" => "page", "ids" => Enum.join([mine.id, foreign.id], ","), "q" => "nope"}
      assert [row] = conn |> csv(params) |> table()
      assert row["id"] == mine.id
    end

    test "ids that are not UUIDs, an empty selection and an oversized one are refused", %{
      conn: conn
    } do
      for ids <- ["not-a-uuid", Ecto.UUID.generate() <> ",x", "", ","] do
        assert conn |> csv(%{"ids" => ids}) |> json_response(400)
      end

      many = Enum.map_join(1..101, ",", fn _ -> Ecto.UUID.generate() end)
      assert %{"error" => "too_many_ids"} = conn |> csv(%{"ids" => many}) |> json_response(400)
      assert conn |> csv(%{"ids" => %{"a" => "b"}}) |> json_response(400)
    end

    test "an unknown type is refused rather than exported as everything", %{conn: conn} do
      assert conn |> csv(%{"type" => "no-such-type"}) |> json_response(403)
    end
  end

  describe "a refusal in the browser" do
    # A link clicked in the list asks for HTML: back to the list with the reason.
    defp browser(conn), do: Plug.Conn.put_req_header(conn, "accept", "text/html")

    test "a bad selection returns to the list without the ids, with a flash", %{conn: conn} do
      conn = conn |> browser() |> csv(%{"type" => "page", "ids" => "nope", "private" => "1"})

      assert redirected_to(conn) == "/editor?type=page"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "not a list of content ids"
    end

    test "an unknown type returns to the list without it", %{conn: conn} do
      conn = conn |> browser() |> csv(%{"type" => "no-such-type", "q" => "x"})

      assert redirected_to(conn) == "/editor?q=x"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "cannot export"
    end

    test "over the cap returns to the same filtered list", %{conn: conn, prefix: prefix} do
      Application.put_env(:kiln_cms, :content_export, max_rows: 1)
      for _ <- 1..2, do: a_page(prefix)

      conn = conn |> browser() |> csv(%{"q" => prefix})

      assert redirected_to(conn) == "/editor?q=#{prefix}"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "more than 1 rows"
    end

    test "a script that does not ask for HTML still gets JSON", %{conn: conn} do
      assert %{"error" => "invalid_ids"} =
               conn |> csv(%{"ids" => "nope"}) |> json_response(400)
    end
  end

  describe "limits" do
    test "over the row cap is a 413 with a message, never a truncated file", %{
      conn: conn,
      prefix: prefix
    } do
      Application.put_env(:kiln_cms, :content_export, max_rows: 3)
      for _ <- 1..4, do: a_page(prefix)

      assert %{"error" => "too_many_rows", "message" => message} =
               conn |> csv(%{"q" => prefix}) |> json_response(413)

      assert message =~ "3"
      assert conn |> json_export(%{"q" => prefix}) |> json_response(413)

      # At the cap exactly is fine.
      Application.put_env(:kiln_cms, :content_export, max_rows: 4)
      assert length(conn |> csv(%{"q" => prefix}) |> table()) == 4
    end

    test "the cap is per export across types, not per type", %{conn: conn, prefix: prefix} do
      Application.put_env(:kiln_cms, :content_export, max_rows: 3)
      for _ <- 1..2, do: a_page(prefix)

      for n <- 1..2,
          do:
            Ash.Seed.seed!(Post, %{title: "#{prefix} #{n}", slug: "exp-#{uniq()}", state: :draft})

      assert conn |> csv(%{"q" => prefix}) |> json_response(413)
    end

    test "the :export bucket is per actor and answers 429", %{conn: conn, prefix: prefix} do
      # A window that opened as the test started (#3651): at the shipped
      # one-minute scale a minute boundary between the exports lets the third
      # one through.
      RateLimitHelpers.put_limit(:export, 2, BudgetWindow.fresh_window_ms())
      other = log_in(build_conn(), authed_user(:editor))

      for _ <- 1..2, do: assert(conn |> csv(%{"q" => prefix}) |> response(200))
      assert conn |> csv(%{"q" => prefix}) |> response(429)
      assert [retry] = conn |> csv(%{"q" => prefix}) |> get_resp_header("retry-after")
      assert String.to_integer(retry) >= 1

      # Another account's budget is untouched.
      assert other |> csv(%{"q" => prefix}) |> response(200)
    end

    test "the shipped :export default is ten a minute" do
      assert {10, 60_000} = KilnCMSWeb.RateLimit.default_limits()[:export]
    end

    test "HEAD neither bills the budget nor streams", %{conn: conn, prefix: prefix} do
      # A window that opened as the test started (#3651): a minute boundary
      # before the GET would let it through even if a HEAD had billed.
      RateLimitHelpers.put_limit(:export, 1, BudgetWindow.fresh_window_ms())

      for _ <- 1..3 do
        conn = head(conn, "/editor/content/export.csv?q=#{prefix}")
        assert response(conn, 200) == ""
      end

      assert conn |> csv(%{"q" => prefix}) |> response(200)
    end

    test "a failure part-way raises instead of ending the download cleanly", %{
      conn: conn,
      prefix: prefix
    } do
      # Past the time limit before the first page: the failure happens after
      # the response has started, which is what must stay visible.
      Application.put_env(:kiln_cms, :content_export, time_limit_ms: -1)
      a_page(prefix)

      for action <- [&csv/2, &json_export/2] do
        assert_raise ContentExport.AbortedError, ~r/time limit/, fn ->
          action.(conn, %{"q" => prefix})
        end
      end
    end

    test "the row cap is enforced again inside the stream", %{prefix: prefix} do
      # Counting passes (below the cap), reading finds more: the stream stops.
      # Drive the stream directly with a plan whose types are read over a cap
      # lowered after the count.
      admin = authed_user(:admin)
      org = Accounts.default_org()
      for _ <- 1..3, do: a_page(prefix)
      Application.put_env(:kiln_cms, :content_export, max_rows: 2)

      plan = %{
        actor: admin,
        org: org,
        types: [KilnCMS.CMS.ContentTypes.get!(:page)],
        filters:
          KilnCMSWeb.EditorLive.Filters.parse(%{"q" => prefix}, %{types: ["page"], locales: []}),
        extra: [],
        columns: [],
        options: []
      }

      assert_raise ContentExport.AbortedError, ~r/row limit/, fn ->
        Enum.to_list(ContentExport.stream(plan))
      end
    end
  end

  describe "the audit trail (#2377)" do
    # The site's `content_exported` entries by `user`, read by an admin.
    defp exports_by(user, reader) do
      KilnCMS.Security.list_events!(%{type: :content_exported, actor_id: user.id},
        actor: reader,
        tenant: Accounts.default_org_id()
      )
    end

    test "a finished export is recorded with who, from where and what — never a value or the filter",
         %{conn: conn, admin: admin, prefix: prefix} do
      a_page(prefix, %{"secret" => "hush", "price" => 3})
      save_columns(admin, ["secret", "price"])

      conn =
        conn
        |> put_req_header("user-agent", "ExportAgent/1.0")
        |> csv(%{"type" => "page", "q" => prefix, "private" => "1"})

      assert [%{"secret" => "hush"}] = table(conn)

      assert [event] = exports_by(admin, admin)
      assert event.actor_label == to_string(admin.email)
      assert event.ip == conn.remote_ip |> :inet.ntoa() |> to_string()
      assert event.user_agent == "ExportAgent/1.0"
      assert event.target_id == nil

      assert event.metadata == %{
               "type" => "page",
               "format" => "csv",
               "rows" => 1,
               "columns" => "secret,price",
               "column_count" => 2,
               "include_private" => true,
               "outcome" => "complete"
             }

      refute inspect(event) =~ "hush"
      refute inspect(event) =~ prefix
    end

    test "a JSON export of a selection records the selection's size and the scope", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      page = a_page(prefix)
      params = %{"type" => "page", "ids" => Enum.join([page.id, Ecto.UUID.generate()], ",")}
      assert [_row] = conn |> json_export(params) |> rows_json()

      assert [%{metadata: metadata}] = exports_by(admin, admin)

      assert metadata == %{
               "type" => "page",
               "format" => "json",
               "rows" => 1,
               "column_count" => 0,
               "include_private" => false,
               "outcome" => "complete",
               "selected" => 2
             }
    end

    test "include_private is what was exported, not what was asked for", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      a_page(prefix, %{"secret" => "hush", "price" => 3})
      save_columns(admin, ["price"])

      # Asked for, but no private field among the columns, and none in a
      # type=all export (no field columns at all).
      assert conn |> csv(%{"type" => "page", "q" => prefix, "private" => "1"}) |> table()
      assert conn |> csv(%{"q" => prefix, "private" => "1"}) |> table()

      assert exports_by(admin, admin) |> Enum.map(& &1.metadata["include_private"]) == [
               false,
               false
             ]
    end

    test "a type=all export records the scope as all", %{conn: conn, admin: admin, prefix: prefix} do
      a_page(prefix)
      assert conn |> csv(%{"q" => prefix}) |> table()
      assert [%{metadata: %{"type" => "all", "rows" => 1}}] = exports_by(admin, admin)
    end

    test "an export that aborts part-way is recorded with how it ended", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      Application.put_env(:kiln_cms, :content_export, time_limit_ms: -1)
      a_page(prefix)

      for action <- [&csv/2, &json_export/2] do
        assert_raise ContentExport.AbortedError, fn -> action.(conn, %{"q" => prefix}) end
      end

      events = exports_by(admin, admin)
      assert length(events) == 2

      assert events |> Enum.map(& &1.metadata["format"]) |> Enum.sort() == ["csv", "json"]

      for event <- events do
        assert %{"outcome" => "time_limit", "rows" => 0} = event.metadata
      end
    end

    test "a refusal and a HEAD export nothing and record nothing", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      viewer = authed_user(:viewer)
      assert build_conn() |> log_in(viewer) |> csv(%{}) |> json_response(403)
      assert conn |> csv(%{"type" => "no-such-type"}) |> json_response(403)
      assert conn |> csv(%{"ids" => "not-a-uuid"}) |> json_response(400)

      Application.put_env(:kiln_cms, :content_export, max_rows: 1)
      for _ <- 1..2, do: a_page(prefix)
      assert conn |> csv(%{"q" => prefix}) |> json_response(413)

      assert conn |> head("/editor/content/export.csv?q=#{prefix}") |> response(200) == ""

      assert exports_by(admin, admin) == []
      assert exports_by(viewer, admin) == []
    end

    test "the editor who exported cannot read the entry; only an admin can", %{prefix: prefix} do
      editor = authed_user(:editor)
      a_page(prefix)
      assert log_in(build_conn(), editor) |> csv(%{"q" => prefix}) |> table()

      # A non-admin's read of the log is filtered to nothing, not refused.
      assert exports_by(editor, editor) == []
      assert [_event] = exports_by(editor, authed_user(:admin))
    end

    test "an abort after the first page records the rows already sent, and re-raises", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      for _ <- 1..150, do: a_page(prefix)

      # The count passes at the shipped cap; once it has run, the cap drops to
      # one page, so the stream sends page one and aborts on page two.
      me = self()
      id = "export-audit-cap-#{uniq()}"

      :telemetry.attach(
        id,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, meta, _config ->
          if self() == me and meta.query =~ ~r/count\(/i,
            do: Application.put_env(:kiln_cms, :content_export, max_rows: 100)
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      assert_raise ContentExport.AbortedError, ~r/row limit/, fn ->
        csv(conn, %{"type" => "page", "q" => prefix})
      end

      :telemetry.detach(id)

      assert [%{metadata: %{"outcome" => "row_limit", "rows" => 100}}] =
               exports_by(admin, admin)
    end

    test "an aborted export emits :exception telemetry, a finished one :stop", %{
      conn: conn,
      prefix: prefix
    } do
      ref = make_ref()
      me = self()
      id = "export-audit-telemetry-#{uniq()}"

      :telemetry.attach_many(
        id,
        [[:kiln_cms, :content_export, :stop], [:kiln_cms, :content_export, :exception]],
        fn event, %{rows: rows}, meta, _config ->
          send(me, {ref, List.last(event), rows, meta.outcome})
          send(me, {ref, :type, meta.type})
          if meta[:kind], do: send(me, {ref, :raised, meta.kind, meta.reason})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
      a_page(prefix)

      assert conn |> csv(%{"q" => prefix}) |> table()
      assert_received {^ref, :stop, 1, :complete}
      # The scope, not the empty filter it comes from (#3816).
      assert_received {^ref, :type, "all"}
      assert conn |> csv(%{"type" => "page", "q" => prefix}) |> table()
      assert_received {^ref, :type, "page"}

      Application.put_env(:kiln_cms, :content_export, time_limit_ms: -1)
      assert_raise ContentExport.AbortedError, fn -> csv(conn, %{"q" => prefix}) end
      assert_received {^ref, :exception, 0, :time_limit}
      assert_received {^ref, :raised, :error, %ContentExport.AbortedError{}}
    end

    test "outcome/2 maps what leaves the stream" do
      alias KilnCMSWeb.ContentExportController, as: Controller

      assert Controller.outcome(:error, %ContentExport.AbortedError{reason: "time limit"}) ==
               :time_limit

      assert Controller.outcome(:error, %ContentExport.AbortedError{reason: "row limit"}) ==
               :row_limit

      assert Controller.outcome(:error, %RuntimeError{message: "boom"}) == :failed
      assert Controller.outcome(:exit, :shutdown) == :failed
      assert Controller.outcome(:throw, :x) == :failed
    end

    test "column_list/1 keeps whole names within the metadata cap" do
      alias KilnCMSWeb.ContentExportController, as: Controller

      assert Controller.column_list([]) == nil
      assert Controller.column_list(["a", "b"]) == "a,b"

      long = for n <- 1..40, do: "field_#{n}"
      joined = Controller.column_list(long)
      assert String.length(joined) <= KilnCMS.Security.Event.max_metadata_value()
      names = String.split(joined, ",")
      assert names == Enum.take(long, length(names))
      assert length(names) < 40

      assert Controller.column_list([String.duplicate("x", 201)]) == nil
    end
  end

  describe "pages" do
    test "more rows than one page are all exported, with a query count that does not grow", %{
      conn: conn,
      admin: admin,
      prefix: prefix
    } do
      target = Ash.Seed.seed!(Post, %{title: "T #{uniq()}", slug: "t-#{uniq()}", state: :draft})
      ref = %{"id" => target.id, "type" => "post", "slug" => "s", "title" => "t"}
      for _ <- 1..205, do: a_page(prefix, %{"related" => ref, "price" => 1})
      save_columns(admin, ["related", "price"])

      {count, rows} =
        count_queries(fn -> conn |> csv(%{"type" => "page", "q" => prefix}) |> table() end)

      assert length(rows) == 205
      assert length(Enum.uniq_by(rows, & &1["id"])) == 205
      assert Enum.all?(rows, &(&1["related"] == target.title))

      # Fewer pages: fewer queries; not a query per row.
      {small, _} =
        count_queries(fn ->
          conn |> csv(%{"type" => "page", "q" => prefix, "from" => "2999-01-01"}) |> table()
        end)

      # Per page: reference labels read each content resource once
      # (`LinkEndsReadable.readable_labels/3`), so the allowance follows the
      # registry, which a project overlay grows: 12 for core's three.
      resources =
        KilnCMS.CMS.ContentTypes.blocks_resources() |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

      per_page = 9 + length(resources)

      assert count < small + 3 * per_page,
             "#{count} queries for 205 rows vs #{small} for none"

      assert count < 205
    end
  end

  defp count_queries(fun) do
    ref = make_ref()
    me = self()
    id = "export-count-#{inspect(ref)}"

    :telemetry.attach(
      id,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, _meta, _config ->
        if self() == me, do: send(me, {:query, ref})
      end,
      nil
    )

    result = fun.()
    :telemetry.detach(id)
    {drain(ref, 0), result}
  end

  defp drain(ref, n) do
    receive do
      {:query, ^ref} -> drain(ref, n + 1)
    after
      0 -> n
    end
  end
end
