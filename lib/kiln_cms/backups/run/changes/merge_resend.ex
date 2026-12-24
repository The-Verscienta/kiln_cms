defmodule KilnCMS.Backups.Run.Changes.MergeResend do
  @moduledoc """
  Merges the `artifacts` a re-send sends into the row's own (the
  `:record_resend` action, #3448).

  A re-send works for as long as its uploads take, with the artifacts it read
  when it started. Retention may delete a file of the same run meanwhile and
  mark it `pruned` (`Changes.MarkFiles`). So the caller's artifacts never
  replace the row's: this runs in a `before_action`, declared after
  `get_and_lock_for_update()`, and computes the new ones from the row **as
  locked**, taking from the caller only what is newer:

    * **per file and destination key, the entry with the newer `at` wins**,
      except that a `pruned` one gives way only to an `ok` one: a copy whose
      upload began after the delete (ADR 0071). A later attempt that failed
      put nothing back. `at` has a precision of one second, so on a tie, or
      when either entry has no `at`, the mark is kept;
    * a key only the row has stays, and so does a file only the row has. A
      re-send adds no files, so a name the row doesn't have is ignored;
    * `verified` only goes from true to false (a file refused before its
      copy);
    * everything else about a file is the row's.

  A media set's parts are merged first. The set's own entry for a key is then
  derived from them: `pruned` once every part is, otherwise what the parts
  that aren't pruned add up to. A key no part changed for keeps the row's.

  A write without `artifacts` leaves them alone.
  """
  use Ash.Resource.Change

  @artifact_fields [
    :kind,
    :name,
    :bytes,
    :sha256,
    :verified,
    :parts,
    :encrypted?,
    :key_ids,
    :destinations
  ]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &merge/1)
  end

  # An `artifacts` equal to those of the struct the caller holds is no change
  # to Ash, and nothing to merge: the row has them, or something newer.
  defp merge(changeset) do
    case Ash.Changeset.fetch_change(changeset, :artifacts) do
      {:ok, [_ | _] = sent} ->
        sent = Map.new(sent, &{&1.name, &1})
        artifacts = Enum.map(changeset.data.artifacts, &merge_artifact(&1, sent[&1.name]))
        Ash.Changeset.force_change_attribute(changeset, :artifacts, artifacts)

      {:ok, _none} ->
        Ash.Changeset.clear_change(changeset, :artifacts)

      :error ->
        changeset
    end
  end

  defp merge_artifact(row, nil), do: Map.take(row, @artifact_fields)

  defp merge_artifact(row, sent) do
    parts = merge_parts(row.parts, sent.parts)
    entries = merge_entries(row.destinations, sent.destinations)

    row
    |> Map.take(@artifact_fields)
    |> Map.merge(%{
      verified: row.verified and sent.verified,
      parts: parts,
      destinations: set_entries(entries, row, parts)
    })
  end

  defp merge_parts(parts, sent) do
    sent = Map.new(sent, &{&1["name"], &1["destinations"]})

    Enum.map(parts, fn part ->
      case merge_entries(part["destinations"], sent[part["name"]]) do
        none when none == %{} -> part
        entries -> Map.put(part, "destinations", entries)
      end
    end)
  end

  defp merge_entries(row, sent),
    do: Map.merge(row || %{}, sent || %{}, fn _key, row, sent -> newer(row, sent) end)

  defp newer(row, sent) do
    case {pruned?(row), pruned?(sent)} do
      {true, false} -> if uploaded_after?(sent, row), do: sent, else: row
      {false, true} -> if uploaded_after?(row, sent), do: row, else: sent
      _same -> if after?(row, sent), do: row, else: sent
    end
  end

  defp uploaded_after?(entry, mark),
    do: entry["status"] == "ok" and at(mark) != nil and after?(entry, mark)

  # An entry with a time is after one with none.
  defp after?(entry, other) do
    case {at(entry), at(other)} do
      {nil, _any} -> false
      {_at, nil} -> true
      {at, other_at} -> DateTime.compare(at, other_at) == :gt
    end
  end

  defp pruned?(entry), do: entry["status"] == "pruned"

  defp at(%{"at" => at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> DateTime.truncate(at, :second)
      _ -> nil
    end
  end

  defp at(_entry), do: nil

  # The set's own entries, for each key a part's entry changed under.
  defp set_entries(entries, _row, []), do: entries

  defp set_entries(entries, row, parts) do
    keys = parts |> Enum.flat_map(&Map.keys(&1["destinations"] || %{})) |> Enum.uniq()

    Enum.reduce(keys, entries, fn key, entries ->
      merged = part_entries(parts, key)

      cond do
        merged != part_entries(row.parts, key) ->
          Map.put(entries, key, set_entry(merged))

        entry = row.destinations[key] ->
          Map.put(entries, key, entry)

        true ->
          entries
      end
    end)
  end

  defp part_entries(parts, key), do: Enum.map(parts, &get_in(&1, ["destinations", key]))

  # As `KilnCMS.Backups.Recorder.put_destination/5` derives it, over the
  # parts that are still there: `MarkFiles` doesn't mark a set some of whose
  # parts are left.
  defp set_entry(entries) do
    case Enum.reject(entries, &(&1 != nil and pruned?(&1))) do
      [] ->
        Enum.max_by(entries, &(&1["at"] || ""))

      left ->
        cond do
          failing = Enum.find(left, &(&1 != nil and &1["status"] != "ok")) -> failing
          Enum.any?(left, &is_nil/1) -> %{"status" => "pending"}
          true -> List.last(left)
        end
    end
  end
end
