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
  query after those hooks would have run. `keep_loaded/2` covers it.
  """

  @doc """
  `query` with `mask` applied to what it returns. `mask` takes the records and
  the query and returns the records.
  """
  @spec mask(Ash.Query.t(), ([Ash.Resource.record()], Ash.Query.t() -> [Ash.Resource.record()])) ::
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

  @doc """
  `query` without `field` when it is a load building its own query: the record
  keeps the `field` it was handed, masked by the read that returned it, instead
  of the stored one. A record that never had it stays without.
  """
  @spec keep_loaded(Ash.Query.t(), atom()) :: Ash.Query.t()
  def keep_loaded(%Ash.Query{select: select} = query, field) when is_list(select) do
    if load?(query), do: %{query | select: List.delete(select, field)}, else: query
  end

  def keep_loaded(query, _field), do: query

  @doc "Is `query` run for `Ash.load/3`, on records already read?"
  @spec load?(Ash.Query.t()) :: boolean()
  def load?(query), do: query.context[:query_for] == :load
end
