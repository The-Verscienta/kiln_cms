defmodule KilnCMSWeb.McpWriteConflictTest do
  @moduledoc """
  A content write over `/mcp` that loses a race (#4070,
  `KilnCMS.CMS.Changes.ReportWriteConflict`): a tool error that says the record
  changed when the key can still read it, and the same "could not be found" as an
  id nobody ever used when it can't. `KilnCMSWeb.WriteConflictTest` is the twin
  for JSON:API and GraphQL.
  """
  use KilnCMSWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import KilnCMSWeb.McpHelpers, only: [call: 3, mint: 2, user: 1]

  alias KilnCMS.CMS

  @conflict "This content was changed by someone else while the request was running, " <>
              "so nothing was written. Read it again and retry."
  @missing "could not be found"

  @types [:page, :post, :entry]

  # verb, the state the record starts from, and what another writer does to the
  # row once the tool has read it.
  @races [
    {:update, "draft", "lock_version = lock_version + 1"},
    {:update, "draft", "state = 'published'"},
    {:submit, "draft", "state = 'in_review'"},
    {:submit, "draft", "state = 'published'"},
    {:save, "published", "lock_version = lock_version + 1"},
    {:save, "published", "state = 'draft'"},
    {:save, "published", "state = 'archived'"}
  ]

  setup do
    admin = user(:admin)
    %{admin: admin, key: mint(admin, :read_write), editor_key: mint(user(:editor), :read_write)}
  end

  describe "a record that changed during the call" do
    for type <- @types, {verb, from, set} <- @races do
      test "#{verb} #{type} is a conflict, and writes nothing (#{set})", ctx do
        type = unquote(type)

        for key <- [ctx.key, ctx.editor_key] do
          record = record!(type, ctx.admin, unquote(from))
          left = race(record, unquote(set))

          assert error(call(key, tool(unquote(verb), type), args(unquote(verb), record))) ==
                   @conflict

          assert row(record) == left.()
        end
      end
    end

    test "the call made again goes through", ctx do
      post = record!(:post, ctx.admin, "draft")
      race(post, "lock_version = lock_version + 1")

      assert error(call(ctx.key, "update_post", args(:update, post))) == @conflict

      assert %{"result" => %{"isError" => false}} =
               call(ctx.key, "update_post", args(:update, post))

      assert %{"title" => "Late"} = row(post)
    end

    test "a held setting is not kept", ctx do
      page = record!(:page, ctx.admin, "published")
      left = race(page, "lock_version = lock_version + 1")

      args = %{id: page.id, input: %{fields: %{seo_title: "Late"}}}
      assert error(call(ctx.key, "save_page_working_copy", args)) == @conflict
      assert row(page) == left.()
    end
  end

  describe "a record the key can't read any more is not found" do
    for type <- @types, {verb, from, set} <- @races do
      test "#{verb} #{type}: trashed as well as changed (#{set})", ctx do
        type = unquote(type)
        record = record!(type, ctx.admin, unquote(from))
        left = race(record, unquote(set) <> ", archived_at = now()")

        assert_missing(ctx.key, unquote(verb), type, record)
        assert row(record) == left.()
      end
    end

    for type <- @types, {verb, from} <- [update: "draft", submit: "draft", save: "published"] do
      test "#{verb} #{type}: only trashed, deleted, or moved to another site", ctx do
        type = unquote(type)
        other = site!()

        for change <- [
              "archived_at = now()",
              "lock_version = lock_version + 1, org_id = '#{other.id}'",
              :delete
            ] do
          record = record!(type, ctx.admin, unquote(from))
          left = race(record, change)

          assert_missing(ctx.key, unquote(verb), type, record)
          assert row(record) == left.()
        end
      end

      test "#{verb} #{type}: another site's record, race or not", ctx do
        type = unquote(type)
        other = site!()
        record = record!(type, ctx.admin, unquote(from))
        set!(record, "org_id = '#{other.id}'")

        assert_missing(ctx.key, unquote(verb), type, record)
      end
    end

    # It reads a post only while the post is public and live, though its edits
    # are not restricted to the types it reads.
    test "save: an editor whose view of the record ended with the change", ctx do
      editor = user(:editor) |> Ash.Seed.update!(%{readable_types: ["page"]})
      key = mint(editor, :read_write)

      for set <- ["state = 'draft'", "lock_version = lock_version + 1, audience = 'members'"] do
        post = record!(:post, ctx.admin, "published")
        left = race(post, set)
        assert_missing(key, :save, :post, post)
        assert row(post) == left.()
      end

      # The control: still readable, so it is told.
      post = record!(:post, ctx.admin, "published")
      race(post, "lock_version = lock_version + 1")
      assert error(call(key, "save_post_working_copy", args(:save, post))) == @conflict
    end

    test "update: a drafts-only key whose own draft moved on", ctx do
      owner = user(:viewer)
      key = mint(owner, :draft_write)

      own = fn ->
        post = record!(:post, ctx.admin, "draft")
        set!(post, "author_id = '#{owner.id}'")
        post
      end

      for set <- ["state = 'in_review'", "archived_at = now()"] do
        post = own.()
        race(post, set)
        assert_missing(key, :update, :post, post)
      end

      post = own.()
      race(post, "lock_version = lock_version + 1")
      assert error(call(key, "update_post", args(:update, post))) == @conflict
    end

    # The stored values kept from this editor are read again before the race is
    # looked at, and the held settings are checked by an `:update` of their own.
    test "a writer some fields are hidden from", ctx do
      name = "secret#{System.unique_integer([:positive])}"

      CMS.create_field_definition!(
        %{content_type: :post, name: name, label: "Secret", field_type: :string, private: true},
        actor: ctx.admin
      )

      editor = user(:editor) |> Ash.Seed.update!(%{field_read_grants: %{"post" => []}})
      key = mint(editor, :read_write)
      fields = %{fields: %{seo_title: "Late", custom_fields: %{}}}

      # What else is wrong with the call is not said beside the not-found.
      wrong = %{seo_title: "Late", slug: "no such slug!", custom_fields: %{nope: "x"}}

      for {verb, from, input} <- [
            {:update, "draft", wrong},
            {:save, "published", %{fields: wrong}},
            {:save, "draft", %{title: "Late"}}
          ] do
        post = record!(:post, ctx.admin, from)
        race(post, "archived_at = now()")
        assert error(call(key, tool(verb, :post), %{id: post.id, input: input})) == @missing
      end

      for {verb, from, input} <- [
            {:update, "draft", %{title: "Late"}},
            {:save, "published", %{title: "Late"}},
            {:save, "published", fields}
          ] do
        for change <- ["archived_at = now()", :delete] do
          post = record!(:post, ctx.admin, from)
          race(post, change)
          assert error(call(key, tool(verb, :post), %{id: post.id, input: input})) == @missing
        end

        post = record!(:post, ctx.admin, from)
        race(post, "lock_version = lock_version + 1")
        assert error(call(key, tool(verb, :post), %{id: post.id, input: input})) == @conflict
      end
    end

    test "with no race, a draft the key can't read answers as an unknown id", ctx do
      outsider = user(:editor) |> Ash.Seed.update!(%{readable_types: ["page"]})
      key = mint(outsider, :read_write)

      for verb <- [:update, :submit, :save] do
        assert_missing(key, verb, :post, record!(:post, ctx.admin, "draft"))
      end

      assert_missing(
        mint(user(:viewer), :draft_write),
        :update,
        :post,
        record!(:post, ctx.admin, "draft")
      )
    end
  end

  describe "what is not a conflict" do
    # The working copy's row filter misses for these with no race at all.
    test "a working copy of a record that is not published names the other tool", ctx do
      for type <- @types, state <- ["draft", "in_review", "archived"] do
        record = record!(type, ctx.admin, state)
        before = row(record)

        text = error(call(ctx.key, tool(:save, type), args(:save, record)))
        assert text =~ "this record is not published"
        assert text =~ "update_*"
        assert row(record) == before
      end
    end

    # It takes no optimistic lock, so a save must not refuse it.
    test "submitting a draft that was just saved goes through", ctx do
      post = record!(:post, ctx.admin, "draft")
      race(post, "lock_version = lock_version + 1, title = 'Saved'")

      assert %{"result" => %{"isError" => false}} =
               call(ctx.key, "submit_post_for_review", args(:submit, post))

      assert %{"state" => "in_review", "title" => "Saved"} = row(post)
    end

    test "submitting a record in the wrong state says which state it is in", ctx do
      for type <- @types, state <- ["in_review", "published"] do
        record = record!(type, ctx.admin, state)

        {response, log} =
          with_log(fn -> call(ctx.key, tool(:submit, type), args(:submit, record)) end)

        assert error(response) =~ ~s(This content is in the "#{state}" state)
        refute log =~ "ToToolError not implemented"
      end
    end

    test "an expected_lock_version that does not match names the current one", ctx do
      for {verb, input} <- [update: %{title: "Late"}, submit: %{}] do
        post = record!(:post, ctx.admin, "draft")
        set!(post, "lock_version = 4")
        before = row(post)

        args = %{id: post.id, input: Map.put(input, :expected_lock_version, 3)}
        text = error(call(ctx.key, tool(verb, :post), args))

        assert text =~ "it is now version 4 (draft)"
        assert row(post) == before
      end
    end

    test "an expected_lock_version on a record that went away is not found", ctx do
      owner = user(:viewer)
      drafts_only = mint(owner, :draft_write)

      for {key, change} <- [
            {ctx.key, "archived_at = now()"},
            {ctx.key, :delete},
            {drafts_only, "state = 'in_review', lock_version = lock_version + 1"}
          ] do
        post = record!(:post, ctx.admin, "draft")
        set!(post, "author_id = '#{owner.id}'")
        race(post, change)

        args = %{id: post.id, input: %{title: "Late", expected_lock_version: 1}}
        assert error(call(key, "update_post", args)) == @missing
      end
    end
  end

  # `KilnCMS.CMS.FieldValueLockRaceTest` races the one that names a field.
  test "a StaleRecord reads as a conflict, and names nothing internal" do
    stale = &AshAi.Tool.Errors.format(Ash.Error.Changes.StaleRecord.exception(&1))

    assert stale.(resource: CMS.Post) == @conflict
    text = stale.(resource: CMS.Post, field: :custom_fields)
    assert text =~ "custom_fields: the custom fields of this content type were being changed"
    refute text =~ "KilnCMS"
  end

  # ── Calls ─────────────────────────────────────────────────────────────────

  defp tool(:update, type), do: "update_#{type}"
  defp tool(:submit, type), do: "submit_#{type}_for_review"
  defp tool(:save, type), do: "save_#{type}_working_copy"

  defp args(:submit, record), do: %{id: record.id, input: %{}}
  defp args(_verb, record), do: %{id: record.id, input: %{title: "Late"}}

  defp error(%{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}), do: text
  defp error(response), do: flunk("not a tool error: #{inspect(response)}")

  # The whole answer is the one an id nobody ever used gets, not only its text.
  defp assert_missing(key, verb, type, record) do
    answer = call(key, tool(verb, type), args(verb, record))
    unknown = call(key, tool(verb, type), args(verb, %{id: Ash.UUID.generate()}))

    assert error(answer) == @missing
    assert answer == unknown
  end

  # ── Records ───────────────────────────────────────────────────────────────

  defp record!(type, admin, state) do
    attrs = %{title: "Raced", slug: "mcp-raced-#{System.unique_integer([:positive])}"}

    record =
      case type do
        :page ->
          CMS.create_page!(attrs, actor: admin)

        :post ->
          CMS.create_post!(attrs, actor: admin)

        :entry ->
          CMS.create_entry!(Map.put(attrs, :type_definition_id, type!(admin)), actor: admin)
      end

    if state != "draft", do: set!(record, "state = '#{state}'")
    record
  end

  defp type!(admin) do
    CMS.create_type_definition!(
      %{name: "mcpraced#{System.unique_integer([:positive])}", label: "Raced"},
      actor: admin
    ).id
  end

  defp site! do
    unique = System.unique_integer([:positive])

    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: "Elsewhere #{unique}",
      slug: "mcp-elsewhere-#{unique}"
    })
  end

  # Raw SQL, written here and never input: nothing of the other writer's own
  # action runs inside the call.
  defp set!(%resource{} = record, set) do
    KilnCMS.Repo.query!("UPDATE #{table(resource)} SET #{set} WHERE id = $1", [dump(record)])
  end

  defp delete!(%resource{} = record) do
    KilnCMS.Repo.query!("DELETE FROM #{table(resource)} WHERE id = $1", [dump(record)])
  end

  # Every column, so that "nothing was written" covers them all.
  defp row(%resource{} = record) do
    "SELECT to_jsonb(r) FROM #{table(resource)} r WHERE id = $1"
    |> KilnCMS.Repo.query!([dump(record)])
    |> Map.fetch!(:rows)
    |> case do
      [[row]] -> row
      [] -> nil
    end
  end

  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp dump(record), do: Ecto.UUID.dump!(record.id)

  # Changes the row once the next call has read it: the call runs in this
  # process, and only its first read of the resource counts. Returns a function
  # that gives the row as the other writer left it.
  defp race(record, :delete), do: race(record, fn -> delete!(record) end)
  defp race(record, set) when is_binary(set), do: race(record, fn -> set!(record, set) end)

  defp race(%resource{} = record, change) when is_function(change, 0) do
    test_pid = self()
    handler = "mcp-conflict-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ash, Ash.Domain.Info.short_name(CMS), :read, :stop],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and metadata.resource == resource and !Process.get(handler) do
          Process.put(handler, {:raced, nil})
          change.()
          Process.put(handler, {:raced, row(record)})
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    fn ->
      assert {:raced, left} = Process.get(handler), "the race never ran"
      left
    end
  end
end
