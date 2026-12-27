defmodule KilnCMS.CMS.FieldSyncRaceTest do
  @moduledoc """
  A content save that lands while a field rename, delete or reshape is still
  rewriting the stored values (#3372).

  Before, the value sync ran after the definition committed. A save in that
  window read the *new* definitions against a row still holding the old key,
  and `Changes.ApplyCustomFields` dropped the key from it before the sync got
  there: the renamed value was lost. The sync now runs in the definition's own
  transaction, so until it is done every other connection still reads the old
  definitions, and a save that lands meanwhile keeps the key for the sync to
  move.

  To hold a sync part-way through with no test seam, a third connection locks
  the row with the lowest id (`FOR UPDATE`). The sync locks the rows it
  rewrites in id order, so it waits there, before it has reached the others;
  a save to a row with a higher id then goes through. Run **outside** the
  sandbox (`Ecto.Adapters.SQL.Sandbox.unboxed_run/2`), where a row lock makes
  something wait, in an org of its own deleted again on exit. Not `async`.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.CMS
  alias KilnCMS.Repo

  @moduletag :capture_log

  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  setup do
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

    opts = [actor: admin, tenant: org.id]

    {subtitle, summary} =
      unboxed(fn ->
        {field!(%{name: unique("subtitle")}, opts), field!(%{name: unique("summary")}, opts)}
      end)

    %{opts: opts, subtitle: subtitle, summary: summary}
  end

  defp field!(attrs, opts),
    do:
      CMS.create_field_definition!(
        Map.merge(%{content_type: :post, label: "Field", field_type: :string}, attrs),
        opts
      )

  # Two posts, the first by id the one the blocker holds.
  defp posts!(fields_low, fields_high, opts) do
    unboxed(fn ->
      [a, b] =
        for _ <- 1..2,
            do:
              CMS.create_post!(
                %{title: "Race", slug: "race-#{System.unique_integer([:positive])}"},
                opts
              )

      [low, high] = Enum.sort_by([a, b], & &1.id)
      {set!(low, fields_low, opts), set!(high, fields_high, opts)}
    end)
  end

  defp set!(post, fields, opts), do: CMS.update_post!(post, %{custom_fields: fields}, opts)

  # Read and written now, as an editor's save is: the definitions it is
  # checked against are read when it is built.
  defp save(post, fields, opts) do
    unboxed(fn ->
      post.id |> CMS.get_post!(opts) |> CMS.update_post(%{custom_fields: fields}, opts)
    end)
  end

  defp reload(post, opts), do: unboxed(fn -> CMS.get_post!(post.id, opts) end)

  defp reload_def(definition, opts),
    do: unboxed(fn -> CMS.get_field_definition!(definition.id, opts) end)

  # Holds `post`'s row `FOR UPDATE` on its own connection until released.
  defp block(post) do
    parent = self()
    task = Task.async(fn -> unboxed(fn -> locked(post, parent) end) end)
    assert_receive {:blocking, pid, backend}, 5_000
    {task, pid, backend}
  end

  defp locked(post, parent), do: Repo.transaction(fn -> hold(post, parent) end)

  defp hold(post, parent) do
    Repo.query!("SELECT 1 FROM posts WHERE id = $1 FOR UPDATE", [Ecto.UUID.dump!(post.id)])
    %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
    send(parent, {:blocking, self(), backend})
    receive do: (:release -> :ok)
  end

  defp release({task, pid, _backend}) do
    send(pid, :release)
    Task.await(task)
  end

  # Starts the definition write on its own connection and returns once its
  # value rewrite is waiting on the blocker's row lock: a backend blocked by
  # this blocker's, running the sync's statement, so no other test's sync
  # counts.
  defp start({_task, _pid, backend}, fun) do
    task = Task.async(fn -> unboxed(fun) end)
    wait_for_sync!(backend, 50)
    task
  end

  defp wait_for_sync!(_backend, 0), do: flunk("the value sync never reached the blocked row")

  defp wait_for_sync!(backend, tries) do
    %{rows: [[waiting]]} =
      unboxed(fn ->
        Repo.query!(
          """
          SELECT count(*) FROM pg_stat_activity
           WHERE pg_blocking_pids(pid) @> ARRAY[$1::int]
             AND query LIKE '%WITH c AS%FOR UPDATE%'
          """,
          [backend]
        )
      end)

    if waiting > 0 do
      :ok
    else
      Process.sleep(100)
      wait_for_sync!(backend, tries - 1)
    end
  end

  test "a save while a rename's sync runs keeps the renamed value", ctx do
    %{opts: opts, subtitle: subtitle, summary: summary} = ctx
    to = unique("tagline")
    {low, high} = posts!(%{subtitle.name => "Low"}, %{subtitle.name => "High"}, opts)

    blocker = block(low)
    rename = start(blocker, fn -> CMS.update_field_definition(subtitle, %{name: to}, opts) end)

    # The definition has not committed: the sync is part of its transaction.
    assert reload_def(subtitle, opts).name == subtitle.name

    # An edit to another field, built and saved now, on a row the sync has
    # not reached. It reads the definitions as they are, the old ones.
    assert {:ok, _saved} = save(high, %{summary.name => "Edited"}, opts)

    release(blocker)
    assert {:ok, %{name: ^to}} = Task.await(rename, 10_000)

    saved = reload(high, opts)
    assert saved.custom_fields[to] == "High"
    assert saved.custom_fields[summary.name] == "Edited"
    refute Map.has_key?(saved.custom_fields, subtitle.name)
    assert reload(low, opts).custom_fields[to] == "Low"
  end

  test "a save while a reshape's sync runs keeps the value, reshaped", ctx do
    %{opts: opts, summary: summary} = ctx

    terms =
      unboxed(fn ->
        field!(%{name: unique("terms"), field_type: :select, options: ["a", "b"]}, opts)
      end)

    {low, high} = posts!(%{terms.name => "a"}, %{terms.name => "b"}, opts)

    blocker = block(low)
    flip = start(blocker, fn -> CMS.update_field_definition(terms, %{multiple: true}, opts) end)

    assert reload_def(terms, opts).multiple == false

    assert {:ok, _saved} = save(high, %{summary.name => "Edited"}, opts)

    release(blocker)
    assert {:ok, %{multiple: true}} = Task.await(flip, 10_000)

    assert reload(high, opts).custom_fields[terms.name] == ["b"]
    assert reload(low, opts).custom_fields[terms.name] == ["a"]
  end

  test "a save while a delete's purge runs: the key still goes, the save's edit stays", ctx do
    %{opts: opts, subtitle: subtitle, summary: summary} = ctx
    {low, high} = posts!(%{subtitle.name => "Low"}, %{subtitle.name => "High"}, opts)

    blocker = block(low)
    purge = start(blocker, fn -> CMS.destroy_field_definition(subtitle, opts) end)

    # Still there for every other connection until the purge is done.
    assert reload_def(subtitle, opts).name == subtitle.name

    assert {:ok, _saved} = save(high, %{summary.name => "Edited"}, opts)

    release(blocker)
    assert :ok = Task.await(purge, 10_000)

    saved = reload(high, opts)
    refute Map.has_key?(saved.custom_fields, subtitle.name)
    assert saved.custom_fields[summary.name] == "Edited"
    refute Map.has_key?(reload(low, opts).custom_fields, subtitle.name)
  end

  # The sync cannot see this row: it holds nothing under the key. The save
  # shares a lock with it instead (`KilnCMS.CMS.FieldValueLock`, #3875), so it
  # waits and is refused as changed elsewhere; the editor keeps its text.
  test "a first value under the old key, saved meanwhile, is refused", ctx do
    %{opts: opts, subtitle: subtitle} = ctx
    to = unique("tagline")
    {low, high} = posts!(%{subtitle.name => "Low"}, %{}, opts)

    blocker = block(low)
    rename = start(blocker, fn -> CMS.update_field_definition(subtitle, %{name: to}, opts) end)

    save = Task.async(fn -> save(high, %{subtitle.name => "Late"}, opts) end)
    # It waits for the rename rather than storing the value.
    refute Task.yield(save, 500)

    release(blocker)
    assert {:ok, _renamed} = Task.await(rename, 10_000)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Task.await(save, 10_000)

    assert reload(high, opts).custom_fields == %{}
    assert {:ok, _saved} = save(high, %{to => "Late"}, opts)
    assert reload(high, opts).custom_fields == %{to => "Late"}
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
