defmodule KilnCMS.Security.FieldGrantChange do
  @moduledoc """
  What a change of per-field grants amounts to, for the security log: how many
  entries and content types it touched, and whether it allows more than before.
  Counts only, never a field or type name.

  Shared by `KilnCMS.Security.Changes.RecordRoleFieldGrants` (a custom role's
  grants, #3800) and `KilnCMS.Security.Changes.RecordMemberFieldGrants` (a
  membership's or an account's own, #4031).
  """

  @attributes [:field_grants, :field_read_grants]

  @typedoc "A normalised grant map: content type name to its sorted, unique entries."
  @type grants :: %{optional(String.t()) => [String.t()]}

  @typedoc "`{before, now}` of `field_grants`, then of `field_read_grants`."
  @type pairs :: [{grants(), grants()}]

  @doc "The grant attributes, write then read: the order of `t:pairs/0`."
  @spec attributes() :: [:field_grants | :field_read_grants]
  def attributes, do: @attributes

  @doc """
  `record`'s `attribute` grants, normalised so that two maps are equal exactly
  when they grant the same: lists as sets, as their order grants nothing.

  A stored value the shape validation would refuse today (a non-list, a
  non-string entry) is read as `KilnCMS.Accounts.Scoping` reads it, as no
  grant, so an old row can still be written. `nil` for a record has none.
  """
  @spec grants(map() | nil, atom()) :: grants()
  def grants(nil, _attribute), do: %{}

  def grants(record, attribute) do
    case Map.get(record, attribute) do
      %{} = grants when not is_struct(grants) ->
        for {type, entries} when is_list(entries) <- grants, into: %{} do
          {type, entries |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort()}
        end

      _none ->
        %{}
    end
  end

  @doc "Whether either map changed."
  @spec changed?(pairs()) :: boolean()
  def changed?(pairs), do: Enum.any?(pairs, fn {old, new} -> old != new end)

  @doc """
  The event metadata the change is counted in: `added` / `removed` (grant
  entries put in and taken out, over both maps) and `write_types` /
  `read_types` (content types whose write or read grant changed).
  """
  @spec counts(pairs()) :: %{String.t() => non_neg_integer()}
  def counts([{write_before, write_now}, {read_before, read_now}] = pairs) do
    %{
      "added" => Enum.sum_by(pairs, fn {old, new} -> count_new(old, new) end),
      "removed" => Enum.sum_by(pairs, fn {old, new} -> count_new(new, old) end),
      "write_types" => changed_types(write_before, write_now),
      "read_types" => changed_types(read_before, read_now)
    }
  end

  @doc """
  Whether going from the grant map `old` to `new` allows something `old` did
  not, on the terms of whatever holds the map.

  A type with no entry is unrestricted, so losing its entry widens, and gaining
  one never does. Between two lists, an entry the old list did not cover
  widens: `custom_fields` covers every `custom_fields.<name>`, and
  `custom_fields.<group>` its `custom_fields.<group>.<sub>`
  (`KilnCMS.CMS.FieldAccess`).

  Each map is judged by itself. A write grant also lets its holder read the
  field, so a read entry the write grant already implied counts as widening.
  """
  @spec widened?(map(), map()) :: boolean()
  def widened?(old, new) do
    Enum.any?(old, fn {type, held} ->
      case new do
        %{^type => entries} -> Enum.any?(entries, &(not covered?(&1, held)))
        _unrestricted -> true
      end
    end)
  end

  defp covered?(entry, held) do
    Enum.any?(held, fn grant ->
      entry == grant or String.starts_with?(entry, grant <> ".")
    end)
  end

  defp count_new(old, new) do
    Enum.sum_by(new, fn {type, entries} ->
      length(entries -- Map.get(old, type, []))
    end)
  end

  defp changed_types(old, new) do
    (Map.keys(old) ++ Map.keys(new))
    |> Enum.uniq()
    |> Enum.count(&(Map.fetch(old, &1) != Map.fetch(new, &1)))
  end
end
