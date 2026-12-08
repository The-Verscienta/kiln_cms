defmodule KilnCMSWeb.MediaImportTimeoutTest do
  @moduledoc """
  `POST /api/media/import-url`'s wall-clock bound on its download (#3327).

  SafeFetch's own timeout is a gap between chunks, so a server trickling its
  body used to hold the request open for as long as it liked. The import now
  passes `Upload.import_fetch_timeout/0` to `Ingest.store_url/2`.

  `async: false`: the tests shorten that bound, and swap the fetch
  supervisor, through the application env, which is VM-global.
  The rest of the import route is `KilnCMSWeb.MediaUploadControllerTest`'s.
  """
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Media.{Ingest, Upload}

  # The refusal paths log what they refused.
  @moduletag :capture_log

  setup do
    editor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "media-import-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :editor
      })

    key =
      editor.id
      |> Accounts.mint_api_key!(
        "media-import",
        DateTime.add(DateTime.utc_now(), 30, :day),
        %{access: :read_write},
        actor:
          Ash.Seed.seed!(KilnCMS.Accounts.User, %{
            email: "media-import-admin-#{System.unique_integer([:positive])}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("password123456"),
            confirmed_at: DateTime.utc_now(),
            role: :admin
          })
      )
      |> Ash.Resource.get_metadata(:plaintext_api_key)

    %{editor: editor, key: key}
  end

  defp import_url(conn, key, url) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("content-type", "application/json")
    |> post("/api/media/import-url", Jason.encode!(%{"url" => url}))
  end

  defp fetch_timeout(ms) do
    previous = Application.get_env(:kiln_cms, Upload)
    Application.put_env(:kiln_cms, Upload, fetch_timeout: ms)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, Upload, previous),
        else: Application.delete_env(:kiln_cms, Upload)
    end)
  end

  defp media_count(actor), do: length(CMS.list_media_items!(actor: actor))

  test "the bound is a minute unless configured" do
    assert Application.get_env(:kiln_cms, Upload) == nil
    assert Upload.import_fetch_timeout() == 60_000

    fetch_timeout(250)
    assert Upload.import_fetch_timeout() == 250
  end

  test "a body that never finishes is a 422 fetch_failed at the bound, and stores nothing", ctx do
    fetch_timeout(200)

    # Headers at once, then a byte every 20 ms, forever: each gap is well
    # inside SafeFetch's per-chunk timeout, so only the wall-clock bound ends it.
    Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
      conn = Plug.Conn.send_chunked(conn, 200)

      Stream.repeatedly(fn -> Process.sleep(20) end)
      |> Enum.reduce(conn, fn _, conn ->
        {:ok, conn} = Plug.Conn.chunk(conn, "x")
        conn
      end)
    end)

    before = media_count(ctx.editor)
    started = System.monotonic_time(:millisecond)

    conn = import_url(ctx.conn, ctx.key, "https://media.test/trickle.png")

    assert %{"code" => "fetch_failed", "detail" => detail} =
             json_response(conn, 422)["errors"] |> hd()

    assert detail == "The URL didn't finish downloading within 0.2 seconds."
    assert System.monotonic_time(:millisecond) - started < 5_000
    assert media_count(ctx.editor) == before
  end

  test "no room to start the download is a retryable 503", ctx do
    # A fetch supervisor with no room: the import can't start its bounded
    # download, which is the server's state, not the URL's fault.
    test = self()

    Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
      send(test, :fetched)
      Plug.Conn.send_resp(conn, 404, "")
    end)

    full = start_supervised!({Task.Supervisor, name: __MODULE__.Full, max_children: 0})
    ingest = Application.get_env(:kiln_cms, Ingest)
    Application.put_env(:kiln_cms, Ingest, Keyword.put(ingest, :fetch_supervisor, full))
    on_exit(fn -> Application.put_env(:kiln_cms, Ingest, ingest) end)

    conn = import_url(ctx.conn, ctx.key, "https://media.test/cat.png")

    assert json_response(conn, 503)["errors"] |> hd() |> Map.fetch!("code") ==
             "temporarily_unavailable"

    assert get_resp_header(conn, "retry-after") == ["5"]
    refute_received :fetched
  end

  test "the download runs on the media fetch supervisor, not the shared one", ctx do
    # A slow import must not hold a slot S3 multipart parts, the challenge gate
    # and analytics need (`KilnCMS.TaskSupervisor`).
    test = self()

    Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
      send(test, {:ancestors, Process.get(:"$ancestors")})
      Plug.Conn.send_resp(conn, 404, "")
    end)

    import_url(ctx.conn, ctx.key, "https://media.test/cat.png")

    assert_received {:ancestors, ancestors}
    fetch_supervisor = Process.whereis(KilnCMS.Media.FetchSupervisor)
    assert is_pid(fetch_supervisor)
    assert fetch_supervisor in ancestors or KilnCMS.Media.FetchSupervisor in ancestors
    refute Process.whereis(KilnCMS.TaskSupervisor) in ancestors
  end
end
