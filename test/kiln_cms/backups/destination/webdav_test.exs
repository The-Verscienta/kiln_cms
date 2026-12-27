defmodule KilnCMS.Backups.Destination.WebdavTest do
  @moduledoc """
  The WebDAV backup destination (#2222) against `KilnCMS.Test.FakeWebdav`:
  finding and making its folder, copying a file under a temporary name and
  moving it into place, listing what several servers' answers say, reading
  back, deleting, the Test button, and how a server's errors are classified
  (and never echoed). Retries don't wait in the test env
  (`config/test.exs`).
  """
  use ExUnit.Case, async: true

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups.Destination
  alias KilnCMS.Backups.Destination.Webdav
  alias KilnCMS.Backups.Destination.Webdav.{Client, Errors, Target}
  alias KilnCMS.Test.FakeWebdav

  @moduletag :tmp_dir

  @password "app-password-123"
  @root "/remote.php/dav/files/alice"
  @base @root <> "/Backups/kiln"
  @url "https://dav.test" <> @base
  @db "kiln-db-20261210-000000.dump"

  defp config(settings \\ %{}, secrets \\ %{"password" => @password}) do
    %Config{
      id: nil,
      key: "dest:webdav",
      kind: "webdav",
      settings: Map.merge(%{"url" => @url, "username" => "alice"}, settings),
      secrets: secrets
    }
  end

  defp fake(opts \\ []), do: FakeWebdav.start(Keyword.put_new(opts, :dav_root, @root))

  defp file!(dir, bytes, name \\ @db, subdir \\ "db") do
    path = Path.join(dir, name)
    body = :crypto.strong_rand_bytes(bytes)
    File.write!(path, body)

    %{
      path: path,
      subdir: subdir,
      name: name,
      bytes: bytes,
      sha256: Base.encode16(:crypto.hash(:sha256, body), case: :lower)
    }
  end

  defp put(file, opts \\ []), do: Webdav.put(config(), file, opts)

  defp text(reason), do: Destination.format_reason(reason)

  describe "validate/1" do
    test "accepts a well-formed destination, offline" do
      assert Webdav.validate(config()) == :ok
    end

    test "wants a password, and a username Basic auth can carry" do
      assert {:error, "the password is missing"} = Webdav.validate(config(%{}, %{}))

      assert {:error, "the username must not contain : or control characters"} =
               Webdav.validate(config(%{"username" => "al:ice"}))

      assert {:error, "the URL must use https://" <> _} =
               Webdav.validate(config(%{"url" => "http://dav.test/x"}))
    end
  end

  describe "test/1" do
    test "makes the folder below the WebDAV root, writes, reads back and removes a probe" do
      fake = fake()

      assert Webdav.test(config()) == :ok

      assert FakeWebdav.dir?(fake, @base <> "/.kiln-test")
      assert FakeWebdav.paths(fake) |> Enum.filter(&String.contains?(&1, "kiln-test-")) == []

      made =
        for %{method: :mkcol, path: path, slash?: slash?} <- FakeWebdav.requests(fake),
            do: {path, slash?}

      assert made == [
               {@root <> "/Backups", true},
               {@base, true},
               {@base <> "/.kiln-test", true}
             ]
    end

    test "removes the probe when reading it back fails" do
      fake = fake()
      FakeWebdav.inject(fake, :get, {:status, 500, []}, times: :infinity)

      assert {:error, "reading the test file back: the server failed the request (HTTP 500)"} =
               Webdav.test(config())

      assert FakeWebdav.paths(fake) |> Enum.filter(&String.contains?(&1, "kiln-test-")) == []
      assert FakeWebdav.count(fake, :delete) == 1
    end

    test "a refused login is permanent and says so" do
      fake(password: "other")

      assert {:error, {:permanent, message}} = Webdav.test(config())
      assert message =~ "the server refused the username and password (HTTP 401)"
    end

    test "a server that asks for Digest is told apart from a wrong password" do
      fake = fake()

      FakeWebdav.inject(
        fake,
        :propfind,
        {:status, 401, [{"www-authenticate", ~s(Digest realm="x", nonce="SERVER-MESSAGE")}]}
      )

      assert {:error, {:permanent, message}} = Webdav.test(config())
      assert message =~ "asks for an authentication other than Basic"
      refute message =~ "SERVER-MESSAGE"
    end

    test "a URL that doesn't answer PROPFIND is permanent" do
      fake = fake()
      FakeWebdav.inject(fake, :propfind, {:status, 405, []}, times: :infinity)

      assert {:error, {:permanent, message}} = Webdav.test(config())
      assert message =~ "the URL doesn't answer WebDAV"
    end

    test "a plain web page answering PROPFIND with 200 is permanent, and nothing is made" do
      fake = fake()

      FakeWebdav.inject(fake, :propfind, {:raw, 200, "<html>SERVER-MESSAGE</html>"},
        times: :infinity
      )

      assert {:error, {:permanent, message}} = Webdav.test(config())
      assert message =~ "the URL doesn't answer WebDAV (HTTP 200 to PROPFIND, not 207)"
      refute message =~ "SERVER-MESSAGE"
      assert FakeWebdav.count(fake, :propfind) == 1
      assert FakeWebdav.count(fake, :mkcol) == 0
    end

    test "a refusal with a page past the size bound is still read by its status" do
      fake = fake()

      FakeWebdav.inject(fake, :propfind, {:raw, 403, :binary.copy("x", 9 * 1024 * 1024)},
        times: :infinity
      )

      assert {:error, {:permanent, message}} = Webdav.test(config())
      assert message =~ "the server refused access (HTTP 403)"
      assert FakeWebdav.count(fake, :propfind) == 1
    end

    test "a certificate that can't be verified is permanent" do
      fake = fake()

      FakeWebdav.inject(
        fake,
        :propfind,
        {:transport, {:tls_alert, {:unknown_ca, ~c"TLS client: SERVER-MESSAGE"}}}
      )

      assert {:error, {:permanent, message}} = Webdav.test(config())
      assert message =~ "the server's certificate couldn't be verified"
      refute message =~ "SERVER-MESSAGE"
      assert FakeWebdav.count(fake, :propfind) == 1
    end
  end

  describe "folders (ensure_dir)" do
    test "a mistyped WebDAV root, where every level answers 404, makes nothing",
         %{tmp_dir: dir} do
      fake = fake(dav_root: "/dav", above_root: 404)
      config = config(%{"url" => "https://dav.test/dva/a"})

      for result <- [Webdav.put(config, file!(dir, 10), []), Webdav.test(config)] do
        assert {:error, {:permanent, message}} = result
        assert message =~ "no folder on the URL's path answers WebDAV"
        assert message =~ "check the URL"
      end

      assert FakeWebdav.count(fake, :mkcol) == 0
      assert FakeWebdav.count(fake, :put) == 0
    end

    for above <- [403, 404, 501] do
      test "levels above the WebDAV root answering #{above} are never made", %{tmp_dir: dir} do
        fake = fake(dav_root: "/dav", above_root: unquote(above))
        config = config(%{"url" => "https://dav.test/dav/a/b"})

        assert Webdav.put(config, file!(dir, 10), []) == :ok
        assert FakeWebdav.file(fake, "/dav/a/b/db/#{@db}")

        made = for %{method: :mkcol, path: path} <- FakeWebdav.requests(fake), do: path
        assert made == ["/dav/a", "/dav/a/b", "/dav/a/b/db"]
      end
    end

    test "nothing is made where the folder already answers", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.mkdir(fake, @base <> "/db")

      assert put(file!(dir, 10)) == :ok
      assert FakeWebdav.count(fake, :mkcol) == 0
    end

    test "a file where the folder should be is permanent", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.put_file(fake, @base, "not a folder")

      assert {:error, {:permanent, message}} = put(file!(dir, 10))
      assert message =~ "on the server is not a folder"
      assert FakeWebdav.count(fake, :put) == 0
    end

    test "nginx's MKCOL wants the trailing slash it is always sent", %{tmp_dir: dir} do
      fake = fake(profile: :nginx)

      assert put(file!(dir, 10)) == :ok
      assert FakeWebdav.file(fake, @base <> "/db/#{@db}")
    end
  end

  describe "a folder spelled in another Unicode composition (#3426)" do
    @nfc "Sauvegardes Société"
    @nfd "Sauvegardes Société"

    defp accented_config,
      do: config(%{"url" => "https://dav.test#{@root}/Sauvegardes%20Soci%C3%A9t%C3%A9"})

    test "one folder the server has in NFD is used as it is spelled there", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.mkdir(fake, "#{@root}/#{@nfd}")

      assert Webdav.put(accented_config(), file!(dir, 10), []) == :ok
      assert FakeWebdav.file(fake, "#{@root}/#{@nfd}/db/#{@db}")
      refute FakeWebdav.dir?(fake, "#{@root}/#{@nfc}")

      assert {:ok, [%{name: @db}]} = Webdav.list(accented_config())
    end

    test "none: the NFC spelling is made", %{tmp_dir: dir} do
      fake = fake()

      assert Webdav.put(accented_config(), file!(dir, 10), []) == :ok
      assert FakeWebdav.file(fake, "#{@root}/#{@nfc}/db/#{@db}")
    end

    test "two that differ only in composition: permanent, nothing written", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.mkdir(fake, "#{@root}/#{@nfd}")
      FakeWebdav.mkdir(fake, "#{@root}/Sauvegardes Société")

      assert {:error, {:permanent, message}} = Webdav.put(accented_config(), file!(dir, 10), [])
      assert message =~ "differ only in Unicode composition"
      assert FakeWebdav.count(fake, :put) == 0
    end

    # The parent of the accented folder, which answers by name (`Depth: 0`)
    # but whose listing (`Depth: 1`) answers `response`.
    defp unlistable(fake, response),
      do: FakeWebdav.inject(fake, :propfind, response, path: @root, depth: 1, times: :infinity)

    # #4040, as SFTP's #3766: another spelling may be there unseen.
    test "a parent that can't be listed: refused with SFTP's advice, nothing made", %{
      tmp_dir: dir
    } do
      ref = %{subdir: "db", name: @db}

      for status <- [403, 405, 501] do
        fake = fake()
        FakeWebdav.mkdir(fake, "#{@root}/#{@nfd}")
        unlistable(fake, {:status, status, []})
        before = FakeWebdav.paths(fake)

        for result <- [
              Webdav.test(accented_config()),
              Webdav.put(accented_config(), file!(dir, 10), []),
              Webdav.list(accented_config()),
              Webdav.get(accented_config(), ref, Path.join(dir, "back")),
              Webdav.delete(accented_config(), ref)
            ] do
          assert {:error, {:permanent, message}} = result
          assert message =~ ~s(no folder "Sauvegardes Société" spelled as Kiln stores it)
          assert message =~ "let the account list that folder"
          refute message =~ "SERVER-MESSAGE"
        end

        assert FakeWebdav.paths(fake) == before
        assert Enum.all?([:mkcol, :put, :delete], &(FakeWebdav.count(fake, &1) == 0))
      end
    end

    test "a parent that refuses to answer at all is one too", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.inject(fake, :propfind, {:status, 403, []}, path: @root, times: :infinity)

      assert {:error, {:permanent, message}} = Webdav.put(accented_config(), file!(dir, 10), [])
      assert message =~ "let the account list that folder"
      assert FakeWebdav.count(fake, :mkcol) == 0
    end

    test "a listing of another path makes nothing", %{tmp_dir: dir} do
      elsewhere =
        ~s(<d:multistatus xmlns:d="DAV:"><d:response><d:href>/other/</d:href><d:propstat>) <>
          ~s(<d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop>) <>
          ~s(<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>)

      fake = fake()
      unlistable(fake, {:raw, 207, elsewhere})

      assert {:error, {:permanent, message}} = Webdav.put(accented_config(), file!(dir, 10), [])
      assert message =~ "the server's listing names other paths than the folder's"
      assert FakeWebdav.count(fake, :mkcol) == 0
    end

    test "a file in the way under another spelling makes no folder beside it", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@root}/#{@nfd}", "a file")

      assert {:error, {:permanent, message}} = Webdav.put(accented_config(), file!(dir, 10), [])
      assert message =~ "is not a folder"
      assert FakeWebdav.count(fake, :mkcol) == 0
    end

    test "a listing that can't be read makes nothing and may be retried", %{tmp_dir: dir} do
      for response <- [{:raw, 207, "not xml"}, {:status, 404, []}] do
        fake = fake()
        unlistable(fake, response)

        assert {:error, message} = Webdav.put(accented_config(), file!(dir, 10), [])
        assert is_binary(message)
        assert message =~ "let the account list that folder"
        assert FakeWebdav.count(fake, :mkcol) == 0
      end
    end

    test "a listing the server failed says so, and makes nothing", %{tmp_dir: dir} do
      fake = fake()
      unlistable(fake, {:status, 503, []})

      assert {:error, message} = Webdav.put(accented_config(), file!(dir, 10), [])
      assert message =~ ~s(looking for the folder "Sauvegardes Société": the server failed)
      assert FakeWebdav.count(fake, :mkcol) == 0
    end

    test "a folder there as stored, and an ASCII one, need no listing", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.mkdir(fake, "#{@root}/#{@nfc}")
      unlistable(fake, {:status, 403, []})

      assert Webdav.put(accented_config(), file!(dir, 10), []) == :ok
      assert put(file!(dir, 10)) == :ok
      assert FakeWebdav.file(fake, "#{@root}/#{@nfc}/db/#{@db}")
      assert FakeWebdav.file(fake, "#{@base}/db/#{@db}")
    end
  end

  describe "put/3" do
    test "sends the file whole to a temporary name, then moves it into place", %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 3_000)

      assert put(file, tag: "41-2") == :ok
      assert FakeWebdav.file(fake, @base <> "/db/" <> @db) == File.read!(file.path)

      [put] = for %{method: :put} = request <- FakeWebdav.requests(fake), do: request
      assert put.path == @base <> "/db/#{@db}.41-2.partial"
      assert put.headers["content-length"] == "3000"
      refute Map.has_key?(put.headers, "transfer-encoding")

      [move] = for %{method: :move} = request <- FakeWebdav.requests(fake), do: request
      assert move.path == put.path
      assert move.headers["destination"] == "https://dav.test#{@base}/db/#{@db}"
      assert move.headers["overwrite"] == "T"

      refute Enum.any?(FakeWebdav.paths(fake), &String.ends_with?(&1, ".partial"))
    end

    test "nothing is ever written under the final name but by the MOVE", %{tmp_dir: dir} do
      fake = fake()
      assert put(file!(dir, 100)) == :ok

      refute Enum.any?(
               FakeWebdav.requests(fake),
               &(&1.method == :put and &1.path == @base <> "/db/" <> @db)
             )
    end

    test "a temporary file of another size is removed, nothing moved", %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 100)
      FakeWebdav.put_file(fake, @base <> "/db/#{@db}.partial", "short")
      FakeWebdav.inject(fake, :put, {:raw, 201, ""})

      assert {:error, message} = put(file)
      assert message =~ "the server holds 5 of 100 bytes; nothing was kept"
      assert FakeWebdav.count(fake, :move) == 0
      assert FakeWebdav.file(fake, @base <> "/db/#{@db}.partial") == nil
      assert FakeWebdav.file(fake, @base <> "/db/#{@db}") == nil
    end

    test "a lost lease moves nothing, and leaves its temporary file", %{tmp_dir: dir} do
      fake = fake()

      assert put(file!(dir, 100), holds: fn -> {:error, :superseded} end) ==
               {:error, :superseded}

      assert FakeWebdav.count(fake, :move) == 0
      assert FakeWebdav.file(fake, @base <> "/db/#{@db}") == nil
      assert FakeWebdav.file(fake, @base <> "/db/#{@db}.partial")
    end

    test "a file already there, same size and sha256, is not sent again", %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 100)
      FakeWebdav.put_file(fake, @base <> "/db/" <> @db, File.read!(file.path))

      assert put(file) == {:ok, :already_present}
      assert FakeWebdav.count(fake, :put) == 0
    end

    test "a file there with other bytes is replaced", %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 100)
      FakeWebdav.put_file(fake, @base <> "/db/" <> @db, :binary.copy("x", 100))

      assert put(file) == :ok
      assert FakeWebdav.file(fake, @base <> "/db/" <> @db) == File.read!(file.path)
    end

    test "out of space is permanent, and the temporary file is removed", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.inject(fake, :put, {:status, 507, []})

      assert {:error, {:permanent, message}} = put(file!(dir, 100))
      assert message =~ "out of space or the account is over its quota (HTTP 507)"
      assert FakeWebdav.count(fake, :put) == 1
      assert FakeWebdav.count(fake, :delete) == 1
    end

    for {status, words} <- [
          {409, "a folder above it is missing"},
          {413, "too large"},
          {400, "refused the request (HTTP 400)"},
          {411, "(HTTP 411)"},
          {415, "(HTTP 415)"}
        ] do
      test "a PUT answered #{status} is permanent", %{tmp_dir: dir} do
        fake = fake()
        FakeWebdav.inject(fake, :put, {:status, unquote(status), []}, times: :infinity)

        assert {:error, {:permanent, message}} = put(file!(dir, 100))
        assert message =~ unquote(words)
        assert FakeWebdav.count(fake, :put) == 1
      end
    end

    test "503 and 423 are retried, then it goes through", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.inject(fake, :put, {:status, 503, []})
      FakeWebdav.inject(fake, :put, {:status, 423, []})

      assert put(file!(dir, 100)) == :ok
      assert FakeWebdav.count(fake, :put) == 3
    end

    test "a transient error that doesn't clear fails after bounded retries", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.inject(fake, :put, {:status, 503, []}, times: :infinity)

      assert {:error, message} = put(file!(dir, 100))
      assert message =~ "the server failed the request (HTTP 503)"
      assert FakeWebdav.count(fake, :put) == 6
    end

    test "a redirect is permanent and never followed", %{tmp_dir: dir} do
      fake = fake()

      FakeWebdav.inject(
        fake,
        :propfind,
        {:status, 301, [{"location", "https://evil.test/steal"}]},
        times: :infinity
      )

      assert {:error, {:permanent, message}} = put(file!(dir, 100))
      assert message =~ "the URL answered with a redirect (HTTP 301)"
      assert Enum.all?(FakeWebdav.requests(fake), &(&1.host == "dav.test"))
    end

    test "a MOVE retried after its answer was lost, then 404, is done", %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 100)
      FakeWebdav.inject(fake, :move, {:after, :drop})

      assert put(file) == :ok
      assert FakeWebdav.count(fake, :move) == 2
      assert FakeWebdav.file(fake, @base <> "/db/" <> @db) == File.read!(file.path)
    end

    test "a MOVE answered 404 on its first try is an error", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.inject(fake, :move, {:status, 404, []})

      assert {:error, message} = put(file!(dir, 100))
      assert message =~ "moving db/#{@db} into place"
      assert FakeWebdav.file(fake, @base <> "/db/" <> @db) == nil
    end

    test "a 502 to the MOVE is retried, and one that passes is done", %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 100)
      FakeWebdav.inject(fake, :move, {:status, 502, []})

      assert put(file) == :ok
      assert FakeWebdav.count(fake, :move) == 2
      assert FakeWebdav.file(fake, @base <> "/db/" <> @db) == File.read!(file.path)
    end

    test "a 502 to the MOVE that doesn't pass says what to check, and keeps the temporary " <>
           "file; the next run sends the file again",
         %{tmp_dir: dir} do
      fake = fake()
      file = file!(dir, 100)
      FakeWebdav.inject(fake, :move, {:status, 502, []}, times: 6)

      assert {:error, message} = put(file, tag: "7-1")
      assert is_binary(message), "transient, not permanent: #{inspect(message)}"
      assert message =~ "a proxy in front of it may be changing the scheme or port (HTTP 502)"
      assert FakeWebdav.count(fake, :move) == 6
      assert FakeWebdav.count(fake, :delete) == 0
      assert FakeWebdav.file(fake, @base <> "/db/#{@db}.7-1.partial")

      # The next attempt: not in place, so sent again under its own name.
      assert put(file, tag: "7-2") == :ok
      assert FakeWebdav.file(fake, @base <> "/db/" <> @db) == File.read!(file.path)
    end

    test "a MOVE answered 400 is permanent", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.inject(fake, :move, {:status, 400, []}, times: :infinity)

      assert {:error, {:permanent, _message}} = put(file!(dir, 100))
      assert FakeWebdav.count(fake, :move) == 1
    end

    test "stale temporary files are swept; recent ones and ones of unknown age are kept",
         %{tmp_dir: dir} do
      fake = fake()
      old = DateTime.add(DateTime.utc_now(), -3 * 86_400, :second)
      stale = "kiln-db-20261201-000000.dump.7-1.partial"
      recent = "kiln-db-20261202-000000.dump.8-1.partial"
      unknown = "kiln-db-20261203-000000.dump.9-1.partial"
      foreign = "notes.txt.partial"

      FakeWebdav.put_file(fake, "#{@base}/db/#{stale}", "x", old)
      FakeWebdav.put_file(fake, "#{@base}/db/#{recent}", "x")
      FakeWebdav.put_file(fake, "#{@base}/db/#{unknown}", "x", nil)
      FakeWebdav.put_file(fake, "#{@base}/db/#{foreign}", "x", old)

      assert put(file!(dir, 10)) == :ok

      refute FakeWebdav.file(fake, "#{@base}/db/#{stale}")
      assert FakeWebdav.file(fake, "#{@base}/db/#{recent}")
      assert FakeWebdav.file(fake, "#{@base}/db/#{unknown}")
      assert FakeWebdav.file(fake, "#{@base}/db/#{foreign}")
    end

    test "refuses names that are not a backup's" do
      assert {:error, _} = put(%{subdir: "db", name: "../x", path: "/dev/null", bytes: 0})
      assert {:error, _} = put(%{subdir: "etc", name: @db, path: "/dev/null", bytes: 0})
    end
  end

  describe "list/1" do
    defp seed(fake, count) do
      for n <- 1..count do
        stamp =
          "2026#{String.pad_leading(Integer.to_string(rem(n, 12) + 1), 2, "0")}10-" <>
            String.pad_leading(Integer.to_string(n), 6, "0")

        FakeWebdav.put_file(fake, "#{@base}/db/kiln-db-#{stamp}.dump", "data-#{n}")
      end
    end

    for profile <- [:nextcloud, :apache, :nginx, :default_ns, :absolute_hrefs] do
      test "reads a #{profile} listing of 1,000 files within its name budget" do
        fake = fake(profile: unquote(profile))
        seed(fake, 1_000)
        FakeWebdav.put_file(fake, "#{@base}/media/kiln-media-20261210-000000.tar.gz", "media")

        assert {:ok, entries} = Webdav.list(config())
        assert length(entries) == 1_001
        assert %{subdir: "media", bytes: 5, mtime: %DateTime{}} = List.last(entries)
        assert Enum.all?(entries, &(&1.bytes > 0))
      end
    end

    test "only whole backup files directly in db/ and media/" do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "data")
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}.partial", "data")
      FakeWebdav.put_file(fake, "#{@base}/db/notes.txt", "data")
      FakeWebdav.put_file(fake, "#{@base}/db/sub/kiln-db-20261211-000000.dump", "data")
      FakeWebdav.mkdir(fake, "#{@base}/db/old-backups")
      FakeWebdav.put_file(fake, "#{@base}/kiln-db-20261213-000000.dump", "data")

      assert {:ok, [%{subdir: "db", name: @db, bytes: 4}]} = Webdav.list(config())
    end

    test "a listing that names entries but not the folder itself is no listing" do
      fake = fake()
      FakeWebdav.mkdir(fake, "#{@base}/db")

      body =
        ~s(<d:multistatus xmlns:d="DAV:">) <>
          for href <- ["/elsewhere/db/", "/elsewhere/db/#{@db}"], into: "" do
            "<d:response><d:href>#{href}</d:href><d:propstat><d:prop>" <>
              "<d:getcontentlength>4</d:getcontentlength><d:resourcetype/></d:prop>" <>
              "<d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
          end <> "</d:multistatus>"

      FakeWebdav.inject(fake, :propfind, {:raw, 207, body}, path: "#{@base}/db")

      assert {:error, {:permanent, message}} = Webdav.list(config())
      assert message =~ "the server's listing names other paths than the folder's"
    end

    test "a missing subfolder is none" do
      fake()
      assert Webdav.list(config()) == {:ok, []}
    end

    test "an href deeper than the folder, or outside it, is not listed" do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "data")

      extra = fn p ->
        for href <- [
              "#{@base}/db/sub/kiln-db-20261211-000000.dump",
              "/elsewhere/db/kiln-db-20261212-000000.dump",
              "#{@base}/db/%2e%2e/kiln-db-20261213-000000.dump"
            ],
            into: "" do
          "<#{p}response><#{p}href>#{href}</#{p}href><#{p}propstat><#{p}prop>" <>
            "<#{p}getcontentlength>4</#{p}getcontentlength><#{p}resourcetype/></#{p}prop>" <>
            "<#{p}status>HTTP/1.1 200 OK</#{p}status></#{p}propstat></#{p}response>"
        end
      end

      FakeWebdav.inject(fake, :propfind, {:extra, extra}, path: "#{@base}/db")

      assert {:ok, [%{name: @db}]} = Webdav.list(config())
    end

    test "a file without a time has none" do
      FakeWebdav.put_file(fake(), "#{@base}/db/#{@db}", "data", nil)
      assert {:ok, [%{name: @db, mtime: nil}]} = Webdav.list(config())
    end

    # Left out, it would leave a backup judged by its other files (#3838).
    test "a backup's file without a size fails the listing; another tool's doesn't" do
      name = "kiln-db-20261211-000000.dump"

      for length <- ["", "<LENGTH>many</LENGTH>", "<LENGTH>-1</LENGTH>"] do
        fake = fake()
        FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "data")

        extra = fn file ->
          fn p ->
            "<#{p}response><#{p}href>#{@base}/db/#{file}</#{p}href><#{p}propstat><#{p}prop>" <>
              String.replace(length, "LENGTH", "#{p}getcontentlength") <>
              "<#{p}resourcetype/></#{p}prop><#{p}status>HTTP/1.1 200 OK</#{p}status>" <>
              "</#{p}propstat></#{p}response>"
          end
        end

        FakeWebdav.inject(fake, :propfind, {:extra, extra.("notes.txt")}, path: "#{@base}/db")
        assert {:ok, [%{name: @db}]} = Webdav.list(config())

        FakeWebdav.inject(fake, :propfind, {:extra, extra.(name)}, path: "#{@base}/db")
        assert {:error, {:permanent, message}} = Webdav.list(config())
        assert message == "the server doesn't tell the size of db/#{name}"
      end
    end

    test "a folder with a backup's name fails the listing" do
      fake = fake()
      FakeWebdav.mkdir(fake, "#{@base}/db/#{@db}")

      assert {:error, {:permanent, message}} = Webdav.list(config())
      assert message == "db/#{@db} on the server is a folder, not a file"
    end

    # Such a server never held a copy of Kiln's: a send can't check its size.
    test "a server that never tells a size takes no copy and lists none, but deletes one",
         %{tmp_dir: dir} do
      fake = fake(sizes: false)

      assert {:error, message} = put(file!(dir, 10))
      assert text(message) =~ "didn't say how large"
      assert Webdav.list(config()) == {:ok, []}

      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "data")
      assert {:error, {:permanent, _}} = Webdav.list(config())
      assert Webdav.delete(config(), %{subdir: "db", name: @db}) == :ok
      assert Webdav.list(config()) == {:ok, []}
    end

    test "an oversized answer is cut off, not buffered" do
      fake = fake()

      FakeWebdav.inject(fake, :propfind, {:raw, 207, :binary.copy("x", 9 * 1024 * 1024)},
        times: :infinity
      )

      assert {:error, message} = Webdav.list(config())
      assert message =~ "larger than the 8388608 bytes expected"
    end

    test "too many names, a DTD or an entity is no listing" do
      names = for n <- 1..100, into: "", do: "<x#{n}/>"

      for body <- [
            ~s(<d:multistatus xmlns:d="DAV:">#{names}</d:multistatus>),
            ~s(<?xml version="1.0"?><!DOCTYPE d [<!ENTITY e "x">]><d:multistatus xmlns:d="DAV:">&e;</d:multistatus>),
            "not xml at all"
          ] do
        fake = fake()
        FakeWebdav.inject(fake, :propfind, {:raw, 207, body}, path: "#{@base}/db")

        assert {:error, message} = Webdav.list(config())
        assert message =~ "listing db: the server's folder listing couldn't be read"
      end
    end
  end

  describe "get/3" do
    test "writes the file's bytes to `to`", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "the backup")
      to = Path.join(dir, "out")

      assert Webdav.get(config(), %{subdir: "db", name: @db}, to) == :ok
      assert File.read!(to) == "the backup"
    end

    test "a read retried after a failure writes the file once", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "the backup")
      FakeWebdav.inject(fake, :get, {:status, 503, []})
      to = Path.join(dir, "out")

      assert Webdav.get(config(), %{subdir: "db", name: @db}, to) == :ok
      assert File.read!(to) == "the backup"
    end

    test "a short or long answer keeps nothing", %{tmp_dir: dir} do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "the backup")
      to = Path.join(dir, "out")

      FakeWebdav.inject(fake, :get, {:raw, 200, "the"}, times: :infinity)
      assert {:error, message} = Webdav.get(config(), %{subdir: "db", name: @db}, to)
      assert message =~ "shorter than the server said"
      refute File.exists?(to)

      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "the backup")
      FakeWebdav.inject(fake, :get, {:raw, 200, "the backup and more"})

      assert {:error, {:permanent, message}} =
               Webdav.get(config(), %{subdir: "db", name: @db}, to)

      assert message =~ "sent more than its size"
      refute File.exists?(to)
    end

    test "a refusal of the read with a page past the error bound is still a refusal", %{
      tmp_dir: dir
    } do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "the backup")
      FakeWebdav.inject(fake, :get, {:raw, 403, :binary.copy("x", 128 * 1024)}, times: :infinity)
      to = Path.join(dir, "out")

      assert {:error, {:permanent, message}} =
               Webdav.get(config(), %{subdir: "db", name: @db}, to)

      assert message =~ "the server refused access (HTTP 403)"
      assert FakeWebdav.count(fake, :get) == 1
    end

    test "a missing file is an error", %{tmp_dir: dir} do
      fake()
      to = Path.join(dir, "out")

      assert {:error, "db/#{@db} is not on the server"} =
               Webdav.get(config(), %{subdir: "db", name: @db}, to)
    end
  end

  describe "delete/2" do
    test "deletes a file; one already gone is done" do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}", "x")

      assert Webdav.delete(config(), %{subdir: "db", name: @db}) == :ok
      refute FakeWebdav.file(fake, "#{@base}/db/#{@db}")
      assert Webdav.delete(config(), %{subdir: "db", name: @db}) == :ok
    end

    test "a file whose folder is gone is not counted as deleted (#4041)" do
      fake()

      assert {:error, message} = Webdav.delete(config(), %{subdir: "db", name: @db})

      assert message ==
               "the db folder is no longer on the server " <>
                 "(renamed, or its volume unmounted?), so db/#{@db} was not counted as deleted"
    end

    test "a folder of a backup file's name is never deleted" do
      fake = fake()
      FakeWebdav.put_file(fake, "#{@base}/db/#{@db}/inside.txt", "keep me")

      assert {:error, {:permanent, message}} = Webdav.delete(config(), %{subdir: "db", name: @db})
      assert message =~ "is a folder, not a file"
      assert FakeWebdav.file(fake, "#{@base}/db/#{@db}/inside.txt") == "keep me"
      assert FakeWebdav.count(fake, :delete) == 0
    end
  end

  describe "secrets and the server's words" do
    test "appear in no error, through the core's call too", %{tmp_dir: dir} do
      basic = Base.encode64("alice:" <> @password)
      file = file!(dir, 100)

      scenarios = [
        {:propfind, {:status, 401, [{"www-authenticate", "Digest SERVER-MESSAGE"}]}},
        {:propfind, {:status, 500, []}},
        {:propfind, {:raw, 207, "<SERVER-MESSAGE"}},
        {:put, {:status, 507, []}},
        {:put, {:status, 418, []}},
        {:put, :drop},
        {:move, {:status, 502, []}},
        {:propfind, {:transport, {:tls_alert, {:bad_certificate, ~c"SERVER-MESSAGE"}}}},
        {:propfind, {:transport, :econnrefused}}
      ]

      for {method, response} <- scenarios, call <- [:direct, :core] do
        fake = fake()
        FakeWebdav.inject(fake, method, response, times: :infinity)

        result =
          case call do
            :direct -> Webdav.put(config(), file, [])
            :core -> Destination.call(config(), :put, [file, []])
          end

        assert {:error, reason} = result
        printed = inspect(reason) <> text(reason)

        for secret <- [@password, basic, "SERVER-MESSAGE", "Req.Request", "Req.Response"] do
          refute printed =~ secret, "#{inspect({method, response})} leaked #{secret}: #{printed}"
        end
      end
    end

    test "a client inspects as its target, never its password" do
      {:ok, target} = Target.parse(config().settings)
      {:ok, client} = Client.new(target, "alice", @password)

      refute inspect(client) =~ @password
      assert inspect(client) =~ "dav.test"
    end

    test "classify/3 names a status, never a body or a reason phrase" do
      for status <- [400, 401, 403, 404, 405, 409, 412, 413, 418, 423, 500, 501, 502, 507] do
        error = Errors.classify(:put, status, [{"www-authenticate", "Basic SERVER-MESSAGE"}])
        refute error.message =~ "SERVER-MESSAGE"
        assert error.message =~ "HTTP #{status}"
      end
    end
  end

  describe "requests" do
    test "are sent pinned: the address in the URL, the name in Host and SNI" do
      {:ok, target} = Target.parse(%{"url" => "https://dav.test:8443/x", "username" => "alice"})

      client = %Client{
        target: target,
        username: "alice",
        password: @password,
        pinned: {203, 0, 113, 7}
      }

      options = Client.req_options(client, :propfind, Target.collection_url(target), [], "")

      assert options[:url] == "https://203.0.113.7:8443/x/"
      assert {"host", "dav.test:8443"} in options[:headers]
      assert options[:redirect] == false
      assert options[:retry] == false
      assert options[:auth] == {:basic, "alice:" <> @password}
      assert options[:method] == "PROPFIND"

      transport = options[:connect_options][:transport_opts]
      assert transport[:verify] == :verify_peer
      assert transport[:server_name_indication] == ~c"dav.test"
      assert is_list(transport[:cacerts]) and transport[:cacerts] != []
    end

    test "unpinned (no DNS in the test env), the URL goes as built" do
      {:ok, target} = Target.parse(config().settings)
      client = %Client{target: target, username: "alice", password: @password}
      options = Client.req_options(client, :get, Target.file_url(target, "db", @db), [], nil)

      assert options[:url] == "https://dav.test#{@base}/db/#{@db}"
      refute List.keymember?(options[:headers], "host", 0)
    end

    test "telemetry names the operation and status, never a URL", %{tmp_dir: dir} do
      fake()
      test = self()
      id = make_ref()

      :telemetry.attach(
        id,
        Client.event(),
        fn _event, measurements, metadata, _ -> send(test, {:event, measurements, metadata}) end,
        nil
      )

      try do
        assert put(file!(dir, 10)) == :ok
      after
        :telemetry.detach(id)
      end

      assert_received {:event, %{duration: _}, metadata}
      assert Map.keys(metadata) |> Enum.sort() == [:class, :method, :operation, :status]
      refute inspect(metadata) =~ "dav.test"
    end
  end

  test "describe/1 and location/1 name no secret" do
    assert Webdav.describe(config()) == "https://alice@dav.test#{@base}"

    assert Webdav.place(config()) ==
             {:webdav, "dav.test", 443, "alice",
              ["remote.php", "dav", "files", "alice", "Backups", "kiln"]}

    refute inspect(Webdav.place(config())) =~ @password
  end
end
