defmodule KilnCMS.Backups.VerifyTest do
  @moduledoc """
  `KilnCMS.Backups.Verify` (#2234): `bin/backup verify` re-checks a recorded
  backup's files on this host and records nothing.

  Media sets need no `pg_restore`; a dump is listed by a stub `pg_restore`
  script passed through the `:pg_restore` seam.

  `async: false`: it changes the VM-wide `KilnCMS.Backups` env (`:dir`).
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Checksum, DirId, Verify}

  @stamp "20261118-031700"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_verify_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "db"))
    File.mkdir_p!(Path.join(dir, "media"))

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    Application.put_env(:kiln_cms, KilnCMS.Backups, Keyword.put(original, :dir, dir))

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(dir)
    end)

    %{dir: dir}
  end

  defp write_file!(dir, sub, name, data) do
    path = Path.join([dir, sub, name])
    File.write!(path, data)
    {name, sha(data), byte_size(data)}
  end

  defp sha(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  # A media set of `n` parts on disk, its sidecar, and its row.
  defp media_set!(dir, n, opts \\ []) do
    stamp = Keyword.get(opts, :stamp, @stamp)
    datas = for i <- 1..n, do: :crypto.strong_rand_bytes(200 + i)
    names = Artifact.set_names(stamp, n)

    files =
      for {name, data} <- Enum.zip(names, datas), do: write_file!(dir, "media", name, data)

    :ok =
      Checksum.write_sidecar(
        Path.join([dir, "media", Artifact.sidecar_name(:media, stamp)]),
        Enum.map(files, fn {name, hex, _bytes} -> {name, hex} end)
      )

    artifact =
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

    {import!(stamp, [artifact], opts), files}
  end

  defp import!(stamp, artifacts, opts \\ []) do
    Backups.import_run!(
      %{
        stamp: stamp,
        trigger: "cron",
        status: Keyword.get(opts, :status, :succeeded),
        components: Enum.map(artifacts, & &1.kind) |> Enum.uniq(),
        started_at: ~U[2026-11-18 03:17:00.000000Z],
        finished_at: ~U[2026-11-18 03:20:00.000000Z],
        artifacts: artifacts
      },
      actor: Backups.system()
    )
  end

  defp flip_byte!(path, at) do
    data = File.read!(path)
    <<head::binary-size(^at), byte, tail::binary>> = data
    File.write!(path, <<head::binary, Bitwise.bxor(byte, 0xFF), tail::binary>>)
  end

  defp verify(run, opts \\ []),
    do: Verify.run(run, Keyword.put_new(opts, :held_stamp, fn -> {:ok, nil} end))

  defp failed(report), do: Enum.filter(report.checks, &(&1.result == :failed))

  defp stub_pg_restore!(dir, status) do
    path = Path.join(dir, "pg_restore_stub")
    File.write!(path, "#!/bin/sh\necho 'listing password=hunter2'\nexit #{status}\n")
    File.chmod!(path, 0o755)
    path
  end

  test "a good single-file set verifies", %{dir: dir} do
    {run, _files} = media_set!(dir, 1)

    assert {:ok, %{verified: true, hashed: 1, failed: 0} = report} = verify(run)
    assert Enum.map(report.checks, & &1.check) == [:sha256, :sidecar]
    assert [%{recorded_verified: true, result: :ok}] = report.artifacts
  end

  test "a good three-part set verifies, set digest included", %{dir: dir} do
    {run, _files} = media_set!(dir, 3)

    assert {:ok, %{verified: true, hashed: 3} = report} = verify(run)
    assert [%{result: :ok}] = Enum.filter(report.checks, &(&1.check == :set_sha256))
  end

  test "one changed byte in part 2 fails part 2's sha256 check", %{dir: dir} do
    {run, [_p1, {p2, _, _}, _p3]} = media_set!(dir, 3)
    flip_byte!(Path.join([dir, "media", p2]), 100)

    assert {:ok, %{verified: false} = report} = verify(run)

    assert [%{file: ^p2, check: :sha256, code: :changed}] = failed(report)
    assert [%{result: :failed}] = report.artifacts
  end

  test "a same-sized file with one different byte is caught by the hash", %{dir: dir} do
    {run, [{name, _hex, bytes}]} = media_set!(dir, 1)
    path = Path.join([dir, "media", name])
    flip_byte!(path, 0)
    assert File.stat!(path).size == bytes

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{check: :sha256, code: :changed}] = failed(report)
  end

  test "a missing part is named", %{dir: dir} do
    {run, [_p1, {p2, _, _}, _p3]} = media_set!(dir, 3)
    File.rm!(Path.join([dir, "media", p2]))

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{file: ^p2, check: :present, code: :missing}] = failed(report)
  end

  test "a symlink in place of a file is refused, not followed", %{dir: dir} do
    {run, [{name, _hex, _bytes}]} = media_set!(dir, 1)
    path = Path.join([dir, "media", name])
    real = Path.join(dir, "elsewhere")
    File.rename!(path, real)
    File.ln_s!(real, path)

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{check: :present, code: :not_regular}] = failed(report)
  end

  test "a sidecar changed after the backup fails", %{dir: dir} do
    {run, [{name, _hex, _bytes}]} = media_set!(dir, 1)
    sidecar = Path.join([dir, "media", Artifact.sidecar_name(:media, @stamp)])
    File.write!(sidecar, "#{String.duplicate("0", 64)}  #{name}\n")

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{check: :sidecar, code: :sidecar_changed}] = failed(report)
  end

  test "a missing sidecar fails", %{dir: dir} do
    {run, _files} = media_set!(dir, 1)
    File.rm!(Path.join([dir, "media", Artifact.sidecar_name(:media, @stamp)]))

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{check: :sidecar, code: :sidecar_missing}] = failed(report)
  end

  test "a row with no digest is checked against the sidecar", %{dir: dir} do
    {name, hex, bytes} = write_file!(dir, "media", "kiln-media-#{@stamp}.tar.gz", "abc")

    :ok =
      Checksum.write_sidecar(Path.join([dir, "media", Artifact.sidecar_name(:media, @stamp)]), [
        {name, hex}
      ])

    run = import!(@stamp, [%{kind: :media, name: name, bytes: bytes}])

    assert {:ok, %{verified: true} = report} = verify(run)
    assert [%{check: :sha256, detail: "matches the sidecar" <> _}] = report.checks
  end

  test "no digest anywhere fails as no_digest", %{dir: dir} do
    {name, _hex, bytes} = write_file!(dir, "media", "kiln-media-#{@stamp}.tar.gz", "abc")
    run = import!(@stamp, [%{kind: :media, name: name, bytes: bytes}])

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{check: :sha256, code: :no_digest}] = failed(report)
  end

  describe "a dump" do
    setup %{dir: dir} do
      {name, hex, bytes} = write_file!(dir, "db", "kiln-db-#{@stamp}.dump", "PGDMP fake")

      :ok =
        Checksum.write_sidecar(Path.join([dir, "db", Artifact.sidecar_name(:db, @stamp)]), [
          {name, hex}
        ])

      run = import!(@stamp, [%{kind: :db, name: name, bytes: bytes, sha256: hex}])
      %{run: run}
    end

    test "is listed with pg_restore --list", %{dir: dir, run: run} do
      assert {:ok, %{verified: true} = report} = verify(run, pg_restore: stub_pg_restore!(dir, 0))
      assert [:sha256, :sidecar, :pg_restore] = Enum.map(report.checks, & &1.check)
    end

    test "fails when pg_restore is missing, even with a matching digest", %{run: run} do
      assert {:ok, %{verified: false} = report} =
               verify(run, pg_restore: "definitely-not-installed-pg_restore")

      assert [%{check: :pg_restore, code: :pg_restore_missing}] = failed(report)
      assert [%{check: :sha256, result: :ok} | _] = report.checks
    end

    test "fails when pg_restore can't list it, with its output redacted", %{dir: dir, run: run} do
      assert {:ok, %{verified: false} = report} =
               verify(run, pg_restore: stub_pg_restore!(dir, 1))

      assert [%{check: :pg_restore, code: :pg_restore_list, detail: detail}] = failed(report)
      refute detail =~ "hunter2"
    end

    test "is listed with no time limit of its own by default", %{run: run} do
      test = self()

      command = fn exe, args, env, opts ->
        send(test, {:listed, exe, args, env, opts})
        :ok
      end

      assert {:ok, %{verified: true}} = verify(run, command: command)
      assert_received {:listed, "pg_restore", ["--list", _path], [], [timeout: :infinity]}

      assert {:ok, %{verified: true}} = verify(run, command: command, pg_restore_timeout: 50)
      assert_received {:listed, _exe, _args, [], [timeout: 50]}
    end

    test "a listing stopped at its time limit has its own code", %{dir: dir, run: run} do
      path = Path.join(dir, "pg_restore_slow")
      File.write!(path, "#!/bin/sh\nsleep 30\n")
      File.chmod!(path, 0o755)

      assert {:ok, %{verified: false} = report} =
               verify(run, pg_restore: path, pg_restore_timeout: 200)

      assert [%{check: :pg_restore, code: :pg_restore_stopped}] = failed(report)
    end
  end

  describe "an encrypted dump (#3824)" do
    setup %{dir: dir} do
      name = "kiln-db-#{@stamp}.dump.age"
      {^name, hex, bytes} = write_file!(dir, "db", name, "age-encryption.org/v1 fake")

      :ok =
        Checksum.write_sidecar(Path.join([dir, "db", Artifact.sidecar_name(:db, @stamp)]), [
          {name, hex}
        ])

      %{name: name, hex: hex, bytes: bytes}
    end

    # Any listing is a failure of this test: pg_restore never sees ciphertext.
    defp no_listing do
      test = self()

      fn exe, args, _env, _opts ->
        send(test, {:listed, exe, args})
        :ok
      end
    end

    test "its digest and sidecar are checked, and it is not listed", ctx do
      run = import!(@stamp, [%{kind: :db, name: ctx.name, bytes: ctx.bytes, sha256: ctx.hex}])

      assert {:ok, %{verified: true, hashed: 1, failed: 0} = report} =
               verify(run, command: no_listing())

      refute_received {:listed, _exe, _args}
      assert [:sha256, :sidecar, :pg_restore] = Enum.map(report.checks, & &1.check)

      assert %{
               result: :skipped,
               code: :encrypted,
               detail: "encrypted: listing needs the key" <> _
             } =
               List.last(report.checks)
    end

    test "the row's flag alone is enough to skip the listing", %{dir: dir} do
      {name, hex, bytes} = write_file!(dir, "db", "kiln-db-#{@stamp}.dump", "not plaintext")

      :ok =
        Checksum.write_sidecar(Path.join([dir, "db", Artifact.sidecar_name(:db, @stamp)]), [
          {name, hex}
        ])

      run =
        import!(@stamp, [
          %{kind: :db, name: name, bytes: bytes, sha256: hex, encrypted?: true}
        ])

      assert {:ok, %{verified: true} = report} = verify(run, command: no_listing())
      refute_received {:listed, _exe, _args}
      assert %{check: :pg_restore, result: :skipped, code: :encrypted} = List.last(report.checks)
    end

    test "a changed ciphertext still fails its digest, and isn't listed", ctx do
      run = import!(@stamp, [%{kind: :db, name: ctx.name, bytes: ctx.bytes, sha256: ctx.hex}])
      flip_byte!(Path.join([ctx.dir, "db", ctx.name]), 3)

      assert {:ok, %{verified: false} = report} = verify(run, command: no_listing())
      refute_received {:listed, _exe, _args}
      assert [%{check: :sha256, code: :changed}] = failed(report)
      refute Enum.any?(report.checks, &(&1.check == :pg_restore))
    end
  end

  describe "an encrypted backup with a key (#3824)" do
    alias KilnCMS.Backups.Crypt
    alias KilnCMS.Backups.Crypt.Bech32
    alias KilnCMS.Test.FakeAge

    @without_ml_kem if(Crypt.available?(),
                      do: false,
                      else: "needs ML-KEM-768 in :crypto (OTP built against OpenSSL 3.5 or later)"
                    )

    setup %{dir: dir} do
      {:ok, identity} =
        "age-secret-key-pq-"
        |> Bech32.encode(:crypto.strong_rand_bytes(32))
        |> Crypt.parse_identity()

      # Three chunks and a bit, so a listing that stops early leaves most
      # of it unread.
      plaintext = "PGDMP" <> :crypto.strong_rand_bytes(200_000)
      expected = Path.join(dir, "expected-plaintext")
      File.write!(expected, plaintext)

      # A pg_restore that lists only from standard input, and only the
      # plaintext. It can't write anywhere: its file size limit is 0.
      pg_restore = Path.join(dir, "pg_restore_stdin")

      File.write!(pg_restore, """
      #!/bin/sh
      [ "$#" = 1 ] && [ "$1" = --list ] || exit 9
      cmp -s - '#{expected}' || exit 8
      echo 'listing ROWMARKER'
      """)

      File.chmod!(pg_restore, 0o755)
      %{identity: identity, plaintext: plaintext, pg_restore: pg_restore}
    end

    defp encrypted_dump!(dir, data, key_ids \\ [], stamp \\ @stamp) do
      name = "kiln-db-#{stamp}.dump.age"
      {^name, hex, bytes} = write_file!(dir, "db", name, data)

      :ok =
        Checksum.write_sidecar(Path.join([dir, "db", Artifact.sidecar_name(:db, stamp)]), [
          {name, hex}
        ])

      import!(stamp, [
        %{kind: :db, name: name, bytes: bytes, sha256: hex, encrypted?: true, key_ids: key_ids}
      ])
    end

    defp with_key(ctx, opts \\ []) do
      Keyword.merge(
        [identity: ctx.identity, decryptor: FakeAge.decryptor(), pg_restore: ctx.pg_restore],
        opts
      )
    end

    defp check(report, name), do: Enum.find(report.checks, &(&1.check == name))

    test "decrypts in full, then lists the plaintext from standard input", ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))

      assert {:ok, %{verified: true, failed: 0} = report} = verify(run, with_key(ctx))
      assert Enum.map(report.checks, & &1.check) == [:sha256, :sidecar, :decrypt, :pg_restore]
      assert %{result: :ok, detail: "decrypts with the key" <> _} = check(report, :decrypt)

      assert %{result: :ok, detail: "pg_restore --list reads the decrypted dump"} =
               check(report, :pg_restore)

      refute inspect(report) =~ "ROWMARKER"
    end

    test "the full pass comes first: a damaged end fails before anything is listed", ctx do
      file = FakeAge.encrypt(ctx.plaintext, ctx.identity)
      run = encrypted_dump!(ctx.dir, binary_part(file, 0, byte_size(file) - 1) <> <<0>>)
      test = self()

      list_stdin = fn _exe, _args, _input, _opts ->
        send(test, :listed)
        :ok
      end

      assert {:ok, %{verified: false} = report} =
               verify(run, with_key(ctx, list_stdin: list_stdin))

      refute_received :listed
      assert [%{check: :decrypt, code: :damaged, detail: detail}] = failed(report)
      assert detail =~ "damaged or truncated"
      refute check(report, :pg_restore)
    end

    test "a listing that stops after the start of the dump is a pass", ctx do
      pg_restore = Path.join(ctx.dir, "pg_restore_toc")
      File.write!(pg_restore, "#!/bin/sh\nhead -c 100 >/dev/null\necho toc\n")
      File.chmod!(pg_restore, 0o755)
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))

      assert {:ok, %{verified: true}} = verify(run, with_key(ctx, pg_restore: pg_restore))
    end

    test "a listing that fails keeps none of pg_restore's output", ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))
      pg_restore = stub_pg_restore!(ctx.dir, 1)

      assert {:ok, %{verified: false} = report} =
               verify(run, with_key(ctx, pg_restore: pg_restore))

      assert [%{check: :pg_restore, code: :pg_restore_list, detail: detail}] = failed(report)
      refute detail =~ "hunter2"

      missing = with_key(ctx, pg_restore: Path.join(ctx.dir, "no_pg_restore"))
      assert {:ok, report} = verify(run, missing)
      assert [%{check: :pg_restore, code: :pg_restore_missing}] = failed(report)
    end

    test "a dump that changes after the full pass fails the listing", ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))
      calls = :counters.new(1, [])

      # Authentic the first time, damaged the second: as if the file changed.
      decryptor = fn ciphertext, identity ->
        :counters.add(calls, 1, 1)
        stream = FakeAge.decryptor().(ciphertext, identity)

        if :counters.get(calls, 1) == 1,
          do: stream,
          else: Stream.map(stream, fn _ -> raise Crypt.Error, reason: :payload end)
      end

      assert {:ok, report} = verify(run, with_key(ctx, decryptor: decryptor))
      assert %{result: :ok} = check(report, :decrypt)
      assert [%{check: :pg_restore, code: :decrypt_changed}] = failed(report)
    end

    test "the wrong key names the keys it needs", ctx do
      needed = "sha256:" <> String.duplicate("ab", 32)
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, needed), [needed])

      assert {:ok, %{verified: false} = report} = verify(run, with_key(ctx))

      assert [%{check: :decrypt, code: :wrong_key, key_ids: [^needed], detail: detail}] =
               failed(report)

      assert detail =~ Crypt.short_key_id(needed)
      assert detail =~ ctx.identity |> Crypt.key_id() |> Crypt.short_key_id()
    end

    test "no match with this key recorded is a damaged header; with none, either", ctx do
      ours = Crypt.key_id(ctx.identity)
      elsewhere = "sha256:" <> String.duplicate("cd", 32)

      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, elsewhere), [ours])
      assert {:ok, report} = verify(run, with_key(ctx))
      assert [%{check: :decrypt, code: :header_damaged}] = failed(report)

      file = FakeAge.encrypt(ctx.plaintext, elsewhere)
      run = encrypted_dump!(ctx.dir, file, [], "20261119-031700")
      assert {:ok, report} = verify(run, with_key(ctx))
      assert [%{check: :decrypt, code: :wrong_key_or_damaged, key_ids: []}] = failed(report)
    end

    test "a node without ML-KEM-768 fails, saying why: a key was asked for; nothing is listed",
         ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))

      assert {:ok, %{verified: false, failed: 1} = report} =
               verify(run, with_key(ctx, decryptor: FakeAge.decryptor(unavailable: true)))

      assert %{result: :failed, code: :no_ml_kem, detail: detail} = check(report, :decrypt)
      assert detail =~ "ML-KEM-768"
      refute check(report, :pg_restore)
    end

    test "a configured key that can't be read fails each file: nothing is verified", ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))

      assert {:ok, %{verified: false} = report} =
               verify(run, with_key(ctx, identity: {:error, :key_unreadable}))

      assert %{result: :failed, code: :key_unreadable, detail: detail} = check(report, :decrypt)
      assert detail =~ "--identity-file"
      refute check(report, :pg_restore)
    end

    test "without a key nothing changes, and the hint names --identity-file", ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))

      assert {:ok, %{verified: true} = report} =
               verify(run, decryptor: fn _, _ -> flunk("decrypted without a key") end)

      assert Enum.map(report.checks, & &1.check) == [:sha256, :sidecar, :pg_restore]
      assert %{result: :skipped, code: :encrypted, detail: detail} = check(report, :pg_restore)
      assert detail =~ "--identity-file"
    end

    test "a changed ciphertext fails its digest and is never decrypted", ctx do
      run = encrypted_dump!(ctx.dir, FakeAge.encrypt(ctx.plaintext, ctx.identity))
      flip_byte!(Path.join([ctx.dir, "db", "kiln-db-#{@stamp}.dump.age"]), 300)

      decryptor = fn _, _ -> flunk("decrypted a file whose digest failed") end
      assert {:ok, report} = verify(run, with_key(ctx, decryptor: decryptor))
      assert [%{check: :sha256, code: :changed}] = failed(report)
    end

    defp encrypted_media!(dir, stamp, datas) do
      names = Artifact.set_names(stamp, length(datas), true)
      files = for {n, d} <- Enum.zip(names, datas), do: write_file!(dir, "media", n, d)

      :ok =
        Checksum.write_sidecar(
          Path.join([dir, "media", Artifact.sidecar_name(:media, stamp)]),
          Enum.map(files, fn {n, hex, _} -> {n, hex} end)
        )

      run =
        import!(stamp, [
          %{
            kind: :media,
            name: "kiln-media-#{stamp}",
            bytes: files |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
            sha256: sha(Enum.join(datas)),
            encrypted?: true,
            parts: for({n, hex, b} <- files, do: %{"name" => n, "sha256" => hex, "bytes" => b})
          }
        ])

      {run, names}
    end

    test "each media part is decrypted in full, and none is listed", ctx do
      datas = [FakeAge.encrypt("one", ctx.identity), FakeAge.encrypt("two", ctx.identity)]
      {run, names} = encrypted_media!(ctx.dir, @stamp, datas)

      assert {:ok, %{verified: true} = report} = verify(run, with_key(ctx))
      decrypts = Enum.filter(report.checks, &(&1.check == :decrypt))
      assert Enum.map(decrypts, &{&1.file, &1.result}) == Enum.map(names, &{&1, :ok})
      refute check(report, :pg_restore)
    end

    test "a media part encrypted to another key fails on its own", ctx do
      other = "sha256:" <> String.duplicate("ef", 32)
      datas = [FakeAge.encrypt("one", ctx.identity), FakeAge.encrypt("two", other)]
      {run, [first, second]} = encrypted_media!(ctx.dir, @stamp, datas)

      assert {:ok, %{verified: false} = report} = verify(run, with_key(ctx))
      assert [%{check: :decrypt, file: ^second, code: :wrong_key_or_damaged}] = failed(report)

      assert %{result: :ok} =
               Enum.find(report.checks, &(&1.file == first and &1.check == :decrypt))
    end

    @tag skip: @without_ml_kem
    test "a real age file round trips into pg_restore's standard input", ctx do
      file = [ctx.plaintext] |> Crypt.encrypt(Crypt.to_recipient(ctx.identity)) |> Enum.join()
      run = encrypted_dump!(ctx.dir, file, [Crypt.key_id(ctx.identity)])

      assert {:ok, %{verified: true, failed: 0} = report} =
               verify(run, identity: ctx.identity, pg_restore: ctx.pg_restore)

      assert Enum.map(report.checks, &{&1.check, &1.result}) == [
               sha256: :ok,
               sidecar: :ok,
               decrypt: :ok,
               pg_restore: :ok
             ]

      # The plaintext is nowhere on disk but the test's own copy.
      for path <- Path.wildcard(Path.join(ctx.dir, "**/*"), match_dot: true),
          File.regular?(path),
          path != Path.join(ctx.dir, "expected-plaintext"),
          do: refute(File.read!(path) =~ binary_part(ctx.plaintext, 1000, 64))
    end
  end

  test "an encrypted media set is hashed part by part like any other", %{dir: dir} do
    names = Artifact.set_names(@stamp, 2, true)
    datas = ["one ciphertext", "two ciphertext"]
    files = for {n, d} <- Enum.zip(names, datas), do: write_file!(dir, "media", n, d)

    :ok =
      Checksum.write_sidecar(
        Path.join([dir, "media", Artifact.sidecar_name(:media, @stamp)]),
        Enum.map(files, fn {n, hex, _} -> {n, hex} end)
      )

    run =
      import!(@stamp, [
        %{
          kind: :media,
          name: "kiln-media-#{@stamp}",
          bytes: 28,
          sha256: sha(Enum.join(datas)),
          encrypted?: true,
          parts: for({n, hex, b} <- files, do: %{"name" => n, "sha256" => hex, "bytes" => b})
        }
      ])

    assert {:ok, %{verified: true, hashed: 2, failed: 0}} = verify(run)
  end

  test "a name that leaves the directory is refused before any file is opened", %{dir: dir} do
    outside = Path.join(Path.dirname(dir), "kiln-db-#{@stamp}.dump")

    run =
      import!(@stamp, [
        %{kind: :db, name: "../kiln-db-#{@stamp}.dump", bytes: 1, sha256: sha("x")}
      ])

    assert {:ok, %{verified: false} = report} = verify(run)
    assert [%{check: :name, code: :unsafe_name}] = report.checks
    refute File.exists?(outside)
  end

  test "a part named for another stamp, or out of order, is refused", %{dir: dir} do
    {run, _files} = media_set!(dir, 2)
    [one, two] = hd(run.artifacts).parts
    swapped = %{hd(run.artifacts) | parts: [two, one]}

    assert {:ok, %{verified: false} = report} = verify(%{run | artifacts: [swapped]})
    assert [%{code: :unsafe_name}] = report.checks

    other = %{
      hd(run.artifacts)
      | parts: [%{one | "name" => "kiln-media-20200101-000000.part01.tar.gz"}, two]
    }

    assert {:ok, %{checks: [%{code: :unsafe_name}]}} = verify(%{run | artifacts: [other]})
  end

  test "a running backup is refused", %{dir: dir} do
    {run, _files} = media_set!(dir, 1, status: :running)
    assert {:error, :in_progress} = verify(run)
  end

  test "a backup whose stamp the lock holds is refused", %{dir: dir} do
    {run, _files} = media_set!(dir, 1)
    assert {:error, :in_progress} = Verify.run(run, held_stamp: fn -> {:ok, @stamp} end)
  end

  # `Backups.in_flight/0` answers nil on a failed lock read; that must not
  # read as "nothing running".
  test "a lock that can't be read refuses, rather than hashing a backup in flight", %{dir: dir} do
    {run, _files} = media_set!(dir, 1)

    assert {:error, {:lock_unreadable, :boom}} =
             Verify.run(run, held_stamp: fn -> {:error, :boom} end)
  end

  test "the real lock: free, so the run verifies", %{dir: dir} do
    {run, _files} = media_set!(dir, 1)
    assert {:ok, %{verified: true}} = Verify.run(run)
  end

  test "a pruned part is skipped, not missing; the rest are checked", %{dir: dir} do
    {run, [{p1, _, _}, _p2]} = media_set!(dir, 2)
    File.rm!(Path.join([dir, "media", p1]))
    [one, two] = hd(run.artifacts).parts
    pruned = Map.put(one, "destinations", %{"local" => %{"status" => "pruned"}})
    run = %{run | artifacts: [%{hd(run.artifacts) | parts: [pruned, two]}]}

    assert {:ok, %{verified: true, hashed: 1} = report} = verify(run)

    assert [%{file: ^p1, result: :skipped, code: :pruned}] =
             Enum.filter(report.checks, &(&1.check == :present))

    # The set digest can't be checked with a part gone.
    refute Enum.any?(report.checks, &(&1.check == :set_sha256))
  end

  test "a set the cron prune removed is skipped, as History judges it", %{dir: dir} do
    # An imported run years old, with a newer complete unit beside it and a
    # cron manifest's window: History calls it expired.
    {old, files} = media_set!(dir, 1, stamp: "20200101-000000")
    for {name, _, _} <- files, do: File.rm!(Path.join([dir, "media", name]))
    {_newer, _} = media_set!(dir, 1)

    File.write!(
      Path.join(dir, "manifest.json"),
      Jason.encode!(%{
        "status" => "ok",
        "source" => "cron",
        "started_at" => "2026-11-18T03:17:00Z",
        "finished_at" => "2026-11-18T03:20:00Z",
        "keep_days" => 14,
        "artifacts" => []
      })
    )

    old = %{
      old
      | started_at: ~U[2020-01-01 00:00:00.000000Z],
        finished_at: ~U[2020-01-01 00:01:00.000000Z]
    }

    assert {:ok, %{verified: false, hashed: 0, failed: 0} = report} = verify(old)
    assert [%{result: :skipped, code: code}] = report.checks
    assert code in [:expired, :probably_expired]
  end

  test "every artifact pruned: nothing hashed, not verified", %{dir: dir} do
    {run, files} = media_set!(dir, 1)
    for {name, _, _} <- files, do: File.rm!(Path.join([dir, "media", name]))
    artifact = %{hd(run.artifacts) | destinations: %{"local" => %{"status" => "pruned"}}}

    assert {:ok, %{verified: false, hashed: 0, failed: 0}} =
             verify(%{run | artifacts: [artifact]})
  end

  test "an off-site-only file is skipped, never fetched", %{dir: dir} do
    {run, files} = media_set!(dir, 1)
    for {name, _, _} <- files, do: File.rm!(Path.join([dir, "media", name]))

    artifact = %{
      hd(run.artifacts)
      | destinations: %{"local" => %{"status" => "ok"}, "rclone:offsite" => %{"status" => "ok"}}
    }

    assert {:ok, %{verified: false, checks: [%{result: :skipped, code: :off_site_only}]}} =
             verify(%{run | artifacts: [artifact]})
  end

  test "a missing file of a run recorded on another node says so", %{dir: dir} do
    {run, files} = media_set!(dir, 1)
    for {name, _, _} <- files, do: File.rm!(Path.join([dir, "media", name]))
    {:ok, _here} = DirId.ensure_existing(dir)
    other = Ecto.UUID.generate()

    assert {:ok, %{dir_id_mismatch: true} = report} = verify(%{run | dir_id: other})
    assert [%{code: :missing, detail: detail}] = failed(report)
    assert detail =~ "another node's backup directory (#{other})"
  end

  test "an unreadable directory id is its own case, not another node's", %{dir: dir} do
    {run, files} = media_set!(dir, 1)
    for {name, _, _} <- files, do: File.rm!(Path.join([dir, "media", name]))
    File.write!(DirId.path(dir), "not an id\n")

    assert {:ok, %{dir_id_mismatch: false, dir_id_error: error} = report} =
             verify(%{run | dir_id: Ecto.UUID.generate()})

    assert error =~ "couldn't be read"
    assert [%{code: :missing, detail: detail}] = failed(report)
    assert detail =~ "can't be told"
    refute detail =~ "another node's backup directory ("
  end

  test "the same directory id is no mismatch", %{dir: dir} do
    {run, _files} = media_set!(dir, 1)
    {:ok, here} = DirId.ensure_existing(dir)

    assert {:ok, %{dir_id_mismatch: false, dir_id_error: nil, verified: true}} =
             verify(%{run | dir_id: here})
  end

  test "verifying changes nothing on the row", %{dir: dir} do
    {run, _files} = media_set!(dir, 3)
    flip_byte!(Path.join([dir, "media", hd(Artifact.files(hd(run.artifacts)))]), 5)
    before = Backups.get_run!(run.id, actor: Backups.system())

    assert {:ok, %{verified: false}} = verify(run)
    assert Backups.get_run!(run.id, actor: Backups.system()) == before
  end
end
