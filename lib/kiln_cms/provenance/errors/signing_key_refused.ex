defmodule KilnCMS.Provenance.Errors.SigningKeyRefused do
  @moduledoc """
  Rotating or forgetting a `KilnCMS.Provenance.SigningKey` refused by the state
  things are in, not by a policy (#3829). Its own type, so a caller can tell the
  cases apart without reading a message.

  Rotating:

    * `:disabled`: provenance is off;
    * `:mounted`: an ML-DSA-65 key is mounted, whatever state it is in. A new
      stored one would not sign;
    * `:unsupported`: this runtime has no ML-DSA-65;
    * `:missing`: there is no active stored key, so there is one to generate and
      none to replace;
    * `:not_active`: the key named is not the active one, or is no longer.

  Forgetting:

    * `:active`: the key is the active one;
    * `:opens`: its public half passes its check, so it is needed to verify what
      it signed;
    * `:mismatch`: its public half opens and is not the row's. The row was
      changed outside Kiln, and is left for someone to look at.

  Both: `:unavailable`, when the database could not be asked, or failed part way.
  """
  use Splode.Error, fields: [:reason], class: :invalid

  @type reason ::
          :disabled
          | :mounted
          | :unsupported
          | :missing
          | :not_active
          | :active
          | :opens
          | :mismatch
          | :unavailable

  @type t :: Exception.t()

  @impl true
  def message(%{reason: :disabled}), do: "provenance is off, so no signing key is replaced"

  def message(%{reason: :mounted}),
    do:
      "an ML-DSA-65 key is mounted (KILN_PROVENANCE_ML_DSA_KEY_FILE or :ml_dsa_signing_key), " <>
        "so a new stored one would not sign. To replace a mounted key, mount another"

  def message(%{reason: :unsupported}),
    do: "this server can't make one: " <> KilnCMS.Keys.describe_error(:ml_dsa_unavailable)

  def message(%{reason: :missing}),
    do: "there is no active stored ML-DSA-65 provenance signing key to replace"

  def message(%{reason: :not_active}),
    do:
      "the key named is not the active stored ML-DSA-65 provenance signing key. " <>
        "It may have been replaced already"

  def message(%{reason: :active}),
    do: "the key is the active one. Rotate it first, and then forget it"

  def message(%{reason: :opens}),
    do: "the key's public half still opens, and checking what it signed may need it"

  def message(%{reason: :mismatch}),
    do:
      "the key's row was changed outside Kiln: its public half is not the one sealed with it. " <>
        "Find out what changed it"

  def message(%{reason: :unavailable}),
    do: "the database could not be read or written. Check which key is active before trying again"

  def message(_error), do: "the signing key refused the change"

  @doc """
  Why `error` (an Ash error, a class or a list of them) was refused, or nil
  when it holds no `SigningKeyRefused`.
  """
  @spec reason(term()) :: reason() | nil
  def reason(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.find_value(fn
      %__MODULE__{reason: reason} -> reason
      _other -> nil
    end)
  end
end
