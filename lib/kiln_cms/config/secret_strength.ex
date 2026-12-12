defmodule KilnCMS.Config.SecretStrength do
  @moduledoc """
  Whether `SECRET_KEY_BASE` looks strong enough to derive keys from (#3827).

  Everything Kiln protects with symmetric cryptography derives from that one
  secret: the vault's AES-256-GCM key (`KilnCMS.Keys.Vault`), the session
  cookie, every `Phoenix.Token`, keyset cursor signatures, and the HMACs over
  client addresses. AES-256 and HMAC-SHA256 hold up against a quantum
  computer (Grover's algorithm halves their margin to 128 bits), but only if
  the secret has the entropy to fill them. A short, guessable or patterned
  secret undoes all of it, today and later. See ADR 0109.

  `assess/1` is a heuristic, not a measurement. It can't tell a random value
  from a non-random one that merely looks random. It catches the mistakes
  that happen: a value copied from this repository's dev or test config, one
  too short for Phoenix, one drawn from too small an alphabet, and one that
  repeats itself. It errs towards passing: `mix phx.gen.secret`,
  `openssl rand -base64 48` and `openssl rand -hex 32` all pass.

  A production boot that fails it warns (`boot_warning/2`), and never raises:
  refusing to boot would lock an operator out of the rotation that fixes it
  (`docs/secrets-rotation.md`). No message carries the value itself, since
  `KilnCMS.Config.Report` also sends it to Sentry.
  """

  # Values committed to this repository, so public: `config/dev.exs` and
  # `config/test.exs`. A test holds these to the config files.
  @public_values [
    "OluEpbxI8ouMfdhAmfUQ2mt0H/1ewFUIRNXmQeFLrFo8AxZGW+8wXiwDpKfV3mNF",
    "zXEJCKb9XY9OLFWheUXYzIb7uNd/polpymYt9sZ63H8kZSs9i/Bl7UAqiM2uGbHF"
  ]

  # Plug's cookie store raises on a shorter secret at the first request that
  # touches a session (`Plug.Session.COOKIE`).
  @min_bytes 64
  @min_bits 256
  # A random 64-character hex value can lack a few of its 16 digits (13 is
  # the fewest seen in 5,000 draws); a patterned one uses a handful.
  @min_distinct 10

  @type weakness :: :public | :too_short | :low_entropy | :patterned

  @doc "The values this module treats as public. For its test."
  @spec public_values() :: [String.t()]
  def public_values, do: @public_values

  @doc """
  `:ok`, or `{:weak, reason}` naming the first problem found, in the order
  `:public`, `:too_short`, `:low_entropy`, `:patterned`.
  """
  @spec assess(String.t()) :: :ok | {:weak, weakness()}
  def assess(secret) when is_binary(secret) do
    cond do
      secret in @public_values -> {:weak, :public}
      byte_size(secret) < @min_bytes -> {:weak, :too_short}
      estimated_bits(secret) < @min_bits -> {:weak, :low_entropy}
      patterned?(secret) -> {:weak, :patterned}
      true -> :ok
    end
  end

  @doc """
  An upper estimate of `secret`'s entropy in bits: its length times log2 of
  the alphabet it draws from. The alphabet is hexadecimal when every
  character is a digit or a hex letter of one case, with at least one such
  letter; otherwise the sum of the classes
  present (26 lower, 26 upper, 10 digits, 33 other printable ASCII, 128 for
  any byte outside printable ASCII).
  """
  @spec estimated_bits(String.t()) :: float()
  def estimated_bits(secret) when is_binary(secret) do
    byte_size(secret) * :math.log2(max(alphabet_size(secret), 2))
  end

  @doc """
  The warning a `:prod` boot logs for `secret`, or `nil`. Never includes the
  secret.
  """
  @spec boot_warning(atom(), term()) :: String.t() | nil
  def boot_warning(env \\ Application.get_env(:kiln_cms, :compile_env), secret \\ secret())

  def boot_warning(:prod, secret) when is_binary(secret) do
    case assess(secret) do
      :ok -> nil
      {:weak, reason} -> "SECRET_KEY_BASE " <> explain(reason) <> " " <> advice()
    end
  end

  def boot_warning(_env, _secret), do: nil

  defp explain(:public),
    do:
      "is a value published in Kiln's own repository (config/dev.exs or config/test.exs), " <>
        "so anyone can forge session cookies and tokens and open the vault."

  defp explain(:too_short),
    do:
      "is shorter than #{@min_bytes} bytes. Phoenix's cookie store refuses it, so every " <>
        "request that uses a session fails, and the keys derived from it are weak."

  defp explain(:low_entropy),
    do:
      "holds less than about #{@min_bits} bits of entropy for its length and characters, " <>
        "so the vault, cookies and tokens derived from it are weaker than their ciphers."

  defp explain(:patterned),
    do:
      "repeats itself or uses few distinct characters, so it is probably not random, " <>
        "and the vault, cookies and tokens derived from it are only as strong as it is."

  defp advice,
    do:
      "Generate a new one with `mix phx.gen.secret` (or `openssl rand -base64 48`) and " <>
        "rotate to it as docs/secrets-rotation.md#secret_key_base describes."

  defp secret,
    do: Application.get_env(:kiln_cms, KilnCMSWeb.Endpoint, [])[:secret_key_base]

  defp alphabet_size(secret) do
    chars = :binary.bin_to_list(secret)

    # Hex only with a hex letter in it: a string of digits alone draws from 10
    # symbols, not 16.
    cond do
      hex?(chars, ?a..?f) -> 16
      hex?(chars, ?A..?F) -> 16
      true -> chars |> Enum.map(&class/1) |> Enum.uniq() |> Enum.map(&class_size/1) |> Enum.sum()
    end
  end

  defp hex?(chars, letters),
    do: Enum.any?(chars, &(&1 in letters)) and Enum.all?(chars, &(&1 in ?0..?9 or &1 in letters))

  defp class(c) when c in ?a..?z, do: :lower
  defp class(c) when c in ?A..?Z, do: :upper
  defp class(c) when c in ?0..?9, do: :digit
  defp class(c) when c in 0x21..0x7E, do: :other
  defp class(_c), do: :byte

  defp class_size(:lower), do: 26
  defp class_size(:upper), do: 26
  defp class_size(:digit), do: 10
  defp class_size(:other), do: 33
  defp class_size(:byte), do: 128

  # Deflate cannot shrink random input below its entropy, so a random value
  # compresses to at least `estimated_bits/1` worth of bytes (plus a few of
  # overhead). A repeated unit compresses far below it: `"abcd"` sixteen
  # times to 15 bytes against an estimate of 38. The 0.9 margin covers a
  # random value drawn from a smaller alphabet than its classes suggest.
  defp patterned?(secret) do
    distinct = secret |> :binary.bin_to_list() |> Enum.uniq() |> length()
    compressed = secret |> :zlib.compress() |> byte_size()

    distinct < @min_distinct or compressed < 0.9 * estimated_bits(secret) / 8
  end
end
