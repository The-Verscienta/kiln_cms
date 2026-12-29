defmodule KilnCMS.FetchErrorCallersTest do
  @moduledoc """
  A request the HTTP client refuses to send leaves none of its URL or headers
  in what each caller stores, logs or returns (`KilnCMS.FetchError`).

  Against a real listener: the refusal is the client's own, which a `Req.Test`
  stub replaces.
  """
  # async: false — each caller's transport is set in the app env.
  use KilnCMSWeb.ConnCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias KilnCMS.Billing
  alias KilnCMS.CMS
  alias KilnCMS.Governance
  alias KilnCMS.Governance.Checkpoint
  alias KilnCMS.Governance.Witness
  alias KilnCMS.LLM
  alias KilnCMS.LoopbackReceiver
  alias KilnCMS.Notifications
  alias KilnCMS.Repo
  alias KilnCMS.SafeFetch
  alias KilnCMS.Webhooks

  @sentinel "S3NTINEL"
  @bad_value "#{@sentinel}\nx"

  setup do
    # What production logs. At `:debug` Ecto logs every query's parameters.
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
    %{url: LoopbackReceiver.start()}
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:kiln_cms, key)
    Application.put_env(:kiln_cms, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:kiln_cms, key, value)
        :error -> Application.delete_env(:kiln_cms, key)
      end
    end)
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fetch-error-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp log_in(conn, user) do
    {:ok, user} =
      KilnCMS.Accounts.User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => to_string(user.email), "password" => "password123456"},
        []
      )

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp clean!(value) do
    text = if is_binary(value), do: value, else: inspect(value, limit: :infinity)
    refute text =~ @sentinel
    value
  end

  describe "SafeFetch" do
    test "names a refused path, query and header without quoting them", %{url: url} do
      for {method, opts} <- [
            {:get, [req_options: [url: url <> "/#{@sentinel} x"]]},
            {:post, [body: "x", req_options: [url: url <> "/?token=#{@sentinel}|x"]]},
            {:get, [headers: [{"authorization", @bad_value}], req_options: [url: url]]}
          ] do
        assert {:error, "request failed: %Req.HTTPError{" <> _rest = reason} =
                 SafeFetch.request(method, "https://example.test/", opts)

        assert reason =~ "invalid_"
        clean!(reason)
      end

      refute_received {:received, _request}
    end

    test "names a refused redirect by its origin" do
      plug = fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://169.254.169.254/#{@sentinel}")
        |> Plug.Conn.send_resp(302, "")
      end

      assert {:error, reason} =
               SafeFetch.request(
                 :get,
                 "https://#{@sentinel}:pw@example.test:8443/#{@sentinel}?k=#{@sentinel}",
                 plug: plug,
                 max_redirects: 2
               )

      assert reason ==
               "blocked redirect from https://example.test:8443: " <>
                 "must not target private or link-local addresses"
    end
  end

  describe "a webhook whose URL the client refuses" do
    test "leaves it in no ledger row, notice, trail, export, page, log or job", %{
      conn: conn,
      url: url
    } do
      admin = admin()
      hook = "/hooks/#{@sentinel} x"
      put_env(KilnCMS.Webhooks, req_options: [url: url <> hook])

      page =
        CMS.create_page!(
          %{title: "Dosage", slug: "dosage-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      page = CMS.publish_page!(page, %{}, actor: admin)

      # Saved before `SafeUrl.validate_target/1`, which refuses it now.
      Ash.Seed.seed!(CMS.WebhookEndpoint, %{
        url: "https://example.test" <> hook,
        secret_encrypted: KilnCMS.Keys.Vault.encrypt("s3cret"),
        events: ["page.unpublished"],
        active: true
      })

      log =
        capture_log(fn ->
          CMS.unpublish_page!(page, %{}, actor: admin)

          Oban.drain_queue(queue: :webhooks, with_scheduled: true, with_recursion: true)
        end)

      refute_received {:received, _request}
      assert log =~ "exhausted its retries"
      clean!(log)

      assert [delivery] = CMS.recent_webhook_deliveries!(actor: admin)
      assert delivery.status == :failed

      assert delivery.last_error ==
               "delivery failed: %Req.HTTPError{protocol: :http1, reason: :invalid_request_target}"

      org = KilnCMS.Accounts.default_org_id()

      assert [notice] =
               admin
               |> Notifications.recent(org, 10)
               |> Enum.filter(&(&1.event == :retraction_lost))

      assert notice.excerpt =~ "invalid_request_target"
      clean!(notice.excerpt)

      assert [lost] = Governance.trail("page", page.id, org).lost_retractions
      assert lost.last_error == delivery.last_error
      clean!(lost)

      conn = log_in(conn, admin)

      for format <- ["json", "csv"] do
        body = conn |> get("/editor/governance/page/#{page.id}/export.#{format}") |> response(200)
        assert body =~ "invalid_request_target"
        clean!(body)
      end

      {:ok, view, _html} = live(conn, "/editor/webhooks")
      html = render_async(view, 5_000)
      assert html =~ "invalid_request_target"
      clean!(html)

      %{rows: jobs} =
        Repo.query!(
          "SELECT array_to_string(errors, ' ') FROM oban_jobs WHERE worker = $1",
          ["KilnCMS.Webhooks.DeliveryWorker"]
        )

      assert jobs != []
      assert jobs |> List.flatten() |> Enum.join() =~ "invalid_request_target"
      clean!(jobs)
    end
  end

  describe "a header the client refuses" do
    test "Stripe's secret key", %{url: url} do
      put_env(
        Billing,
        Keyword.put(Application.get_env(:kiln_cms, Billing, []), :req_options, url: url)
      )

      assert {:error, %Req.HTTPError{} = error} =
               Billing.Providers.Stripe.retrieve_account(%{secret_key: @bad_value})

      clean!(error)

      assert Billing.describe_error(error) =~ "Could not reach the payment provider: "
      clean!(Billing.describe_error(error))
    end

    test "Meilisearch's master key", %{url: url} do
      config = %{url: url, master_key: @bad_value}
      client = KilnCMS.Search.Meilisearch.ReqClient

      assert {:error, %Req.HTTPError{} = error} = client.request(:get, "/health", nil, config)
      clean!(error)
    end

    test "S3's session token", %{url: url} do
      assert {:error, %{reason: %Req.HTTPError{}} = error} =
               KilnCMS.Storage.S3.ReqClient.request(
                 :get,
                 url,
                 "",
                 [{"x-amz-security-token", @bad_value}],
                 req_options: [plug: nil]
               )

      clean!(error)
    end

    test "the witness log's token, in the row, the audit line and the log", %{url: url} do
      put_env(Witness, adapter: Witness.HTTP)

      put_env(Witness.HTTP,
        url: "https://log.test/kiln?key=#{@sentinel}",
        token: @bad_value,
        req_options: [url: url]
      )

      admin = admin()

      page =
        CMS.create_page!(
          %{title: "Witnessed", slug: "witnessed-#{System.unique_integer([:positive])}"},
          actor: admin
        )

      page = CMS.publish_page!(page, %{}, actor: admin)

      log =
        capture_log(fn ->
          {:ok, checkpoint} = Checkpoint.mint(page.org_id)
          send(self(), {:checkpoint, checkpoint})
        end)

      assert_received {:checkpoint, checkpoint}
      assert checkpoint.witnessed_at == nil
      assert checkpoint.witness_error =~ "invalid_header_value"
      clean!(checkpoint.witness_error)
      assert log =~ "https://log.test"
      clean!(log)
    end

    test "an AI provider's key", %{url: url} do
      put_env(LLM.SiteProvider, [])

      route = %LLM.Route{
        source: :site,
        provider: :anthropic,
        model: "anthropic:claude-haiku-5",
        base_url: url,
        api_key: @bad_value
      }

      log =
        capture_log(fn ->
          send(self(), {:answer, LLM.Client.text(route, "a passage", max_retries: 0)})
        end)

      assert_received {:answer, {:error, error}}
      assert Exception.message(error) =~ "invalid_header_value"
      clean!(error)
      clean!(Exception.message(error))
      clean!(log)
    end
  end

  describe "a generator that raises or exits" do
    defmodule Crashing do
      @behaviour KilnCMS.Ask.Generator

      def generate(_first, _second), do: crash()
      def draft(_document, _opts), do: crash()

      defp crash do
        case Application.get_env(:kiln_cms, __MODULE__) do
          :raise -> raise ArgumentError, "scheme is required for url: /S3NTINEL"
          :exit -> exit({:timeout, {GenServer, :call, ["S3NTINEL"]}})
        end
      end
    end

    test "is logged by what it raised, for each of the three" do
      title = "zorp#{System.unique_integer([:positive])}"
      long = String.duplicate("The kiln fires overnight. ", 40)

      for feature <- [KilnCMS.Assist, KilnCMS.Seo] do
        put_env(
          feature,
          Keyword.merge(Application.get_env(:kiln_cms, feature, []),
            generator: Crashing,
            model: "stub:stub"
          )
        )
      end

      request =
        KilnCMS.Assist.Request.new(%{action: :rewrite, text: long, title: title, locale: "en"})

      document = KilnCMS.Seo.Document.new(%{title: title, body_text: long, locale: "en"})

      page = CMS.create_page!(%{title: title, slug: title}, authorize?: false)
      CMS.publish_page!(page, %{}, authorize?: false)

      for {how, kind} <- [raise: "ArgumentError", exit: "{:timeout, GenServer}"],
          run <- [
            fn -> %{generation: :failed} = KilnCMS.Ask.answer(title, generator: Crashing) end,
            fn -> {:error, :crashed} = KilnCMS.Assist.run(request) end,
            fn -> {:error, :crashed} = KilnCMS.Seo.draft(document) end
          ] do
        put_env(Crashing, how)
        log = capture_log(run)
        assert log =~ kind
        clean!(log)
      end
    end
  end

  describe "what an operator's own adapter answers" do
    defmodule Answering do
      @behaviour KilnCMS.Search.Embedder

      @refused %Req.HTTPError{
        protocol: :http1,
        reason: {:invalid_header_value, "authorization", "S3NTINEL\n"}
      }

      @impl true
      def embed(_text), do: {:error, {:request, @refused}}
      def generate(_first, _second), do: {:error, @refused}
      def draft(_document, _opts), do: {:error, @refused}
    end

    test "a drafting generator's error is kept without the request" do
      long = String.duplicate("The kiln fires overnight. ", 40)

      for feature <- [KilnCMS.Assist, KilnCMS.Seo] do
        config = Application.get_env(:kiln_cms, feature, [])
        put_env(feature, Keyword.merge(config, generator: Answering, model: "stub:stub"))
      end

      request =
        KilnCMS.Assist.Request.new(%{action: :rewrite, text: long, title: "a", locale: "en"})

      document = KilnCMS.Seo.Document.new(%{title: "a", body_text: long, locale: "en"})

      for {:error, reason} <- [KilnCMS.Assist.run(request), KilnCMS.Seo.draft(document)] do
        assert %Req.HTTPError{reason: :invalid_header_value} = clean!(reason)
      end
    end

    test "an embedder's error is kept in the job without the request" do
      config = Application.get_env(:kiln_cms, KilnCMS.Search, [])
      page = CMS.create_page!(%{title: "Kilns", slug: "kilns-embed"}, authorize?: false)
      put_env(KilnCMS.Search, Keyword.merge(config, semantic: true, embedder: Answering))

      args = %{"org_id" => page.org_id, "resource" => "#{CMS.Page}", "id" => page.id}

      log =
        capture_log(fn ->
          assert {:error, {:request, %Req.HTTPError{reason: :invalid_header_value}}} =
                   clean!(perform_job(KilnCMS.Search.EmbeddingWorker, args))
        end)

      clean!(log)
    end
  end

  test "a search job keeps an instance's status, not its answer" do
    defmodule RefusingClient do
      @behaviour KilnCMS.Search.Meilisearch.Client
      @impl true
      def request(_method, _path, _body, _config),
        do: {:error, {:http_status, 403, %{"message" => "S3NTINEL"}}}
    end

    put_env(KilnCMS.Search.Meilisearch,
      enabled: true,
      url: "https://search.test",
      index: "idx",
      client: RefusingClient
    )

    args = %{"org_id" => KilnCMS.Accounts.default_org_id(), "op" => "reindex"}

    log =
      capture_log(fn ->
        assert {:error, reason} = perform_job(KilnCMS.Search.MeilisearchWorker, args)
        assert inspect(reason) =~ "403"
        clean!(reason)
      end)

    clean!(log)
  end

  describe "Billing.failure/1" do
    test "keeps a refused write, and only the kind of anything else" do
      refused = Ash.Error.Changes.InvalidAttribute.exception(field: :status, message: "is bad")
      assert Billing.failure(refused) == refused

      assert {:exception, "Ash.Error.Unknown.UnknownError"} =
               Billing.failure(Ash.Error.Unknown.UnknownError.exception(error: @sentinel))

      assert Billing.failure({:http_status, 402, %{"error" => @sentinel}}) == {:http_status, 402}
      assert Billing.failure(%RuntimeError{message: @sentinel}) == RuntimeError
      assert Billing.failure({:exception, "RuntimeError"}) == {:exception, "RuntimeError"}
    end
  end
end
