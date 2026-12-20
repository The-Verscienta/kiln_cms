defmodule KilnCMS.CMS.FieldSyncWriterRaceTest do
  @moduledoc """
  The content writes that take no optimistic lock, interleaved with a field
  rename (#3876): a publish, the four transitions out of `:published`, and the
  three background writers that compare `lock_version` instead.

  Each is built from a struct read before the rename, meets the row while the
  value sync holds it, and goes on once the rename has committed. It must not
  write the map it was built from back over the rewritten one.

  Outside the sandbox (`KilnCMS.Test.FieldSyncRace`). Not `async`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Computed.DailyRefresh
  alias KilnCMS.Repo

  @moduletag :capture_log

  setup do
    opts = setup_org()
    %{opts: opts, subtitle: field!(%{name: unique("subtitle")}, opts), to: unique("tagline")}
  end

  # The row under test is the lower id, which the sync has locked and
  # rewritten; it then waits for the higher one, so `write` finds the row held.
  defp race(ctx, high, write) do
    blocker = block(high)
    rename = hold(blocker, fn -> rename(ctx) end)
    writer = waiting(write)
    release(blocker)
    to = ctx.to
    assert {:ok, %{name: ^to}} = Task.await(rename, 10_000)
    Task.await(writer, 10_000)
  end

  defp rename(ctx), do: CMS.update_field_definition(ctx.subtitle, %{name: ctx.to}, ctx.opts)

  # A computed field added once the records exist, so their stored maps do not
  # hold it yet and any pass over them writes the whole map.
  defp shout!(opts, compute \\ "{{ title }}!"),
    do: field!(%{name: unique("shout"), field_type: :computed, compute: compute}, opts)

  defp assert_moved(post, ctx, value) do
    row = row(post)
    assert row.custom_fields[ctx.to] == value
    refute Map.has_key?(row.custom_fields, ctx.subtitle.name)
    row
  end

  defp schedule!(post, opts) do
    unboxed(fn ->
      CMS.update_post!(post, %{scheduled_at: DateTime.add(DateTime.utc_now(), -60)}, opts)
    end)
  end

  describe ":publish" do
    test "re-derives its computed fields from the row, not from its struct", ctx do
      [low, high] = posts!(List.duplicate(%{ctx.subtitle.name => "Kept"}, 2), ctx.opts)
      shout = shout!(ctx.opts)

      assert {:ok, published} = race(ctx, high, fn -> CMS.publish_post(low, %{}, ctx.opts) end)

      assert published.custom_fields[ctx.to] == "Kept"
      row = assert_moved(low, ctx, "Kept")
      assert row.state == "published"
      assert row.custom_fields[shout.name] == "Race!"
    end

    # Built after the rename committed, from a struct read before it: the
    # definitions are the new ones and only the map is old.
    test "from a struct older than the rename, keeps the renamed value", ctx do
      [post] = posts!([%{ctx.subtitle.name => "Kept"}], ctx.opts)
      shout = shout!(ctx.opts)
      unboxed(fn -> {:ok, _renamed} = rename(ctx) end)

      assert {:ok, _published} = unboxed(fn -> CMS.publish_post(post, %{}, ctx.opts) end)
      assert assert_moved(post, ctx, "Kept").custom_fields[shout.name] == "Race!"
    end

    test "a required field renamed meanwhile is not blank, with no computed field", ctx do
      [low, high] = posts!(List.duplicate(%{ctx.subtitle.name => "Kept"}, 2), ctx.opts)
      unboxed(fn -> CMS.update_field_definition!(ctx.subtitle, %{required: true}, ctx.opts) end)

      assert {:ok, _published} = race(ctx, high, fn -> CMS.publish_post(low, %{}, ctx.opts) end)
      assert assert_moved(low, ctx, "Kept").state == "published"

      # The same from a struct older than a rename that has committed.
      assert {:ok, _published} = unboxed(fn -> CMS.publish_post(high, %{}, ctx.opts) end)
      assert assert_moved(high, ctx, "Kept").state == "published"
    end

    test "an expected_lock_version the rename moved past still refuses", ctx do
      [low, high] = posts!(List.duplicate(%{ctx.subtitle.name => "Kept"}, 2), ctx.opts)
      args = %{expected_lock_version: low.lock_version}

      assert {:error, %{errors: [%KilnCMS.CMS.Errors.PreconditionFailed{}]}} =
               race(ctx, high, fn -> CMS.publish_post(low, args, ctx.opts) end)

      assert assert_moved(low, ctx, "Kept").state == "draft"
    end
  end

  describe ":publish_scheduled" do
    setup ctx do
      [low, high] = posts!(List.duplicate(%{ctx.subtitle.name => "Kept"}, 2), ctx.opts)
      %{low: schedule!(low, ctx.opts), high: high, shout: shout!(ctx.opts)}
    end

    test "re-derives its computed fields from the row", %{low: low} = ctx do
      assert {:ok, _published} =
               race(ctx, ctx.high, fn -> CMS.publish_scheduled_post(low, %{}, ctx.opts) end)

      row = assert_moved(low, ctx, "Kept")
      assert row.state == "published"
      assert row.custom_fields[ctx.shout.name] == "Race!"
    end

    # AshOban reads the row again itself, under its own lock, in a hook ahead
    # of the action's: the write was still built before that.
    test "through the AshOban worker", %{low: low} = ctx do
      job =
        low
        |> AshOban.build_trigger(:publish_scheduled)
        |> Ecto.Changeset.apply_changes()
        |> Map.merge(%{attempt: 1, max_attempts: 1})
        |> Map.update!(:args, &(&1 |> Jason.encode!() |> Jason.decode!()))

      worker = Module.safe_concat([job.worker])

      result = race(ctx, ctx.high, fn -> worker.perform(job) end)
      assert result == :ok or match?({:ok, _}, result)

      row = assert_moved(low, ctx, "Kept")
      assert row.state == "published"
      assert row.custom_fields[ctx.shout.name] == "Race!"
    end

    test "of a record trashed since is refused, and leaves the sync's rewrite", ctx do
      low = ctx.low
      unboxed(fn -> :ok = CMS.destroy_post!(low, ctx.opts) end)

      assert {:error, %{errors: [%StaleRecord{}]}} =
               unboxed(fn ->
                 {:ok, _renamed} = rename(ctx)
                 CMS.publish_scheduled_post(low, %{}, ctx.opts)
               end)

      assert assert_moved(low, ctx, "Kept").state == "draft"
    end
  end

  # A pending draft holds its own map, and the rename moves its recorded base
  # with it. Judged against the struct's older live map, that base reads as a
  # conflict nobody made, and the draft's fields were dropped.
  describe "a held draft" do
    setup ctx do
      posts = posts!(List.duplicate(%{ctx.subtitle.name => "Live"}, 2), ctx.opts)

      [low, high] =
        unboxed(fn ->
          for post <- posts do
            CMS.publish_post!(post, %{}, ctx.opts)

            CMS.save_post_working_copy!(
              CMS.get_post!(post.id, ctx.opts),
              %{fields: %{"custom_fields" => %{ctx.subtitle.name => "Held"}}},
              ctx.opts
            )
          end
        end)

      %{low: low, high: high}
    end

    for {action, state} <- [
          unpublish: "draft",
          archive: "archived",
          unpublish_scheduled: "draft",
          archive_scheduled: "archived"
        ] do
      test "is promoted under the new name by #{inspect(action)}", %{low: low} = ctx do
        low = expiring(low, unquote(action), ctx.opts)
        interface = String.to_existing_atom("#{unquote(action)}_post")

        assert {:ok, _retired} =
                 race(ctx, ctx.high, fn -> apply(CMS, interface, [low, %{}, ctx.opts]) end)

        row = assert_moved(low, ctx, "Held")
        assert row.state == unquote(state)
        assert row.working_fields == %{}
      end
    end

    defp expiring(post, action, opts) when action in [:unpublish_scheduled, :archive_scheduled] do
      expiry = if action == :archive_scheduled, do: :archive, else: :unpublish
      attrs = %{unpublish_at: DateTime.add(DateTime.utc_now(), -60), expiry_action: expiry}
      unboxed(fn -> CMS.update_post!(post, attrs, opts) end)
    end

    defp expiring(post, _action, _opts), do: post
  end

  # With nothing held, a retiring transition writes no custom fields, but it
  # rebuilds the search text from them.
  test "an unpublish with no draft indexes the renamed value", ctx do
    unboxed(fn -> CMS.update_field_definition!(ctx.subtitle, %{searchable: true}, ctx.opts) end)
    [low, high] = posts!(List.duplicate(%{ctx.subtitle.name => "Findme"}, 2), ctx.opts)
    low = unboxed(fn -> CMS.publish_post!(low, %{}, ctx.opts) end)

    assert {:ok, _draft} = race(ctx, high, fn -> CMS.unpublish_post(low, %{}, ctx.opts) end)
    assert assert_moved(low, ctx, "Findme").search_text =~ "Findme"
  end

  # A child's `parent_id` points at its parent's row, and the foreign key check
  # locks that row `FOR KEY SHARE`. A transition waits for other writers of the
  # row, not for those checks: a release holds its rows until it has gone live.
  describe "the row lock a transition takes" do
    setup ctx do
      [draft, live] = posts!(List.duplicate(%{ctx.subtitle.name => "Kept"}, 2), ctx.opts)
      %{draft: draft, live: unboxed(fn -> CMS.publish_post!(live, %{}, ctx.opts) end)}
    end

    for {action, record} <- [publish: :draft, unpublish: :live, archive: :live] do
      test "in #{inspect(action)} lets a foreign key check through, but no writer", ctx do
        post = ctx[unquote(record)]
        parent = self()

        # Stops after the action's own hooks, with the lock taken and before the
        # UPDATE, which would take one of its own.
        {open, _backend} =
          started(fn ->
            post
            |> Ash.Changeset.for_update(unquote(action), %{}, ctx.opts)
            |> Ash.Changeset.before_action(fn changeset ->
              send(parent, {:locked, self()})
              receive do: (:go -> changeset)
            end)
            |> Ash.update()
          end)

        assert_receive {:locked, pid}, 10_000

        probes = for mode <- ["KEY SHARE", "NO KEY UPDATE", "UPDATE"], do: lockable?(post, mode)
        send(pid, :go)
        assert {:ok, _moved} = Task.await(open, 10_000)
        assert probes == [true, false, false]
      end
    end

    test "lets a page move under one an open release publishes", ctx do
      [above, child] =
        unboxed(fn ->
          for _ <- 1..2 do
            slug = "race-#{System.unique_integer([:positive])}"
            CMS.create_page!(%{title: "Race", slug: slug}, ctx.opts)
          end
        end)

      parent = self()

      {open, _backend} =
        started(fn ->
          Repo.transaction(fn ->
            CMS.publish_page!(above, %{}, ctx.opts)
            send(parent, {:locked, self()})
            receive do: (:go -> :ok)
          end)
        end)

      assert_receive {:locked, pid}, 10_000
      move = fn -> CMS.move_page(child, %{parent_id: above.id}, ctx.opts) end
      moving = Task.async(fn -> unboxed(move) end)
      moved = Task.yield(moving, 5_000)
      send(pid, :go)
      Task.await(open, 10_000)
      if is_nil(moved), do: Task.await(moving, 10_000)

      assert {:ok, {:ok, %{parent_id: parent_id}}} = moved
      assert parent_id == above.id
    end
  end

  defp lockable?(post, mode) do
    unboxed(fn ->
      case Repo.query("SELECT 1 FROM posts WHERE id = $1 FOR #{mode} NOWAIT", [
             Ecto.UUID.dump!(post.id)
           ]) do
        {:ok, %{num_rows: 1}} -> true
        {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} -> false
      end
    end)
  end

  # These three filter on the `lock_version` they read (`UnchangedSinceRead`),
  # which the sync moves: they lose, and the next run meets the new row.
  describe "a background writer refuses a row the rename rewrote:" do
    setup ctx do
      media = unboxed(fn -> image!(ctx.opts) end)
      hero = field!(%{name: unique("hero"), field_type: :media}, ctx.opts)
      group = field!(%{name: unique("box"), field_type: :group}, ctx.opts)
      field!(%{content_type: nil, group_of_id: group.id, name: "width"}, ctx.opts)

      fields = %{ctx.subtitle.name => "Kept", hero.name => media.id}
      [low, high] = posts!([fields, fields], ctx.opts)
      %{low: low, high: high, media: media, group: group}
    end

    test ":refresh_computed", %{low: low} = ctx do
      shout = shout!(ctx.opts)
      today = Date.utc_today()

      assert {:error, %{errors: [%StaleRecord{}]}} =
               race(ctx, ctx.high, fn -> DailyRefresh.refresh(low, low.org_id, today) end)

      refute Map.has_key?(assert_moved(low, ctx, "Kept").custom_fields, shout.name)
    end

    test ":resnapshot_media", %{low: low, media: media} = ctx do
      unboxed(fn ->
        Repo.query!("UPDATE media_items SET width = 640, height = 480 WHERE id = $1", [
          Ecto.UUID.dump!(media.id)
        ])
      end)

      assert {:error, %{errors: [%StaleRecord{}]}} =
               race(ctx, ctx.high, fn ->
                 low
                 |> Ash.Changeset.for_update(:resnapshot_media, %{},
                   actor: KilnCMS.Media.system(),
                   tenant: low.org_id
                 )
                 |> Ash.update()
               end)

      assert_moved(low, ctx, "Kept")
    end

    test ":convert_custom_field", %{low: low, group: group} = ctx do
      conversion = %{name: group.name, live: %{"width" => "3"}}

      assert {:error, %{errors: [%StaleRecord{}]}} =
               race(ctx, ctx.high, fn ->
                 low
                 |> Ash.Changeset.for_update(:convert_custom_field, %{},
                   actor: KilnCMS.SystemActor.resolve(:field_conversion),
                   tenant: low.org_id,
                   context: %{convert_custom_field: conversion}
                 )
                 |> Ash.update()
               end)

      refute Map.has_key?(assert_moved(low, ctx, "Kept").custom_fields, group.name)
    end
  end

  defp image!(opts) do
    Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
      org_id: opts[:tenant],
      filename: "#{unique("race")}.png",
      url: "/uploads/#{unique("race")}.png",
      alt: "Race",
      width: 320,
      height: 240
    })
  end
end
