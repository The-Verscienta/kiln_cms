defmodule KilnCMS.Test.BackupKeys do
  @moduledoc """
  Backup encryption keys and configuration for tests (#3824). Parsing a key
  needs no ML-KEM-768, so these work on any node; only encrypting with the
  real cipher does (`KilnCMS.Test.Sealer`).

  `configure/1` sets the application environment, VM-wide: only from an
  `async: false` module, with `restore/1` in `on_exit`.
  """

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.Bech32
  alias KilnCMS.Backups.Crypt.Config, as: CryptConfig

  @doc "A fresh `AGE-SECRET-KEY-PQ-1…` identity string."
  def new_key do
    "age-secret-key-pq-" |> Bech32.encode(:crypto.strong_rand_bytes(32)) |> String.upcase()
  end

  @doc "The `age1pq1…` recipient of an identity string."
  def recipient_of(key) do
    {:ok, identity} = Crypt.parse_identity(key)
    identity |> Crypt.to_recipient() |> to_string()
  end

  @doc "The key id of an identity or recipient string."
  def key_id_of("AGE-SECRET-KEY-PQ-1" <> _ = key), do: key |> recipient_of() |> key_id_of()

  def key_id_of(recipient) do
    {:ok, parsed} = Crypt.parse_recipient(recipient)
    Crypt.key_id(parsed)
  end

  @doc """
  Configure backup encryption from `env` (the variables, as
  `KilnCMS.Backups.Crypt.Config.read/2` takes them), on any node; returns
  what was configured before, for `restore/1`.
  """
  def configure(env) do
    caps = %KilnCMS.Crypto.Capabilities{
      openssl: "test",
      kems: [:mlkem768],
      signatures: [],
      tls_groups: [],
      ssh_kex: []
    }

    previous = Application.get_env(:kiln_cms, Crypt)
    {:ok, opts} = CryptConfig.read(&Map.get(env, &1), caps)
    Application.put_env(:kiln_cms, Crypt, opts)
    previous
  end

  @doc "Put back what `configure/1` returned."
  def restore(nil), do: Application.delete_env(:kiln_cms, Crypt)
  def restore(previous), do: Application.put_env(:kiln_cms, Crypt, previous)
end
