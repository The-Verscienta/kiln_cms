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
       (`SyncFieldValues.writers_key/2`) for each introduced field, sorted by
       key. Saves never wait for each other; only a sync of one of those fields
       makes them wait, or waits for them. One statement takes every lock that
       is free, and stops at the first that is not: only then does the save ask
       for the rest in a statement that waits, under a `statement_timeout`. A
       `lock_timeout` would start again at every lock.
    2. In a **later** statement, reads the definitions again by id. It has to
       be a later one: under READ COMMITTED a statement sees what had
       committed when it started, and the lock may have been granted after
       that. A field whose name, type, parent or `multiple` is no longer what
       the write was built from, or which is gone, is a mismatch: the sync has
       converted the other records' values to the new type (#3881). A changed
       label or a new sibling field is not.

  A mismatch refuses the write (`guard/2`): an update as `StaleRecord`, the
  conflict the editor already keeps its text through (over the APIs and MCP, as
  not-found when the caller can no longer read the record), a create with an error on
  `custom_fields` that says to save again. A save that has waited ten seconds
  in all, however many fields it introduces, is refused the same way.

  A publish, an unpublish and an archive have to happen, so they are not
  refused (`settle/1`). The only values they introduce are computed ones and
  defaults. One whose field is being changed is left out, or kept as the row
  holds it, and the next save fills it in.

  ## The lock order

  One order, so that no two writers wait for each other in a ring:

    1. the field definition's own row, several by id;
    2. the advisory lock of the field the values live under (shared for a
       content write, exclusive for a sync), several sorted by key;
    3. the advisory locks of the unique values a write stores
       (`KilnCMS.CMS.UniqueValues`), sorted by key;
    4. the content rows, by id;
    5. their edges.

  A content write that already holds a row lock, or runs inside a transaction
  that may (a release, a bulk write), must not wait at step 2. It only **tries**
  the lock, and a sync in progress counts as a mismatch at once. A bulk write
  of one record, which is what an API update is, takes step 3 before its
  record's own hooks run, so it takes step 2 just ahead of that (`ahead/1`). A
  definition write that changes several fields in one transaction (a
  `FieldSync` import, `JoinGraduation.retire/2`) takes steps 1 and 2 for all of
  them before it rewrites any row (`lock_fields/2`).

  ### The exceptions

  An unpublish or an archive that folds a draft in takes step 3 with its
  record's row already held. A save of the same unique value to the same record
  can then wait for it in a ring, which Postgres ends by aborting one of them.

  `JoinGraduation.retire/2` locks the whole `content_links` table after step 2,
  before the rows, so that no edge is written between its check and its
  deletes. A save that changes the references a record already holds locks the
  record's row first and writes its edges after, so the two can wait for each
  other. Postgres finds that within its `deadlock_timeout` and aborts one of
  them: the retire reports an error with nothing deleted, or the save fails
  with nothing stored, and either can be run again.

  Locking the rows before the table would only move the ring. A release writes
  the edges of its first record and then the row of its second, which the
  retire would hold while it waits for the table. Retiring a field is a single
  step an operator takes once.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS.Changes.ApplyCustomFields
  alias KilnCMS.CMS.Changes.ReportWriteConflict
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FlexiblePath
  alias KilnCMS.Repo

  # Below the repository's own 15 second query timeout, which would drop the
  # connection instead of refusing the save.
  @wait_ms 10_000

  # Takes the keys in the order given up to the first one that is not free, and
  # returns how many. Taking a later one past it would break the lock order.
  @free_sql """
  WITH RECURSIVE taken AS (
    SELECT 1 AS at, pg_try_advisory_xact_lock_shared(hashtextextended(($1::text[])[1], 0)) AS free
    UNION ALL
    SELECT at + 1, pg_try_advisory_xact_lock_shared(hashtextextended(($1::text[])[at + 1], 0))
      FROM taken
     WHERE free AND at < cardinality($1::text[])
  )
  SELECT count(*) FILTER (WHERE free) FROM taken
  """

  @wait_sql """
  SELECT pg_advisory_xact_lock_shared(hashtextextended(key, 0)) FROM unnest($1::text[]) AS key
  """

  # It limits the statements after it, and returns the limit it replaces.
  @limit_sql """
  WITH previous AS MATERIALIZED (SELECT current_setting('statement_timeout') AS value)
  SELECT value, set_config('statement_timeout', $1, true) FROM previous
  """

  # The definitions given, and everything under them: a delete cascades there.
  @rows_sql """
  WITH RECURSIVE written AS (
    SELECT id FROM field_definitions WHERE id = ANY($1::uuid[])
    UNION
    SELECT child.id
      FROM field_definitions AS child
      JOIN written ON written.id IN (child.link_of_id, child.group_of_id, child.flex_of_id)
  )
  SELECT 1 FROM field_definitions WHERE id IN (SELECT id FROM written) ORDER BY id FOR UPDATE
  """

  @try_sql """
  SELECT key, pg_try_advisory_xact_lock_shared(hashtextextended(key, 0))
    FROM unnest($1::text[]) AS key
  """

  # Puts the timeout back (`$2`, or the one in force) on the way.
  @recheck_sql """
  SELECT set_config(
           'statement_timeout', coalesce($2::text, current_setting('statement_timeout')), true),
         (SELECT coalesce(jsonb_object_agg(id, jsonb_build_array(
                   name, field_type, format, multiple, link_of_id, group_of_id, flex_of_id)),
                 '{}'::jsonb)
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
  Marks `changeset` for `ahead/1`: whichever of it and `guard/2` runs first
  does the work, and leaves it marked `:done`.
  """
  @spec mark(Ash.Changeset.t(), :wait | :try | :done) :: Ash.Changeset.t()
  def mark(changeset, mode),
    do: Ash.Changeset.set_context(changeset, %{kiln_field_value_guard: mode})

  @doc """
  `guard/2` for a changeset marked by `mark/2`, once.
  """
  @spec guard_marked(Ash.Changeset.t()) :: Ash.Changeset.t()
  def guard_marked(changeset) do
    case changeset.context[:kiln_field_value_guard] do
      mode when mode in [:wait, :try] -> changeset |> guard(mode) |> mark(:done)
      _done -> changeset
    end
  end

  @doc """
  Runs the guard of a bulk write of one record now, from a `before_batch`, for
  a change that takes locks there (`Changes.ApplyCustomFields`). The records of
  a larger batch only try their locks, which never waits, so theirs stays with
  the record.
  """
  @spec ahead([Ash.Changeset.t()]) :: [Ash.Changeset.t()]
  def ahead([changeset]), do: [guard_marked(changeset)]
  def ahead(changesets), do: changesets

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
  Takes the locks that writing `rewritten` takes, for a transaction that writes
  several fields, before its first write: the rows of those definitions and of
  everything under them, by id, then the exclusive advisory lock of each field
  the values live under, sorted.

  Options:

    * `also:` definitions the transaction writes without rewriting a value (a
      label, a rule). Only their rows are locked.
    * `timeout:` the limit on the whole wait, in milliseconds (ten seconds).

  `{:error, message}` past it, or on any other failure. The transaction is
  aborted then, and the caller has to roll it back.
  """
  @spec lock_fields([FieldDefinition.t()], keyword()) :: :ok | {:error, String.t()}
  def lock_fields(rewritten, opts \\ []) do
    case Enum.uniq_by(rewritten ++ Keyword.get(opts, :also, []), & &1.id) do
      [] -> :ok
      written -> lock_fields(rewritten, written, deadline(opts[:timeout] || @wait_ms))
    end
  end

  defp lock_fields(rewritten, written, deadline) do
    with {:ok, previous} <- limit(deadline),
         {:ok, _rows} <- Repo.query(@rows_sql, [Enum.map(written, &Ecto.UUID.dump!(&1.id))]),
         governing = governing(rewritten),
         {:ok, _previous} <- limit(deadline),
         :ok <- SyncFieldValues.lock_all(governing),
         {:ok, _limit} <- Repo.query(@limit_sql, [previous]) do
      :ok
    else
      {:error, error} -> {:error, lock_message(error)}
    end
  end

  defp lock_message(error) do
    if gave_up?(error),
      do:
        "content that uses these fields is being saved, or another field change is running. " <>
          "Nothing was changed; try again in a moment",
      else: "could not lock the fields: " <> Exception.message(error)
  end

  # The fields the values of `definitions` live under, in the lock order.
  defp governing(definitions) do
    definitions
    |> Enum.map(&FlexiblePath.owner(&1, &1.org_id))
    |> Enum.flat_map(&governed/1)
    |> Enum.uniq_by(fn {table, owner} -> {table, owner.id} end)
    |> Enum.sort_by(fn {table, owner} -> SyncFieldValues.writers_key(table, owner) end)
  end

  # An orphaned field, or one whose owner is gone, syncs no table.
  defp governed(nil), do: []

  defp governed(owner) do
    with false <- FieldDefinition.orphaned?(owner),
         {:ok, table, _filter, _params} <- SyncFieldValues.target(owner) do
      [{table, owner}]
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
    case Repo.query(@free_sql, [keys]) do
      {:ok, %{rows: [[free]]}} when free == length(keys) -> {:ok, MapSet.new(keys), nil}
      {:ok, %{rows: [[free]]}} -> wait(keys, free, timeout)
      {:error, error} -> {:error, error}
    end
  end

  defp lock(:try, keys, _timeout) do
    with {:ok, %{rows: rows}} <- Repo.query(@try_sql, [keys]),
         do: {:ok, for([key, true] <- rows, into: MapSet.new(), do: key), nil}
  end

  defp wait(keys, free, timeout) do
    with {:ok, previous} <- limit(deadline(timeout)) do
      # Under a savepoint: a wait given up would abort the transaction, and
      # `refuse/1` has still to read whether the record is there for the caller.
      case Repo.query(@wait_sql, [Enum.drop(keys, free)], mode: :savepoint) do
        {:ok, _locked} ->
          {:ok, MapSet.new(keys), previous}

        {:error, error} ->
          {:error, waited_in_vain(error, previous)}
      end
    end
  end

  # Puts the limit back for the statements that follow.
  defp waited_in_vain(error, previous) do
    if gave_up?(error) do
      Repo.query(@limit_sql, [previous])
      :timeout
    else
      error
    end
  end

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  # What is left until `deadline`, as the limit on each statement from here on.
  # Never zero, which would lift it.
  defp limit(deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 1)

    with {:ok, %{rows: [[previous, _limit]]}} <- Repo.query(@limit_sql, ["#{left}ms"]),
         do: {:ok, previous}
  end

  # The limit above, or a `lock_timeout` the database sets on its own.
  defp gave_up?(%Postgrex.Error{postgres: %{code: code}}),
    do: code in [:query_canceled, :lock_not_available]

  defp gave_up?(_error), do: false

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
      # The column's text on both sides: a type is an atom here, or a
      # `KilnCMS.Types.UnknownAtom`.
      to_string(definition.field_type),
      # A value stored as plain text is not one a formatted field may hold.
      to_string(definition.format),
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

  # The wait may have outlived the record, or the caller's view of it: over the
  # APIs and MCP that is a not-found, as for any lost race (#4070).
  defp refuse(changeset) do
    ReportWriteConflict.refuse_unless_gone(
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
