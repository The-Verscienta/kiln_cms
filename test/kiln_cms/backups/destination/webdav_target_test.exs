defmodule KilnCMS.Backups.Destination.WebdavTargetTest do
  @moduledoc """
  A WebDAV destination's settings, checked offline (#2222): what its URL and
  username may be, how a pasted path is read, where it writes for the
  overlap and retention rules, all without contacting anything.

  `async: false`: one test puts S3's and SFTP's private-host lists in the
  node-wide config, to show they don't open a WebDAV host.
  """
  use ExUnit.Case, async: false

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups.{Destination, Retention}
  alias KilnCMS.Backups.Destination.Webdav
  alias KilnCMS.Backups.Destination.Webdav.Target

  @settings %{
    "url" => "https://cloud.example.com/remote.php/dav/files/alice/Backups",
    "username" => "alice"
  }

  defp parse(overrides, listed \\ []), do: Target.parse(Map.merge(@settings, overrides), listed)
  defp url(url, listed \\ []), do: parse(%{"url" => url}, listed)

  defp location(overrides),
    do: Destination.location(%Config{kind: "webdav", settings: Map.merge(@settings, overrides)})

  describe "the URL" do
    test "https://, port 443 unless named, the path as segments" do
      assert {:ok, %Target{host: "cloud.example.com", port: 443, username: "alice"} = target} =
               parse(%{})

      assert target.segments == ["remote.php", "dav", "files", "alice", "Backups"]
      assert {:ok, %Target{port: 8443}} = url("https://nas.example.com:8443/dav")

      assert {:ok, %Target{host: "nas.example.com", segments: []}} =
               url("https://NAS.Example.com./")

      assert {:ok, %Target{segments: []}} = url("https://nas.example.com")
      assert {:ok, %Target{segments: ["a"]}} = url("https://nas.example.com/a/")
    end

    test "http:// is refused, even for a listed host" do
      for listed <- [[], ["nas.lan"]] do
        assert {:error, "the URL must use https:// (Basic auth over http:// would send the " <> _} =
                 url("http://nas.lan/dav", listed)
      end
    end

    test "no user, query, fragment or other scheme" do
      assert {:error, "the URL must not hold a username or password" <> _} =
               url("https://alice:pw@cloud.example.com/x")

      for bad <- [
            "https://cloud.example.com/x?a=1",
            "https://cloud.example.com/x?",
            "https://cloud.example.com/x#f"
          ] do
        assert {:error, "the URL must not have a query" <> _} = url(bad), bad
      end

      for bad <- ["ftp://cloud.example.com/x", "cloud.example.com/x", "https:///x", "", "  "] do
        assert {:error, _} = url(bad), inspect(bad)
      end

      assert {:error, "the URL's port must be a number" <> _} = url("https://a.example.com:0/x")

      assert {:error, "the URL's port must be a number" <> _} =
               url("https://a.example.com:70000/x")
    end

    test "private, loopback and local hosts need BACKUP_WEBDAV_PRIVATE_HOSTS; metadata never" do
      assert {:error, message} = url("https://10.0.0.5/dav")
      assert message =~ "BACKUP_WEBDAV_PRIVATE_HOSTS"

      assert {:error, message} = url("https://nas.local/dav")
      assert message =~ "BACKUP_WEBDAV_PRIVATE_HOSTS"

      assert {:error, "the host must not be a loopback host"} = url("https://localhost/dav")

      assert {:ok, %Target{host: "10.0.0.5"}} = url("https://10.0.0.5/dav", ["10.0.0.5"])
      assert {:ok, %Target{host: "nas.local"}} = url("https://nas.local/dav", ["nas.local"])
      assert {:ok, %Target{host: "::1"}} = url("https://[::1]:8443/dav", ["::1"])

      for host <- ["169.254.169.254", "metadata.google.internal"] do
        assert {:error, _} = url("https://#{host}/dav", [host]), host
      end
    end

    test "S3's and SFTP's lists don't open a WebDAV host" do
      s3 = Application.get_env(:kiln_cms, KilnCMS.Backups.Destination.S3, [])
      sftp = Application.get_env(:kiln_cms, KilnCMS.Backups.Destination.Sftp, [])

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups.Destination.S3,
        Keyword.put(s3, :private_hosts, ["10.0.0.5", "nas.local"])
      )

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups.Destination.Sftp,
        Keyword.put(sftp, :private_hosts, ["10.0.0.5", "nas.local"])
      )

      on_exit(fn ->
        Application.put_env(:kiln_cms, KilnCMS.Backups.Destination.S3, s3)
        Application.put_env(:kiln_cms, KilnCMS.Backups.Destination.Sftp, sftp)
      end)

      assert Target.private_hosts() == []
      assert {:error, _} = Target.parse(Map.put(@settings, "url", "https://10.0.0.5/dav"))
      assert {:error, _} = Target.parse(Map.put(@settings, "url", "https://nas.local/dav"))
    end
  end

  describe "the path" do
    test "percent-encoded, raw or decomposed, an accented name is one NFC segment" do
      expected = ["Sauvegardes Société"]

      for spelled <- [
            "https://nas.example.com/Sauvegardes%20Soci%C3%A9t%C3%A9",
            "https://nas.example.com/Sauvegardes Société",
            "https://nas.example.com/Sauvegardes%20Socie%CC%81te%CC%81",
            "https://nas.example.com/Sauvegardes Société"
          ] do
        assert {:ok, %Target{segments: ^expected}} = url(spelled), spelled
        assert {:webdav, _, _, _, ^expected} = location(%{"url" => spelled})
      end
    end

    test "an encoded separator, NUL, climb or a % that isn't text is refused" do
      for bad <- [
            "https://nas.example.com/a%2Fb",
            "https://nas.example.com/a%00b",
            "https://nas.example.com/a/../b",
            "https://nas.example.com/a/%2E%2E/b",
            "https://nas.example.com/a/./b",
            "https://nas.example.com/a//b",
            "https://nas.example.com/~alice",
            "https://nas.example.com/a%20",
            "https://nas.example.com/%20a",
            "https://nas.example.com/a%5Cb"
          ] do
        assert {:error, _} = url(bad), bad
      end

      assert {:error, "the URL's path must be text"} = url("https://nas.example.com/a%FF")
      assert {:error, "the URL's path has a % that" <> _} = url("https://nas.example.com/a%G1")
    end

    test "location/1 stays tolerant of a path that isn't text" do
      assert {:webdav, "nas.example.com", 443, "alice", ["a%FF"]} =
               location(%{"url" => "https://nas.example.com/a%FF"})

      assert {:webdav, "", 0, "alice", []} = location(%{"url" => "not a url at all"})

      assert {:webdav, "", 0, "", []} =
               Destination.location(%Config{kind: "webdav", settings: %{}})
    end
  end

  describe "the username" do
    test "is required, with no : or control character" do
      assert {:error, "the username is missing"} = parse(%{"username" => " "})
      assert {:error, "the username must not contain" <> _} = parse(%{"username" => "a:b"})
      assert {:error, "the username must not contain" <> _} = parse(%{"username" => "a\nb"})

      assert {:ok, %Target{username: "alice@example.com"}} =
               parse(%{"username" => "alice@example.com"})
    end
  end

  describe "where it writes" do
    test "location is host, port, account and decoded path, as parse/1 reads them" do
      settings = %{
        "url" => "https://Cloud.Example.com.:443/Remote.php/a%20b/",
        "username" => " bob "
      }

      {:ok, target} = Target.parse(settings, [])

      assert location(settings) ==
               {:webdav, "cloud.example.com", 443, "bob", target.segments}

      assert Webdav.describe(%Config{kind: "webdav", settings: settings}) ==
               "https://bob@cloud.example.com/Remote.php/a b"

      assert Webdav.describe(%Config{
               kind: "webdav",
               settings: %{"url" => "https://[::1]:8443/x", "username" => "a"}
             }) == "https://a@[::1]:8443/x"
    end

    test "Nextcloud's legacy webdav/ URL is the user's files folder" do
      legacy = location(%{"url" => "https://cloud.example.com/remote.php/webdav/Backups"})
      files = location(%{"url" => "https://cloud.example.com/remote.php/dav/files/alice/Backups"})

      assert legacy == files
      assert Destination.overlap?(legacy, files)
    end

    test "so is it under a subdirectory install, and a username typed in another case may be" do
      legacy =
        location(%{"url" => "https://cloud.example.com/nextcloud/remote.php/webdav/Backups"})

      files =
        location(%{
          "url" => "https://cloud.example.com/nextcloud/remote.php/dav/files/alice/Backups"
        })

      assert legacy == files
      assert Destination.overlap?(legacy, files)

      upper =
        location(%{
          "url" => "https://cloud.example.com/nextcloud/remote.php/webdav/Backups/kiln",
          "username" => "Alice"
        })

      refute Destination.overlap?(upper, files)
      assert Destination.possible_overlap?(upper, files)

      # Only the endpoint's own two segments are rewritten.
      assert {:webdav, _, _, _, ["a", "remote.php", "webdavx"]} =
               location(%{"url" => "https://cloud.example.com/a/remote.php/webdavx"})
    end

    test "overlap: same host, port and account, one path inside the other" do
      a = location(%{"url" => "https://nas.example.com/dav/kiln"})

      assert Destination.overlap?(a, location(%{"url" => "https://nas.example.com/dav/kiln/x"}))
      assert Destination.overlap?(a, location(%{"url" => "https://nas.example.com/dav"}))
      refute Destination.overlap?(a, location(%{"url" => "https://nas.example.com/dav/other"}))

      refute Destination.overlap?(
               a,
               location(%{"url" => "https://nas.example.com:8443/dav/kiln"})
             )

      refute Destination.overlap?(a, location(%{"url" => "https://other.example.com/dav/kiln"}))
    end

    test "two accounts on one URL are not the same place, but may be" do
      alice = location(%{"url" => "https://nas.example.com/dav/kiln"})
      bob = location(%{"url" => "https://nas.example.com/dav/kiln", "username" => "bob"})

      refute Destination.overlap?(alice, bob)
      assert Destination.possible_overlap?(alice, bob)
    end

    test "possible overlap: nested on any host or port, case-folded; exact stays exact" do
      a = location(%{"url" => "https://nas.example.com/dav/Société"})
      b = location(%{"url" => "https://10.0.0.5:8443/DAV/SOCIÉTÉ/kiln"})

      refute Destination.overlap?(a, b)
      assert Destination.possible_overlap?(a, b)

      refute Destination.possible_overlap?(
               a,
               location(%{"url" => "https://nas.example.com/dav/other"})
             )
    end

    test "a folder at a server's root may overlap every other" do
      root = location(%{"url" => "https://nas.example.com/"})

      assert Destination.possible_overlap?(
               root,
               location(%{"url" => "https://x.example.com/a/b"})
             )
    end

    test "never compared with another kind" do
      webdav = location(%{"url" => "https://nas.example.com/backups/kiln"})
      sftp = {:sftp, "nas.example.com", 443, "alice", ["backups", "kiln"]}

      refute Destination.overlap?(webdav, sftp)
      refute Destination.possible_overlap?(webdav, sftp)
      refute Destination.possible_overlap?(sftp, webdav)
    end

    test "the target key is stable, and differs across accounts" do
      entry = %{"key" => "dest:1", "source" => "db"}
      config = %Config{kind: "webdav", settings: @settings}
      bob = %Config{kind: "webdav", settings: Map.put(@settings, "username", "bob")}

      assert Destination.target_key(entry, config) == Destination.target_key(entry, config)
      refute Destination.target_key(entry, config) == Destination.target_key(entry, bob)
    end

    test "the url and username are fixed once stored" do
      assert Destination.location_fields("webdav") == ["url", "username"]
    end

    test "retention: WebDAV can't be compared with BACKUP_RCLONE_REMOTE either way" do
      assert Retention.describe(:destination_webdav) =~ "WebDAV"

      assert Retention.describe(:destination_overlap_possible_webdav) =~
               "can't tell whether it is the same server"
    end
  end
end
