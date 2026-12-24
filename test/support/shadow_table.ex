defmodule KilnCMS.Test.ShadowTable do
  @moduledoc """
  Makes writes to one table fail in this test's connection, at the database,
  without locking the real table.

  `shadow!/2` copies the table's rows into a temporary table of the same name
  that also has a `CHECK` constraint, and puts it first on the `search_path`,
  so reads work and a write that breaks the constraint fails. A trigger or an
  `ALTER TABLE` on the real table would lock it until the sandbox rolled back,
  and stall every other connection that uses it (the `:table_lock` tests). The
  copy (`pg_temp.<table>`) can be altered freely, to make a read fail, say.

  The temporary table and the `search_path` are the sandbox transaction's, and
  go with it. Writes made while shadowed land in the copy.
  """
  alias KilnCMS.Repo

  @doc "Shadow `table` with a copy whose rows must satisfy the SQL `check`."
  @spec shadow!(String.t()) :: :ok
  @spec shadow!(String.t(), String.t()) :: :ok
  def shadow!(table, check \\ "true") do
    Repo.query!(
      "CREATE TEMP TABLE #{table} (LIKE public.#{table} INCLUDING ALL, CHECK (#{check})) " <>
        "ON COMMIT DROP"
    )

    Repo.query!("INSERT INTO pg_temp.#{table} SELECT * FROM public.#{table}")
    # Changing the path, not only adding the table, makes Postgres parse the
    # connection's prepared statements again.
    Repo.query!("SET LOCAL search_path TO pg_temp, public")
    :ok
  end

  @doc """
  Shadow `billing_memberships` and give row `id` a status no atom exists for, so
  loading it fails in Ash with no failed statement to abort the transaction.
  Returns a function that makes it `active`, and so readable, again.
  """
  @spec unreadable_membership!(String.t()) :: (-> term())
  def unreadable_membership!(id) do
    shadow!("billing_memberships")

    Repo.query!(
      "ALTER TABLE pg_temp.billing_memberships " <>
        "DROP CONSTRAINT billing_memberships_status_must_be_known"
    )

    set_status = fn status ->
      Repo.query!("UPDATE billing_memberships SET status = $1 WHERE id = $2", [
        status,
        Ecto.UUID.dump!(id)
      ])
    end

    set_status.("unreadable_#{System.unique_integer([:positive])}")
    fn -> set_status.("active") end
  end

  @doc "Go back to the real tables."
  @spec unshadow!() :: :ok
  def unshadow! do
    Repo.query!("SET LOCAL search_path TO public, pg_temp")
    :ok
  end
end
