defmodule KilnCMS.Test.FieldSyncRace do
  @moduledoc """
  Content writers interleaved with a custom field's value sync
  (`KilnCMS.CMS.Changes.SyncFieldValues`) on real connections, for the
  `field_sync_*_race_test.exs` modules.

  A sync is held part-way through with no test seam: `block/1` locks one row
  `FOR UPDATE` on its own connection, and the sync, which locks the rows it
  rewrites in id order, waits there with every row of a lower id already
  locked. `hold/2` starts a definition write and returns once it waits;
  `waiting/1` starts a content write and returns once it waits for something,
  so each test knows where both stand before it lets go.

  Everything runs **outside** the sandbox
  (`Ecto.Adapters.SQL.Sandbox.unboxed_run/2`), where a lock makes something
  wait, in an org of its own that is deleted again on exit. Only for modules
  that are not `async`.
  """
  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.CMS
  alias KilnCMS.Repo

  @doc "Runs `fun` on a real connection of its own."
  @spec unboxed((-> result)) :: result when result: term()
  def unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  @doc "`prefix` with a suffix no other test of this run has."
  @spec unique(String.t()) :: String.t()
  def unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  @doc "An org and an admin of their own, deleted again on exit: the action `opts`."
  @spec setup_org() :: keyword()
  def setup_org do
    {org, admin} =
      unboxed(fn ->
        org =
          Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
            name: "field sync race",
            slug: unique("field-sync-race") |> String.replace("_", "-"),
            status: :active
          })

        admin =
          Ash.Seed.seed!(KilnCMS.Accounts.User, %{
            email: "#{unique("fsr")}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt("password123456"),
            confirmed_at: DateTime.utc_now(),
            role: :admin
          })

        {org, admin}
      end)

    on_exit(fn -> unboxed(fn -> delete_org(org.id, admin.id) end) end)
    [actor: admin, tenant: org.id]
  end

  @doc "A field definition on `:post`."
  @spec field!(map(), keyword()) :: struct()
  def field!(attrs, opts) do
    defaults = %{content_type: :post, label: "Field", field_type: :string}
    unboxed(fn -> CMS.create_field_definition!(Map.merge(defaults, attrs), opts) end)
  end

  @doc "One draft post per map of custom fields, by ascending id."
  @spec posts!([map()], keyword()) :: [struct()]
  def posts!(fields, opts) do
    unboxed(fn ->
      fields
      |> Enum.map(fn _ ->
        slug = "race-#{System.unique_integer([:positive])}"
        CMS.create_post!(%{title: "Race", slug: slug}, opts)
      end)
      |> Enum.sort_by(& &1.id)
      |> Enum.zip(fields)
      |> Enum.map(fn
        {post, fields} when fields == %{} -> post
        {post, fields} -> CMS.update_post!(post, %{custom_fields: fields}, opts)
      end)
    end)
  end

  @doc "One draft entry of the dynamic type `type` per map of custom fields, by ascending id."
  @spec entries!(struct(), [map()], keyword()) :: [struct()]
  def entries!(type, fields, opts) do
    unboxed(fn ->
      fields
      |> Enum.map(fn _ ->
        slug = "race-#{System.unique_integer([:positive])}"
        CMS.create_entry!(%{type_definition_id: type.id, title: "Race", slug: slug}, opts)
      end)
      |> Enum.sort_by(& &1.id)
      |> Enum.zip(fields)
      |> Enum.map(fn
        {entry, fields} when fields == %{} -> entry
        {entry, fields} -> CMS.update_entry!(entry, %{custom_fields: fields}, opts)
      end)
    end)
  end

  @doc "The record as stored, trashed or not. Raises when it is gone."
  @spec row(struct()) :: map()
  def row(record) do
    %{columns: columns, rows: [row]} =
      unboxed(fn ->
        Repo.query!(
          """
          SELECT state, custom_fields, working_fields, working_base, lock_version, search_text
            FROM #{table(record)} WHERE id = $1
          """,
          [Ecto.UUID.dump!(record.id)]
        )
      end)

    columns |> Enum.map(&String.to_existing_atom/1) |> Enum.zip(row) |> Map.new()
  end

  defp table(%resource{}), do: AshPostgres.DataLayer.Info.table(resource)

  @doc "Holds `record`'s row `FOR UPDATE` on its own connection until `release/1`."
  @spec block(struct()) :: {Task.t(), pid(), integer()}
  def block(record) do
    parent = self()

    task = Task.async(fn -> unboxed(fn -> hold_row(record, parent) end) end)

    assert_receive {:blocking, pid, backend}, 5_000
    {task, pid, backend}
  end

  defp hold_row(record, parent) do
    Repo.transaction(fn ->
      Repo.query!("SELECT 1 FROM #{table(record)} WHERE id = $1 FOR UPDATE", [
        Ecto.UUID.dump!(record.id)
      ])

      send(parent, {:blocking, self(), backend()})
      receive do: (:release -> :ok)
    end)
  end

  defp backend do
    %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
    backend
  end

  @doc "Lets a `block/1` go."
  @spec release({Task.t(), pid(), integer()}) :: term()
  def release({task, pid, _backend}) do
    send(pid, :release)
    Task.await(task)
  end

  @doc """
  Runs the definition write `fun` on its own connection, and returns its task
  once its value rewrite waits for `blocker`'s row.
  """
  @spec hold({Task.t(), pid(), integer()}, (-> term())) :: Task.t()
  def hold({_task, _pid, backend}, fun) do
    task = Task.async(fn -> unboxed(fun) end)

    wait_until!("the value sync never reached the blocked row", fn ->
      1 <=
        count("""
        SELECT count(*) FROM pg_stat_activity
         WHERE pg_blocking_pids(pid) @> ARRAY[#{backend}::int]
           AND query LIKE '%WITH c AS%FOR UPDATE%'
        """)
    end)

    task
  end

  @doc """
  Runs the content write `fun` on its own connection, and returns its task
  once that connection waits for a lock another one holds.
  """
  @spec waiting((-> term())) :: Task.t()
  def waiting(fun) do
    {task, backend} = started(fun)

    wait_until!("the content write never waited", fn ->
      0 < count("SELECT cardinality(pg_blocking_pids(#{backend}))")
    end)

    task
  end

  @doc "Runs `fun` on its own connection: its task, and that connection's backend pid."
  @spec started((-> term())) :: {Task.t(), integer()}
  def started(fun) do
    parent = self()

    task =
      Task.async(fn ->
        unboxed(fn ->
          send(parent, {:writing, backend()})
          fun.()
        end)
      end)

    assert_receive {:writing, backend}, 5_000
    {task, backend}
  end

  @doc """
  Runs `fun` in a transaction on its own connection and keeps that open until
  `finish/1`: a save or a sync part-way through, or a release.
  """
  @spec open((-> term())) :: {Task.t(), pid()}
  def open(fun) do
    parent = self()

    task = Task.async(fn -> unboxed(fn -> hold_open(fun, parent) end) end)
    assert_receive {:open, pid}, 10_000
    {task, pid}
  end

  # No limit of its own: what waits for it has to be the one to give up.
  defp hold_open(fun, parent) do
    Repo.transaction(
      fn ->
        result = fun.()
        send(parent, {:open, self()})
        receive do: (:finish -> result)
      end,
      timeout: :infinity
    )
  end

  @doc "Commits an `open/1`: the result of its transaction."
  @spec finish({Task.t(), pid()}) :: {:ok, term()} | {:error, term()}
  def finish({task, pid}) do
    send(pid, :finish)
    Task.await(task, 10_000)
  end

  defp count(sql) do
    %{rows: [[count]]} = unboxed(fn -> Repo.query!(sql) end)
    count
  end

  @doc "Polls `fun` for up to ten seconds; fails with `message` if it never holds."
  @spec wait_until!(String.t(), (-> boolean()), non_neg_integer()) :: :ok
  def wait_until!(message, fun, tries \\ 200)
  def wait_until!(message, _fun, 0), do: flunk(message)

  def wait_until!(message, fun, tries) do
    if fun.() do
      :ok
    else
      Process.sleep(50)
      wait_until!(message, fun, tries - 1)
    end
  end

  # Everything the tests committed lives in their own organization: delete it
  # table by table, looping while a foreign key refuses an order.
  defp delete_org(org_id, user_id) do
    {:ok, uuid} = Ecto.UUID.dump(org_id)

    %{rows: tables} =
      Repo.query!("""
      SELECT table_name FROM information_schema.columns
      WHERE column_name = 'org_id' AND table_schema = 'public'
      """)

    sweep(Enum.map(tables, &hd/1), uuid, 10)
    Repo.query!("DELETE FROM oban_jobs WHERE args::text ~ $1", [org_id])
    Repo.query!("DELETE FROM organizations WHERE id = $1", [uuid])
    {:ok, user} = Ecto.UUID.dump(user_id)
    Repo.query("DELETE FROM users WHERE id = $1", [user])
  end

  defp sweep([], _uuid, _passes), do: :ok
  defp sweep(_tables, _uuid, 0), do: :ok

  defp sweep(tables, uuid, passes) do
    left =
      Enum.reject(tables, fn table ->
        match?({:ok, _}, Repo.query(~s(DELETE FROM "#{table}" WHERE org_id = $1), [uuid]))
      end)

    sweep(left, uuid, passes - 1)
  end
end
