defmodule KilnCMS.StorableText do
  @moduledoc """
  Whether a string can be written to Postgres as it is.

  Postgres can't store U+0000 in `text` or `jsonb`, and refuses a string that
  isn't valid UTF-8, whether it arrives as a column value or a query
  parameter. Either one fails the statement: in `jsonb` as an unknown error,
  in `text` as an error that names no field. Everything else, including other
  control characters such as tab, CR and LF, is storable.

    * `storable?/1` is for input someone should hear about: refuse the value
      with the usual validation error.
    * `strip/1` is for values not worth refusing (a request's user agent, a
      newsletter subscriber's display name): store a cleaned copy instead.
  """

  @doc """
  True when `value` is valid UTF-8 without U+0000. An `Ash.CiString` is
  checked as its string. Lists and maps are storable when every element, key
  and value is. Other terms are storable.

      iex> KilnCMS.StorableText.storable?("one\\n\\ttwo")
      true
      iex> KilnCMS.StorableText.storable?("a\\u0000b")
      false
      iex> KilnCMS.StorableText.storable?(<<0xFF>>)
      false
      iex> KilnCMS.StorableText.storable?(%{"k" => ["ok", "no\\u0000"]})
      false
  """
  @spec storable?(term()) :: boolean()
  def storable?(value) when is_binary(value),
    do: String.valid?(value) and not String.contains?(value, <<0>>)

  def storable?(%Ash.CiString{} = value), do: value |> to_string() |> storable?()

  def storable?(value) when is_list(value), do: Enum.all?(value, &storable?/1)

  def storable?(value) when is_map(value) and not is_struct(value),
    do: Enum.all?(value, fn {key, val} -> storable?(key) and storable?(val) end)

  def storable?(_value), do: true

  @doc """
  `value` with U+0000 dropped and any invalid UTF-8 replaced with U+FFFD.

      iex> KilnCMS.StorableText.strip("a\\u0000b")
      "ab"
      iex> KilnCMS.StorableText.strip(<<"a", 0xFF, "b">>)
      "a�b"
  """
  @spec strip(String.t()) :: String.t()
  def strip(value) when is_binary(value) do
    value
    |> String.replace_invalid()
    |> String.replace(<<0>>, "")
  end
end
