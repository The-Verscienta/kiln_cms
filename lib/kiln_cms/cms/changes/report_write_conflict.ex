defmodule KilnCMS.CMS.Changes.ReportWriteConflict do
  @moduledoc """
  Tells an API client that its write lost a race, instead of that the record
  does not exist (#4030, and #4070 for MCP).

  JSON:API, GraphQL and an MCP tool run an update as a bulk update. When the record changes
  between the request's read and its write, the action's own row filter (the
  optimistic lock, the workflow state) makes the `UPDATE` match nothing, and
  Ash's stream strategy drops the resulting `StaleRecord` without raising. The
  route is left with no record and answers not-found, for a record that is
  there.

  So, in a `before_action`, inside the write's transaction:

    1. Read the row with the changeset's own filter, and lock it. Found: the
       `UPDATE` cannot miss any more, and the write goes on. A concurrent writer
       that holds the row is waited for, and the filter is judged on what it
       wrote.
    2. Missed: read the record **as the caller**, through its read policy and
       the trash filter. Found: refuse with `KilnCMS.CMS.Errors.WriteConflict`,
       which rolls back. Not found: refuse with the not-found the route or tool
       itself gives an id it cannot find, word for word. Stopping here matters: a later
       hook (a publish gate) would judge the row and answer in its place.

  Step 2 is what keeps the answer from telling anyone that a record exists.
  That the request read the record a moment ago is not enough: what the caller
  may read can have changed with it. A trashed record is not-found for the same
  reason: the ordinary read does not return it.

  The filter decides, not the version: a publish takes no optimistic lock, so
  one that meets a mere save still succeeds.

  Only for a request marked `kiln_api_surface: :json_api`
  (`KilnCMSWeb.Plugs.JsonApiSurface`) or `:graphql`
  (in the GraphQL schema's `context`), or `kiln_surface: :mcp`
  (`KilnCMSWeb.Plugs.McpSurface`). The marks are set by the server, never
  read from the request. The editor, the workers and releases keep the answer
  they had.

  A filter that misses is taken for a race. So an action must refuse a record
  that did not match when it was *read* before this runs, or a caller is told to
  retry a write that can never succeed: a transition's `transition_state` does,
  and `KilnCMS.CMS.Validations.McpWorkingCopyPublished` does for
  `:save_working_copy`.

  Declared right after `KilnCMS.CMS.Changes.CheckExpectedVersion`, so a client
  that sent a precondition is told that it failed, and before every hook that
  judges the record the request read. An action without it, such as one an
  overlay routes itself, keeps answering not-found.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias Ash.Error.Query.NotFound
  alias KilnCMS.CMS.CallerVersion
  alias KilnCMS.CMS.Errors.WriteConflict

  @impl true
  def change(changeset, _opts, context) do
    if surface(changeset.context),
      do: Ash.Changeset.before_action(changeset, &check(&1, context.actor)),
      else: changeset
  end

  defp surface(%{kiln_api_surface: surface}) when surface in [:json_api, :graphql], do: surface
  defp surface(%{kiln_surface: :mcp}), do: :mcp
  defp surface(_context), do: nil

  # An earlier hook already refused, and its error is the answer.
  defp check(%{valid?: false} = changeset, _actor), do: changeset

  defp check(changeset, actor) do
    case writable(changeset) do
      {:ok, nil} -> Ash.Changeset.add_error(changeset, missed(changeset, actor))
      {:ok, _row} -> changeset
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  # The row the `UPDATE` is about to match, locked until the transaction ends.
  # The lock an `UPDATE` takes itself, so it does not block the foreign key
  # check of a child being filed under this record.
  defp writable(%{resource: resource, data: %{id: id}, filter: filter} = changeset) do
    query = Ash.Query.filter(resource, id == ^id)
    query = if filter, do: Ash.Query.do_filter(query, filter), else: query

    # authorize?: false — the caller has already been authorized for this very
    # write on this record. Only whether the row matched is used.
    query
    |> Ash.Query.select([:id])
    |> Ash.Query.lock("FOR NO KEY UPDATE")
    |> Ash.read_one(authorize?: false, tenant: changeset.to_tenant)
  end

  defp missed(changeset, actor) do
    case CallerVersion.read(changeset, actor) do
      {:ok, nil} -> not_found(changeset)
      {:ok, current} -> current |> Map.to_list() |> WriteConflict.exception() |> whole(changeset)
      {:error, error} -> error
    end
  end

  @doc """
  For a change that finds the row gone before this one's hook runs: refuses with
  the not-found this one gives, as the changeset's only error. What the request
  got wrong otherwise says nothing to a caller who is told the record is not
  there, and would tell this answer from an unknown id's. A caller that is none
  of the three surfaces gets `otherwise`.
  """
  @spec refuse_gone(Ash.Changeset.t(), term()) :: Ash.Changeset.t()
  def refuse_gone(changeset, otherwise) do
    case not_found(changeset) do
      nil ->
        Ash.Changeset.add_error(changeset, otherwise)

      not_found ->
        %{changeset | errors: [], handle_errors: nil}
        |> Ash.Changeset.add_error(not_found)
        |> Ash.Changeset.handle_errors(fn _changeset, _error -> :ignore end)
    end
  end

  @doc """
  For a change that refuses an update with `error` before this one's hook runs,
  because something changed meanwhile: the same not-found when the caller can no
  longer read the record, and `error` otherwise.
  """
  @spec refuse_unless_gone(Ash.Changeset.t(), term()) :: Ash.Changeset.t()
  def refuse_unless_gone(changeset, error) do
    with true <- surface(changeset.context) != nil,
         {:ok, nil} <- CallerVersion.read(changeset, changeset.context[:private][:actor]) do
      refuse_gone(changeset, error)
    else
      _not_told_apart -> Ash.Changeset.add_error(changeset, error)
    end
  end

  @doc """
  For a refusal that found no record the caller may read, and that JSON:API and
  GraphQL give an answer of its own (`KilnCMS.CMS.Changes.CheckExpectedVersion`):
  the not-found over MCP, and `error` everywhere else.
  """
  @spec refuse_gone_over_mcp(Ash.Changeset.t(), term()) :: Ash.Changeset.t()
  def refuse_gone_over_mcp(changeset, error) do
    if surface(changeset.context) == :mcp,
      do: refuse_gone(changeset, error),
      else: Ash.Changeset.add_error(changeset, error)
  end

  # The error each surface's library answers with when its bulk update returns no
  # record. `nil` for a caller that is none of them.
  defp not_found(%{context: context, resource: resource, data: %{id: id}} = changeset) do
    case surface(context) do
      :json_api ->
        AshJsonApi.Error.NotFound.exception(filter: %{id: id}, resource: resource)

      nil ->
        nil

      _graphql_or_mcp ->
        [primary_key: %{id: id}, resource: resource] |> NotFound.exception() |> whole(changeset)
    end
  end

  # A bulk update puts the record's place in the batch in the path of its errors,
  # and ash_ai prints the path: "0: could not be found", where an id nobody ever
  # used gets "could not be found". An error whose path is not a list is about
  # the call as a whole: `Splode` leaves it alone, and ash_ai prints the text.
  defp whole(error, changeset) do
    if surface(changeset.context) == :mcp, do: %{error | path: nil}, else: error
  end
end
