defmodule KilnCMS.CMS.Preparations.ReturnedRecords do
  @moduledoc """
  Runs a mask over the records a read hands its actor, whichever way Ash gets
  them.

  An `after_action` hook covers a read. It does not cover `Ash.load/3` given
  a query built for the action: Ash reselects the attributes of the records it
  was handed and runs no action hook on them. AshGraphql answers a
  subscription that way when the changed record passes the read policy in
  memory, so a mask that is only an `after_action` hook is skipped there. The
  one hook Ash runs around both is `around_transaction`; it masks here for a
  load only, so a read is masked once.

  A load named by fields (`Ash.load(record, [:custom_fields])`) builds its
  query after those hooks would have run. `keep_loaded/1` covers it.
  """

  @doc """
  `query` with `mask` applied to what it returns. `mask` takes the records and
  the query and returns the records.
  """
  @spec mask(Ash.Query.t(), ([Ash.Resource.Record.t()], Ash.Query.t() ->
                               [Ash.Resource.Record.t()])) ::
          Ash.Query.t()
  def mask(query, mask) do
    query
    |> Ash.Query.after_action(fn query, records -> {:ok, mask.(records, query)} end)
    |> Ash.Query.around_transaction(fn query, run ->
      case run.(query) do
        {:ok, records} when is_list(records) ->
          {:ok, if(load?(query), do: mask.(records, query), else: records)}

        result ->
          result
      end
    end)
  end

  # Where a record holds custom fields: its own, and its working copy's.
  @masked [:custom_fields, :working_fields]

  @doc """
  `query` without the attributes that hold custom fields when it is a load
  building its own query: the record keeps the ones it was handed, masked by the
  read that returned it, instead of the stored ones. A record that never had
  them stays without.
  """
  @spec keep_loaded(Ash.Query.t()) :: Ash.Query.t()
  def keep_loaded(%Ash.Query{select: select} = query) when is_list(select) do
    if load?(query), do: %{query | select: select -- @masked}, else: query
  end

  def keep_loaded(query), do: query

  @doc """
  `query` selecting nothing yet when it is a load that names no attribute.
  Selecting anything on it as it is would first select every attribute, and
  write the stored row over the values of the record that was handed in: over
  the held ones of a working copy's view (`KilnCMS.CMS.WorkingCopy.view/1`).
  """
  @spec only_loaded(Ash.Query.t()) :: Ash.Query.t()
  def only_loaded(%Ash.Query{select: nil} = query),
    do: if(load?(query), do: Ash.Query.select(query, [], replace?: true), else: query)

  def only_loaded(query), do: query

  @doc "Is `query` run for `Ash.load/3`, on records already read?"
  @spec load?(Ash.Query.t()) :: boolean()
  def load?(query), do: query.context[:query_for] == :load
end
