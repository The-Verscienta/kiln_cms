defmodule KilnCMS.CMS.Changes.ReportWriteConflict do
  @moduledoc """
  Tells an API client that its write lost a race, instead of that the record
  does not exist (#4030).

  JSON:API and GraphQL run an update as a bulk update. When the record changes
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
       which rolls back. Not found: refuse with the not-found the route itself
       gives an id it cannot find, word for word. Stopping here matters: a later
       hook (a publish gate) would judge the row and answer in its place.

  Step 2 is what keeps the answer from telling anyone that a record exists.
  That the request read the record a moment ago is not enough: what the caller
  may read can have changed with it. A trashed record is not-found for the same
  reason: the ordinary read does not return it.

  The filter decides, not the version: a publish takes no optimistic lock, so
  one that meets a mere save still succeeds.

  Only for a request marked `kiln_api_surface: :json_api`
  (`KilnCMSWeb.Plugs.JsonApiSurface`) or `:graphql`
  (in the GraphQL schema's `context`). The mark is set by the server, never
  read from the request. The editor, the workers, releases and MCP keep the
  answer they had.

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

  @surfaces [:json_api, :graphql]

  @impl true
  def change(%{context: %{kiln_api_surface: surface}} = changeset, _opts, context)
      when surface in @surfaces do
    Ash.Changeset.before_action(changeset, &check(&1, context.actor))
  end

  def change(changeset, _opts, _context), do: changeset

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
      {:ok, current} -> WriteConflict.exception(Map.to_list(current))
      {:error, error} -> error
    end
  end

  @doc """
  The error each API's library answers with when its bulk update returns no
  record, for a request one of the two APIs made, and `nil` for any other. For a
  change that finds the row gone before this one's hook runs.
  """
  @spec not_found(Ash.Changeset.t()) :: Exception.t() | nil
  def not_found(%{context: context, resource: resource, data: %{id: id}}) do
    case context[:kiln_api_surface] do
      :json_api -> AshJsonApi.Error.NotFound.exception(filter: %{id: id}, resource: resource)
      :graphql -> NotFound.exception(primary_key: %{id: id}, resource: resource)
      _other -> nil
    end
  end
end
