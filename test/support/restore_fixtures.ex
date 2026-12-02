defmodule KilnCMS.Test.RestoreFixtures do
  @moduledoc """
  Made-up backup files for the restore preflight's tests (part of #2226): sets
  in a temporary backup directory, their rows, and `pg_restore` stand-ins.
  """

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Checksum}

  @stamp "20261118-031700"

  @doc """
  Put `names` back as they were when the test ends. The preflight sets
  `ERL_CRASH_DUMP_SECONDS` in the VM that runs it.
  """
  def keep_env!(names \\ ["ERL_CRASH_DUMP_SECONDS"]) do
    before = Map.new(names, &{&1, System.get_env(&1)})

    ExUnit.Callbacks.on_exit(fn -> Enum.each(before, &put_back/1) end)
    :ok
  end

  defp put_back({name, nil}), do: System.delete_env(name)
  defp put_back({name, value}), do: System.put_env(name, value)

  @doc "The stamp every fixture uses unless told otherwise."
  def stamp, do: @stamp

  @doc "A fresh backup directory holding `db/` and `media/`."
  def backup_dir! do
    dir = Path.join(System.tmp_dir!(), "kiln_restore_#{System.unique_integer([:positive])}")
    for sub <- ~w(db media), do: File.mkdir_p!(Path.join(dir, sub))
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  @doc "The lowercase hex SHA-256 of `data`."
  def sha(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  @doc "Write one file under `dir`/`sub`; returns `{name, sha256, bytes}`."
  def write!(dir, sub, name, data) do
    File.write!(Path.join([dir, sub, name]), data)
    {name, sha(data), byte_size(data)}
  end

  @doc "Write the sidecar of `files` (`write!/4` tuples) for `kind`."
  def sidecar!(dir, kind, files, stamp \\ @stamp) do
    path = Path.join([dir, Artifact.subdir(kind), Artifact.sidecar_name(kind, stamp)])
    :ok = Checksum.write_sidecar(path, Enum.map(files, fn {name, hex, _} -> {name, hex} end))
    path
  end

  @doc "A dump and its sidecar; returns the artifact's attributes."
  def dump!(dir, data \\ "PGDMP made-up dump", stamp \\ @stamp) do
    {name, hex, bytes} = file = write!(dir, "db", "kiln-db-#{stamp}.dump", data)
    sidecar!(dir, :db, [file], stamp)
    %{kind: :db, name: name, bytes: bytes, sha256: hex, verified: true}
  end

  @doc "A media set of `n` parts and its sidecar; returns the artifact's attributes."
  def media!(dir, n \\ 1, stamp \\ @stamp) do
    datas = for i <- 1..n, do: "media part #{i}"

    files =
      for {name, data} <- Enum.zip(Artifact.set_names(stamp, n), datas),
          do: write!(dir, "media", name, data)

    sidecar!(dir, :media, files, stamp)

    if n == 1 do
      [{name, hex, bytes}] = files
      %{kind: :media, name: name, bytes: bytes, sha256: hex, verified: true}
    else
      %{
        kind: :media,
        name: "kiln-media-#{stamp}",
        bytes: files |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
        sha256: sha(Enum.join(datas)),
        verified: true,
        parts:
          for(
            {name, hex, bytes} <- files,
            do: %{"name" => name, "sha256" => hex, "bytes" => bytes}
          )
      }
    end
  end

  @doc "An imported run of `artifacts`."
  def imported!(artifacts, attrs \\ %{}) do
    Backups.import_run!(
      Map.merge(
        %{
          stamp: @stamp,
          trigger: "cron",
          status: :succeeded,
          components: artifacts |> Enum.map(& &1.kind) |> Enum.uniq(),
          started_at: ~U[2026-11-18 03:17:00.000000Z],
          finished_at: ~U[2026-11-18 03:20:00.000000Z],
          artifacts: artifacts
        },
        attrs
      ),
      actor: Backups.system()
    )
  end

  @doc "An in-memory run struct, for tests without a database."
  def run(artifacts, attrs \\ %{}) do
    struct!(
      %KilnCMS.Backups.Run{
        id: Ash.UUID.generate(),
        stamp: @stamp,
        status: :succeeded,
        origin: :app,
        components: Enum.map(artifacts, & &1.kind),
        artifacts:
          Enum.map(
            artifacts,
            &struct!(%Artifact{parts: [], destinations: %{}, encrypted?: false}, &1)
          )
      },
      attrs
    )
  end

  @doc "An executable `sh` script named `name` under `dir`; returns its path."
  def script!(dir, name, body) do
    path = Path.join(dir, name)
    File.write!(path, "#!/bin/sh\n" <> body)
    File.chmod!(path, 0o755)
    path
  end

  @header """
  ;
  ; Archive created at 2026-11-18 03:17:01 UTC
  ;     dbname: made_up
  ;     TOC Entries: 3
  ;     Compression: gzip
  ;     Dump Version: 1.16-0
  ;     Format: CUSTOM
  ;     Dumped from database version: 17.2
  ;     Dumped by pg_dump version: 17.2
  ;
  ;
  ; Selected TOC Entries:
  ;
  2; 3079 16385 EXTENSION - citext 
  3928; 0 0 COMMENT - EXTENSION citext 
  219; 1259 16390 TABLE public schema_migrations postgres
  """

  @doc "A `pg_restore --list` header and contents."
  def listing, do: @header

  @doc "What `pg_restore` prints for `schema_migrations` with `rows`."
  def copy_output(rows) do
    """
    --
    -- PostgreSQL database dump
    --

    \\restrict abcDEF123

    -- Dumped from database version 17.2
    -- Dumped by pg_dump version 17.2

    SET statement_timeout = 0;
    SET client_encoding = 'UTF8';
    SELECT pg_catalog.set_config('search_path', '', false);

    --
    -- Data for Name: schema_migrations; Type: TABLE DATA; Schema: public; Owner: postgres
    --

    COPY public.schema_migrations (version, inserted_at) FROM stdin;
    #{Enum.map_join(rows, "\n", &"#{&1}\t2026-01-01 00:00:00")}
    \\.


    --
    -- PostgreSQL database dump complete
    --

    \\unrestrict abcDEF123

    """
  end

  @doc """
  A `pg_restore` stand-in under `dir`: answers `--version`, `--list` and the
  `schema_migrations` read. Options: `:version`, `:list`, `:copy` (texts) and
  `:list_status`, `:copy_status` (exit codes).
  """
  def pg_restore!(dir, opts \\ []) do
    base = Path.join(dir, "stub_#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    File.write!(Path.join(base, "list"), Keyword.get(opts, :list, @header))

    File.write!(
      Path.join(base, "copy"),
      Keyword.get(opts, :copy, copy_output([20_240_101_000_000]))
    )

    version = Keyword.get(opts, :version, "pg_restore (PostgreSQL) 17.12 (Homebrew)")

    script!(base, "pg_restore", """
    case "$1" in
      --version) echo '#{version}' ;;
      --list) cat '#{base}/list'; exit #{Keyword.get(opts, :list_status, 0)} ;;
      *) cat '#{base}/copy'; exit #{Keyword.get(opts, :copy_status, 0)} ;;
    esac
    """)
  end
end
