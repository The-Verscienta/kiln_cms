defmodule KilnCMS.Backups.Destination.RemotePathTest do
  @moduledoc """
  The path rules Kiln's remote destinations share (#2221, #2222): a folder
  setting, the file a call names, and the names a listing answers.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Destination.RemotePath

  test "a folder setting is segments of safe characters, ends trimmed" do
    assert RemotePath.segments("/backups/kiln/", "the path") == {:ok, ["backups", "kiln"]}
    assert RemotePath.segments("", "the path") == {:ok, []}
    assert RemotePath.segments(nil, "the path") == {:ok, []}

    for hostile <- ["../x", "a/../../b", "~/x", "a/./b", "a b", "a\0b", "a//b"] do
      assert {:error, message} = RemotePath.segments(hostile, "the path"), inspect(hostile)
      assert message =~ "the path"
    end

    assert {:error, "the path is too long"} =
             RemotePath.segments(String.duplicate("a/", 300), "the path")

    assert {:error, "the path must be text"} = RemotePath.segments(1, "the path")
  end

  test "S3's rule still refuses what only a file server's folder may hold" do
    for wider <- ["a b", "Backup Share", "a+b", "me@host", "a,b"] do
      assert {:error, _} = RemotePath.segments(wider, "the prefix"), inspect(wider)
    end
  end

  describe "folder_segments/2 (a folder on a file server, #3199)" do
    test "spaces, +, @ and , are allowed inside a folder name" do
      assert RemotePath.folder_segments("/volume1/Backup Share/kiln", "the path") ==
               {:ok, ["volume1", "Backup Share", "kiln"]}

      assert RemotePath.folder_segments("/a+b/me@nas/x,y/A-Z_0.9", "the path") ==
               {:ok, ["a+b", "me@nas", "x,y", "A-Z_0.9"]}

      assert RemotePath.folder_segments("  /backups/kiln/  ", "the path") ==
               {:ok, ["backups", "kiln"]}

      assert RemotePath.folder_segments("", "the path") == {:ok, []}
      assert RemotePath.folder_segments(nil, "the path") == {:ok, []}
    end

    test "names that climb, separators and control characters are refused" do
      for hostile <- [
            "..",
            ".",
            "/a/../b",
            "/a/./b",
            "../x",
            "~",
            "~root",
            "/a/~/b",
            "/home/~kiln",
            "a\\..\\b",
            "a\\b",
            "a\0b",
            "a\nb",
            "a\tb",
            "a\rb",
            "a\x7fb",
            "a//b",
            "/Backup Share//kiln",
            "a:b",
            "a*b",
            "a$b",
            "a;b",
            "a'b",
            "a\"b"
          ] do
        assert {:error, message} = RemotePath.folder_segments(hostile, "the path"),
               inspect(hostile)

        assert message =~ "the path"
      end
    end

    test "letters and digits of any script are allowed (#3426)" do
      for {path, segments} <- [
            {"/volume1/Sauvegardes Société", ["volume1", "Sauvegardes Société"]},
            {"/Ünïcödé/kiln", ["Ünïcödé", "kiln"]},
            {"/备份/站点", ["备份", "站点"]},
            {"/Резервные копии", ["Резервные копии"]},
            {"/Straße 12", ["Straße 12"]}
          ] do
        assert RemotePath.folder_segments(path, "the path") == {:ok, segments}, inspect(path)
      end
    end

    test "decomposed text, marks, look-alikes and invisible characters are refused (#3426)" do
      nfd = :unicode.characters_to_nfd_binary("/Société")
      assert nfd != "/Société"

      for hostile <- [
            # NFD: e + U+0301 COMBINING ACUTE ACCENT.
            nfd,
            # A combining mark on its own.
            "/a/\u0301",
            # U+212B ANGSTROM SIGN, whose NFC is U+00C5.
            "/\u212B",
            # NO-BREAK SPACE, RIGHT-TO-LEFT OVERRIDE, ZERO WIDTH JOINER.
            "/a\u00A0b",
            "/a\u202Eb",
            "/a\u200Db",
            # Other spaces and separators.
            "/a\u2028b",
            "/a\u3000b",
            # Invalid UTF-8.
            "/a" <> <<0xFF>> <> "b",
            "/é/../x",
            "/é\0",
            "/é\x1f",
            "/~é",
            "/é\\x"
          ] do
        assert {:error, message} = RemotePath.folder_segments(hostile, "the path"),
               inspect(hostile)

        assert message =~ "the path"
      end

      assert {:error, "the path must be written in composed (NFC) form"} =
               RemotePath.folder_segments("/\u212B", "the path")
    end

    test "a folder name is at most 255 bytes, however few characters" do
      # "é" is two bytes in UTF-8.
      assert {:ok, [_]} =
               RemotePath.folder_segments("/" <> String.duplicate("é", 127), "the path")

      assert {:error, _} =
               RemotePath.folder_segments("/" <> String.duplicate("é", 128), "the path")

      assert {:error, "the path is too long"} =
               RemotePath.folder_segments(
                 String.duplicate("/" <> String.duplicate("é", 100), 3),
                 "the path"
               )
    end

    test "S3's prefix and a call's file names stay ASCII" do
      assert {:error, _} = RemotePath.segments("Société", "the prefix")
      assert {:error, _} = RemotePath.safe_ref("db", "kiln-db-é.dump")
      refute RemotePath.segment?("é")
    end

    test "a folder name may not start or end with a space" do
      for edged <- ["/ lead/kiln", "/trail /kiln", "/a/ b ", "/a/   /b", "/a/b /c"] do
        assert {:error, message} = RemotePath.folder_segments(edged, "the path"),
               inspect(edged)

        assert message =~ "space at the start or end"
      end
    end

    test "the same length limits as S3's rule" do
      assert {:ok, [_]} = RemotePath.folder_segments(String.duplicate("a", 255), "the path")

      assert {:error, _} = RemotePath.folder_segments(String.duplicate("a", 256), "the path")

      assert {:error, "the path is too long"} =
               RemotePath.folder_segments(String.duplicate("a b/", 130), "the path")

      assert {:error, "the path must be text"} = RemotePath.folder_segments(1, "the path")
    end
  end

  test "a call touches only a backup subdirectory and a single safe name" do
    assert :ok = RemotePath.safe_ref("db", "kiln-db-20260101-000000.dump")

    for {subdir, name} <- [
          {"../db", "x.dump"},
          {"etc", "x.dump"},
          {"db", "../../etc/passwd"},
          {"db", ".."},
          {"db", "a/b"},
          {"db", ""},
          {"db", nil}
        ] do
      assert {:error, _} = RemotePath.safe_ref(subdir, name), inspect({subdir, name})
    end
  end

  test "a listing answers whole backup files only" do
    assert RemotePath.listed_name?("kiln-db-20260101-000000.dump")
    assert RemotePath.listed_name?("kiln-db-20260101-000000.sha256")

    for hostile <- [
          "kiln-db-20260101-000000.dump.partial",
          "../kiln-db-20260101-000000.dump",
          "kiln-db-20260101-000000.dump\0",
          "..",
          "notes.txt",
          nil
        ] do
      refute RemotePath.listed_name?(hostile), inspect(hostile)
    end
  end
end
