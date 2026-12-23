defmodule KilnCMSWeb.RedirectExportControllerTest do
  @moduledoc """
  `GET /editor/redirects/export.csv` (part of #2260): admin-only, this site's
  rows only (automatic and manual), formula-guarded, and the file the
  redirects page imports back.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.Redirect
  alias KilnCMSWeb.CSV
  alias KilnCMSWeb.RedirectCSV

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  defp authed_user(role) do
    email = "rexp-#{role}-#{uniq()}@example.com"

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

  defp page(attrs \\ %{}) do
    Ash.Seed.seed!(
      Page,
      Map.merge(%{title: "T", slug: "rexp-#{uniq()}", state: :published}, attrs)
    )
  end

  test "an editor, a viewer and an anonymous visitor are refused", %{conn: conn} do
    for c <- [log_in(conn, authed_user(:editor)), log_in(build_conn(), authed_user(:viewer))] do
      assert json_response(get(c, ~p"/editor/redirects/export.csv"), 403)["error"] ==
               "admin_required"
    end

    assert build_conn() |> get(~p"/editor/redirects/export.csv") |> response(403)
  end

  test "an admin downloads this site's redirects, automatic and manual", %{conn: conn} do
    admin = authed_user(:admin)
    page = page()
    old_slug = page.slug
    renamed = CMS.update_page!(page, %{slug: "rexp-#{uniq()}"}, authorize?: false)
    manual = "/rexp-manual-#{uniq()}"

    CMS.create_redirect!(%{path: manual, target_type: "page", target_id: page.id},
      actor: admin,
      tenant: Accounts.default_org_id()
    )

    other_org = KilnCMS.OrgFixtures.org("rexp")
    theirs = page(%{org_id: other_org.id})
    foreign = "/rexp-foreign-#{uniq()}"

    Ash.Seed.seed!(Redirect, %{
      path: foreign,
      locale: "en",
      target_type: "page",
      target_id: theirs.id,
      org_id: other_org.id
    })

    conn = conn |> log_in(admin) |> get(~p"/editor/redirects/export.csv")
    body = response(conn, 200)

    assert response_content_type(conn, :csv)
    assert [disposition] = get_resp_header(conn, "content-disposition")
    assert disposition =~ ~s(attachment; filename="redirects-)
    assert String.starts_with?(body, CSV.bom())

    [header | rows] = CSV.parse(body)
    assert header == RedirectCSV.header()
    assert ["/" <> old_slug, "en", "page", renamed.slug] in rows
    assert [manual, "en", "page", renamed.slug] in rows
    refute Enum.any?(rows, &(hd(&1) == foreign))

    # The download is the import's own format: it parses and plans cleanly.
    assert {:ok, parsed} = RedirectCSV.parse(body)

    planned =
      RedirectCSV.plan(parsed, admin, Accounts.default_org_id())
      |> Enum.filter(&(&1.path in ["/" <> old_slug, manual]))

    assert [%{status: :unchanged}, %{status: :unchanged}] = planned
  end
end
