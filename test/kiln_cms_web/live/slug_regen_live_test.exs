defmodule KilnCMSWeb.SlugRegenLiveTest do
  @moduledoc """
  /editor/slugs (#455): admin-only access, dry-run preview, and background
  apply through the Oban worker (drained inline here) with the completion
  broadcast updating the view.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(role) do
    email = "slugregen-#{role}-#{System.unique_integer([:positive])}@example.com"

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
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  test "anonymous and non-admin users are turned away", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/slugs")

    conn = log_in(conn, authed_user(:editor))

    assert {:error,
            {:redirect,
             %{
               to: "/access-denied?needs=admin"
             }}} =
             live(conn, ~p"/editor/slugs")
  end

  test "preview lists renames and apply performs them in the background", %{conn: conn} do
    admin = authed_user(:admin)
    page = CMS.create_page!(%{title: "A Regen Live Guide"}, actor: admin)
    # Title-only edit leaves the slug stale, so include_pinned surfaces it.
    CMS.update_page!(page, %{title: "Renamed Regen Live Guide"}, actor: admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/slugs")

    html =
      lv
      |> form("#slug-regen-options", %{"kind" => "page", "include_pinned" => "true"})
      |> render_change()

    assert html =~ "regen-live-guide"
    assert html =~ "renamed-regen-live-guide"

    lv |> element(~s{button[phx-click="apply"]}) |> render_click()
    KilnCMS.DataCase.drain_oban()

    assert CMS.get_page!(page.id, actor: admin).slug == "renamed-regen-live-guide"
    # The worker's completion broadcast reaches the subscribed view.
    assert render(lv) =~ "Done:"
  end

  # The worker checks the admin again when it runs; a run it refuses must not
  # leave the page showing "Applying renames…" for good.
  test "a run the worker refuses leaves the running state, with nothing renamed", %{conn: conn} do
    admin = authed_user(:admin)
    page = CMS.create_page!(%{title: "A Regen Refused Guide"}, actor: admin)
    CMS.update_page!(page, %{title: "Renamed Regen Refused Guide"}, actor: admin)

    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/slugs")

    lv
    |> form("#slug-regen-options", %{"kind" => "page", "include_pinned" => "true"})
    |> render_change()

    assert lv |> element(~s{button[phx-click="apply"]}) |> render_click() =~ "Applying renames"

    # Demoted while the job waits.
    Ash.Seed.update!(admin, %{role: :editor})
    KilnCMS.DataCase.drain_oban()

    html = render(lv)
    refute html =~ "Applying renames"
    assert html =~ "Slug regeneration was canceled before renaming anything"
    assert CMS.get_page!(page.id, actor: authed_user(:admin)).slug == "regen-refused-guide"
  end

  # A database error reading the account is no verdict on it: the page says
  # to try again, not that the account lost its rights.
  test "a run the worker could not check says to try again", %{conn: conn} do
    admin = authed_user(:admin)
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/slugs")

    send(lv.pid, {:slug_regen_canceled, :actor_unreadable})

    html = render(lv)
    assert html =~ "Slug regeneration could not start, and nothing was renamed. Try again."
    refute html =~ "can no longer run it here"
  end

  # #1160. `SlugRegenerationWorker.enqueue/4` takes the actor but authorizes
  # nothing, so the mount guard is the only thing in front of it — and a mount
  # guard runs once. Called directly because a refused mount leaves no socket to
  # push an event down: the question is what the handler does by itself.
  test "the apply handler refuses on its own, without the mount guard in front of it" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        current_user: %{role: :editor},
        current_org: KilnCMS.Accounts.default_org()
      }
    }

    assert {:noreply, ^socket} = KilnCMSWeb.SlugRegenLive.handle_event("apply", %{}, socket)

    # Scoped to the worker this handler would have enqueued (#1354).
    refute Enum.any?(
             KilnCMS.Repo.all(Oban.Job),
             &String.starts_with?(&1.worker, "KilnCMS.CMS.Workers.SlugRegenerationWorker")
           )
  end

  # #2764: the preview scans every record without authorization, titles of
  # drafts included, and unlike "apply" it did not re-check the tier.
  test "the preview handler refuses on its own, without the mount guard in front of it" do
    socket = %Phoenix.LiveView.Socket{
      assigns: %{
        __changed__: %{},
        current_user: %{role: :editor},
        current_org: KilnCMS.Accounts.default_org(),
        kind: "all",
        include_pinned: false,
        preview: nil,
        result: nil
      }
    }

    assert {:noreply, ^socket} =
             KilnCMSWeb.SlugRegenLive.handle_event(
               "preview",
               %{"kind" => "page", "include_pinned" => "true"},
               socket
             )
  end
end
