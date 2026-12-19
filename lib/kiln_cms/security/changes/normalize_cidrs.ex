defmodule KilnCMS.Security.Changes.NormalizeCidrs do
  @moduledoc """
  One stored spelling per entry of a list of networks, for the admin
  allowlist (#2248, `KilnCMS.CMS.Changes.NormalizeAdminAllowlist`) and an API
  key's own networks (#2494, `KilnCMS.Accounts.ApiKey`'s `allowed_cidrs`):
  each entry through `KilnCMS.Security.Cidr.allowable/1` (masked, compressed,
  mapped IPv4 folded, no loopback, nothing wider than `/8` or `/16`), blanks
  dropped, duplicates dropped in order, at most `:max` of them.

  Options: `:attribute` (the list attribute) and `:max` (the cap, counted after
  de-duplication). Runs only when the attribute is being changed.

  An entry that is not allowed is an error on the attribute naming the text it
  was given, never anything else's. The messages are fixed English templates
  (`%{entry} is not an IP address or range`, `%{entry} is too broad`,
  `%{entry} includes loopback`, `at most %{max} entries`), which the console
  pages match to translated sentences.
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.Cidr

  @impl true
  def init(opts) do
    cond do
      not is_atom(opts[:attribute]) or is_nil(opts[:attribute]) ->
        {:error, "attribute must be an atom"}

      not (is_integer(opts[:max]) and opts[:max] > 0) ->
        {:error, "max must be a positive integer"}

      true ->
        {:ok, opts}
    end
  end

  @impl true
  def change(changeset, opts, _context) do
    attribute = opts[:attribute]

    if Ash.Changeset.changing_attribute?(changeset, attribute) do
      normalise(
        changeset,
        attribute,
        opts[:max],
        Ash.Changeset.get_attribute(changeset, attribute) || []
      )
    else
      changeset
    end
  end

  defp normalise(changeset, attribute, max, entries) do
    {normalised, errors} =
      entries
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.reduce({[], []}, fn entry, {ok, errors} ->
        case Cidr.allowable(entry) do
          {:ok, cidr} -> {[cidr | ok], errors}
          {:error, reason} -> {ok, [{entry, reason} | errors]}
        end
      end)

    normalised = normalised |> Enum.reverse() |> Enum.uniq()

    cond do
      errors != [] ->
        errors
        |> Enum.reverse()
        |> Enum.reduce(changeset, fn {entry, reason}, changeset ->
          Ash.Changeset.add_error(
            changeset,
            invalid(attribute, message: message(reason), vars: [entry: entry])
          )
        end)

      length(normalised) > max ->
        Ash.Changeset.add_error(
          changeset,
          invalid(attribute, message: "at most %{max} entries", vars: [max: max])
        )

      true ->
        Ash.Changeset.force_change_attribute(changeset, attribute, normalised)
    end
  end

  # Built as the struct: `add_error/2` given a keyword list files its `vars:`
  # one level down, under `vars`.
  defp invalid(attribute, opts),
    do: Ash.Error.Changes.InvalidAttribute.exception([field: attribute] ++ opts)

  defp message(:invalid), do: "%{entry} is not an IP address or range"
  defp message(:too_broad), do: "%{entry} is too broad"
  defp message(:loopback), do: "%{entry} includes loopback"
end
