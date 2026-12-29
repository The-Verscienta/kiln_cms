defmodule KilnCMS.Keys.Vault.Seal do
  @moduledoc """
  A column holding `KilnCMS.Keys.Vault.seal/1` output: a value that opens only if
  Kiln sealed it. Stored as `:binary`.

  Seals are made with a key of their own, so a seal and a
  `KilnCMS.Keys.Vault.Ciphertext` don't open as each other.
  """
  use Ash.Type.NewType, subtype_of: :binary
end
