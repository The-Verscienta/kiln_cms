defmodule KilnCMS.CMS.FieldRetype.Store do
  @moduledoc """
  Converts the values every record stores under a top-level field whose type
  changed (`KilnCMS.CMS.FieldRetype`, #3881), in the definition's own
  transaction. Called by `KilnCMS.CMS.Changes.SyncFieldValues` with the field's
  advisory locks held.

    1. Locks every row that carries the key, in the live map or a working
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

  Every row that carries the key gets a new `lock_version`, also where its
  value stays as it is: a save built under the old type must be refused, not
  store a value of that type after the change.

  A value that is the same in the live map and the working copy counts once.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.CMS.Changes.SyncFieldValues
  alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost
  alias KilnCMS.CMS.FieldRetype
  alias KilnCMS.CMS.UniqueValues
  alias KilnCMS.Repo

  @page 1_000

  @held "(working_fields -> 'custom_fields')"

  @typedoc "What a caller agreed to lose: `nil` agrees to nothing."
  @type limits :: %{
          remove_at_most: non_neg_integer() | nil,
          rewrite_at_most: non_neg_integer() | nil
        }

  @doc """
  Converts the values under `to`'s name from the definition `from` to `to`, in
  the table, filter and parameters of `SyncFieldValues.target/1`.

  `{:ok, count}` is the number of records rewritten. `{:refused, error}` is an
  answer for the caller as it stands: values would be lost, or unique values
  would repeat. `{:error, reason}` is a failure, as a sentence that holds no
  stored value: a database error or a raise can quote one.

  Must run in a transaction, which has to be rolled back on either of the last
  two.
  """
  @spec convert(struct(), struct(), tuple(), module(), limits()) ::
          {:ok, non_neg_integer()} | {:refused, Exception.t()} | {:error, String.t()}
  def convert(from, to, {table, filter, params}, resource, limits) do
    state = %{from: from, to: to, table: table, resource: resource, limits: limits}
    repeated = repeated(from, state)

    with {:ok, ids} <- lock_rows(to.name, table, filter, params),
         {:ok, tally} <- pages(ids, state),
         :ok <- within(tally, state),
         :ok <- still_unique(repeated, state) do
      {:ok, length(ids)}
    else
      {:refused, _error} = refused -> refused
      {:error, reason} -> {:error, describe(reason)}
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

  # The table name and the `$n` tail are the only interpolations, as in
  # `SyncFieldValues.rewrite_both/4`; every value is a bound parameter.
  # sobelow_skip ["SQL.Query"]
  defp lock_rows(name, table, filter, params) do
    sql = """
    SELECT id FROM #{table}
     WHERE (custom_fields ? $1::text OR #{@held} ? $1::text)#{filter.(1)}
     ORDER BY id
       FOR UPDATE
    """

    with {:ok, %{rows: rows}} <- Repo.query(sql, [name | params]),
         do: {:ok, Enum.map(rows, &hd/1)}
  end

  defp pages(ids, state) do
    ids
    |> Enum.chunk_every(@page)
    |> Enum.reduce_while(
      {:ok, Map.merge(FieldRetype.none(), %{documents: 0, trashed: 0})},
      fn page, {:ok, tally} ->
        case page(page, tally, state) do
          {:ok, tally} -> {:cont, {:ok, tally}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end
    )
  end

  defp page(ids, tally, state) do
    with {:ok, rows} <- read(ids, state),
         {:ok, converted, tally} <- convert_rows(rows, tally, state),
         :ok <- if(over?(tally, state.limits), do: :ok, else: write(converted, state)) do
      {:ok, tally}
    end
  end

  # `live` and `held` say whether each map carries the key: a stored `null`
  # reads as `nil` too. The three images are what the re-base needs, and only
  # of a row that holds a copy.
  # sobelow_skip ["SQL.Query"]
  defp read(ids, %{table: table, to: to}) do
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

    with {:ok, %{rows: rows}} <- Repo.query(sql, [to.name, ids]), do: {:ok, rows}
  end

  defp convert_rows(rows, tally, state) do
    rows
    |> Enum.reduce_while({:ok, [], tally}, fn row, {:ok, converted, tally} ->
      case convert_row(row, state) do
        {:ok, outcomes, lost} ->
          {:cont, {:ok, [{row, outcomes} | converted], add(tally, lost, row)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, converted, tally} -> {:ok, Enum.reverse(converted), tally}
      {:error, _reason} = error -> error
    end
  end

  # The same value in both maps is converted, and counted, once.
  defp convert_row([_id, true, value, true, value | _rest], state) do
    with {:ok, outcome, lost} <- FieldRetype.convert(value, state.from, state.to),
         do: {:ok, {outcome, outcome}, lost}
  end

  defp convert_row([_id, live?, live, held?, held | _rest], state) do
    with {:ok, live, lost_live} <- convert_carried(live?, live, state),
         {:ok, held, lost_held} <- convert_carried(held?, held, state) do
      {:ok, {live, held}, FieldRetype.merge(lost_live, lost_held)}
    end
  end

  defp convert_carried(false, _value, _state), do: {:ok, :keep, FieldRetype.none()}
  defp convert_carried(true, value, state), do: FieldRetype.convert(value, state.from, state.to)

  defp add(tally, %{removed: 0, rewritten: 0}, _row), do: tally

  defp add(tally, lost, row) do
    trashed? = Enum.at(row, 5)

    Map.merge(tally, FieldRetype.merge(tally, lost))
    |> Map.update!(:documents, &(&1 + 1))
    |> Map.update!(:trashed, &if(trashed?, do: &1 + 1, else: &1))
  end

  # sobelow_skip ["SQL.Query"]
  defp write(converted, %{table: table, to: to, resource: resource}) do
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

    ids = for {[id | _row], _outcomes} <- converted, do: id
    {live, held} = converted |> Enum.map(&elem(&1, 1)) |> Enum.unzip()
    {live, live_values} = live |> Enum.map(&bound/1) |> Enum.unzip()
    {held, held_values} = held |> Enum.map(&bound/1) |> Enum.unzip()

    with {:ok, %{rows: rows}} <-
           Repo.query(sql, [to.name, ids, live, live_values, held, held_values]) do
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

    for {[id, _, _, _, _, _, live, held, base], _outcomes} <- converted, held != nil do
      [id, live, held, base | Map.fetch!(after_images, id)]
    end
  end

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
  defp repeated(from, state) do
    cond do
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
