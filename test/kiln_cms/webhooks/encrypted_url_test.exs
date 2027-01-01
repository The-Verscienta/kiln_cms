defmodule KilnCMS.Webhooks.EncryptedUrlTest do
  @moduledoc """
  Webhook endpoint URLs encrypted at rest (#2794): what the columns hold, a node
  of the previous release writing beside this one, the boot pass, the way back,
  a URL that does not decrypt, and the masked delivery log.

  A previous-release node is a plain `UPDATE`/`INSERT` of the plaintext column:
  that is all it knows.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias KilnCMS.CMS
  alias KilnCMS.CMS.WebhookEndpoint
  alias KilnCMS.Keys.Vault
  alias KilnCMS.Repo
  alias KilnCMS.Webhooks
  alias KilnCMS.Webhooks.UrlBackfill

  @moduletag :capture_log

  @a "https://hooks.test/services/T0/B0/SECRET-aaaa-Aa11"
  @b "https://hooks.test/services/T0/B0/SECRET-bbbb-Bb22"
  @a_masked "https://hooks.test/…/Aa11"
  @b_masked "https://hooks.test/…/Bb22"

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "enc-url-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp endpoint!(admin, attrs \\ %{}),
    do: CMS.create_webhook_endpoint!(Map.merge(%{url: @a}, attrs), actor: admin)

  defp reload(endpoint), do: CMS.get_webhook_endpoint!(endpoint.id, authorize?: false)

  # `{plaintext column, decrypted ciphertext}`, past Ash.
  defp stored(endpoint) do
    %{rows: [[plain, encrypted]]} =
      Repo.query!("SELECT url, url_encrypted FROM webhook_endpoints WHERE id = $1", [
        Ecto.UUID.dump!(endpoint.id)
      ])

    {plain, with({:ok, url} <- Vault.decrypt(encrypted || ""), do: url)}
  end

  defp old_node_repoints(endpoint, url),
    do: set!(endpoint, "url", url)

  defp make_unreadable(endpoint), do: set!(endpoint, "url_encrypted", "not ciphertext")

  defp set!(endpoint, column, value) do
    Repo.query!("UPDATE webhook_endpoints SET #{column} = $1 WHERE id = $2", [
      value,
      Ecto.UUID.dump!(endpoint.id)
    ])
  end

  defp stub(status \\ 200) do
    test = self()

    Req.Test.stub(KilnCMS.Webhooks, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Map.new(conn.req_headers), body})
      Plug.Conn.send_resp(conn, status, "ok")
    end)
  end

  defp drain, do: Oban.drain_queue(queue: :webhooks, with_scheduled: true, with_recursion: true)

  defp deliveries, do: CMS.recent_webhook_deliveries!(authorize?: false)

  defp repoint_events(endpoint) do
    %{rows: rows} =
      Repo.query!(
        "SELECT metadata->>'change' FROM security_events WHERE type = 'webhook_endpoint_changed' AND target_id = $1 ORDER BY inserted_at",
        [Ecto.UUID.dump!(endpoint.id)]
      )

    List.flatten(rows)
  end

  describe "the columns" do
    test "a created or edited URL is stored encrypted only", %{admin: admin} do
      endpoint = endpoint!(admin)
      assert stored(endpoint) == {nil, @a}

      updated = CMS.update_webhook_endpoint!(endpoint, %{url: "  #{@b} "}, actor: admin)
      assert WebhookEndpoint.url(updated) == @b
      assert stored(endpoint) == {nil, @b}
    end

    test "the length limit and the requirement still hold", %{admin: admin} do
      long = "https://hooks.test/" <> String.duplicate("a", KilnCMS.Limits.url())

      for attrs <- [%{url: long}, %{url: ""}, %{url: nil}, %{}] do
        assert {:error, %Ash.Error.Invalid{}} = CMS.create_webhook_endpoint(attrs, actor: admin)
      end
    end

    test "a filter on the URL fails instead of matching nothing" do
      assert {:error, _} =
               WebhookEndpoint
               |> Ash.Query.filter_input(%{"url" => @a})
               |> Ash.read(authorize?: false)
    end

    test "url/1 refuses a record read without the plaintext column", %{admin: admin} do
      endpoint!(admin)
      [partial] = WebhookEndpoint |> Ash.Query.select([:url]) |> Ash.read!(authorize?: false)
      assert_raise ArgumentError, ~r/url_fields/, fn -> WebhookEndpoint.url(partial) end
    end
  end

  describe "a node of the previous release writing meanwhile" do
    test "its endpoint, without ciphertext, is read and delivered to", %{admin: admin} do
      endpoint = endpoint!(admin)
      set!(endpoint, "url_encrypted", nil)
      old_node_repoints(endpoint, @b)
      stub()

      assert WebhookEndpoint.url(reload(endpoint)) == @b
      Webhooks.ping(reload(endpoint))
      drain()
      assert_received {:posted, "/services/T0/B0/SECRET-bbbb-Bb22", _headers, _body}
    end

    test "a URL it wrote wins over the older ciphertext", %{admin: admin} do
      endpoint = endpoint!(admin)
      old_node_repoints(endpoint, @b)
      assert WebhookEndpoint.url(reload(endpoint)) == @b
    end

    test "an edit of something else keeps it, and is not a re-point", %{admin: admin} do
      stale = endpoint!(admin)
      old_node_repoints(stale, @b)

      CMS.update_webhook_endpoint!(stale, %{active: false}, actor: admin)

      assert stored(stale) == {@b, @a}
      assert repoint_events(stale) == ["created", "updated"]
    end

    # Ash drops a change equal to the record in hand, which still says A.
    for which <- [:stale, :fresh] do
      test "setting the URL back to what the ciphertext says takes effect (#{which} record)",
           %{admin: admin} do
        stale = endpoint!(admin)
        old_node_repoints(stale, @b)
        record = if unquote(which) == :stale, do: stale, else: reload(stale)

        updated = CMS.update_webhook_endpoint!(record, %{url: @a}, actor: admin)

        assert WebhookEndpoint.url(updated) == @a
        assert stored(stale) == {nil, @a}
        assert repoint_events(stale) == ["created", "repointed"]
      end
    end

    test "silencing a security receiver that way still raises the notice", %{admin: admin} do
      stale = endpoint!(admin, %{events: ["security.lockout"]})
      old_node_repoints(stale, @b)
      count = fn -> Repo.aggregate(KilnCMS.Security.AlertDispatch, :count) end

      before = count.()
      CMS.update_webhook_endpoint!(stale, %{url: @b}, actor: admin)
      assert count.() == before

      CMS.update_webhook_endpoint!(stale, %{url: @a}, actor: admin)
      assert count.() == before + 1
    end
  end

  describe "run/1" do
    test "moves plaintext over the ciphertext, once", %{admin: admin} do
      moved = endpoint!(admin)
      untouched = endpoint!(admin)
      old_node_repoints(moved, @b)

      assert UrlBackfill.run() == %{encrypted: 1, ledger_masked: 0}
      assert stored(moved) == {nil, @b}
      assert stored(untouched) == {nil, @a}
      assert UrlBackfill.run() == %{encrypted: 0, ledger_masked: 0}
    end

    test "masks what a previous-release node put in the ledger", %{admin: admin} do
      endpoint = endpoint!(admin)
      stub()
      ping = Webhooks.ping(endpoint)

      Webhooks.dispatch("page.published", %{"endpoint_url" => @a}, endpoint.org_id,
        announce: :delivery
      )

      Repo.query!("UPDATE webhook_deliveries SET endpoint_url = $1", [@a])

      Repo.query!(
        "UPDATE webhook_deliveries SET payload = jsonb_set(payload, '{endpoint_url}', to_jsonb($1::text)) WHERE event = 'ping'",
        [@a]
      )

      assert UrlBackfill.run() == %{encrypted: 0, ledger_masked: 2}
      assert Enum.map(deliveries(), & &1.endpoint_url) == [@a_masked, @a_masked]

      assert CMS.get_webhook_delivery!(ping.id, authorize?: false).payload["endpoint_url"] ==
               @a_masked

      # Only a ping's payload carries the endpoint's URL; a document's is its own.
      other = Enum.find(deliveries(), &(&1.event != "ping"))
      assert other.payload["endpoint_url"] == @a
      assert UrlBackfill.run().ledger_masked == 0
    end

    test "leaves a ping payload that is no object alone", %{admin: admin} do
      Webhooks.ping(endpoint!(admin))
      Repo.query!("UPDATE webhook_deliveries SET payload = '\"text\"'::jsonb")
      assert UrlBackfill.run().ledger_masked == 0
    end

    test "the boot job queues a second pass a day later, which queues none" do
      jobs = fn ->
        Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(UrlBackfill), order_by: j.id))
      end

      :ok = UrlBackfill.enqueue()
      :ok = UrlBackfill.enqueue()
      assert [first] = jobs.()
      :ok = UrlBackfill.perform(first)
      assert [_, second] = jobs.()
      assert second.args == %{"pass" => 2}
      :ok = UrlBackfill.perform(second)
      assert length(jobs.()) == 2
    end
  end

  describe "revert/1" do
    test "writes each URL back and keeps the encrypted copy and a newer one", %{admin: admin} do
      restored = endpoint!(admin)
      newer = endpoint!(admin)
      broken = endpoint!(admin)
      old_node_repoints(newer, @b)
      make_unreadable(broken)

      assert UrlBackfill.revert() == %{restored: 1, unreadable: 1}
      assert stored(restored) == {@a, @a}
      assert stored(newer) == {@b, @a}
      assert {nil, {:error, :decrypt_failed}} = stored(broken)
    end

    test "a pass that was waiting does not undo it, and a roll forward runs again",
         %{admin: admin} do
      endpoint = endpoint!(admin)
      :ok = UrlBackfill.enqueue()
      job = Repo.get_by!(Oban.Job, worker: inspect(UrlBackfill))

      UrlBackfill.revert()
      assert UrlBackfill.run(job_id: job.id) == :reverted
      assert stored(endpoint) == {@a, @a}

      :ok = UrlBackfill.enqueue()
      job = Repo.get_by!(Oban.Job, worker: inspect(UrlBackfill))
      assert %{encrypted: 1} = UrlBackfill.run(job_id: job.id)
      assert stored(endpoint) == {nil, @a}
    end
  end

  test "a pass still at work when it is reverted queues no other", %{admin: admin} do
    endpoint = endpoint!(admin)
    jobs = fn -> Repo.all(from(j in Oban.Job, where: j.worker == ^inspect(UrlBackfill))) end
    :ok = UrlBackfill.enqueue()
    [job] = jobs.()

    UrlBackfill.revert()
    assert :ok = UrlBackfill.queue_second_pass(job.id)
    assert jobs.() == []
    assert stored(endpoint) == {@a, @a}
  end

  test "an attempt a previous-release node failed is not the last" do
    attempts = Ecto.Changeset.get_field(UrlBackfill.new(%{}), :max_attempts)
    assert attempts * UrlBackfill.backoff(%Oban.Job{}) >= 3_600
  end

  test "a submitted URL is judged even when it equals the older ciphertext", %{admin: admin} do
    endpoint = endpoint!(admin)
    blocked = "http://127.0.0.1/hook"
    set!(endpoint, "url_encrypted", Vault.encrypt(blocked))
    old_node_repoints(endpoint, @b)

    assert {:error, %Ash.Error.Invalid{}} =
             CMS.update_webhook_endpoint(reload(endpoint), %{url: blocked}, actor: admin)

    assert {@b, _ciphertext} = stored(endpoint)
  end

  describe "a URL that does not decrypt" do
    test "is refused by the worker, and a new one mends it", %{admin: admin} do
      endpoint = endpoint!(admin)
      make_unreadable(endpoint)
      stub()

      unreadable = reload(endpoint)
      assert is_nil(WebhookEndpoint.url(unreadable))
      Webhooks.ping(unreadable)
      drain()

      assert [%{last_error: "delivery failed: endpoint URL unreadable"}] = deliveries()
      refute_received {:posted, _path, _headers, _body}

      # Anything else about it can still be changed; blank is no URL.
      CMS.update_webhook_endpoint!(unreadable, %{active: false}, actor: admin)

      for blank <- [nil, "", "  "] do
        assert {:error, %Ash.Error.Invalid{}} =
                 CMS.update_webhook_endpoint(unreadable, %{url: blank}, actor: admin)
      end

      CMS.update_webhook_endpoint!(unreadable, %{url: @b}, actor: admin)
      Webhooks.ping(reload(endpoint))
      drain()
      assert_received {:posted, "/services/T0/B0/SECRET-bbbb-Bb22", _headers, _body}
    end

    # The secret went with the same key, and a Slack endpoint has no
    # "Rotate secret" to replace it with.
    test "with the secret lost too, a new URL is enough on a Slack endpoint only",
         %{admin: admin} do
      stub()

      for format <- [:slack, :kiln] do
        endpoint = endpoint!(admin, %{format: format})
        kept = reload(CMS.update_webhook_endpoint!(endpoint, %{url: @a}, actor: admin))
        assert WebhookEndpoint.secret(kept) == WebhookEndpoint.secret(endpoint)

        make_unreadable(endpoint)
        set!(endpoint, "secret_encrypted", "not ciphertext")
        CMS.update_webhook_endpoint!(reload(endpoint), %{url: @b}, actor: admin)
        mended = reload(endpoint)
        assert WebhookEndpoint.url(mended) == @b
        assert is_binary(WebhookEndpoint.secret(mended)) == (format == :slack)
      end
    end
  end

  describe "the delivery log" do
    test "a ping is stored masked, and signed and sent with the full URL", %{admin: admin} do
      endpoint = endpoint!(admin)
      stub()
      ping = Webhooks.ping(endpoint)
      assert ping.endpoint_url == @a_masked
      drain()

      # Sent again after a re-point: the receiver hears its own URL.
      CMS.update_webhook_endpoint!(endpoint, %{url: @b}, actor: admin)
      Webhooks.redeliver(CMS.get_webhook_delivery!(ping.id, authorize?: false))
      drain()

      for url <- [@a, @b] do
        path = URI.parse(url).path
        assert_received {:posted, ^path, headers, body}
        assert Jason.decode!(body)["data"]["endpoint_url"] == url

        assert :ok =
                 Webhooks.verify(
                   WebhookEndpoint.secret(endpoint),
                   body,
                   headers[Webhooks.timestamped_signature_header()]
                 )
      end

      %{rows: rows} = Repo.query!("SELECT row_to_json(d)::text FROM webhook_deliveries d")
      refute inspect(rows) =~ "SECRET"
    end

    test "sending an unmasked ping again does not copy its URL", %{admin: admin} do
      stub()
      ping = Webhooks.ping(endpoint!(admin))

      Repo.query!(
        "UPDATE webhook_deliveries SET payload = jsonb_set(payload, '{endpoint_url}', to_jsonb($1::text))",
        [@a]
      )

      again = Webhooks.redeliver(CMS.get_webhook_delivery!(ping.id, authorize?: false))
      assert again.payload["endpoint_url"] == @a_masked
    end

    test "a delivery with no URL recorded keeps none when sent again", %{admin: admin} do
      stub()
      ping = Webhooks.ping(endpoint!(admin))
      Repo.query!("UPDATE webhook_deliveries SET endpoint_url = NULL")
      again = Webhooks.redeliver(CMS.get_webhook_delivery!(ping.id, authorize?: false))
      assert is_nil(again.endpoint_url)
    end
  end

  describe "the migrations" do
    @encrypt {20_261_231_221_019, KilnCMS.Repo.Migrations.EncryptWebhookEndpointUrls,
              "encrypt_webhook_endpoint_urls"}
    @mask {20_261_231_221_030, KilnCMS.Repo.Migrations.MaskWebhookUrlsInTheDeliveryLog,
           "mask_webhook_urls_in_the_delivery_log"}

    defp migrate!({version, module, name}, direction) do
      unless Code.ensure_loaded?(module),
        do: Code.require_file("priv/repo/migrations/#{version}_#{name}.exs")

      Ecto.Migration.Runner.run(
        Repo,
        Repo.config(),
        version,
        module,
        :forward,
        direction,
        direction,
        log: false
      )
    end

    test "down writes the URLs back and up encrypts them, leaving the plaintext",
         %{admin: admin} do
      encrypted = endpoint!(admin)
      newer = endpoint!(admin)
      old_node_repoints(newer, @b)

      migrate!(@encrypt, :down)

      assert %{rows: [[2]]} =
               Repo.query!("SELECT count(*) FROM webhook_endpoints WHERE url IN ($1, $2)", [
                 @a,
                 @b
               ])

      log = capture_log(fn -> migrate!(@encrypt, :up) end)
      refute log =~ "SECRET"
      assert stored(encrypted) == {@a, @a}
      assert stored(newer) == {@b, @b}
    end

    test "down refuses while a URL can't be read, naming the endpoint", %{admin: admin} do
      endpoint = endpoint!(admin)
      make_unreadable(endpoint)
      assert_raise RuntimeError, ~r/#{endpoint.id}/, fn -> migrate!(@encrypt, :down) end
    end

    test "the ledger is masked by the rule the console uses, and a rerun changes nothing",
         %{admin: admin} do
      urls = [
        @a,
        @b,
        @b_masked,
        "https://short.test/x",
        "https://user:pw@host.test:8443/a/long/enough/path?token=abcd",
        "http://[::1]:80/hook",
        "no url at all"
      ]

      endpoint = endpoint!(admin)

      ids =
        for url <- urls do
          ping = Webhooks.ping(endpoint)

          Repo.query!(
            "UPDATE webhook_deliveries SET endpoint_url = $1, payload = jsonb_set(payload, '{endpoint_url}', to_jsonb($1::text)) WHERE id = $2",
            [url, Ecto.UUID.dump!(ping.id)]
          )

          ping.id
        end

      for _run <- 1..2 do
        migrate!(@mask, :up)

        for {id, url} <- Enum.zip(ids, urls) do
          row = CMS.get_webhook_delivery!(id, authorize?: false)
          assert row.endpoint_url == Webhooks.display_url(url)
          assert row.payload["endpoint_url"] == Webhooks.display_url(url)
          assert row.payload["message"] == "KilnCMS webhook test"
        end
      end
    end
  end
end
