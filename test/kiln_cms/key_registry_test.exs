defmodule KilnCMS.Provenance.KeyRegistryTest do
  @moduledoc """
  Scope-lifetime caching of key resolution (#643): `with_cache/1` collapses the
  repeated file reads / PEM parses (and the repeated unreadable-entry warnings)
  a batch of verifications would otherwise do, without a standing cache that
  could keep trusting rotated-out key material.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Provenance.KeyRegistry

  # With its env var unset, the signing key falls back to the key `/setup`
  # stored (`KilnCMS.Provenance.stored_key/0`): a VM-wide cached PEM, else a
  # database read. This module checks out no connection, so that read must find
  # nothing. The previous sync module's `DataCase` leaves the sandbox in
  # `{:shared, owner}` mode and stops that owner from an `on_exit`; until the
  # ownership manager sees it go, a read here is handed the owner's connection,
  # and either sees whatever that sandbox holds or exits with `owner #PID<…>
  # exited` (#2504, CI on #2520). `:manual` mode refuses a process with no
  # checkout outright, whatever the module before left behind.
  setup_all do
    Ecto.Adapters.SQL.Sandbox.mode(KilnCMS.Repo, :manual)
    :ok
  end

  setup do
    prev = Application.get_env(:kiln_cms, KilnCMS.Provenance)
    # The cached stored key outlives any sandbox: forget one another module left.
    KilnCMS.Provenance.forget_stored_key()

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Provenance, prev || [])
      KilnCMS.Provenance.forget_stored_key()
    end)

    :ok
  end

  # A retired-key file whose contents we control, so a rotation-in-place can be
  # simulated by rewriting it. Returns the path.
  defp retired_key_file! do
    path =
      Path.join(
        System.tmp_dir!(),
        "kiln-keyreg-#{System.pid()}-#{System.unique_integer([:positive])}.pub.pem"
      )

    private = KilnCMS.Keys.generate_rsa_pem() |> KilnCMS.Keys.rsa_private_key() |> elem(1)
    File.write!(path, KilnCMS.Keys.rsa_public_key_pem(private))
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp configure(retired_keys) do
    active = KilnCMS.Keys.generate_rsa_pem()
    var = "KILN_TEST_KEYREG_#{System.unique_integer([:positive])}"
    System.put_env(var, active)
    on_exit(fn -> System.delete_env(var) end)

    Application.put_env(:kiln_cms, KilnCMS.Provenance,
      signing_key: {:env, %{"var" => var}},
      retired_keys: retired_keys,
      retired_key_files: []
    )
  end

  describe "with_cache/1" do
    test "resolves retired/0 once inside the scope regardless of call count" do
      path = retired_key_file!()
      configure([{:file, %{"path" => path}}])

      # The key_id is a fingerprint over the file's contents. If resolution were
      # re-run after the file is rewritten mid-scope, the second read would
      # return a different key_id — the cache means it does not.
      {first, second} =
        KeyRegistry.with_cache(fn ->
          [%{key_id: first}] = KeyRegistry.retired()

          other = KilnCMS.Keys.generate_rsa_pem() |> KilnCMS.Keys.rsa_private_key() |> elem(1)
          File.write!(path, KilnCMS.Keys.rsa_public_key_pem(other))

          [%{key_id: second}] = KeyRegistry.retired()
          {first, second}
        end)

      assert first == second
    end

    test "a stale retired path warns once for the whole scope, not once per call" do
      configure([{:file, %{"path" => "/nonexistent/kiln-keyreg-stale.pem"}}])

      log =
        capture_log(fn ->
          KeyRegistry.with_cache(fn ->
            for _ <- 1..25, do: KeyRegistry.retired()
          end)
        end)

      occurrences =
        log
        |> String.split("Skipping unreadable")
        |> length()
        |> Kernel.-(1)

      assert occurrences == 1
    end

    test "an unreadable inline entry is named by its shape, not printed" do
      configure([
        "-----BEGIN RSA PRIVATE KEY-----\nnot-really-a-key\n-----END RSA PRIVATE KEY-----\n"
      ])

      log = capture_log(fn -> KeyRegistry.retired() end)

      assert log =~ "Skipping unreadable :retired_keys entry (an inline PEM)"
      refute log =~ "BEGIN"
      refute log =~ "not-really-a-key"
    end

    test "without a scope, every call re-resolves (a running server stays fresh)" do
      configure([{:file, %{"path" => "/nonexistent/kiln-keyreg-stale.pem"}}])

      log =
        capture_log(fn ->
          for _ <- 1..3, do: KeyRegistry.retired()
        end)

      occurrences =
        log
        |> String.split("Skipping unreadable")
        |> length()
        |> Kernel.-(1)

      assert occurrences == 3
    end

    test "a separate scope re-reads, so content rotated in place is picked up without a restart" do
      path = retired_key_file!()
      configure([{:file, %{"path" => path}}])

      [%{key_id: before}] = KeyRegistry.with_cache(fn -> KeyRegistry.retired() end)

      # Operator rotates the key's contents at the same configured path.
      rotated = KilnCMS.Keys.generate_rsa_pem() |> KilnCMS.Keys.rsa_private_key() |> elem(1)
      File.write!(path, KilnCMS.Keys.rsa_public_key_pem(rotated))

      [%{key_id: after_rotation}] = KeyRegistry.with_cache(fn -> KeyRegistry.retired() end)

      refute before == after_rotation
    end

    test "the cache does not outlive the scope" do
      configure([])
      refute Process.get(KilnCMS.Provenance.KeyRegistry.Cache)
      KeyRegistry.with_cache(fn -> KeyRegistry.retired() end)
      refute Process.get(KilnCMS.Provenance.KeyRegistry.Cache)
    end

    test "the scope is torn down even when the body raises" do
      configure([])

      assert_raise RuntimeError, fn ->
        KeyRegistry.with_cache(fn -> raise "boom" end)
      end

      refute Process.get(KilnCMS.Provenance.KeyRegistry.Cache)
    end

    test "nesting reuses the outer scope rather than tearing it down early" do
      path = retired_key_file!()
      configure([{:file, %{"path" => path}}])

      result =
        KeyRegistry.with_cache(fn ->
          [%{key_id: outer}] = KeyRegistry.retired()

          inner = KeyRegistry.with_cache(fn -> KeyRegistry.retired() end)

          # The inner block's `after` must NOT have deleted the outer cache:
          # a resolution here still succeeds and the outer scope is intact.
          assert Process.get(KilnCMS.Provenance.KeyRegistry.Cache)
          {outer, inner}
        end)

      {outer, [%{key_id: inner}]} = result
      assert outer == inner
      refute Process.get(KilnCMS.Provenance.KeyRegistry.Cache)
    end

    test "current/0 does not cache an error, so a transient read glitch is retried in-scope" do
      # A key source that starts unresolvable (var unset) then becomes readable
      # stands in for a momentary File/env glitch on the first document of a
      # sweep. Caching that error would relabel every current-key signature
      # :unverifiable for the whole run (#643 review, MEDIUM).
      var = "KILN_TEST_KEYREG_TRANSIENT_#{System.unique_integer([:positive])}"
      on_exit(fn -> System.delete_env(var) end)

      Application.put_env(:kiln_cms, KilnCMS.Provenance,
        signing_key: {:env, %{"var" => var}},
        retired_keys: [],
        retired_key_files: []
      )

      result =
        KeyRegistry.with_cache(fn ->
          assert {:error, {:env_var_unset, ^var}} = KeyRegistry.current()
          System.put_env(var, KilnCMS.Keys.generate_rsa_pem())
          KeyRegistry.current()
        end)

      assert {:ok, %{key_id: _}} = result
    end

    test "current/0 DOES cache a success, so a rotation mid-scope is not seen" do
      var = "KILN_TEST_KEYREG_STABLE_#{System.unique_integer([:positive])}"
      System.put_env(var, KilnCMS.Keys.generate_rsa_pem())
      on_exit(fn -> System.delete_env(var) end)

      Application.put_env(:kiln_cms, KilnCMS.Provenance,
        signing_key: {:env, %{"var" => var}},
        retired_keys: [],
        retired_key_files: []
      )

      {first, second} =
        KeyRegistry.with_cache(fn ->
          {:ok, %{key_id: first}} = KeyRegistry.current()
          System.put_env(var, KilnCMS.Keys.generate_rsa_pem())
          {:ok, %{key_id: second}} = KeyRegistry.current()
          {first, second}
        end)

      assert first == second
    end

    test "the value returned is the body's value, uncached path unchanged" do
      configure([])
      assert KeyRegistry.with_cache(fn -> :sentinel end) == :sentinel
      # current/0 resolves the active key the same whether cached or not.
      assert {:ok, %{key_id: cached}} = KeyRegistry.with_cache(fn -> KeyRegistry.current() end)
      assert {:ok, %{key_id: uncached}} = KeyRegistry.current()
      assert cached == uncached
    end
  end

  describe "revoking a key you no longer trust" do
    alias KilnCMS.Keys
    alias KilnCMS.Provenance.Signer

    # An active key mounted through an env var plus one retired key registered
    # by its public half. Returns both key ids and the retired private key.
    defp active_and_retired! do
      active = Keys.generate_rsa_pem()
      var = "KILN_TEST_KEYREG_REV_#{System.unique_integer([:positive])}"
      System.put_env(var, active)
      on_exit(fn -> System.delete_env(var) end)

      {:ok, retired_private} = Keys.rsa_private_key(Keys.generate_rsa_pem())

      Application.put_env(:kiln_cms, KilnCMS.Provenance,
        signing_key: {:env, %{"var" => var}},
        retired_keys: [Keys.rsa_public_key_pem(retired_private)],
        retired_key_files: []
      )

      {:ok, active_private} = Keys.rsa_private_key(active)
      {key_id_of(active_private), key_id_of(retired_private), retired_private}
    end

    defp key_id_of(private_key),
      do:
        private_key
        |> Keys.rsa_public_key()
        |> Keys.rsa_public_key_der_b64()
        |> KeyRegistry.key_id()

    defp revoke!(source_ids, env_ids \\ []) do
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.merge(cfg, revoked_key_ids: source_ids, revoked_key_ids_env: env_ids)
      )
    end

    defp sign_with(private_key, payload),
      do: payload |> :public_key.sign(:sha256, private_key) |> Base.encode64()

    test "a revoked retired key stops verifying, distinctly, and is not published" do
      {_active, retired, retired_private} = active_and_retired!()
      signature = sign_with(retired_private, "payload")
      assert {:ok, true} = Signer.verify("payload", signature, retired)

      revoke!([retired])

      assert {:error, {:revoked_key_id, ^retired}} = KeyRegistry.verifier(retired)
      assert {:error, {:revoked_key_id, ^retired}} = Signer.verify("payload", signature, retired)
      refute Enum.any?(KeyRegistry.retired(), &(&1.key_id == retired))

      {:ok, info} = Signer.public_key_info()
      refute Enum.any?(info["keys"], &(&1["key_id"] == retired))
      assert info["revoked"] == [retired]

      # A key this instance does not hold at all is still the other error.
      missing = "sha256:" <> String.duplicate("b", 64)
      assert {:error, {:unknown_key_id, ^missing}} = KeyRegistry.verifier(missing)
    end

    test "a revoked active key neither signs nor verifies, and is not published" do
      {active, _retired, _} = active_and_retired!()
      {:ok, signature} = Signer.sign("payload")

      revoke!([active])

      # KeyRegistry and Signer add nothing to the log per call; the boot
      # report (`revocation_report/0`) says it, and the callers that sign on a
      # write keep the per-write line they already log for a missing key.
      log =
        capture_log(fn ->
          assert {:error, {:revoked_key_id, ^active}} = KeyRegistry.current()
          assert {:error, {:revoked_key_id, ^active}} = KeyRegistry.verifier(nil)
          assert {:error, {:revoked_key_id, ^active}} = KeyRegistry.verifier(active)
          # `sign/1` reads the key source itself, so it refuses on its own
          # rather than relying on its callers to have asked `current/0` first.
          assert {:error, {:revoked_key_id, ^active}} = Signer.sign("payload")
          assert {:error, {:revoked_key_id, ^active}} = Signer.key_id()
          assert {:error, {:revoked_key_id, ^active}} = Signer.public_key_info()

          assert {:error, {:revoked_key_id, ^active}} =
                   Signer.verify("payload", signature, active)
        end)

      refute log =~ "revoked"
      refute KilnCMS.Provenance.key_available?()
      assert KilnCMS.Provenance.key_status() == {:revoked, active}
    end

    test "source config and the env var are a union, and both are honored" do
      {active, retired, _} = active_and_retired!()
      revoke!([retired], [active])

      assert KeyRegistry.revoked() == MapSet.new([active, retired])
      assert {:error, {:revoked_key_id, ^retired}} = KeyRegistry.verifier(retired)
      assert {:error, {:revoked_key_id, ^active}} = KeyRegistry.current()
    end

    test "ids are normalized: case, surrounding space and the prefix are optional" do
      {_active, "sha256:" <> hex = retired, _} = active_and_retired!()

      for spelling <- ["  " <> String.upcase(retired) <> " ", hex, String.upcase(hex)] do
        revoke!([spelling])

        assert {:error, {:revoked_key_id, ^retired}} = KeyRegistry.verifier(retired),
               "#{inspect(spelling)} should revoke #{retired}"
      end

      # And a manifest naming the key in another case is refused all the same.
      assert {:error, {:revoked_key_id, ^retired}} =
               KeyRegistry.verifier("SHA256:" <> String.upcase(hex))
    end

    test "a malformed id revokes nothing at runtime and refuses to boot" do
      {_active, retired, _} = active_and_retired!()
      revoke!(["sha256:not-a-key", "pasted-by-mistake", 42])

      assert {:ok, _} = KeyRegistry.verifier(retired)

      error = assert_raise ArgumentError, fn -> KeyRegistry.validate_revoked!() end
      assert error.message =~ "3 entries that are not key ids"
      refute error.message =~ "pasted-by-mistake"

      revoke!(["pasted-by-mistake"])
      error = assert_raise ArgumentError, fn -> KeyRegistry.validate_revoked!() end
      assert error.message =~ "has 1 entry that is not a key id."
    end

    test "well-formed ids pass the boot check" do
      {_active, retired, _} = active_and_retired!()
      revoke!([retired], [String.duplicate("c", 64)])
      assert KeyRegistry.validate_revoked!() == :ok
    end

    test "revocation holds inside a with_cache/1 scope that resolved the keys first" do
      {active, retired, _} = active_and_retired!()

      KeyRegistry.with_cache(fn ->
        assert {:ok, _} = KeyRegistry.current()
        assert Enum.any?(KeyRegistry.retired(), &(&1.key_id == retired))

        revoke!([active, retired])

        assert {:error, {:revoked_key_id, ^active}} = KeyRegistry.current()
        refute Enum.any?(KeyRegistry.retired(), &(&1.key_id == retired))
      end)
    end

    test "the boot report names a revoked active key and an id matching no key" do
      {active, retired, _} = active_and_retired!()
      stray = "sha256:" <> String.duplicate("d", 64)
      revoke!([active, retired, stray])

      report = KeyRegistry.revocation_report()

      assert [active_message] = for({"provenance_active_key_revoked", m} <- report, do: m)
      assert active_message =~ active
      assert active_message =~ "KILN_PROVENANCE_KEY_FILE"

      # The retired key is one of ours, so only the stray id is unmatched.
      assert [stray_message] = for({"provenance_revoked_key_unmatched", m} <- report, do: m)
      assert stray_message =~ stray
    end

    test "the boot report is empty when nothing is revoked" do
      active_and_retired!()
      assert KeyRegistry.revocation_report() == []
    end
  end
end
