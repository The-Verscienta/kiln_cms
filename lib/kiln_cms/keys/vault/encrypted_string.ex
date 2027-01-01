defmodule KilnCMS.Keys.Vault.EncryptedString do
  @moduledoc """
  A string attribute stored as `KilnCMS.Keys.Vault` ciphertext and held as
  plaintext in memory: `KilnCMS.Keys.Vault.EncryptedBinary` for text.

  Input is cast and constrained exactly as Ash's `:string` (trimmed, `""` is
  `nil`, `max_length` and the rest), so an attribute can move from `:string` to
  this type and keep its rules. It exists for the URL of
  `KilnCMS.CMS.WebhookEndpoint`.

  A value that does not decrypt loads as `nil`, with a log line, for the reason
  `KilnCMS.Keys.Vault.EncryptedBinary` gives: one unreadable column must not
  fail every read of its row. Whoever reads the attribute must treat `nil` as
  "unreadable", not as "none".

  The same plaintext encrypts to different bytes each time, so a column of this
  type cannot be filtered or sorted on. Declare such an attribute
  `filterable?: false, sortable?: false`.
  """
  use Ash.Type

  alias KilnCMS.Keys.Vault.EncryptedBinary

  @impl true
  def storage_type(_constraints), do: :binary

  @impl true
  def constraints, do: Ash.Type.String.constraints()

  @impl true
  def matches_type?(value, constraints), do: Ash.Type.String.matches_type?(value, constraints)

  @impl true
  def cast_input(value, constraints), do: Ash.Type.String.cast_input(value, constraints)

  @impl true
  def apply_constraints(value, constraints),
    do: Ash.Type.String.apply_constraints(value, constraints)

  @impl true
  def cast_stored(value, constraints), do: EncryptedBinary.cast_stored(value, constraints)

  @impl true
  def dump_to_native(value, constraints), do: EncryptedBinary.dump_to_native(value, constraints)
end
