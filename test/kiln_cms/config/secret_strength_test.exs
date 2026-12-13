defmodule KilnCMS.Config.SecretStrengthTest do
  @moduledoc """
  `KilnCMS.Config.SecretStrength` (#3827): what common generators produce
  passes, every time; a public, short, low-entropy or patterned value is
  named; and the boot warning only speaks on :prod and never carries the
  secret.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Config.SecretStrength

  # The generators the docs and deploy templates tell operators to use. Each
  # runs many times: the thresholds have to hold for every draw, not a
  # typical one.
  @generators [
    {"mix phx.gen.secret", &__MODULE__.phx_gen_secret/0},
    {"openssl rand -base64 48", &__MODULE__.b64_48/0},
    {"openssl rand -base64 64 | tr -d '\\n'", &__MODULE__.b64_64/0},
    {"openssl rand -hex 32", &__MODULE__.hex_32/0},
    {"openssl rand -hex 48", &__MODULE__.hex_48/0}
  ]

  def phx_gen_secret,
    do: :crypto.strong_rand_bytes(64) |> Base.encode64(padding: false) |> binary_part(0, 64)

  def b64_48, do: :crypto.strong_rand_bytes(48) |> Base.encode64()
  def b64_64, do: :crypto.strong_rand_bytes(64) |> Base.encode64()
  def hex_32, do: :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
  def hex_48, do: :crypto.strong_rand_bytes(48) |> Base.encode16()

  test "values from the usual generators always pass" do
    for {name, generate} <- @generators, _ <- 1..2_000 do
      secret = generate.()
      assert SecretStrength.assess(secret) == :ok, "#{name} produced a value judged weak"
    end
  end

  test "the values committed in config/dev.exs and config/test.exs are public" do
    for file <- ["config/dev.exs", "config/test.exs"] do
      [_, value] = Regex.run(~r/secret_key_base: "([^"]+)"/, File.read!(file))
      assert value in SecretStrength.public_values(), "#{file}'s value is not listed"
      assert SecretStrength.assess(value) == {:weak, :public}
    end
  end

  test "a value under 64 bytes is too short, even when random" do
    # What Render generates: 256 random bits, base64, 44 characters.
    assert SecretStrength.assess(b64_48() |> binary_part(0, 44)) == {:weak, :too_short}
    assert SecretStrength.assess("") == {:weak, :too_short}
  end

  test "a long value from a small alphabet has too little entropy" do
    digits = for _ <- 1..64, into: "", do: <<Enum.random(?0..?9)>>
    assert SecretStrength.estimated_bits(digits) < 256
    assert SecretStrength.assess(digits) == {:weak, :low_entropy}
  end

  test "a repeated unit or a handful of characters is patterned" do
    for secret <- [
          String.duplicate("a", 64),
          String.duplicate("abcd", 16),
          String.duplicate("Kiln1234", 8),
          String.duplicate("0123456789abcdef", 4),
          String.duplicate("correct-horse-battery-staple ", 3)
        ] do
      assert SecretStrength.assess(secret) == {:weak, :patterned}, inspect(secret)
    end
  end

  test "estimated_bits/1 counts hex as 4 bits a character and classes otherwise" do
    assert SecretStrength.estimated_bits(String.duplicate("0f", 32)) == 256.0
    assert SecretStrength.estimated_bits(String.duplicate("0F", 32)) == 256.0

    assert_in_delta SecretStrength.estimated_bits(String.duplicate("aZ9", 22)),
                    66 * :math.log2(62),
                    0.001

    assert_in_delta SecretStrength.estimated_bits(String.duplicate("a/", 32)),
                    64 * :math.log2(59),
                    0.001
  end

  describe "boot_warning/2" do
    test "is silent off :prod, on a strong value, and on no value" do
      weak = String.duplicate("a", 64)

      assert SecretStrength.boot_warning(:dev, weak) == nil
      assert SecretStrength.boot_warning(:test, weak) == nil
      assert SecretStrength.boot_warning(:prod, phx_gen_secret()) == nil
      assert SecretStrength.boot_warning(:prod, nil) == nil
    end

    test "names the problem and the fix on :prod, and never includes the secret" do
      [public | _] = SecretStrength.public_values()

      for {secret, word} <- [
            {public, "published"},
            {"short-but-random-ish", "64 bytes"},
            {String.duplicate("z", 64), "repeats itself"},
            {for(_ <- 1..64, into: "", do: <<Enum.random(?0..?9)>>), "bits of entropy"}
          ] do
        message = SecretStrength.boot_warning(:prod, secret)
        assert message =~ "SECRET_KEY_BASE"
        assert message =~ word
        assert message =~ "mix phx.gen.secret"
        assert message =~ "secrets-rotation.md"
        refute message =~ secret
      end
    end
  end
end
