defmodule KilnCMS.CMS.CallerVersion do
  @moduledoc """
  The version and workflow state a content record has now, as far as the caller
  of a write may know (#4030).

  A write that is refused because the record moved on reports what it moved to.
  That the caller could read the record when the request began says nothing about
  now: the change it lost to may have trashed the record, or moved it out of
  what the caller may read. So the read goes through the caller's own read
  policy and the trash filter, inside the write's transaction.
  """
  require Ash.Query

  @doc """
  `%{lock_version: _, state: _}` of the record `changeset` writes, or `nil` when
  `actor` may not read it now, or it is gone. An error is a read that failed,
  which says nothing about either.
  """
  @spec read(Ash.Changeset.t(), term()) ::
          {:ok, %{lock_version: integer(), state: atom()} | nil} | {:error, term()}
  def read(%{resource: resource, data: %{id: id}} = changeset, actor) do
    resource
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :lock_version, :state])
    |> Ash.read_one(actor: actor, authorize?: true, tenant: changeset.to_tenant)
    |> case do
      {:ok, %{lock_version: version, state: state}} ->
        {:ok, %{lock_version: version, state: state}}

      {:ok, nil} ->
        {:ok, nil}

      {:error, %Ash.Error.Forbidden{}} ->
        {:ok, nil}

      {:error, error} ->
        {:error, error}
    end
  end
end
