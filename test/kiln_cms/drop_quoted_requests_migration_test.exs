defmodule KilnCMS.DropQuotedRequestsMigrationTest do
  @moduledoc """
  The data migration that cuts quoted text out of errors stored before
  `KilnCMS.FetchError`. Rows are written as an earlier release wrote them, past
  the code that keeps such text out now.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Repo

  @version 20_261_227_160_000
  @migration KilnCMS.Repo.Migrations.DropQuotedRequestsFromStoredErrors
  @file_path "priv/repo/migrations/20261227160000_drop_quoted_requests_from_stored_errors.exs"

  @sentinel "S3NTINEL"
  @refused ~s(%Req.HTTPError{protocol: :http1, reason: {:invalid_request_target, "/#{@sentinel} x"}})
  @refused_binary "%Req.HTTPError{protocol: :http1, reason: {:invalid_request_target, <<47, 83, 51>>}}"
  @refused_cut "%Req.HTTPError{protocol: :http1, reason: {:invalid_request_target, …"

  setup do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(@file_path)
    %{org_id: Ecto.UUID.dump!(Accounts.default_org_id())}
  end

  defp migrate!(direction \\ :up) do
    Ecto.Migration.Runner.run(
      Repo,
      Repo.config(),
      @version,
      @migration,
      :forward,
      direction,
      direction,
      log: false
    )
  end

  defp insert!(table, rows) do
    for chunk <- Enum.chunk_every(rows, 1_000), do: Repo.insert_all(table, chunk)
    Enum.map(rows, & &1.id)
  end

  defp deliveries!(org_id, errors) do
    now = DateTime.utc_now()

    insert!(
      "webhook_deliveries",
      for error <- errors do
        %{
          id: Ecto.UUID.bingenerate(),
          org_id: org_id,
          event: "page.published",
          payload: %{},
          status: "failed",
          last_error: error,
          inserted_at: now,
          updated_at: now
        }
      end
    )
  end

  defp stored(table, column, ids) do
    %{rows: rows} =
      Repo.query!("SELECT id, #{column} FROM #{table} WHERE id = ANY($1)", [ids])

    found = Map.new(rows, fn [id, value] -> {id, value} end)
    Enum.map(ids, &Map.fetch!(found, &1))
  end

  # The row's version: it moves when the row is written at all.
  defp row_versions(table, ids), do: stored(table, "ctid::text", ids)

  test "cuts an error at what it quotes, and a second run writes nothing", %{org_id: org_id} do
    cases = [
      {"delivery failed: " <> @refused, "delivery failed: " <> @refused_cut},
      {"delivery failed: " <> @refused_binary, "delivery failed: " <> @refused_cut},
      {~s(delivery failed: %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, "a", "#{@sentinel}\\n"}}),
       "delivery failed: %Req.HTTPError{protocol: :http1, reason: {:invalid_header_value, …"},
      # Cut at the column's length, inside the quoted text.
      {~s(delivery failed: %E{reason: "/#{@sentinel}), "delivery failed: %E{reason: …"},
      {~s(delivery failed: %E{reason: "a\\nb #{@sentinel}\n#{@sentinel}),
       "delivery failed: %E{reason: …"},
      {~s(delivery failed: %E{reason: {:tls_alert, {:unknown_ca, ~c"text"}}}),
       "delivery failed: %E{reason: {:tls_alert, {:unknown_ca, …"},
      {"delivery failed: unexpected response body: [#{@sentinel}: 1]",
       "delivery failed: unexpected response body"},
      {"delivery failed: blocked redirect from https://u:p@h.test:8443/#{@sentinel}?k=v: must use HTTPS",
       "delivery failed: blocked redirect from https://h.test:8443: must use HTTPS"},
      # A URL that isn't quoted, or only partly.
      {"delivery failed: scheme is required for url: example.test/#{@sentinel}",
       "delivery failed: scheme is required for url"},
      {"delivery failed: host is required for url: https:///#{@sentinel}",
       "delivery failed: host is required for url"},
      {~s(delivery failed: invalid scheme "x" for url: x://h.test/#{@sentinel}),
       "delivery failed: invalid scheme …"},
      {"delivery failed: :path in URI must be empty or an absolute path if URL has a :host, " <>
         ~s(got: %URI{scheme: "https", path: "#{@sentinel}"}),
       "delivery failed: :path in URI must be empty or an absolute path if URL has a :host, " <>
         "got: %URI{scheme: …"},
      # Nothing to cut.
      {"delivery failed: %Req.TransportError{reason: :timeout}",
       "delivery failed: %Req.TransportError{reason: :timeout}"},
      {"delivery failed: %Req.HTTPError{protocol: :http1, reason: :invalid_request_target}",
       "delivery failed: %Req.HTTPError{protocol: :http1, reason: :invalid_request_target}"},
      {"endpoint returned HTTP 503", "endpoint returned HTTP 503"},
      {"blocked webhook URL: must use HTTPS", "blocked webhook URL: must use HTTPS"},
      {nil, nil}
    ]

    ids = deliveries!(org_id, Enum.map(cases, &elem(&1, 0)))
    updated = stored("webhook_deliveries", "updated_at", ids)
    migrate!()

    assert stored("webhook_deliveries", "last_error", ids) == Enum.map(cases, &elem(&1, 1))
    assert stored("webhook_deliveries", "updated_at", ids) == updated

    versions = row_versions("webhook_deliveries", ids)
    migrate!()
    assert row_versions("webhook_deliveries", ids) == versions
  end

  test "keeps the origin before each reason a release has given", %{org_id: org_id} do
    reasons = [
      "must be a valid URL with a host",
      "must use HTTPS",
      "must use HTTP or HTTPS",
      "must not target loopback or internal hostnames",
      "must not target .local hostnames",
      "must not target .internal hostnames",
      "must not target private or link-local addresses",
      "must not resolve to a private or link-local address",
      "hostname could not be resolved",
      "hostname resolution timed out"
    ]

    texts = fn url -> Enum.map(reasons, &"blocked redirect from #{url}: #{&1}") end
    ids = deliveries!(org_id, texts.("https://h.test/#{@sentinel}"))
    migrate!()

    assert stored("webhook_deliveries", "last_error", ids) == texts.("https://h.test")
  end

  test "keeps a refused redirect's origin only, or nothing of a URL that was cut" do
    now = DateTime.utc_now()

    cases = [
      {"blocked redirect from https://example.test/a/#{@sentinel}?k=v: must not target private or link-local addresses",
       "blocked redirect from https://example.test: must not target private or link-local addresses"},
      {"blocked redirect from http://[2001:db8::1]:81/@#{@sentinel}: hostname could not be resolved",
       "blocked redirect from http://[2001:db8::1]:81: hostname could not be resolved"},
      {"blocked redirect from https://example.test/a/#{@sentinel}", "blocked redirect from …"},
      # The userinfo ends at the last `@` before the path.
      {"blocked redirect from https://user:p@#{@sentinel}@h.test/#{@sentinel}: must use HTTPS",
       "blocked redirect from https://h.test: must use HTTPS"},
      {"blocked redirect from https://u:p@#{@sentinel}@#{@sentinel}@h.test:8443?a@b: must use HTTPS",
       "blocked redirect from https://h.test:8443: must use HTTPS"},
      {"blocked redirect from https://u:p@#{@sentinel}@h.test: must use HTTPS",
       "blocked redirect from https://h.test: must use HTTPS"},
      {"blocked redirect from https://u:p@#{@sentinel}@[2001:db8::1]:81/a@b: must use HTTPS",
       "blocked redirect from https://[2001:db8::1]:81: must use HTTPS"},
      {"blocked redirect from https://h.test/#{@sentinel}@b@c: must use HTTPS",
       "blocked redirect from https://h.test: must use HTTPS"},
      {"blocked redirect from https://h.test?to=#{@sentinel}@b: must use HTTPS",
       "blocked redirect from https://h.test: must use HTTPS"},
      # The URL holds a space or a ": ", so where it ends is not certain.
      {"blocked redirect from https://user: p@#{@sentinel}@h.test/tok: must not target " <>
         "private or link-local addresses", "blocked redirect from …"},
      {"blocked redirect from https://h.test/a#b: #{@sentinel}: must use HTTPS",
       "blocked redirect from …"},
      {"blocked redirect from https://h.test/a: must use HTTPS #{@sentinel}: must use HTTPS",
       "blocked redirect from …"},
      # No reason of ours, one with more after it, and one that was cut.
      {"blocked redirect from https://h.test/a: #{@sentinel}", "blocked redirect from …"},
      {"blocked redirect from https://h.test: must use HTTPS#{@sentinel}",
       "blocked redirect from …"},
      {"blocked redirect from https://h.test/a: must use HT", "blocked redirect from …"},
      # Cut inside the userinfo, or with no host after it.
      {"blocked redirect from https://user:p@#{@sentinel}", "blocked redirect from …"},
      {"blocked redirect from https://#{@sentinel}:p@/a: must use HTTPS",
       "blocked redirect from …"},
      {"blocked redirect from https://example.test: must use HTTPS",
       "blocked redirect from https://example.test: must use HTTPS"},
      {"HTTP 404", "HTTP 404"}
    ]

    ids =
      insert!(
        "external_links",
        for {{reason, _expected}, n} <- Enum.with_index(cases) do
          %{
            id: Ecto.UUID.bingenerate(),
            org_id: Ecto.UUID.dump!(Accounts.default_org_id()),
            url: "https://example.test/#{n}",
            url_digest: "digest-#{n}",
            document_type: "page",
            document_id: Ecto.UUID.bingenerate(),
            reason: reason,
            inserted_at: now,
            updated_at: now
          }
        end
      )

    migrate!()
    assert stored("external_links", "reason", ids) == Enum.map(cases, &elem(&1, 1))

    versions = row_versions("external_links", ids)
    migrate!()
    assert row_versions("external_links", ids) == versions
  end

  test "reaches every other column that holds such an error" do
    columns = [
      {"federation_deliveries", "last_error"},
      {"site_index_now", "last_error"},
      {"social_posts", "error"},
      {"chain_checkpoints", "witness_error"},
      {"billing_webhook_events", "error"},
      {"billing_settings", "verification_error"}
    ]

    ids =
      for {table, column} <- columns do
        id = Ecto.UUID.bingenerate()
        relax!(table)
        Repo.query!("INSERT INTO #{table} (id, #{column}) VALUES ($1, $2)", [id, @refused])
        id
      end

    migrate!()

    for {{table, column}, id} <- Enum.zip(columns, ids) do
      assert {table, stored(table, column, [id])} == {table, [@refused_cut]}
    end
  end

  # Drops the table's NOT NULLs for this test's transaction.
  defp relax!(table) do
    Repo.query!("ALTER TABLE #{table} DROP CONSTRAINT #{table}_pkey CASCADE")

    %{rows: rows} =
      Repo.query!(
        "SELECT column_name FROM information_schema.columns " <>
          "WHERE table_name = $1 AND table_schema = 'public' AND is_nullable = 'NO'",
        [table]
      )

    for [column] <- rows,
        do: Repo.query!("ALTER TABLE #{table} ALTER COLUMN #{column} DROP NOT NULL")
  end

  test "cuts a lost retraction's notice, and leaves another event's alone", %{org_id: org_id} do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "drop-quoted-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    comment = ~s(She said "yes" to it)
    lost = "https://example.com/…/oken — delivery failed: "

    ids =
      insert!(
        "notifications",
        for {event, excerpt} <- [
              {"retraction_lost", lost <> @refused},
              {"comment_added", comment}
            ] do
          %{
            id: Ecto.UUID.bingenerate(),
            org_id: org_id,
            user_id: Ecto.UUID.dump!(user.id),
            event: event,
            content_type: "page",
            content_id: Ecto.UUID.bingenerate(),
            title: "Dosage guidance",
            excerpt: excerpt,
            inserted_at: DateTime.utc_now()
          }
        end
      )

    migrate!()
    assert stored("notifications", "excerpt", ids) == [lost <> @refused_cut, comment]
  end

  describe "a job's errors" do
    defp job!(errors) do
      entries =
        for {error, n} <- Enum.with_index(errors, 1),
            do: %{"at" => "2026-12-27T00:00:0#{rem(n, 10)}Z", "attempt" => n, "error" => error}

      {:ok, job} =
        %{}
        |> Oban.Job.new(worker: "KilnCMS.Webhooks.DeliveryWorker", queue: :webhooks)
        |> Repo.insert()

      Repo.query!(
        "UPDATE oban_jobs SET errors = $2, state = 'retryable' WHERE id = $1",
        [job.id, entries]
      )

      job.id
    end

    test "are cut where a client's error begins, and otherwise kept whole and in order" do
      failed = "** (Oban.PerformError) KilnCMS.Webhooks.DeliveryWorker failed with "

      errors = [
        failed <> ~s({:error, "endpoint returned HTTP 503"}),
        failed <> inspect({:error, "request failed: " <> @refused}),
        ~s[** (ArgumentError) scheme is required for url: /#{@sentinel}\n    (req) lib/req.ex:1],
        failed <> ~s({:error, {:http_status, 402, %{"error" => "#{@sentinel}"}}}),
        ~s[** (RuntimeError) said "no"],
        failed <> ~s({:error, {:http_error, 403, %{body: "<Error>#{@sentinel}</Error>"}}}),
        failed <> "{:error, {:store_failed, {:http_error, 503}}}",
        ~s[** (ArgumentError) invalid scheme "x" for url: x://h.test/#{@sentinel}],
        "** (ArgumentError) :path in URI must be empty or an absolute path if URL has a " <>
          ~s(:host, got: %URI{path: "#{@sentinel}"}),
        ~s[** (URI.Error) cannot parse due to reason invalid_uri: "#{@sentinel}"]
      ]

      id = job!(errors)
      untouched = job!([hd(errors)])
      untouched_version = row_versions("oban_jobs", [untouched])
      migrate!()

      assert [entries] = stored("oban_jobs", "errors", [id])
      assert Enum.map(entries, & &1["attempt"]) == Enum.to_list(1..10)
      assert Enum.all?(entries, &(&1["at"] =~ "2026-12-27T00:00:0"))

      assert Enum.map(entries, & &1["error"]) == [
               Enum.at(errors, 0),
               failed <> ~s({:error, "request failed: %Req.HTTPError{…),
               "** (ArgumentError) scheme is required for url…",
               failed <> "{:error, {:http_status, 402…",
               Enum.at(errors, 4),
               failed <> "{:error, {:http_error, 403…",
               failed <> "{:error, {:store_failed, {:http_error, 503}}}",
               "** (ArgumentError) invalid scheme…",
               "** (ArgumentError) :path in URI must be empty or an absolute path…",
               "** (URI.Error) cannot parse due to reason invalid_uri…"
             ]

      assert row_versions("oban_jobs", [untouched]) == untouched_version

      versions = row_versions("oban_jobs", [id])
      migrate!()
      assert row_versions("oban_jobs", [id]) == versions
    end
  end

  test "keeps the text out of the query log", %{org_id: org_id} do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    deliveries!(org_id, [@refused])

    log = ExUnit.CaptureLog.capture_log(fn -> migrate!() end)

    refute log =~ @sentinel
    refute log =~ "UPDATE"
  end

  test "reaches every row across batches", %{org_id: org_id} do
    errors = for n <- 1..2_050, do: if(rem(n, 5) == 0, do: "HTTP #{n}", else: @refused)
    ids = deliveries!(org_id, errors)
    migrate!()

    assert stored("webhook_deliveries", "last_error", ids) ==
             for(n <- 1..2_050, do: if(rem(n, 5) == 0, do: "HTTP #{n}", else: @refused_cut))
  end

  test "down changes nothing", %{org_id: org_id} do
    ids = deliveries!(org_id, [@refused])
    migrate!(:down)
    assert stored("webhook_deliveries", "last_error", ids) == [@refused]
  end
end
