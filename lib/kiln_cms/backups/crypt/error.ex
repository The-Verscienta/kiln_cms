defmodule KilnCMS.Backups.Crypt.Error do
  @moduledoc """
  Why an age file could not be encrypted or decrypted (#2224). `reason` is
  one of:

    * `:header`: the header is malformed;
    * `:no_match`: no stanza in it is for this key (the wrong key, or a file
      encrypted to someone else);
    * `:hmac`: the header was changed after it was written;
    * `:payload`: the content is truncated, changed or has data after its end;
    * `:invalid_recipient`: the recipient can't be encrypted to (its X25519
      part is a low-order point);
    * `:unavailable`: this node's `:crypto` has no ML-KEM-768, so it can
      neither encrypt to nor decrypt with a post-quantum key.

  The message never carries key material.
  """

  defexception [:reason]

  @type reason :: :header | :no_match | :hmac | :payload | :invalid_recipient | :unavailable
  @type t :: %__MODULE__{reason: reason()}

  @impl true
  def message(%__MODULE__{reason: reason}), do: describe(reason)

  @doc "A sentence for `reason`, for logs and operators."
  @spec describe(reason()) :: String.t()
  def describe(:header), do: "the encrypted file's header is malformed"
  def describe(:no_match), do: "the encrypted file is not for this key"
  def describe(:hmac), do: "the encrypted file's header was changed"
  def describe(:payload), do: "the encrypted file is truncated or was changed"

  def describe(:invalid_recipient), do: "the recipient's public key can't be encrypted to"

  def describe(:unavailable),
    do: "this node's crypto library has no ML-KEM-768, so it cannot use a post-quantum key"
end
