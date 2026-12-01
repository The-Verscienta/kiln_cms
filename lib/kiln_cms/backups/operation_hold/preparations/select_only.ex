defmodule KilnCMS.Backups.OperationHold.Preparations.SelectOnly do
  @moduledoc """
  Reads exactly `fields:` (and the primary key), whatever the caller
  selected or asked to load: the select is replaced, not added to, and as
  the last thing before the query runs, so a field the caller names is never
  read.
  """
  use Ash.Resource.Preparation

  @impl true
  def init(opts) do
    case Keyword.get(opts, :fields) do
      [_ | _] -> {:ok, opts}
      other -> {:error, "fields: must be a non-empty list of attributes, got: #{inspect(other)}"}
    end
  end

  @impl true
  def prepare(query, opts, _context) do
    Ash.Query.before_action(query, &Ash.Query.select(&1, opts[:fields], replace?: true))
  end
end
