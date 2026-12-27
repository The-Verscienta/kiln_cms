defmodule KilnCMS.Security.Validations.FinalVersion do
  @moduledoc """
  The attribute named by `attribute:` is a final release version, `X.Y.Z` and
  nothing more, or nil (ADR 0121).

  Checked twice on purpose: the text is digits and two dots from its first
  character to its last (no pre-release, no build metadata, no `v`, no line
  break), and `Version.parse/1` accepts it (no leading zero). The updater
  puts a requested version in an image reference, so nothing else may pass.
  """
  use Ash.Resource.Validation

  @shape ~r/\A\d+\.\d+\.\d+\z/
  @max_length 32

  @impl true
  def init(opts) do
    case Keyword.fetch(opts, :attribute) do
      {:ok, attribute} when is_atom(attribute) -> {:ok, opts}
      _missing -> {:error, "attribute: is required"}
    end
  end

  @impl true
  def validate(changeset, opts, _context) do
    attribute = Keyword.fetch!(opts, :attribute)

    case Ash.Changeset.get_attribute(changeset, attribute) do
      nil ->
        :ok

      value ->
        if final?(value),
          do: :ok,
          else:
            {:error,
             field: attribute, message: "must be a final version, like 1.18.2", value: value}
    end
  end

  @doc "Whether `value` is a final release version."
  @spec final?(term()) :: boolean()
  def final?(value) when is_binary(value) do
    byte_size(value) <= @max_length and Regex.match?(@shape, value) and
      match?({:ok, _version}, Version.parse(value))
  end

  def final?(_value), do: false
end
