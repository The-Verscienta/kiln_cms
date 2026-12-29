defmodule KilnCMS.KeysTest do
  @moduledoc """
  Coverage for the key-provider subsystem: vault encryption at rest, the
  env/file/database providers, and the RSA/PEM helpers behind DKIM key
  management.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Providers
  alias KilnCMS.Keys.Vault

  describe "Vault" do
    test "encrypt/decrypt round-trips and never stores plaintext" do
      secret = "-----BEGIN RSA PRIVATE KEY-----\nsecret material\n"
      encrypted = Vault.encrypt(secret)

      refute encrypted =~ "secret material"
      assert {:ok, ^secret} = Vault.decrypt(encrypted)
    end

    test "tampered or malformed ciphertext fails closed" do
      encrypted = Vault.encrypt("secret")
      <<head::binary-size(30), byte, rest::binary>> = encrypted
      tampered = <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>

      assert {:error, :decrypt_failed} = Vault.decrypt(tampered)
      assert {:error, :decrypt_failed} = Vault.decrypt("too short")
      assert {:error, :decrypt_failed} = Vault.unseal("too short")
    end

    test "a seal and a secret don't open as each other" do
      assert {:ok, "same"} = Vault.unseal(Vault.seal("same"))
      assert {:error, :decrypt_failed} = Vault.unseal(Vault.encrypt("same"))
      assert {:error, :decrypt_failed} = Vault.decrypt(Vault.seal("same"))
    end
  end

  describe "RSA/PEM helpers" do
    test "generated keys are PKCS#1 PEM that validate and yield a public key" do
      pem = Keys.generate_rsa_pem()

      assert pem =~ "BEGIN RSA PRIVATE KEY"
      assert :ok = Keys.validate_private_key_pem(pem)
      assert {:ok, public_b64} = Keys.rsa_public_key_b64(pem)
      # The p= value must be valid base64 DER (SubjectPublicKeyInfo).
      assert {:ok, _der} = Base.decode64(public_b64)
    end

    test "the derived public key is stable per key and distinct across keys" do
      pem = Keys.generate_rsa_pem()

      assert Keys.rsa_public_key_b64(pem) == Keys.rsa_public_key_b64(pem)
      refute Keys.rsa_public_key_b64(pem) == Keys.rsa_public_key_b64(Keys.generate_rsa_pem())
    end

    test "rejects garbage and flags PKCS#8 distinctly" do
      assert {:error, :invalid_pem} = Keys.validate_private_key_pem("not a key")

      pkcs8 =
        "-----BEGIN PRIVATE KEY-----\nMIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQ==\n-----END PRIVATE KEY-----\n"

      assert {:error, :pkcs8_unsupported} = Keys.validate_private_key_pem(pkcs8)
      assert Keys.describe_error(:pkcs8_unsupported) =~ "openssl rsa"
    end

    test "a key source of the wrong shape is described by its shape, never its value" do
      pem = Keys.generate_rsa_pem()

      message = Keys.describe_error({:invalid_key_source, pem})
      assert message =~ "is a string"
      refute message =~ "BEGIN"

      assert Keys.describe_error({:invalid_key_source, {:vault, %{"token" => "s3cr3t"}}}) =~
               "unknown provider :vault"

      refute Keys.describe_error({:invalid_key_source, {:vault, %{"token" => "s3cr3t"}}}) =~
               "s3cr3t"

      # Anything unforeseen: its tag, never its terms.
      message = Keys.describe_error({:something_new, pem, "s3cr3t"})
      assert message =~ ":something_new"
      refute message =~ "BEGIN"
      refute message =~ "s3cr3t"
      refute Keys.describe_error(pem) =~ "BEGIN"
    end

    test "a revoked key is described, not inspected, and points at a new key" do
      message = Keys.describe_error({:revoked_key_id, "sha256:abc"})

      assert message =~ "sha256:abc is revoked"
      assert message =~ "KILN_PROVENANCE_REVOKED_KEY_IDS"
      assert message =~ "KILN_PROVENANCE_KEY_FILE"
      refute message =~ "key source error"
      # Not the retired-key advice: registering a revoked key changes nothing.
      refute message =~ "KILN_PROVENANCE_RETIRED_KEY_FILES"
    end

    test "a manifest that can't be settled is described, with the setting that decides" do
      for reason <- [:signature_required, :signature_not_checked] do
        message = Keys.describe_error(reason)
        assert message =~ "KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES"
        assert message =~ "ML-DSA-65"
      end

      refute Keys.describe_error(:keys_unavailable) =~ "key source error"
    end

    test "rsa_public_key_from_pem accepts either half and agrees on the key" do
      pem = Keys.generate_rsa_pem()
      {:ok, private_key} = Keys.rsa_private_key(pem)
      public_pem = Keys.rsa_public_key_pem(private_key)

      assert public_pem =~ "BEGIN PUBLIC KEY"
      refute public_pem =~ "PRIVATE"

      # A retired key published as its public half alone must resolve to the
      # same key the private half would — that is what makes destroying the
      # rotated-out private key safe (KilnCMS.Provenance.KeyRegistry).
      assert {:ok, from_public} = Keys.rsa_public_key_from_pem(public_pem)
      assert {:ok, from_private} = Keys.rsa_public_key_from_pem(pem)
      assert from_public == from_private
      assert Keys.rsa_public_key_der_b64(from_public) == elem(Keys.rsa_public_key_b64(pem), 1)
    end

    test "rsa_public_key_from_pem rejects garbage" do
      assert {:error, :invalid_pem} = Keys.rsa_public_key_from_pem("not a key at all")
    end

    test "selectors are DNS-label-safe and unique" do
      selectors = for _i <- 1..20, do: Keys.new_selector()

      assert Enum.all?(selectors, &(&1 =~ ~r/^kiln\d{6}[0-9a-f]{8}$/))
      assert selectors == Enum.uniq(selectors)
    end
  end

  describe "providers" do
    test "env provider reads its variable and reports unset ones" do
      var = "KILN_TEST_DKIM_#{System.unique_integer([:positive])}"
      pem = Keys.generate_rsa_pem()

      assert {:error, {:env_var_unset, ^var}} = Providers.Env.fetch(%{"var" => var})

      System.put_env(var, pem)
      on_exit(fn -> System.delete_env(var) end)

      assert {:ok, ^pem} = Providers.Env.fetch(%{"var" => var})
      refute Providers.Env.writable?()
    end

    test "env provider unescapes the literal-\\n form a .env file forces (#609)" do
      var = "KILN_TEST_DKIM_#{System.unique_integer([:positive])}"
      pem = Keys.generate_rsa_pem()
      # The single-line form an operator reaches for when the parser can't carry
      # real newlines — which read verbatim never PEM-decodes and silently
      # disables signing.
      System.put_env(var, String.replace(pem, "\n", "\\n"))
      on_exit(fn -> System.delete_env(var) end)

      assert {:ok, restored} = Providers.Env.fetch(%{"var" => var})
      assert restored == pem
      # And the restored value actually decodes to a usable key.
      assert {:ok, _key} = Keys.rsa_private_key(restored)
    end

    test "env provider unescapes the Windows \\r\\n form too (#609)" do
      var = "KILN_TEST_DKIM_#{System.unique_integer([:positive])}"
      pem = Keys.generate_rsa_pem()
      System.put_env(var, String.replace(pem, "\n", "\\r\\n"))
      on_exit(fn -> System.delete_env(var) end)

      assert {:ok, restored} = Providers.Env.fetch(%{"var" => var})
      # No stray carriage returns left behind — a clean, decodable PEM.
      refute restored =~ "\r"
      assert restored == pem
      assert {:ok, _key} = Keys.rsa_private_key(restored)
    end

    test "env provider strips wrapping double quotes around the escaped PEM (#609)" do
      var = "KILN_TEST_DKIM_#{System.unique_integer([:positive])}"
      pem = Keys.generate_rsa_pem()
      System.put_env(var, ~s(") <> String.replace(pem, "\n", "\\n") <> ~s("))
      on_exit(fn -> System.delete_env(var) end)

      assert {:ok, ^pem} = Providers.Env.fetch(%{"var" => var})
    end

    test "env provider leaves a real multi-line PEM untouched (#609)" do
      var = "KILN_TEST_DKIM_#{System.unique_integer([:positive])}"
      pem = Keys.generate_rsa_pem()
      System.put_env(var, pem)
      on_exit(fn -> System.delete_env(var) end)

      # No literal `\n`, no wrapping quotes → returned byte-for-byte.
      assert {:ok, ^pem} = Providers.Env.fetch(%{"var" => var})
    end

    @tag :tmp_dir
    test "file provider reads its path and reports unreadable ones", %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "dkim.pem")
      pem = Keys.generate_rsa_pem()

      assert {:error, {:unreadable, ^path, :enoent}} = Providers.File.fetch(%{"path" => path})
      assert {:error, :no_path_configured} = Providers.File.fetch(%{})

      File.write!(path, pem)
      assert {:ok, ^pem} = Providers.File.fetch(%{"path" => path})
      refute Providers.File.writable?()
    end

    test "database provider decrypts vault material" do
      pem = Keys.generate_rsa_pem()
      encrypted = Vault.encrypt(pem)

      assert {:ok, ^pem} = Providers.Database.fetch(%{"encrypted" => encrypted})
      assert {:error, :no_key_generated} = Providers.Database.fetch(%{"encrypted" => nil})
      assert Providers.Database.writable?()
    end

    test "an empty source is described as empty, not as a missing key" do
      assert Keys.describe_error(:empty_secret) =~ "is empty"
      refute Keys.describe_error(:empty_secret) == Keys.describe_error(:no_key_generated)
    end

    test "writable?/1 distinguishes generate-here (database) from point-at-source providers" do
      assert Keys.writable?(:database)
      refute Keys.writable?(:env)
      refute Keys.writable?(:file)
    end
  end
end
