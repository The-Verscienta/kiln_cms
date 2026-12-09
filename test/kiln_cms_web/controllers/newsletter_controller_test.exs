defmodule KilnCMSWeb.NewsletterControllerTest do
  @moduledoc "Public newsletter subscribe/confirm/unsubscribe endpoints."
  use KilnCMSWeb.ConnCase, async: true

  use Oban.Testing, repo: KilnCMS.Repo

  require Ash.Query

  alias KilnCMS.Newsletter

  defp subscriber do
    Newsletter.subscribe!(
      %{email: "ctrl-#{System.unique_integer([:positive])}@example.com"},
      authorize?: false
    )
  end

  defp reload(sub), do: Newsletter.get_subscriber!(sub.id, authorize?: false)

  describe "confirm (#1664)" do
    # The emailed link is a GET, and mail scanners / link prefetchers follow it
    # before (or without) the reader. It must render a button and change nothing.
    test "GET renders a one-button page WITHOUT confirming", %{conn: conn} do
      sub = subscriber()
      assert sub.status == :pending

      html = conn |> get(~p"/newsletter/confirm/#{sub.confirm_token}") |> html_response(200)

      assert html =~ "Confirm your subscription"
      assert html =~ to_string(sub.email)
      # The button posts back to the same token, with the session's CSRF token.
      assert html =~ ~s(action="/newsletter/confirm/#{sub.confirm_token}")
      assert html =~ ~s(method="post")
      assert html =~ ~s(name="_csrf_token")
      refute html =~ "Subscription confirmed"

      assert reload(sub).status == :pending
    end

    test "repeated GETs (a scanner re-fetching) never confirm", %{conn: conn} do
      sub = subscriber()

      for _ <- 1..3, do: get(conn, ~p"/newsletter/confirm/#{sub.confirm_token}")

      assert reload(sub).status == :pending
    end

    test "POST confirms the subscriber", %{conn: conn} do
      sub = subscriber()

      conn = post(conn, ~p"/newsletter/confirm/#{sub.confirm_token}")

      assert html_response(conn, 200) =~ "Subscription confirmed"
      assert reload(sub).status == :confirmed
    end

    test "a GET of an already-confirmed link says so, with no button", %{conn: conn} do
      sub = subscriber()
      {:ok, _} = Newsletter.confirm_subscriber(sub, authorize?: false)

      html = conn |> get(~p"/newsletter/confirm/#{sub.confirm_token}") |> html_response(200)

      assert html =~ "Subscription confirmed"
      refute html =~ ~s(action="/newsletter/confirm/)
    end

    test "POST on an already-confirmed link is idempotent (#1690)", %{conn: conn} do
      sub = subscriber()
      {:ok, confirmed} = Newsletter.confirm_subscriber(sub, authorize?: false)

      conn = post(conn, ~p"/newsletter/confirm/#{sub.confirm_token}")

      assert html_response(conn, 200) =~ "Subscription confirmed"
      reloaded = reload(sub)
      assert reloaded.status == :confirmed
      # Not re-stamped: a second click is not a second consent.
      assert reloaded.confirmed_at == confirmed.confirmed_at
    end

    # An unsubscribed reader still has the old confirmation email. Clicking it
    # must not undo the unsubscribe (#1690).
    test "an unsubscribed reader's old link changes nothing, on either verb", %{conn: conn} do
      sub = subscriber()
      {:ok, _} = Newsletter.unsubscribe_subscriber(sub, authorize?: false)

      get_html = conn |> get(~p"/newsletter/confirm/#{sub.confirm_token}") |> html_response(200)
      assert get_html =~ "This link is no longer valid"
      assert get_html =~ "subscribe again"
      # No button to press, and nothing that names the address or its status.
      refute get_html =~ ~s(action="/newsletter/confirm/)
      refute get_html =~ to_string(sub.email)
      refute get_html =~ "unsubscribed"

      post_html =
        conn |> post(~p"/newsletter/confirm/#{sub.confirm_token}") |> html_response(200)

      assert post_html =~ "This link is no longer valid"
      refute post_html =~ "Subscription confirmed"

      reloaded = reload(sub)
      assert reloaded.status == :unsubscribed
      assert reloaded.confirmed_at == nil
    end

    test "the :confirm action itself refuses a non-pending subscriber (#1690)" do
      sub = subscriber()
      {:ok, unsubscribed} = Newsletter.unsubscribe_subscriber(sub, authorize?: false)

      assert {:error, %Ash.Error.Invalid{}} =
               Newsletter.confirm_subscriber(unsubscribed, authorize?: false)

      assert reload(sub).status == :unsubscribed
    end

    test "an unrecognized token is refused on both verbs, changing nothing", %{conn: conn} do
      get_html = conn |> get(~p"/newsletter/confirm/nope-not-a-real-token") |> html_response(200)
      assert get_html =~ "not recognized"
      assert get_html =~ "invalid or expired"
      refute get_html =~ ~s(method="post")

      post_html =
        conn |> post(~p"/newsletter/confirm/nope-not-a-real-token") |> html_response(200)

      assert post_html =~ "not recognized"
    end
  end

  test "GET unsubscribe renders a confirmation page WITHOUT unsubscribing", %{conn: conn} do
    sub = subscriber()

    conn = get(conn, ~p"/newsletter/unsubscribe/#{sub.unsubscribe_token}")
    # A one-button POST form — a GET (e.g. a link prefetcher) must not mutate.
    html = html_response(conn, 200)
    assert html =~ "unsubscribe"

    assert html =~
             ~s(action="/newsletter/unsubscribe/#{sub.unsubscribe_token}" method="post")

    assert reload(sub).status == :pending
  end

  test "POST unsubscribe (one-click) unsubscribes", %{conn: conn} do
    sub = subscriber()

    conn = post(conn, ~p"/newsletter/unsubscribe/#{sub.unsubscribe_token}")
    assert html_response(conn, 200) =~ "unsubscribed"
    assert reload(sub).status == :unsubscribed
  end

  test "an unrecognized token renders a friendly page without erroring", %{conn: conn} do
    conn = get(conn, ~p"/newsletter/unsubscribe/nope-not-a-real-token")
    assert html_response(conn, 200) =~ "not recognized"
  end

  # #2715: the `/newsletter/*` pages render the root layout under the
  # `:public_form` pipeline, whose policy used to carry no nonce, so the
  # layout's theme script never ran and they always rendered light.
  describe "the newsletter pages run the theme script (#2715)" do
    test "the unsubscribe confirmation page", %{conn: conn} do
      sub = subscriber()
      conn = get(conn, ~p"/newsletter/unsubscribe/#{sub.unsubscribe_token}")

      assert assert_inline_scripts_run(conn, 200) =~ "unsubscribe"
    end

    test "the one-click unsubscribe answer", %{conn: conn} do
      sub = subscriber()
      conn = post(conn, ~p"/newsletter/unsubscribe/#{sub.unsubscribe_token}")

      assert assert_inline_scripts_run(conn, 200) =~ "unsubscribed"
    end

    test "the sign-up answer", %{conn: conn} do
      conn =
        conn
        |> unique_ip()
        |> post(~p"/newsletter/subscribe", %{
          "email" => "theme-#{System.unique_integer([:positive])}@example.com"
        })

      assert_inline_scripts_run(conn, 200)
    end
  end

  describe "POST /newsletter/subscribe (#586)" do
    defp address, do: "signup-#{System.unique_integer([:positive])}@example.com"

    defp find(email) do
      KilnCMS.Newsletter.Subscriber
      |> Ash.Query.filter(email == ^email)
      |> Ash.read!(authorize?: false)
      |> List.first()
    end

    test "signing up creates a PENDING subscriber and says to check the inbox", %{conn: conn} do
      email = address()

      conn = post(conn, ~p"/newsletter/subscribe", %{"email" => email, "name" => "Reader"})

      html = html_response(conn, 200)
      assert html =~ "Check your inbox"
      # In the site's own chrome, not a bare page with inline styles: a reader
      # who signed up from a styled page should land on the same site.
      assert html =~ ~s(class="public-shell")
      assert html =~ ~s(href="/assets/css/app.css")
      subscriber = find(email)
      assert subscriber.status == :pending
      assert subscriber.name == "Reader"
    end

    test "a leading/trailing space in the address doesn't reject a real sign-up", %{conn: conn} do
      email = address()

      conn = post(conn, ~p"/newsletter/subscribe", %{"email" => "  #{email} "})

      assert html_response(conn, 200) =~ "Check your inbox"
      assert find(email).status == :pending
    end

    test "an already-subscribed address gets the SAME page (no enumeration)", %{conn: conn} do
      # The response must not reveal whether this address already subscribes to
      # the site — that's the reason every outcome shares one page.
      sub = subscriber()
      {:ok, _} = Newsletter.confirm_subscriber(sub, authorize?: false)

      conn = post(conn, ~p"/newsletter/subscribe", %{"email" => to_string(sub.email)})

      assert html_response(conn, 200) =~ "Check your inbox"
      # ...and it is emphatically not a way to reset someone's consent.
      assert reload(sub).status == :confirmed
    end

    test "an unsubscribed address is not resurrected", %{conn: conn} do
      sub = subscriber()
      {:ok, _} = Newsletter.unsubscribe_subscriber(sub, authorize?: false)

      conn = post(conn, ~p"/newsletter/subscribe", %{"email" => to_string(sub.email)})

      assert html_response(conn, 200) =~ "Check your inbox"
      assert reload(sub).status == :unsubscribed
    end

    test "the honeypot reports fake success and stores nothing", %{conn: conn} do
      email = address()

      conn =
        post(conn, ~p"/newsletter/subscribe", %{
          "email" => email,
          KilnCMS.Forms.honeypot_field() => "http://spam.example"
        })

      assert html_response(conn, 200) =~ "Check your inbox"
      refute find(email)
    end

    # The same predicate as public forms (`KilnCMS.Forms.honeypot_tripped?/1`):
    # a whitespace-only or non-string value is a bot too (#1657).
    for {label, value} <- [
          {"whitespace-only", "   "},
          {"list", ["http://spam.example"]},
          {"map", %{"a" => "b"}}
        ] do
      test "a #{label} honeypot value also reports fake success and stores nothing",
           %{conn: conn} do
        email = address()

        conn =
          post(conn, ~p"/newsletter/subscribe", %{
            "email" => email,
            KilnCMS.Forms.honeypot_field() => unquote(Macro.escape(value))
          })

        assert html_response(conn, 200) =~ "Check your inbox"
        refute find(email)
      end
    end

    test "an empty honeypot (an untouched input) still subscribes", %{conn: conn} do
      email = address()

      conn =
        post(conn, ~p"/newsletter/subscribe", %{
          "email" => email,
          KilnCMS.Forms.honeypot_field() => ""
        })

      assert html_response(conn, 200) =~ "Check your inbox"
      assert find(email).status == :pending
    end

    test "a malformed address is rejected without a 500", %{conn: conn} do
      # `Mail.enqueue!/1` raises on a bad recipient; the resource validation is
      # what keeps that from escaping this anonymous endpoint as a crash.
      conn = post(conn, ~p"/newsletter/subscribe", %{"email" => "not-an-address"})

      assert html_response(conn, 200) =~ "doesn&#39;t look like an email address"
    end

    # Postgres can't store U+0000 or invalid UTF-8 in text. The address is
    # refused as an ordinary validation error; a display name is cleaned and
    # the sign-up goes ahead.
    defp count_starting(local) do
      KilnCMS.Newsletter.Subscriber
      |> Ash.read!(authorize?: false)
      |> Enum.count(&String.starts_with?(to_string(&1.email), local))
    end

    test "an address with U+0000 in it is rejected, nothing stored", %{conn: conn} do
      local = "nul-#{System.unique_integer([:positive])}"

      conn = post(conn, ~p"/newsletter/subscribe", %{"email" => local <> "\u0000@example.com"})

      assert html_response(conn, 200) =~ "doesn&#39;t look like an email address"
      assert count_starting(local) == 0
    end

    test "the :subscribe action refuses U+0000 or invalid UTF-8 in the address" do
      for email <- ["a\u0000b@example.com", <<"a", 0xFF, "@example.com">>] do
        assert {:error, %Ash.Error.Invalid{errors: errors}} =
                 Newsletter.subscribe(%{email: email, name: "Reader"}, authorize?: false)

        assert Enum.any?(errors, &match?(%Ash.Error.Changes.InvalidAttribute{field: :email}, &1))
      end
    end

    test "a name with U+0000 or invalid UTF-8 in it is cleaned, and the sign-up goes ahead",
         %{conn: conn} do
      email = address()

      conn =
        post(conn, ~p"/newsletter/subscribe", %{"email" => email, "name" => "Re\u0000ader"})

      assert html_response(conn, 200) =~ "Check your inbox"
      assert find(email).name == "Reader"

      assert {:ok, subscriber} =
               Newsletter.subscribe(%{email: address(), name: <<"Re", 0xFF, "ader">>},
                 authorize?: false
               )

      assert subscriber.name == "Re\uFFFDader"
    end

    test "a missing address is rejected", %{conn: conn} do
      conn = post(conn, ~p"/newsletter/subscribe", %{})

      assert html_response(conn, 200) =~ "doesn&#39;t look like an email address"
    end

    test "there is no GET sign-up — a prefetcher must not be able to mail anyone" do
      refute Enum.any?(
               Phoenix.Router.routes(KilnCMSWeb.Router),
               &(&1.path == "/newsletter/subscribe" and &1.verb != :post)
             )
    end
  end

  describe "the language of the confirmation (#2597)" do
    defp queued_confirmation(address) do
      [job] =
        Enum.filter(
          all_enqueued(worker: KilnCMS.Mail.DeliveryWorker),
          &match?([_name, ^address], &1.args["to"])
        )

      KilnCMS.Mail.from_args(job.args)
    end

    test "a sign-up under /fr/ is mailed in French, linking the French page", %{conn: conn} do
      email = "signup-fr-#{System.unique_integer([:positive])}@example.com"

      conn |> post("/fr/newsletter/subscribe", %{"email" => email}) |> html_response(200)

      mail = queued_confirmation(email)
      assert mail.subject =~ "Confirmez votre abonnement"
      assert mail.html_body =~ "/fr/newsletter/confirm/"
    end

    test "a sign-up under /es/ is mailed in Spanish", %{conn: conn} do
      email = "signup-es-#{System.unique_integer([:positive])}@example.com"

      conn |> post("/es/newsletter/subscribe", %{"email" => email}) |> html_response(200)

      mail = queued_confirmation(email)
      assert mail.subject =~ "Confirma tu suscripción"
      assert mail.html_body =~ "/es/newsletter/confirm/"
    end

    test "the French link's page is French and posts back under /fr/", %{conn: conn} do
      sub = subscriber()

      html = conn |> get("/fr/newsletter/confirm/#{sub.confirm_token}") |> html_response(200)

      assert html =~ "Oui, abonnez-moi"
      assert html =~ ~s(action="/fr/newsletter/confirm/#{sub.confirm_token}")

      html =
        build_conn() |> post("/fr/newsletter/confirm/#{sub.confirm_token}") |> html_response(200)

      assert html =~ "Abonnement confirmé"
      assert reload(sub).status == :confirmed
    end
  end
end
