defmodule KilnCMS.CMS.FieldValueLockRaceTest do
  @moduledoc """
  A content write that stores a **first** value for a custom field, interleaved
  with a rename, reshape or delete of that field (#3875,
  `KilnCMS.CMS.FieldValueLock`). The sync cannot see such a row, so the two meet
  at an advisory lock instead, in either order, and never in a deadlock.

  The sync is held while it waits for `low`'s row, which holds the field; the
  write under test goes to `high`, which does not.

  Outside the sandbox (`KilnCMS.Test.FieldSyncRace`). Not `async`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  require Ash.Query

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FieldValueLock
  alias KilnCMS.Repo

  @moduletag :capture_log

  setup do
    opts = setup_org()
    %{opts: opts, subtitle: field!(%{name: unique("subtitle")}, opts), to: unique("tagline")}
  end

  defp rename(ctx), do: CMS.update_field_definition(ctx.subtitle, %{name: ctx.to}, ctx.opts)

  # The sync first: `write` starts while it runs, waits for it, and goes on
  # once it has committed.
  defp behind(low, sync, write) do
    blocker = block(low)
    syncing = hold(blocker, sync)
    writing = waiting(write)
    release(blocker)
    synced = Task.await(syncing, 10_000)
    assert synced == :ok or match?({:ok, _}, synced)
    Task.await(writing, 10_000)
  end

  # `write` while the sync still runs: it must answer without waiting for it.
  defp beside(low, sync, write) do
    blocker = block(low)
    syncing = hold(blocker, sync)
    written = Task.await(Task.async(fn -> unboxed(write) end), 5_000)
    release(blocker)
    synced = Task.await(syncing, 10_000)
    assert synced == :ok or match?({:ok, _}, synced)
    written
  end

  # The write first: it runs in a transaction held open until the sync waits
  # for its lock.
  defp ahead(sync, write) do
    parent = self()

    {writing, backend} =
      started(fn ->
        Repo.transaction(fn ->
          result = write.()
          send(parent, {:written, self()})
          receive do: (:commit -> result)
        end)
      end)

    assert_receive {:written, pid}, 10_000
    syncing = waiting(sync)

    # Let go of the write only, with the sync queued behind this very backend.
    assert is_integer(backend)
    send(pid, :commit)
    {:ok, written} = Task.await(writing, 10_000)
    synced = Task.await(syncing, 10_000)
    assert synced == :ok or match?({:ok, _}, synced)
    written
  end

  defp save(post, fields, opts, args \\ %{}) do
    post.id
    |> CMS.get_post!(Keyword.take(opts, [:actor, :tenant]))
    |> CMS.update_post(Map.merge(%{custom_fields: fields}, args), opts)
  end

  defp new_post(fields, opts) do
    slug = "race-#{System.unique_integer([:positive])}"
    CMS.create_post(%{title: "New", slug: slug, custom_fields: fields}, opts)
  end

  defp bulk_update(posts, fields, opts) do
    KilnCMS.CMS.Post
    |> Ash.Query.filter(id in ^Enum.map(posts, & &1.id))
    |> Ash.bulk_update(
      :update,
      %{custom_fields: fields},
      [strategy: [:atomic, :stream, :atomic_batches], return_errors?: true] ++ opts
    )
  end

  defp live!(post, opts), do: unboxed(fn -> CMS.publish_post!(post, %{}, opts) end)

  defp draft!(post, fields, opts) do
    unboxed(fn ->
      post.id
      |> CMS.get_post!(opts)
      |> CMS.save_post_working_copy!(%{fields: %{"custom_fields" => fields}}, opts)
    end)
  end

  defp assert_stale(result), do: assert({:error, %{errors: [%StaleRecord{}]}} = result)

  describe "a save of a first value" do
    test "behind a delete, is refused", ctx do
      [low, high] = posts!([%{ctx.subtitle.name => "Low"}, %{}], ctx.opts)

      fn -> CMS.destroy_field_definition(ctx.subtitle, ctx.opts) end
      |> then(&behind(low, &1, fn -> save(high, %{ctx.subtitle.name => "Late"}, ctx.opts) end))
      |> assert_stale()

      assert row(high).custom_fields == %{}
    end

    test "behind a reshape, is refused rather than stored in the old shape", ctx do
      terms =
        field!(%{name: unique("terms"), field_type: :select, options: ["a", "b"]}, ctx.opts)

      [low, high] = posts!([%{terms.name => "a"}, %{}], ctx.opts)

      fn -> CMS.update_field_definition(terms, %{multiple: true}, ctx.opts) end
      |> then(&behind(low, &1, fn -> save(high, %{terms.name => "b"}, ctx.opts) end))
      |> assert_stale()

      assert row(low).custom_fields[terms.name] == ["a"]
      assert row(high).custom_fields == %{}
    end

    test "ahead of a rename, is moved with the rest", ctx do
      [low, high] = posts!([%{ctx.subtitle.name => "Low"}, %{}], ctx.opts)

      assert {:ok, _saved} =
               ahead(fn -> rename(ctx) end, fn ->
                 save(high, %{ctx.subtitle.name => "First"}, ctx.opts)
               end)

      assert row(low).custom_fields == %{ctx.to => "Low"}
      assert row(high).custom_fields == %{ctx.to => "First"}
    end

    test "held in a working copy, is refused", ctx do
      [low, high] = posts!([%{ctx.subtitle.name => "Low"}, %{}], ctx.opts)
      high = live!(high, ctx.opts)

      behind(low, fn -> rename(ctx) end, fn ->
        fields = %{"custom_fields" => %{ctx.subtitle.name => "Held"}}

        high.id
        |> CMS.get_post!(ctx.opts)
        |> CMS.save_post_working_copy(%{fields: fields}, ctx.opts)
      end)
      |> assert_stale()

      assert row(high).working_fields == %{}
    end

    test "for a sub-field, in a group the record already holds, is refused", ctx do
      box = field!(%{name: unique("box"), field_type: :group}, ctx.opts)
      part = %{content_type: nil, group_of_id: box.id}
      width = field!(Map.put(part, :name, "width"), ctx.opts)
      field!(Map.put(part, :name, "height"), ctx.opts)

      [low, high] =
        posts!([%{box.name => %{"width" => "1"}}, %{box.name => %{"height" => "2"}}], ctx.opts)

      behind(
        low,
        fn -> CMS.update_field_definition(width, %{name: "span"}, ctx.opts) end,
        fn -> save(high, %{box.name => %{"height" => "2", "width" => "3"}}, ctx.opts) end
      )
      |> assert_stale()

      assert row(low).custom_fields[box.name] == %{"span" => "1"}
      assert row(high).custom_fields[box.name] == %{"height" => "2"}
    end

    test "gives up after the lock timeout, as changed elsewhere", ctx do
      [low, high] = posts!([%{ctx.subtitle.name => "Low"}, %{}], ctx.opts)
      opts = Keyword.put(ctx.opts, :context, %{field_value_lock_timeout: 200})

      beside(low, fn -> rename(ctx) end, fn ->
        save(high, %{ctx.subtitle.name => "Late"}, opts)
      end)
      |> assert_stale()

      assert row(high).custom_fields == %{}
    end
  end

  # What `PATCH /api/json` and a GraphQL mutation run: a bulk write of one.
  test "an API update of a first value, behind a rename, is refused", ctx do
    [low, high] = posts!([%{ctx.subtitle.name => "Low"}, %{}], ctx.opts)

    result =
      behind(low, fn -> rename(ctx) end, fn ->
        bulk_update([high], %{ctx.subtitle.name => "Late"}, ctx.opts)
      end)

    assert %Ash.BulkResult{status: :error, errors: [error]} = result
    assert Exception.message(error) =~ "stale record"
    assert row(high).custom_fields == %{}
  end

  # Its records share a transaction, so it must not wait with one's row held.
  test "a bulk update of several records is refused at once", ctx do
    [low | rest] = posts!([%{ctx.subtitle.name => "Low"}, %{}, %{}], ctx.opts)

    result =
      beside(low, fn -> rename(ctx) end, fn ->
        bulk_update(rest, %{ctx.subtitle.name => "Late"}, ctx.opts)
      end)

    assert %Ash.BulkResult{status: :error} = result
    for post <- rest, do: assert(row(post).custom_fields == %{})
  end

  describe "a create" do
    test "behind a rename, is refused with a message on the fields", ctx do
      [low] = posts!([%{ctx.subtitle.name => "Low"}], ctx.opts)

      assert {:error, %{errors: [%{field: :custom_fields, message: message}]}} =
               behind(low, fn -> rename(ctx) end, fn ->
                 new_post(%{ctx.subtitle.name => "Late"}, ctx.opts)
               end)

      assert message =~ "Save again"
    end

    test "ahead of a rename, is moved with the rest", ctx do
      posts!([%{ctx.subtitle.name => "Low"}], ctx.opts)

      assert {:ok, created} =
               ahead(fn -> rename(ctx) end, fn ->
                 new_post(%{ctx.subtitle.name => "First"}, ctx.opts)
               end)

      assert row(created).custom_fields == %{ctx.to => "First"}
    end
  end

  describe "a transition" do
    test "publishes without a first computed value whose field is being renamed", ctx do
      shout =
        field!(%{name: unique("shout"), field_type: :computed, compute: "{{ title }}!"}, ctx.opts)

      # `high` predates the field: its stored map does not hold it.
      [low, high] = posts!([%{}, %{}], ctx.opts)

      unboxed(fn ->
        Repo.query!("UPDATE posts SET custom_fields = '{}' WHERE id = $1", [id(high)])
      end)

      assert {:ok, %{state: :published}} =
               beside(
                 low,
                 fn -> CMS.update_field_definition(shout, %{name: ctx.to}, ctx.opts) end,
                 fn -> CMS.publish_post(high, %{}, ctx.opts) end
               )

      assert row(low).custom_fields == %{ctx.to => "Race!"}
      assert row(high).custom_fields == %{}

      # The next save derives it.
      assert {:ok, _saved} = unboxed(fn -> save(high, %{}, ctx.opts) end)
      assert row(high).custom_fields == %{ctx.to => "Race!"}
    end

    test "unpublishes a draft without a default whose field is being renamed", ctx do
      [low, high] = posts!([%{}, %{ctx.subtitle.name => "Live"}], ctx.opts)
      high = live!(high, ctx.opts)
      draft!(high, %{ctx.subtitle.name => "Held"}, ctx.opts)
      tone = field!(%{name: unique("tone"), default: "calm"}, ctx.opts)
      unboxed(fn -> {:ok, _} = save(low, %{tone.name => "loud"}, ctx.opts) end)

      assert {:ok, %{state: :draft}} =
               beside(
                 low,
                 fn -> CMS.update_field_definition(tone, %{name: ctx.to}, ctx.opts) end,
                 fn -> CMS.unpublish_post(high, %{}, ctx.opts) end
               )

      assert row(low).custom_fields == %{ctx.to => "loud"}
      assert row(high).custom_fields == %{ctx.subtitle.name => "Held"}
    end

    test "unpublishes with the default when nothing is being renamed", ctx do
      [post] = posts!([%{ctx.subtitle.name => "Live"}], ctx.opts)
      post = live!(post, ctx.opts)
      draft!(post, %{ctx.subtitle.name => "Held"}, ctx.opts)
      tone = field!(%{name: unique("tone"), default: "calm"}, ctx.opts)

      assert {:ok, _draft} = unboxed(fn -> CMS.unpublish_post(post, %{}, ctx.opts) end)
      assert row(post).custom_fields == %{ctx.subtitle.name => "Held", tone.name => "calm"}
    end
  end

  test "a version restore that brings a value back is refused at once", ctx do
    [low, high] =
      posts!([%{ctx.subtitle.name => "Low"}, %{ctx.subtitle.name => "Old"}], ctx.opts)

    version = unboxed(fn -> latest_version(high, ctx.opts) end)
    unboxed(fn -> {:ok, _} = save(high, %{ctx.subtitle.name => nil}, ctx.opts) end)
    assert row(high).custom_fields == %{}

    beside(low, fn -> rename(ctx) end, fn ->
      high.id
      |> CMS.get_post!(ctx.opts)
      |> CMS.restore_post_version(%{version_id: version}, ctx.opts)
    end)
    |> assert_stale()

    assert row(high).custom_fields == %{}
  end

  describe "no deadlock" do
    setup ctx do
      box = field!(%{name: unique("box"), field_type: :group}, ctx.opts)
      part = %{content_type: nil, group_of_id: box.id}
      width = field!(Map.put(part, :name, "width"), ctx.opts)
      held = %{box.name => %{"width" => "1"}}
      [low, high] = posts!([held, held], ctx.opts)

      %{
        box: box,
        low: low,
        high: high,
        widen: fn -> CMS.update_field_definition(width, %{name: "span"}, ctx.opts) end
      }
    end

    # `expected_lock_version` locks the row before the write. The sync holds
    # the field's lock and wants this row next.
    test "with a save that locks its row for an expected version", ctx do
      args = %{expected_lock_version: ctx.high.lock_version}

      behind(ctx.low, ctx.widen, fn ->
        save(ctx.high, %{ctx.box.name => %{"width" => "9"}}, ctx.opts, args)
      end)
      |> assert_stale()

      assert row(ctx.high).custom_fields[ctx.box.name] == %{"span" => "1"}
    end

    # A release, or any caller's transaction: it holds rows the sync wants, so
    # the second write may not wait for the field's lock.
    test "with two writes in one transaction", ctx do
      beside(ctx.low, ctx.widen, fn ->
        Repo.transaction(fn ->
          high = CMS.get_post!(ctx.high.id, ctx.opts)
          high = CMS.update_post!(high, %{title: "Held"}, ctx.opts)
          fields = %{ctx.box.name => %{"width" => "9"}}
          # Refused, which rolls the whole transaction back.
          CMS.update_post!(high, %{custom_fields: fields}, ctx.opts)
        end)
      end)
      |> then(&assert {:error, %{errors: [%StaleRecord{}]}} = &1)

      assert row(ctx.high).custom_fields[ctx.box.name] == %{"span" => "1"}
    end

    # Three fields renamed by transactions that lock them up front, in either
    # order given.
    test "between two transactions that write several fields", ctx do
      fields = for _ <- 1..3, do: field!(%{name: unique("part")}, ctx.opts)

      1..5
      |> Enum.flat_map(fn _ -> [fields, Enum.reverse(fields)] end)
      |> Task.async_stream(
        fn fields ->
          unboxed(fn ->
            Repo.transaction(fn ->
              :ok = FieldValueLock.lock_fields(fields)
              Process.sleep(10)
            end)
          end)
        end,
        max_concurrency: 4,
        timeout: 20_000
      )
      |> Enum.each(&assert {:ok, {:ok, :ok}} = &1)
    end
  end

  test "saves that introduce the same field do not wait for each other", ctx do
    [one, two] = posts!([%{}, %{}], ctx.opts)
    parent = self()

    {open, _backend} =
      started(fn ->
        Repo.transaction(fn ->
          {:ok, _} = save(one, %{ctx.subtitle.name => "One"}, ctx.opts)
          send(parent, {:open, self()})
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive {:open, pid}, 10_000
    assert {:ok, _} = unboxed(fn -> save(two, %{ctx.subtitle.name => "Two"}, ctx.opts) end)
    send(pid, :commit)
    Task.await(open)
    assert row(one).custom_fields == %{ctx.subtitle.name => "One"}
  end

  test "the lock timeout a save sets is put back before it writes", ctx do
    [post] = posts!([%{}], ctx.opts)

    unboxed(fn ->
      %{rows: [[before]]} = Repo.query!("SHOW lock_timeout")
      parent = self()

      post.id
      |> CMS.get_post!(ctx.opts)
      |> Ash.Changeset.for_update(
        :update,
        %{custom_fields: %{ctx.subtitle.name => "First"}},
        ctx.opts
      )
      |> Ash.Changeset.after_action(fn _changeset, record ->
        send(parent, {:timeout, Repo.query!("SHOW lock_timeout").rows})
        {:ok, record}
      end)
      |> Ash.update!()

      assert_receive {:timeout, [[^before]]}
    end)
  end

  defp id(post), do: Ecto.UUID.dump!(post.id)

  defp latest_version(post, opts) do
    KilnCMS.CMS.Post.Version
    |> Ash.Query.filter(version_source_id == ^post.id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(opts)
    |> Map.fetch!(:id)
  end
end
