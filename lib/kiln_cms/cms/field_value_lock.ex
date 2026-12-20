defmodule KilnCMS.CMS.FieldValueLock do
  @moduledoc """
  Keeps a content write from storing a value under a custom-field key that a
  rename, reshape or delete of that field is retiring at the same moment
  (#3875).

  `Changes.SyncFieldValues` rewrites, in the definition's own transaction, the
  rows that hold the field's key. A row that already holds it is safe on its
  own: the sync locks it and moves its `lock_version`, so a write built from
  the older row is refused as stale. A row that does **not** hold it yet is
  invisible to the sync, and a write that stores the first value there would
  commit a key no definition declares. This module covers that one case.

  ## Which fields a write locks

  Only those whose values the sync would not find on the row
  (`introduced/1`), compared with the live and the held map of
  `changeset.data`:

    * a field with no value (absent, `nil`, `""` or `[]`) in either map;
    * a `:group`, a `:flexible` or a `:reference` with link fields whose value
      differs from both, since a first sub-field value is a new key inside an
      old one.

  Creating a record introduces every field it stores. A title edit, or an edit
  to a value that is already set, introduces nothing and asks the database
  nothing more.

  ## What it does

    1. Takes, **shared**, an advisory lock the sync takes exclusively
       (`SyncFieldValues.writers_key/2`) for each introduced field, in one
       statement, sorted by key. Saves never wait for each other; only a sync
       of one of those fields makes them wait, or waits for them.
    2. In a **second** statement, reads the definitions again by id. It has to
       be a second one: under READ COMMITTED a statement sees what had
       committed when it started, and the lock may have been granted after
       that. A field whose name, parent or `multiple` is no longer what the
       write was built from, or which is gone, is a mismatch. A changed label
       or a new sibling field is not. Nor is a changed type: the sync rewrites
       values on a type change only when `multiple` changes with it.

  A mismatch refuses the write (`guard/2`): an update as `StaleRecord`, the
  conflict the editor already keeps its text through, a create with an error on
  `custom_fields` that says to save again. A wait longer than ten seconds is
  refused the same way; the transaction's own `lock_timeout` is put back
  afterwards.

  A publish, an unpublish and an archive have to happen, so they are not
  refused (`settle/1`). The only values they introduce are computed ones and
  defaults. One whose field is being changed is left out, or kept as the row
  holds it, and the next save fills it in.

  ## The lock order

  One order everywhere, so that no two writers wait for each other in a ring:

    1. the field definition's own row;
    2. the advisory lock of the field the values live under (shared for a
       content write, exclusive for a sync), several sorted by key;
    3. `LOCK TABLE content_links` (`JoinGraduation.retire/2`);
    4. the content rows, by id;
    5. their edges.

  A content write that already holds a row lock, or runs inside a transaction
  that may (a release, a bulk write), must not wait at step 2. It only **tries**
  the lock, and a sync in progress counts as a mismatch at once. A definition
  write that changes several fields in one transaction (a `FieldSync` import,
  `JoinGraduation.retire/2`) takes steps 1 and 2 for all of them before it
  rewrites any row (`lock_fields/1`).
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FlexiblePath
  alias KilnCMS.Repo

  # Below the repository's own 15 second query timeout, which would drop the
  # connection instead of refusing the save.
  @wait_ms 10_000

  # `$2` is the timeout. The CTE makes the setting apply before the first lock
  # is asked for, and hands back the one it replaced.
  @wait_sql """
  WITH previous AS MATERIALIZED (SELECT current_setting('lock_timeout') AS value),
       timeout AS MATERIALIZED (SELECT value, set_config('lock_timeout', $2, true) FROM previous)
  SELECT timeout.value, pg_advisory_xact_lock_shared(hashtextextended(key, 0))
    FROM timeout CROSS JOIN unnest($1::text[]) AS key
  """

  @try_sql """
  SELECT key, pg_try_advisory_xact_lock_shared(hashtextextended(key, 0))
    FROM unnest($1::text[]) AS key
  """

  # Puts the timeout back (`$2`, or the one in force) on the way.
  @recheck_sql """
  SELECT set_config('lock_timeout', coalesce($2::text, current_setting('lock_timeout')), true),
         (SELECT coalesce(jsonb_object_agg(id, jsonb_build_array(
                   name, multiple, link_of_id, group_of_id, flex_of_id)), '{}'::jsonb)
            FROM field_definitions
           WHERE id = ANY($1::uuid[]))
  """

  @doc """
  Refuses `changeset` when a field it introduces a value for is being renamed,
  reshaped or deleted, or has been since the definitions were read. Runs in a
  `before_action`.

  `:wait` waits for a sync in progress, and must run before the write takes any
  row lock; `:try` refuses at once.
  """
  @spec guard(Ash.Changeset.t(), :wait | :try) :: Ash.Changeset.t()
  def guard(%{valid?: false} = changeset, _mode), do: changeset

  def guard(changeset, mode) do
    with [_ | _] = fields <- introduced(changeset),
         {:ok, unsafe} when unsafe != [] <- unsafe(changeset, fields, mode) do
      refuse(changeset)
    else
      {:error, :timeout} -> refuse(changeset)
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
      _nothing_unsafe -> changeset
    end
  end

  @doc """
  For a transition that has to happen and already holds the row: each value it
  introduces for a field that is being changed goes back to what the row holds,
  or is left out when it holds none. Runs in a `before_action`, with
  `changeset.data` as the locked row has it.
  """
  @spec settle(Ash.Changeset.t()) :: Ash.Changeset.t()
  def settle(changeset) do
    with [_ | _] = fields <- introduced(changeset),
         {:ok, unsafe} <- unsafe(changeset, fields, :try) do
      Enum.reduce(unsafe, changeset, &leave_out/2)
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
      [] -> changeset
    end
  end

  @doc """
  The top-level definitions `changeset` stores a value for that the row does
  not already carry: see "Which fields a write locks".
  """
  @spec introduced(Ash.Changeset.t()) :: [FieldDefinition.t()]
  def introduced(changeset) do
    case written(changeset) do
      [] ->
        []

      written ->
        carried = carried(changeset)

        Enum.filter(definitions(changeset), fn definition ->
          Enum.any?(written, &introduced?(definition, &1, carried))
        end)
    end
  end

  @doc """
  Takes, for every definition in `definitions`, the locks its own write will
  take: the definition rows, then the exclusive advisory lock of each field the
  values live under, sorted. For a transaction that writes several fields.
  """
  @spec lock_fields([FieldDefinition.t()]) :: :ok
  def lock_fields([]), do: :ok

  def lock_fields(definitions) do
    ids = definitions |> Enum.map(& &1.id) |> Enum.uniq() |> Enum.map(&Ecto.UUID.dump!/1)

    Repo.query!(
      "SELECT 1 FROM field_definitions WHERE id = ANY($1::uuid[]) ORDER BY id FOR UPDATE",
      [ids]
    )

    definitions
    |> Enum.map(&FlexiblePath.owner(&1, &1.org_id))
    |> Enum.flat_map(&governed/1)
    |> Enum.uniq_by(fn {key, _table, _owner} -> key end)
    |> Enum.sort_by(fn {key, _table, _owner} -> key end)
    |> Enum.each(fn {_key, table, owner} -> :ok = SyncFieldValues.lock(table, owner) end)
  end

  # An orphaned field, or one whose owner is gone, syncs no table.
  defp governed(nil), do: []

  defp governed(owner) do
    with false <- FieldDefinition.orphaned?(owner),
         {:ok, table, _filter, _params} <- SyncFieldValues.target(owner) do
      [{SyncFieldValues.writers_key(table, owner), table, owner}]
    else
      _no_table -> []
    end
  end

  # ── What the write introduces ─────────────────────────────────────────────

  # The maps this write stores: the live one, and the one a working copy holds.
  defp written(changeset) do
    live =
      case Ash.Changeset.fetch_change(changeset, :custom_fields) do
        {:ok, %{} = fields} -> [fields]
        _unchanged -> []
      end

    case Ash.Changeset.fetch_change(changeset, :working_fields) do
      {:ok, %{"custom_fields" => %{} = held}} -> [held | live]
      _unchanged -> live
    end
  end

  defp carried(%{action_type: :create}), do: []

  defp carried(%{data: data}) do
    held =
      case Map.get(data, :working_fields) do
        %{"custom_fields" => %{} = held} -> [held]
        _none -> []
      end

    held ++ List.wrap(data.custom_fields)
  end

  defp introduced?(%{name: name} = definition, written, carried) do
    value = Map.get(written, name)

    cond do
      blank?(value) -> false
      nested?(definition) -> not Enum.any?(carried, &(Map.get(&1, name) == value))
      true -> Enum.all?(carried, &blank?(Map.get(&1, name)))
    end
  end

  defp blank?(value), do: value in [nil, "", []]

  defp nested?(%{field_type: type}) when type in [:group, :flexible], do: true
  defp nested?(definition), do: children(definition) != []

  defp children(definition) do
    Enum.flat_map([:link_fields, :group_fields, :item_types], fn key ->
      case Map.get(definition, key) do
        children when is_list(children) -> children
        _not_loaded -> []
      end
    end)
  end

  defp tree(definition), do: [definition | Enum.flat_map(children(definition), &tree/1)]

  # What the write was checked against. A write that never went through
  # `ApplyCustomFields` reads them now.
  defp definitions(changeset) do
    ApplyCustomFields.written_definitions(changeset) ||
      ApplyCustomFields.definitions(
        changeset.resource,
        Ash.Changeset.get_attribute(changeset, :type_definition_id),
        changeset.to_tenant
      )
  end

  # ── Lock, then check ──────────────────────────────────────────────────────

  # The fields whose lock was not to be had, or whose definition is no longer
  # the one the write was built from.
  defp unsafe(changeset, fields, mode) do
    table = AshPostgres.DataLayer.Info.table(changeset.resource)
    keys = Map.new(fields, &{&1.id, SyncFieldValues.writers_key(table, &1)})
    timeout = changeset.context[:field_value_lock_timeout] || @wait_ms

    with {:ok, locked, previous} <- lock(mode, keys |> Map.values() |> Enum.sort(), timeout),
         {:ok, stored} <- stored(fields, previous) do
      {:ok,
       Enum.reject(fields, fn field ->
         MapSet.member?(locked, keys[field.id]) and
           Enum.all?(tree(field), &(stored[&1.id] == shape(&1)))
       end)}
    end
  end

  defp lock(:wait, keys, timeout) do
    case Repo.query(@wait_sql, [keys, "#{timeout}ms"]) do
      {:ok, %{rows: [[previous, _void] | _]}} -> {:ok, MapSet.new(keys), previous}
      {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> {:error, :timeout}
      {:error, error} -> {:error, error}
    end
  end

  defp lock(:try, keys, _timeout) do
    with {:ok, %{rows: rows}} <- Repo.query(@try_sql, [keys]),
         do: {:ok, for([key, true] <- rows, into: MapSet.new(), do: key), nil}
  end

  # By id, with no org filter of its own: these are the definitions the write
  # has just read, and each lock is keyed on its definition's own org. Nothing
  # read here leaves this module.
  defp stored(fields, previous) do
    ids = for field <- fields, %{id: id} <- tree(field), do: Ecto.UUID.dump!(id)

    with {:ok, %{rows: [[_timeout, stored]]}} <- Repo.query(@recheck_sql, [ids, previous]),
         do: {:ok, stored}
  end

  defp shape(definition) do
    [
      definition.name,
      definition.multiple,
      definition.link_of_id,
      definition.group_of_id,
      definition.flex_of_id
    ]
  end

  # ── Refusing, or leaving out ──────────────────────────────────────────────

  defp refuse(%{action_type: :create} = changeset) do
    Ash.Changeset.add_error(
      changeset,
      InvalidAttribute.exception(
        field: :custom_fields,
        message:
          dgettext(
            "errors",
            "The fields of this content type were changed while you were saving. Save again."
          )
      )
    )
  end

  defp refuse(changeset) do
    Ash.Changeset.add_error(
      changeset,
      StaleRecord.exception(resource: changeset.resource, field: :custom_fields)
    )
  end

  defp leave_out(%{name: name}, changeset) do
    fields = Ash.Changeset.get_attribute(changeset, :custom_fields)

    kept =
      changeset
      |> carried()
      |> Enum.map(&Map.get(&1, name))
      |> Enum.find(&(not blank?(&1)))

    fields = if is_nil(kept), do: Map.delete(fields, name), else: Map.put(fields, name, kept)
    Ash.Changeset.force_change_attribute(changeset, :custom_fields, fields)
  end
end
