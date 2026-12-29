defmodule KilnCMS.CMS.FieldRetype.Store do
  @moduledoc """
  Converts the values every record stores under a field whose type changed
  (`KilnCMS.CMS.FieldRetype`, #3881), wherever in the record they are
  (`KilnCMS.CMS.FieldRetype.Place`).

  ## The conversion

  `convert/6` runs in the definition's own transaction. Called by
  `KilnCMS.CMS.Changes.SyncFieldValues` with the advisory locks of the
  top-level field held.

    1. Locks every row that carries a value, in the live map or a working
       copy's, by id.
    2. In **later** statements, reads the values in pages, converts each once
       and writes the page back. Under READ COMMITTED a value read by the
       locking statement itself could be older than the lock.
    3. Adds up what the conversion loses, and compares it with the limits at
       the end. Over a limit, it returns
       `KilnCMS.CMS.Errors.FieldValuesWouldBeLost` with the exact numbers and
       the caller rolls the transaction back.

  The numbers are those of the conversion itself, never of a count made
  before it: a plugin's cast may answer differently the next time it is asked.
  Once a limit is passed, the pages that are left are still converted, for the
  count, but no longer written.

  Every row that carries a value gets a new `lock_version`, also where the
  value stays as it is: a save built under the old type must be refused, not
  store a value of that type after the change.

  A link field's values are on the edges of its reference as well
  (`metadata`). Those follow the value of the record they mirror, and are not
  counted.

  ## The count

  `count/4` reads the same rows without a lock and converts them with the same
  code, but writes nothing: what a change would lose, for a plan of it. Saves
  go on meanwhile, so the number is for showing and for a limit, and the
  conversion counts again.

  ## The repair

  `holding/2`, `unclean/4` and `clean/5` serve
  `KilnCMS.CMS.FormattedValuesRepair`, which changes no definition: the first two
  find the records with a value that a given function changes, without a lock, and
  the third rewrites those and no others. The caller hands them the ids in
  batches.

  ## What counts as one value

  The live map and the working copy of a record usually hold the same values,
  so a value both hold counts once: as often as the copy that holds it more
  often does.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost
  alias KilnCMS.CMS.FieldRetype
  alias KilnCMS.CMS.FieldRetype.Place
  alias KilnCMS.CMS.UniqueValues
  alias KilnCMS.Repo

  @page 1_000

  @held "(working_fields -> 'custom_fields')"

  @typedoc "What a caller agreed to lose: `nil` agrees to nothing."
  @type limits :: %{
          remove_at_most: non_neg_integer() | nil,
          rewrite_at_most: non_neg_integer() | nil
        }

  @typedoc "What a conversion loses, and on how many records (the trash included)."
  @type tally :: %{
          removed: non_neg_integer(),
          rewritten: non_neg_integer(),
          examples: [%{from: String.t(), to: String.t()}],
          documents: non_neg_integer(),
          trashed: non_neg_integer()
        }

  @doc """
  Converts the values at `place` from the definition `from` to `to`, in the
  table, filter and parameters of `SyncFieldValues.target/1`.

  `{:ok, count}` is the number of records rewritten. `{:refused, error}` is an
  answer for the caller as it stands: values would be lost, or unique values
  would repeat. `{:error, reason}` is a failure, as a sentence that holds no
  stored value: a database error or a raise can quote one.

  Must run in a transaction, which has to be rolled back on either of the last
  two.
  """
  @spec convert(struct(), struct(), Place.t(), tuple(), module(), limits()) ::
          {:ok, non_neg_integer()} | {:refused, Exception.t()} | {:error, String.t()}
  def convert(from, to, place, {table, filter, params} = target, resource, limits) do
    state = %{
      from: from,
      to: to,
      place: place,
      table: table,
      resource: resource,
      limits: limits,
      cast: &FieldRetype.convert(&1, from, to)
    }

    guarded(fn ->
      repeated = repeated(from, state)

      with {:ok, ids} <- carrying(place, target, "FOR UPDATE"),
           {:ok, tally} <- pages(ids, state, &store/3),
           :ok <- within(tally, state),
           :ok <- still_unique(repeated, state),
           :ok <- drop_stale_metadata(ids, place, {filter, params}, state) do
        {:ok, length(ids)}
      end
    end)
  end

  @doc """
  What converting the values at `place` from `from` to `to` would lose, or the
  reason it can't be told: a sentence that holds no stored value.
  """
  @spec count(struct(), struct(), Place.t(), tuple()) :: {:ok, tally()} | {:error, String.t()}
  def count(from, to, place, {table, _filter, _params} = target) do
    state = %{place: place, table: table, cast: &FieldRetype.convert(&1, from, to)}

    keep_nothing = fn _converted, _tally, _state -> :ok end

    guarded(fn ->
      with {:ok, ids} <- carrying(place, target, ""), do: pages(ids, state, keep_nothing)
    end)
  end

  @doc """
  The ids, in order, of the records with a value at `place`, on the record or on
  one of its edges. Takes no lock.
  """
  @spec holding(Place.t(), tuple()) :: {:ok, [binary()]} | {:error, String.t()}
  def holding(place, target) do
    guarded(fn ->
      with {:ok, carrying} <- carrying(place, target, ""),
           {:ok, linked} <- linked(place, target),
           do: {:ok, (carrying ++ linked) |> Enum.uniq() |> Enum.sort()}
    end)
  end

  @doc """
  Those of the records `ids` names with a value at `place` that `clean` changes,
  on the record or on one of its edges. Takes no lock and writes nothing.
  """
  @spec unclean([binary()], Place.t(), tuple(), (term() -> term())) ::
          {:ok, [binary()]} | {:error, String.t()}
  def unclean(ids, place, {table, _filter, _params}, clean) do
    state = %{place: place, table: table, cast: cleaner(clean)}

    guarded(fn ->
      with {:ok, converted, changes} <- cleaned(ids, state, ""),
           do: {:ok, changed_ids(converted, changes)}
    end)
  end

  @doc """
  Puts each value at `place` through `clean` on the records `ids` names, and
  answers the ids of those it changed. A record that holds nothing to change any
  more is not written, nor one that has left `target` since its id was read: an
  entry of another type may hold another field's value under the same name.

  Must run in a transaction, which has to be rolled back on an error, with the
  advisory locks of the top-level field held.
  """
  @spec clean([binary()], Place.t(), tuple(), module(), (term() -> term())) ::
          {:ok, [binary()]} | {:error, String.t()}
  def clean(ids, place, {table, _filter, _params} = target, resource, clean) do
    state = %{place: place, table: table, resource: resource, cast: cleaner(clean)}

    guarded(fn ->
      with {:ok, ids} <- lock_rows(ids, target),
           {:ok, converted, changes} <- cleaned(ids, state, "FOR UPDATE"),
           touched = changed_ids(converted, changes),
           :ok <- converted |> Enum.filter(&(row_id(&1) in touched)) |> write(state),
           :ok <- update_edges(changes, place),
           do: {:ok, touched}
    end)
  end

  defp cleaner(clean) do
    fn value ->
      case clean.(value) do
        ^value -> {:ok, :keep, FieldRetype.none()}
        cleaned -> {:ok, {:put, cleaned}, FieldRetype.none()}
      end
    end
  end

  # The records with what becomes of each, and the edges to change.
  defp cleaned(ids, state, lock) do
    with {:ok, rows} <- read(ids, state),
         {:ok, converted, _tally} <- convert_rows(rows, nothing_lost(), state),
         {:ok, edges} <- edges(ids, state.place, lock),
         {:ok, changes} <- edge_changes(edges, %{}, state),
         do: {:ok, converted, changes}
  end

  defp changed_ids(converted, changes) do
    edges = MapSet.new(changes, fn {_id, source_id, _bound} -> source_id end)

    for {_row, outcomes, _casts} = row <- converted,
        outcomes != {:keep, :keep} or row_id(row) in edges,
        do: row_id(row)
  end

  defp row_id({[id | _row], _outcomes, _casts}), do: id

  # The records whose edges carry the value of a link field. The record itself
  # may not: an edge can be behind.
  # sobelow_skip ["SQL.Query"]
  defp linked({:link, field, name}, {table, filter, params}) do
    sql = """
    SELECT DISTINCT source_id
      FROM content_links
     WHERE kind = 'reference' AND field = $1 AND metadata ? $2::text
       AND source_id IN (SELECT id FROM #{table} WHERE true#{filter.(2)})
    """

    with {:ok, %{rows: rows}} <-
           Repo.query(sql, [field, name | params], Repo.statement_options()),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  defp linked(_place, _target), do: {:ok, []}

  # sobelow_skip ["SQL.Query"]
  defp lock_rows(ids, {table, filter, params}) do
    sql = """
    SELECT id FROM #{table} WHERE id = ANY($1::uuid[])#{filter.(1)} ORDER BY id FOR UPDATE
    """

    with {:ok, %{rows: rows}} <- Repo.query(sql, [ids | params], Repo.statement_options()),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  @doc "The tally of a change that loses nothing."
  @spec nothing_lost() :: tally()
  def nothing_lost, do: Map.merge(FieldRetype.none(), %{documents: 0, trashed: 0})

  defp guarded(fun) do
    case fun.() do
      {:error, reason} -> {:error, describe(reason)}
      answer -> answer
    end
  rescue
    # A boundary: what a cast of a malformed map or an encoder raises may quote
    # the value, and the caller logs the reason.
    error -> {:error, describe(error)}
  end

  defp describe(reason) when is_binary(reason), do: reason

  defp describe(%DBConnection.ConnectionError{}),
    do: "the database connection was lost, or the conversion took too long"

  defp describe(%Postgrex.Error{postgres: %{code: :query_canceled}}),
    do: "the conversion took too long, and was cancelled"

  defp describe(%Postgrex.Error{postgres: %{code: code}}),
    do: "the database refused a statement (#{code})"

  defp describe(%{__exception__: true, __struct__: module}), do: "#{inspect(module)} was raised"

  # The ids of the rows that hold a value. The table name, the predicate's own
  # SQL, the lock and the `$n` tail are the only interpolations, as in
  # `SyncFieldValues.rewrite_both/4`; every value is a bound parameter.
  # sobelow_skip ["SQL.Query"]
  defp carrying(place, {table, filter, params}, lock) do
    {live, bound} = Place.carries(place, "custom_fields")
    {held, ^bound} = Place.carries(place, @held)

    sql = """
    SELECT id FROM #{table}
     WHERE (#{live} OR #{held})#{filter.(length(bound))}
     ORDER BY id
     #{lock}
    """

    with {:ok, %{rows: rows}} <- Repo.query(sql, bound ++ params, Repo.statement_options()),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  defp pages(ids, state, store) do
    ids
    |> Enum.chunk_every(@page)
    |> Enum.reduce_while(
      {:ok, nothing_lost()},
      fn page, {:ok, tally} ->
        case page(page, tally, state, store) do
          {:ok, tally} -> {:cont, {:ok, tally}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    )
  end

  defp page(ids, tally, state, store) do
    with {:ok, rows} <- read(ids, state),
         {:ok, converted, tally} <- convert_rows(rows, tally, state),
         :ok <- store.(converted, tally, state),
         do: {:ok, tally}
  end

  defp store(converted, tally, state) do
    if over?(tally, state.limits) do
      :ok
    else
      with :ok <- write(converted, state), do: write_metadata(converted, state)
    end
  end

  # `live` and `held` say whether each map carries the key: a stored `null`
  # reads as `nil` too. The three images are what the re-base needs, and only
  # of a row that holds a copy.
  # sobelow_skip ["SQL.Query"]
  defp read(ids, %{table: table, place: place}) do
    sql = """
    SELECT id, custom_fields ? $1::text, custom_fields -> $1::text,
           coalesce(#{@held} ? $1::text, false), #{@held} -> $1::text,
           archived_at IS NOT NULL,
           CASE WHEN #{@held} IS NOT NULL THEN custom_fields END, #{@held},
           CASE WHEN #{@held} IS NOT NULL THEN working_base END
      FROM #{table}
     WHERE id = ANY($2::uuid[])
     ORDER BY id
    """

    with {:ok, %{rows: rows}} <-
           Repo.query(sql, [Place.key(place), ids], Repo.statement_options()),
         do: {:ok, rows}
  end

  # Each row as `{row, {live, held}, casts}`: what becomes of the top-level key
  # in each map, and of each value found under it.
  defp convert_rows(rows, tally, state) do
    rows
    |> Enum.reduce_while({:ok, [], tally}, fn row, {:ok, converted, tally} ->
      case convert_row(row, state) do
        {:ok, outcomes, casts, lost} ->
          {:cont, {:ok, [{row, outcomes, casts} | converted], add(tally, lost, row)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, converted, tally} -> {:ok, Enum.reverse(converted), tally}
      {:error, _reason} = error -> error
    end
  end

  # The two maps share `casts`, so a value is asked about once in a record.
  defp convert_row([_id, live?, live, held?, held | _rest], state) do
    start = %{casts: %{}, seen: [], error: nil}

    {live, after_live} = walk(live?, live, start, state)
    {held, after_held} = walk(held?, held, %{after_live | seen: []}, state)

    if after_held.error,
      do: {:error, after_held.error},
      else: {:ok, {live, held}, after_held.casts, lost(after_live, after_held)}
  end

  defp walk(false, _value, acc, _state), do: {:keep, acc}

  defp walk(true, value, acc, state),
    do: Place.walk(value, state.place, acc, &convert_value(&1, &2, state))

  defp convert_value(_value, %{error: error} = acc, _state) when error != nil, do: {:keep, acc}

  defp convert_value(value, acc, state) do
    case acc.casts do
      %{^value => {outcome, _lost}} ->
        {outcome, %{acc | seen: [value | acc.seen]}}

      _new ->
        case state.cast.(value) do
          {:ok, outcome, lost} ->
            casts = Map.put(acc.casts, value, {outcome, lost})
            {outcome, %{acc | casts: casts, seen: [value | acc.seen]}}

          {:error, reason} ->
            {:keep, %{acc | error: reason}}
        end
    end
  end

  # See "What counts as one value".
  defp lost(%{seen: live}, %{seen: held, casts: casts}) do
    {live_times, held_times} = {Enum.frequencies(live), Enum.frequencies(held)}

    (Enum.reverse(live) ++ Enum.reverse(held))
    |> Enum.uniq()
    |> Enum.reduce(FieldRetype.none(), fn value, tally ->
      {_outcome, lost} = Map.fetch!(casts, value)
      times = max(Map.get(live_times, value, 0), Map.get(held_times, value, 0))

      FieldRetype.merge(tally, %{
        lost
        | removed: lost.removed * times,
          rewritten: lost.rewritten * times
      })
    end)
  end

  defp add(tally, %{removed: 0, rewritten: 0}, _row), do: tally

  defp add(tally, lost, row) do
    trashed? = Enum.at(row, 5)

    Map.merge(tally, FieldRetype.merge(tally, lost))
    |> Map.update!(:documents, &(&1 + 1))
    |> Map.update!(:trashed, &if(trashed?, do: &1 + 1, else: &1))
  end

  # sobelow_skip ["SQL.Query"]
  defp write(converted, %{table: table, place: place, resource: resource}) do
    sql = """
    UPDATE #{table} AS t
       SET custom_fields =
             CASE u.live
               WHEN 'put' THEN jsonb_set(t.custom_fields, ARRAY[$1::text], u.live_value -> 'v')
               WHEN 'remove' THEN t.custom_fields - $1::text
               ELSE t.custom_fields END,
           working_fields =
             CASE u.held
               WHEN 'put' THEN
                 jsonb_set(t.working_fields, ARRAY['custom_fields', $1::text], u.held_value -> 'v')
               WHEN 'remove' THEN t.working_fields #- ARRAY['custom_fields', $1::text]
               ELSE t.working_fields END,
           lock_version = t.lock_version + 1
      FROM unnest($2::uuid[], $3::text[], $4::jsonb[], $5::text[], $6::jsonb[])
             AS u(id, live, live_value, held, held_value)
     WHERE t.id = u.id
    RETURNING t.id,
              CASE WHEN t.working_fields ? 'custom_fields' THEN t.custom_fields END,
              t.working_fields -> 'custom_fields'
    """

    ids = for {[id | _row], _outcomes, _casts} <- converted, do: id
    {live, held} = converted |> Enum.map(&elem(&1, 1)) |> Enum.unzip()
    {live, live_values} = live |> Enum.map(&bound/1) |> Enum.unzip()
    {held, held_values} = held |> Enum.map(&bound/1) |> Enum.unzip()

    with {:ok, %{rows: rows}} <-
           Repo.query(
             sql,
             [Place.key(place), ids, live, live_values, held, held_values],
             Repo.statement_options()
           ) do
      converted |> images(rows) |> SyncFieldValues.rebase(resource, table)
    end
  end

  # Wrapped, or a value that is a list would be read as a second dimension of
  # the `jsonb[]` it is sent in.
  defp bound({:put, value}), do: {"put", %{"v" => value}}
  defp bound(outcome), do: {Atom.to_string(outcome), nil}

  # The rows that hold a copy, before and after, as `SyncFieldValues.rebase/3`
  # takes them.
  defp images(converted, written) do
    after_images = for [id, live, held] <- written, held != nil, into: %{}, do: {id, [live, held]}

    for {[id, _, _, _, _, _, live, held, base], _outcomes, _casts} <- converted, held != nil do
      [id, live, held, base | Map.fetch!(after_images, id)]
    end
  end

  # ── Link values on the edges ──────────────────────────────────────────────

  # An edge's `metadata` mirrors the `"link"` map of a live connection, so its
  # value becomes what the connection's did. One no longer in the record (the
  # edge was behind) is converted here, and one that fails goes.
  defp write_metadata(converted, %{place: {:link, _field, _name} = place} = state) do
    casts = for {[id | _row], _outcomes, casts} <- converted, into: %{}, do: {id, casts}

    with {:ok, edges} <- edges(Map.keys(casts), place, "FOR UPDATE"),
         {:ok, changes} <- edge_changes(edges, casts, state),
         do: update_edges(changes, place)
  end

  defp write_metadata(_converted, _state), do: :ok

  # sobelow_skip ["SQL.Query"]
  defp edges(source_ids, {:link, field, name}, lock) do
    sql = """
    SELECT id, source_id, metadata -> $2::text
      FROM content_links
     WHERE kind = 'reference' AND field = $1 AND metadata ? $2::text
       AND source_id = ANY($3::uuid[])
     ORDER BY id
     #{lock}
    """

    with {:ok, %{rows: rows}} <-
           Repo.query(sql, [field, name, source_ids], Repo.statement_options()),
         do: {:ok, rows}
  end

  defp edges(_source_ids, _place, _lock), do: {:ok, []}

  defp edge_changes(edges, casts, state) do
    Enum.reduce_while(edges, {:ok, []}, fn [id, source_id, value], {:ok, changes} ->
      acc = %{casts: Map.get(casts, source_id, %{}), seen: [], error: nil}

      case convert_value(value, acc, state) do
        {_outcome, %{error: reason}} when reason != nil -> {:halt, {:error, reason}}
        {:keep, _acc} -> {:cont, {:ok, changes}}
        {outcome, _acc} -> {:cont, {:ok, [{id, source_id, bound(outcome)} | changes]}}
      end
    end)
  end

  defp update_edges([], _place), do: :ok

  defp update_edges(changes, {:link, _field, name}) do
    ids = for {id, _source_id, _bound} <- changes, do: id
    {actions, values} = changes |> Enum.map(&elem(&1, 2)) |> Enum.unzip()

    """
    UPDATE content_links AS l
       SET metadata = CASE u.action
                        WHEN 'put' THEN jsonb_set(l.metadata, ARRAY[$1::text], u.value -> 'v')
                        ELSE l.metadata - $1::text END
      FROM unnest($2::uuid[], $3::text[], $4::jsonb[]) AS u(id, action, value)
     WHERE l.id = u.id
    """
    |> Repo.query([name, ids, actions, values], Repo.statement_options())
    |> done()
  end

  # An edge whose record holds no such value any more mirrors nothing.
  # sobelow_skip ["SQL.Query"]
  defp drop_stale_metadata(ids, {:link, field, name}, {filter, params}, %{table: table}) do
    """
    UPDATE content_links
       SET metadata = metadata - $2::text
     WHERE kind = 'reference' AND field = $1 AND metadata ? $2::text
       AND source_id IN (SELECT id FROM #{table}
                          WHERE id <> ALL($3::uuid[])#{filter.(3)})
    """
    |> Repo.query([field, name, ids | params], Repo.statement_options())
    |> done()
  end

  defp drop_stale_metadata(_ids, _place, _scope, _state), do: :ok

  defp done({:ok, _result}), do: :ok
  defp done({:error, error}), do: {:error, error}

  # ── The limits ────────────────────────────────────────────────────────────

  defp over?(tally, limits) do
    tally.removed > (limits.remove_at_most || 0) or
      tally.rewritten > (limits.rewrite_at_most || 0)
  end

  defp within(tally, state) do
    if over?(tally, state.limits) do
      {:refused,
       FieldValuesWouldBeLost.exception(
         field: state.to.name,
         removed: tally.removed,
         rewritten: tally.rewritten,
         documents: tally.documents,
         trashed: tally.trashed,
         examples: tally.examples
       )}
    else
      :ok
    end
  end

  # ── Unique values ─────────────────────────────────────────────────────────

  # A cast can make two values one: "05" and "5" are both 5. A field that asks
  # for unique values may keep the repeats it had, which a definition saves
  # with whatever the data holds, but gains none. One that starts to ask for
  # them (`Validations.UniqueFieldClean`) may hold none.
  # Only a top-level field can.
  defp repeated(from, state) do
    cond do
      not match?({:key, _name}, state.place) -> :any
      not UniqueValues.unique_def?(state.to) -> :any
      not UniqueValues.unique_def?(from) -> 0
      true -> groups(state)
    end
  end

  defp still_unique(:any, _state), do: :ok

  defp still_unique(before, state) do
    now = groups(state)

    if now > before,
      do:
        {:refused,
         InvalidAttribute.exception(
           field: :field_type,
           message:
             dngettext(
               "errors",
               "can't be changed: the field holds unique values, and %{count} value would be shared by several records as the new type. Make them distinct first",
               "can't be changed: the field holds unique values, and %{count} values would be shared by several records as the new type. Make them distinct first",
               now,
               count: now
             )
         )},
      else: :ok
  end

  defp groups(%{resource: resource, to: to}) do
    scope = %{
      resource: resource,
      org_id: to.org_id,
      type_definition_id: to.type_definition_id
    }

    UniqueValues.duplicates(scope, to.name, 1).groups
  end
end
