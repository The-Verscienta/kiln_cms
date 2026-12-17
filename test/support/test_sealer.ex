defmodule KilnCMS.Test.Sealer do
  @moduledoc """
  The cipher `KilnCMS.Backups.Seal` uses in the test build (#3824), set at
  compile time in `config/test.exs`. By default it is the real one
  (`KilnCMS.Backups.Crypt`); a test switches it with `use/1`, process-wide
  (the backup chain runs its steps in Oban's processes), so only from an
  `async: false` module:

    * `:real`: `KilnCMS.Backups.Crypt`, ML-KEM-768 and all;
    * `:fake`: `KilnCMS.Test.FakeAge`'s reversible layout, to the first
      recipient's key id, on any node (CI has no ML-KEM-768, #3851);
    * `:unavailable`: a node without ML-KEM-768;
    * `:fail`: the cipher raises part way through the stream, after it has
      produced some output;
    * `:truncate`: `:fake`, one byte short, as a stream cut off would be.
  """

  alias KilnCMS.Backups.Crypt
  alias KilnCMS.Backups.Crypt.Error
  alias KilnCMS.Test.FakeAge

  @key __MODULE__

  @doc "Switch the cipher for every process until `on_exit`'s `use(:real)`."
  def use(mode) when mode in [:real, :fake, :unavailable, :fail, :truncate],
    do: Application.put_env(:kiln_cms, @key, mode)

  defp mode, do: Application.get_env(:kiln_cms, @key, :real)

  def available? do
    case mode() do
      :real -> Crypt.available?()
      :unavailable -> false
      _fake_or_fail -> true
    end
  end

  def encrypt(plaintext, recipients) do
    case mode() do
      :real ->
        Crypt.encrypt(plaintext, recipients)

      :unavailable ->
        raise Error, reason: :unavailable

      :fake ->
        [FakeAge.encrypt(Enum.join(plaintext), Enum.map(recipients, &Crypt.key_id/1))]

      :truncate ->
        sealed = FakeAge.encrypt(Enum.join(plaintext), Enum.map(recipients, &Crypt.key_id/1))
        [binary_part(sealed, 0, byte_size(sealed) - 1)]

      :fail ->
        boom = Stream.map([:boom], fn _ -> raise Error, reason: :invalid_recipient end)
        Stream.concat(["age-encryption.org/v1\n"], boom)
    end
  end
end
