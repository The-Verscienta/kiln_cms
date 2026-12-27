defmodule KilnCMS.Webhooks.MaskRetractionExcerptsTest do
  @moduledoc """
  The data migration that masks the webhook URL in `retraction_lost` notices
  stored before #2793 (#2795). It carries its own copy of
  `KilnCMS.Webhooks.display_url/1`; the parity test compares the two.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Webhooks, only: [display_url: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Repo

  @version 20_261_227_093_012
  @migration KilnCMS.Repo.Migrations.MaskRetractionLostExcerpts
  @file_path "priv/repo/migrations/20261227093012_mask_retraction_lost_excerpts.exs"

  @slack "https://hooks.slack.com/services/T0001/B0002/XXXXabcd9xQz"
  @slack_masked "https://hooks.slack.com/…/9xQz"

  setup do
    unless Code.ensure_loaded?(@migration), do: Code.require_file(@file_path)

    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "mask-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{user: user}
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

  # Stored as a release before #2793 stored them: past the code that masks.
  defp notices!(user, excerpts, event \\ "retraction_lost") do
    rows =
      for excerpt <- excerpts do
        %{
          id: Ecto.UUID.bingenerate(),
          org_id: Ecto.UUID.dump!(Accounts.default_org_id()),
          user_id: Ecto.UUID.dump!(user.id),
          event: event,
          content_type: "page",
          content_id: Ecto.UUID.bingenerate(),
          title: "Dosage guidance",
          excerpt: excerpt,
          inserted_at: DateTime.utc_now()
        }
      end

    for chunk <- Enum.chunk_every(rows, 1_000), do: Repo.insert_all("notifications", chunk)
    Enum.map(rows, & &1.id)
  end

  defp excerpts(ids) do
    %{rows: rows} =
      Repo.query!("SELECT id, excerpt FROM notifications WHERE id = ANY($1)", [ids])

    found = Map.new(rows, fn [id, excerpt] -> {id, excerpt} end)
    Enum.map(ids, &Map.fetch!(found, &1))
  end

  # The row's version: it moves when the row is written at all.
  defp row_versions(ids) do
    Repo.query!("SELECT id, ctid::text FROM notifications WHERE id = ANY($1) ORDER BY id", [ids]).rows
  end

  defp masks!(user, cases) do
    ids = notices!(user, Enum.map(cases, &elem(&1, 0)))
    migrate!()
    shown = excerpts(ids)

    for {{stored, expected}, actual} <- Enum.zip(cases, shown) do
      assert actual == expected, "#{inspect(stored)} became #{inspect(actual)}"
    end

    ids
  end

  test "masks the URL, keeps the reason, and a second run writes nothing", %{user: user} do
    ids =
      masks!(user, [
        {"#{@slack} — endpoint returned HTTP 503",
         "#{@slack_masked} — endpoint returned HTTP 503"},
        {"https://user:pa55word@example.com/hook — endpoint inactive",
         "https://example.com — endpoint inactive"},
        # A reason cut at 500 characters is kept as far as it goes.
        {String.slice("#{@slack} — delivery failed: #{String.duplicate("r", 600)}", 0, 500),
         String.slice("#{@slack} — delivery failed: #{String.duplicate("r", 600)}", 0, 500)
         |> String.replace(@slack, @slack_masked)},
        {"#{@slack} — blocked webhook URL: must use HTTPS",
         "#{@slack_masked} — blocked webhook URL: must use HTTPS"},
        # A reason that quotes the receiver's answer may hold the separator.
        {"#{@slack} — delivery failed: unexpected response body: a — b",
         "#{@slack_masked} — delivery failed: unexpected response body: a — b"},
        # Nothing to mask.
        {"a deleted endpoint — endpoint deleted", "a deleted endpoint — endpoint deleted"},
        {"a deleted endpoint", "a deleted endpoint"},
        {"#{@slack_masked} — endpoint returned HTTP 500",
         "#{@slack_masked} — endpoint returned HTTP 500"},
        {"https://example.com — delivery failed: a — b",
         "https://example.com — delivery failed: a — b"},
        {"•••• — endpoint inactive", "•••• — endpoint inactive"},
        {nil, nil}
      ])

    versions = row_versions(ids)
    migrate!()
    assert row_versions(ids) == versions
  end

  test "keeps only the origin of a URL that filled the excerpt", %{user: user} do
    secret = String.duplicate("s3cr3t", 100)
    cut = &String.slice(&1 <> " — endpoint inactive", 0, 500)

    ids =
      masks!(user, [
        {cut.("https://user:pa55@example.com:8443/hooks/#{secret}"), "https://example.com:8443"},
        {cut.("https://example.com?token=#{secret}"), "https://example.com"},
        # Cut before the host: what is left is the userinfo.
        {cut.("https://#{secret}@example.com/hook"), "••••"},
        {cut.("https://user:#{secret}@example.com/hook"), "••••"},
        # Cut in the separator, whose trailing space was trimmed on save.
        {String.pad_trailing("https://example.com/", 497, "s3cr3t") <> " —",
         "https://example.com"}
      ])

    versions = row_versions(ids)
    migrate!()
    assert row_versions(ids) == versions
  end

  test "drops the rest of a URL that holds the separator itself", %{user: user} do
    ids =
      masks!(user, [
        {"https://example.com/a — s3cr3t/b — endpoint inactive",
         "https://example.com — endpoint inactive"},
        # The separator is in the userinfo: what looks like the host is not.
        {"https://svc-t0ken — xyz@example.com/hook — endpoint inactive",
         "•••• — endpoint inactive"},
        {"https://us3r:p — w@example.com/hook — endpoint returned HTTP 500",
         "•••• — endpoint returned HTTP 500"},
        {"https://svc-t0ken — xyz@example.com/hook", "••••"},
        # The URL holds text that looks like a reason: the last one counts.
        {"https://example.com/a — endpoint foo?token=s3cr3t — endpoint inactive",
         "https://example.com — endpoint inactive"},
        {"https://example.com/a — delivery failed: s3cr3t — endpoint returned HTTP 500",
         "https://example.com — endpoint returned HTTP 500"},
        {String.slice(
           "https://example.com/a — endpoint #{String.duplicate("s3cr3t", 100)}",
           0,
           500
         ), "https://example.com"},
        # Cut before the reason: nothing says where the URL ends.
        {String.slice("https://example.com/a — #{String.duplicate("s3cr3t", 100)}", 0, 500),
         "https://example.com"}
      ])

    versions = row_versions(ids)
    migrate!()
    assert row_versions(ids) == versions
  end

  test "keeps a reason up to the first text it quotes", %{user: user} do
    failed = "delivery failed: %Error{reason: {:other, "
    long = String.duplicate("quoted", 100)

    ids =
      masks!(user, [
        {~s(https://example.com/a-b/s3cr3t-token — #{failed}"quoted text"}}),
         "https://example.com/…/oken — #{failed}…"},
        {~s(https://example.com/a — s3cr3t/y — #{failed}"quoted — text"}}),
         "https://example.com — #{failed}…"},
        # Already masked, the reason not.
        {~s(https://example.com/…/oken — #{failed}"quoted — text"}}),
         "https://example.com/…/oken — #{failed}…"},
        {"https://example.com/…/oken — #{failed}<<47, 115, 51>>}}",
         "https://example.com/…/oken — #{failed}…"},
        {String.slice(~s(https://example.com/a-b/hooks-token — #{failed}"#{long}"}}), 0, 500),
         "https://example.com/…/oken — #{failed}…"}
      ])

    versions = row_versions(ids)
    migrate!()
    assert row_versions(ids) == versions
  end

  test "keeps the URLs out of the query log", %{user: user} do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    ids = notices!(user, ["https://example.com/hooks/l0g-s3cr3t-token — endpoint inactive"])

    log = ExUnit.CaptureLog.capture_log(fn -> migrate!() end)

    refute log =~ "l0g-s3cr3t"
    refute log =~ "UPDATE notifications"
    assert excerpts(ids) == ["https://example.com/…/oken — endpoint inactive"]
  end

  test "leaves every other event alone", %{user: user} do
    excerpt = "#{@slack} — a comment that names a URL"

    ids =
      Enum.flat_map(
        ["comment_added", "withdrawn_page_still_shown"],
        &notices!(user, [excerpt], &1)
      )

    versions = row_versions(ids)
    migrate!()

    assert excerpts(ids) == [excerpt, excerpt]
    assert row_versions(ids) == versions
  end

  test "reaches every notice across batches", %{user: user} do
    # More than two batches of 1,000, with masked ones among them.
    stored =
      for n <- 1..2_050 do
        url = if rem(n, 5) == 0, do: @slack_masked, else: @slack
        "#{url} — endpoint returned HTTP #{n}"
      end

    ids = notices!(user, stored)
    migrate!()

    assert excerpts(ids) ==
             for(n <- 1..2_050, do: "#{@slack_masked} — endpoint returned HTTP #{n}")
  end

  test "down changes nothing", %{user: user} do
    ids = notices!(user, ["#{@slack} — endpoint inactive"])
    migrate!()
    migrate!(:down)
    assert excerpts(ids) == ["#{@slack_masked} — endpoint inactive"]
  end

  test "masks as display_url/1 does", %{user: user} do
    urls =
      for scheme <- ["https", "http", "HTTPS", "ftp"],
          userinfo <- ["", "user@", "user:pa55word@", "a@b@"],
          host <- ["example.com", "Example.COM", "[2001:db8::1]", "203.0.113.9", ""],
          port <- ["", ":443", ":80", ":8443", ":"],
          tail <- [
            "",
            "/hook",
            "/abcdefghijklmn",
            "/abcdefghijklmno",
            "/hooks/ünïcode/日本語-token",
            "?token=SECRETtokenValue1234",
            "/hook?a=1#fragment-that-is-long",
            "/…/9xQz",
            "/…/9xQz5"
          ],
          do: "#{scheme}://#{userinfo}#{host}#{port}#{tail}"

    urls = urls ++ ["not a url", "/relative/path/abcdefghijklmnop", "mailto:someone@example.com"]

    masks!(
      user,
      for(
        url <- urls,
        do: {"#{url} — endpoint inactive", "#{display_url(url)} — endpoint inactive"}
      )
    )
  end
end
