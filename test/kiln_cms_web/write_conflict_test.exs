defmodule KilnCMSWeb.WriteConflictTest do
  @moduledoc """
  A write that loses a race over JSON:API or GraphQL (#4030,
  `KilnCMS.CMS.Changes.ReportWriteConflict`): a `409` / `conflict` when the
  record is still there for the caller to read, and the same not-found as ever
  when it is not. No answer here may tell a caller that a record they cannot
  read exists.
  """
  use KilnCMSWeb.ConnCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.Accounts
  alias KilnCMS.CMS

  @accept "application/vnd.api+json"

  # action, JSON:API path suffix, mutation (`Post` stands for the type), the
  # state it starts from, and what another writer does to the row meanwhile.
  @races [
    {:update, "", "updatePost", "draft", "lock_version = lock_version + 1"},
    {:update, "", "updatePost", "draft", "state = 'published'"},
    {:submit_for_review, "/submit-for-review", "submitPostForReview", "draft",
     "state = 'in_review'"},
    {:return_to_draft, "/return-to-draft", "returnPostToDraft", "in_review", "state = 'draft'"},
    {:publish, "/publish", "publishPost", "draft", "state = 'published'"},
    {:unpublish, "/unpublish", "unpublishPost", "published", "state = 'draft'"}
  ]

  setup do
    admin = user(:admin)
    %{admin: admin, key: mint(admin, :read_write)}
  end

  describe "a live record that changed during the request" do
    for {action, suffix, _mutation, from, set} <- @races do
      test "JSON:API #{action} is a 409 conflict (#{set})", ctx do
        assert_json_conflict(
          :post,
          post!(ctx.admin),
          ctx.key,
          unquote(Macro.escape({action, suffix, from, set}))
        )
      end
    end

    for {action, _suffix, mutation, from, set} <- @races do
      test "GraphQL #{action} is a conflict (#{set})", ctx do
        assert_gql_conflict(
          :post,
          post!(ctx.admin),
          ctx.key,
          unquote(Macro.escape({action, mutation, from, set}))
        )
      end
    end

    # A dynamic type's entries run the same actions from one shared resource,
    # with a private field in the way of the read that decides the answer.
    test "a dynamic type's entry answers the same on both APIs", ctx do
      entry = entry!(ctx.admin)

      assert_json_conflict(:entry, entry, ctx.key, {:update, "", "draft", "state = 'published'"})
      set!(entry, "state = 'draft'")

      assert_gql_conflict(
        :entry,
        entry,
        ctx.key,
        {:publish, "publishPost", "draft", "state = 'published'"}
      )
    end

    test "nothing it would have caused happens", ctx do
      post = post!(ctx.admin)
      race(post, "state = 'published'")

      assert {409, _} = patch(post, "/publish", %{}, ctx.key)
      refute_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"id" => post.id})
      assert %{rows: [[nil, nil]]} = row(post, "published_at, published_version_id")
    end

    test "a tag write is not kept", ctx do
      post = post!(ctx.admin)
      tag = CMS.create_tag!(%{name: "Raced", slug: slug()}, actor: ctx.admin)
      race(post, "lock_version = lock_version + 1")

      assert {409, _} = patch(post, "", %{add_tag_ids: [tag.id]}, ctx.key)

      assert %{rows: []} =
               KilnCMS.Repo.query!("SELECT tag_id FROM taggings WHERE subject_id = $1", [
                 Ecto.UUID.dump!(post.id)
               ])
    end

    test "the same Idempotency-Key runs again: a 409 is not stored", ctx do
      post = post!(ctx.admin)
      race(post, "lock_version = lock_version + 1")
      headers = [{"idempotency-key", "raced-#{post.id}"}]

      assert {409, _} = patch(post, "", %{title: "Late"}, ctx.key, headers)
      assert {200, _} = patch(post, "", %{title: "Late"}, ctx.key, headers)
      assert %{rows: [["Late"]]} = row(post, "title")
    end

    # GraphQL's conflict is a 200, which is stored: a retry needs a new key.
    test "on GraphQL the same Idempotency-Key replays the conflict", ctx do
      post = post!(ctx.admin)
      race(post, "lock_version = lock_version + 1")

      retry = fn key ->
        mutate(post, "updatePost", %{title: "Late"}, ctx.key, :post, [{"idempotency-key", key}])
      end

      assert %{"errors" => [%{"code" => "conflict"}]} = retry.("gql-#{post.id}")
      assert %{"errors" => [%{"code" => "conflict"}]} = retry.("gql-#{post.id}")
      assert %{"errors" => []} = retry.("gql-again-#{post.id}")
    end
  end

  describe "what is not a conflict" do
    # A publish takes no optimistic lock, so a save must not refuse it.
    test "a publish that meets a mere save goes through, on both APIs", ctx do
      post = post!(ctx.admin)
      race(post, "lock_version = lock_version + 1")
      assert {200, _} = patch(post, "/publish", %{}, ctx.key)

      post = post!(ctx.admin)
      race(post, "lock_version = lock_version + 1")

      assert %{"result" => %{"id" => _}, "errors" => []} =
               mutate(post, "publishPost", nil, ctx.key)
    end

    test "a failed precondition stays a 412 / precondition_failed", ctx do
      post = post!(ctx.admin)
      race(post, "lock_version = lock_version + 1")

      assert {412, %{"errors" => [%{"code" => "precondition_failed"}]}} =
               patch(post, "", %{title: "Late"}, ctx.key, [{"if-match", ~s("1-draft")}])

      post = post!(ctx.admin)
      race(post, "lock_version = lock_version + 1")

      assert %{"result" => nil, "errors" => [%{"code" => "precondition_failed"}]} =
               mutate(post, "updatePost", %{title: "Late", expectedLockVersion: 1}, ctx.key)
    end

    # A caller that is not an API still gets the error it matches on.
    test "the same action called in process is still a StaleRecord", ctx do
      post = post!(ctx.admin)
      set!(post, "lock_version = lock_version + 1")

      assert {:error, %Ash.Error.Invalid{errors: [%StaleRecord{} | _]}} =
               CMS.update_post(post, %{title: "Late"}, actor: ctx.admin)
    end
  end

  describe "a record the caller can no longer read is not found" do
    for {action, suffix, mutation, from, set} <- @races do
      test "#{action}: trashed as well as changed (#{set})", ctx do
        set = unquote(set) <> ", archived_at = now()"

        post = post!(ctx.admin, unquote(from))
        race(post, set)
        assert_json_missing(patch(post, unquote(suffix), attrs(unquote(action)), ctx.key))

        post = post!(ctx.admin, unquote(from))
        race(post, set)
        assert_gql_missing(mutate(post, unquote(mutation), input(unquote(action)), ctx.key))
      end
    end

    test "deleted for good meanwhile", ctx do
      post = post!(ctx.admin)
      race(post, fn -> KilnCMS.Repo.query!("DELETE FROM posts WHERE id = $1", [dump(post)]) end)
      assert_json_missing(patch(post, "", %{title: "Late"}, ctx.key))
    end

    # It reads this post only while the post is public and live: posts are
    # outside its editorial read scope, though its edits are not restricted.
    test "an editor whose view of it ended with the change", ctx do
      editor = user(:editor, %{readable_types: ["page"]})
      key = mint(editor, :read_write)

      for set <- [
            "state = 'draft'",
            "lock_version = lock_version + 1, audience = 'members'"
          ] do
        post = post!(ctx.admin, "published")
        race(post, set)
        assert_json_missing(patch(post, "", %{title: "Late"}, key))

        post = post!(ctx.admin, "published")
        race(post, set)
        assert_gql_missing(mutate(post, "updatePost", %{title: "Late"}, key))
      end

      # The control: still readable, so it is told.
      post = post!(ctx.admin, "published")
      race(post, "lock_version = lock_version + 1")
      assert {409, _} = patch(post, "", %{title: "Late"}, key)
    end

    test "a drafts-only key whose own draft moved on", ctx do
      owner = user(:viewer)
      key = mint(owner, :draft_write)

      post = post!(ctx.admin)
      set!(post, "author_id = '#{owner.id}'")
      race(post, "state = 'in_review'")
      assert_json_missing(patch(post, "", %{title: "Late"}, key))

      post = post!(ctx.admin)
      set!(post, "author_id = '#{owner.id}'")
      race(post, "state = 'in_review'")
      assert_gql_missing(mutate(post, "updatePost", %{title: "Late"}, key))

      # The control: still its draft.
      post = post!(ctx.admin)
      set!(post, "author_id = '#{owner.id}'")
      race(post, "lock_version = lock_version + 1")
      assert {409, _} = patch(post, "", %{title: "Late"}, key)
    end

    # No race: the route's own read finds nothing. The body must be the one an
    # id nobody ever used gets.
    test "a draft the caller cannot read answers exactly as an unknown id", ctx do
      draft = post!(ctx.admin)
      unknown = %{draft | id: Ash.UUID.generate()}

      outsider = user(:editor, %{readable_types: ["page"]})

      for bearer <- [
            nil,
            mint(user(:viewer), :read_write),
            mint(user(:viewer), :draft_write),
            mint(outsider, :read_write)
          ] do
        assert anonymized(patch(draft, "", %{title: "Late"}, bearer), draft) ==
                 anonymized(patch(unknown, "", %{title: "Late"}, bearer), unknown)

        assert anonymized(mutate(draft, "updatePost", %{title: "Late"}, bearer), draft) ==
                 anonymized(mutate(unknown, "updatePost", %{title: "Late"}, bearer), unknown)
      end
    end

    # A caller who may read the post but not write it is refused before the
    # race is looked at, and learns nothing about it.
    test "a reader without write access is forbidden, race or not", ctx do
      for bearer <- [
            nil,
            mint(user(:viewer), :read_write),
            mint(user(:editor), :read),
            mint(user(:viewer), :draft_write)
          ] do
        quiet = post!(ctx.admin, "published")
        raced = post!(ctx.admin, "published")

        without = patch(quiet, "", %{title: "Late"}, bearer)
        race(raced, "lock_version = lock_version + 1")
        with_race = patch(raced, "", %{title: "Late"}, bearer)

        assert {403, %{"errors" => [%{"code" => "forbidden"}]}} = with_race
        assert anonymized(with_race, raced) == anonymized(without, quiet)

        without = mutate(quiet, "updatePost", %{title: "Late"}, bearer)
        raced = post!(ctx.admin, "published")
        race(raced, "lock_version = lock_version + 1")
        with_race = mutate(raced, "updatePost", %{title: "Late"}, bearer)

        assert %{"result" => nil, "errors" => [%{"code" => "forbidden"} | _]} = with_race
        assert anonymized(with_race, raced) == anonymized(without, quiet)
      end
    end
  end

  # `If-Match` and `expectedLockVersion` are compared before the race is looked
  # at, and their refusal names the version the record has now (#4030).
  describe "a failed precondition names the current version" do
    test "to a caller who can still read the record, and only then", ctx do
      owner = user(:viewer)
      key = mint(owner, :draft_write)

      for {set, told} <- [
            {"lock_version = lock_version + 1", {2, "draft"}},
            {"state = 'in_review'", {nil, nil}}
          ] do
        post = post!(ctx.admin)
        set!(post, "author_id = '#{owner.id}'")
        race(post, set)

        # The raced value differs from the tag in both.
        assert {412, %{"errors" => [%{"code" => "precondition_failed"} = error]}} =
                 patch(post, "", %{title: "Late"}, key, [{"if-match", ~s("9-draft")}])

        assert {error["meta"]["lock_version"], error["meta"]["state"]} == told
        if told == {nil, nil}, do: refute(error["detail"] =~ "in_review")
      end
    end
  end

  # Without a stop at the miss, a publish gate judges the record the request read
  # and answers for one that is gone.
  test "a publish gate does not answer in place of not-found", ctx do
    # Created before the field is, so they lack its value.
    [control, json, graphql] = for _ <- 1..3, do: post!(ctx.admin)

    CMS.create_field_definition!(
      %{
        content_type: :post,
        name: unique("needed"),
        label: "Needed",
        field_type: :string,
        required: true
      },
      actor: ctx.admin
    )

    assert {400, %{"errors" => [%{"detail" => detail}]}} =
             patch(control, "/publish", %{}, ctx.key)

    assert detail =~ "required"

    race(json, "archived_at = now()")
    assert_json_missing(patch(json, "/publish", %{}, ctx.key))

    race(graphql, "archived_at = now()")
    assert_gql_missing(mutate(graphql, "publishPost", nil, ctx.key))
  end

  # The second caller is one some stored values are kept from, which reads the
  # row again before the race is looked at.
  test "a lost race's not-found is the one an unknown id gets", ctx do
    unknown = %{post!(ctx.admin) | id: Ash.UUID.generate()}
    owner = user(:viewer)

    for bearer <- [ctx.key, mint(owner, :draft_write)] do
      post = post!(ctx.admin)
      set!(post, "author_id = '#{owner.id}'")
      race(post, "archived_at = now()")

      assert anonymized(patch(post, "", %{title: "Late"}, bearer), post) ==
               anonymized(patch(unknown, "", %{title: "Late"}, bearer), unknown)

      post = post!(ctx.admin)
      set!(post, "author_id = '#{owner.id}'")
      race(post, "archived_at = now()")

      assert anonymized(mutate(post, "updatePost", %{title: "Late"}, bearer), post) ==
               anonymized(mutate(unknown, "updatePost", %{title: "Late"}, bearer), unknown)
    end
  end

  # `add<Type>References` and its siblings run the record's `:update` as a
  # single update, not a bulk one.
  describe "the GraphQL reference mutations" do
    setup ctx do
      field = unique("refs")

      CMS.create_field_definition!(
        %{
          content_type: :post,
          name: field,
          label: "Refs",
          field_type: :reference,
          target_type: "page",
          multiple: true
        },
        actor: ctx.admin
      )

      # Live, so that every caller here may connect it.
      page =
        %{title: "Target", slug: slug()}
        |> CMS.create_page!(actor: ctx.admin)
        |> CMS.publish_page!(actor: ctx.admin)

      %{field: field, page: page}
    end

    test "answer a lost race as updatePost does", ctx do
      for call <- [&add_reference/3, &remove_reference/3, &move_reference/3],
          {set, code} <- [
            {"lock_version = lock_version + 1", "conflict"},
            {"state = 'published'", "conflict"},
            {"lock_version = lock_version + 1, archived_at = now()", "not_found"}
          ] do
        post = referencing(ctx)
        race(post, set)

        assert %{"result" => nil, "errors" => [error]} = call.(post, ctx, ctx.key)
        assert error["code"] == code
        assert %{rows: [[fields]]} = row(post, "custom_fields")
        assert fields == post.custom_fields
      end
    end

    test "are not-found once the caller can no longer read the record", ctx do
      owner = user(:viewer)
      key = mint(owner, :draft_write)

      # Trashed as well: some stored values are kept from this key, so the write
      # reads the row again before it is sent.
      for call <- [&add_reference/3, &remove_reference/3, &move_reference/3],
          {set, codes} <- [
            {"lock_version = lock_version + 1", ["conflict"]},
            {"state = 'in_review'", ["not_found"]},
            {"archived_at = now()", ["not_found"]}
          ] do
        post = referencing(ctx)
        set!(post, "author_id = '#{owner.id}'")
        race(post, set)

        assert %{"result" => nil, "errors" => errors} = call.(post, ctx, key)
        assert Enum.map(errors, & &1["code"]) == codes, "#{set}: #{inspect(errors)}"
      end
    end
  end

  defp referencing(ctx) do
    CMS.create_post!(
      %{title: "Raced", slug: slug(), custom_fields: %{ctx.field => [%{"id" => ctx.page.id}]}},
      actor: ctx.admin
    )
  end

  defp add_reference(post, ctx, key),
    do: reference("addPostReferences", ~s(targets: [{id: "#{ctx.page.id}"}]), post, ctx, key)

  defp remove_reference(post, ctx, key),
    do: reference("removePostReferences", ~s(targets: ["#{ctx.page.id}"]), post, ctx, key)

  defp move_reference(post, ctx, key) do
    arguments = ~s(target: "#{ctx.page.id}", position: {start: true})
    reference("movePostReference", arguments, post, ctx, key)
  end

  defp reference(mutation, arguments, post, ctx, key) do
    query = """
    mutation {
      #{mutation}(id: "#{post.id}", field: "#{ctx.field}", #{arguments}) {
        result { id }
        errors { code }
      }
    }
    """

    graphql(query, %{}, key)["data"][mutation]
  end

  # ── Assertions ────────────────────────────────────────────────────────────

  defp assert_json_conflict(type, record, key, {action, suffix, from, set}) do
    set!(record, "state = '#{from}'")
    race(record, set)

    assert {409, %{"errors" => [error]}} = patch(record, suffix, attrs(action), key, [], type)
    assert %{"code" => "conflict", "status" => "409", "title" => "Conflict"} = error
    assert error["detail"] =~ "changed by someone else"
    assert_current(record, error["meta"])
  end

  defp assert_gql_conflict(type, record, key, {action, mutation, from, set}) do
    set!(record, "state = '#{from}'")
    race(record, set)

    assert %{"result" => nil, "errors" => [error]} =
             mutate(record, mutation, input(action), key, type)

    assert %{"code" => "conflict", "fields" => []} = error
    assert error["message"] =~ "changed by someone else"
    vars = if is_binary(error["vars"]), do: Jason.decode!(error["vars"]), else: error["vars"]
    assert_current(record, vars)
  end

  # What the answer reports is the row as the other writer left it, and nothing
  # of the losing write is in it.
  defp assert_current(record, reported) do
    %{rows: [[title, version, state]]} = row(record, "title, lock_version, state")
    assert title == record.title

    assert reported == %{
             "lock_version" => version,
             "state" => state,
             "current_state" => state,
             "etag" => ~s("#{version}-#{state}")
           }
  end

  defp assert_json_missing(answer),
    do: assert({404, %{"errors" => [%{"code" => "not_found"}]}} = answer)

  defp assert_gql_missing(answer),
    do: assert(%{"result" => nil, "errors" => [%{"code" => "not_found"}]} = answer)

  # Error ids are random, and an answer may repeat the id it was asked for.
  defp anonymized(answer, record) do
    answer
    |> inspect(limit: :infinity, printable_limit: :infinity)
    |> String.replace(record.id, "ID")
    |> String.replace(~r/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/, "UUID")
  end

  # ── Requests ──────────────────────────────────────────────────────────────

  defp attrs(:update), do: %{title: "Late"}
  defp attrs(_transition), do: %{}

  defp input(:update), do: %{title: "Late"}
  defp input(_transition), do: nil

  defp patch(record, suffix, attrs, bearer, headers \\ [], type \\ :post) do
    plural = if type == :entry, do: "entries", else: "posts"
    body = %{data: %{type: to_string(type), id: record.id, attributes: attrs}}

    conn =
      [{"accept", @accept}, {"content-type", @accept} | headers]
      |> request(bearer)
      |> dispatch(
        @endpoint,
        :patch,
        "/api/json/#{plural}/#{record.id}#{suffix}",
        Jason.encode!(body)
      )

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  defp mutate(record, mutation, input, bearer, type \\ :post, headers \\ []) do
    mutation = if type == :entry, do: String.replace(mutation, "Post", "Entry"), else: mutation
    input_type = String.capitalize(String.first(mutation)) <> String.slice(mutation, 1..-1//1)

    {declared, passed} =
      if input, do: {", $input: #{input_type}Input!", ", input: $input"}, else: {"", ""}

    query = """
    mutation ($id: ID!#{declared}) {
      #{mutation}(id: $id#{passed}) {
        result { id }
        errors { code message fields vars }
      }
    }
    """

    variables = if input, do: %{id: record.id, input: input}, else: %{id: record.id}
    body = graphql(query, variables, bearer, headers)
    body["data"][mutation] || flunk("no answer: #{inspect(body)}")
  end

  defp graphql(query, variables, bearer, headers \\ []) do
    [{"content-type", "application/json"} | headers]
    |> request(bearer)
    |> post("/gql", Jason.encode!(%{query: query, variables: variables}))
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  defp request(headers, bearer) do
    headers = if bearer, do: [{"authorization", "Bearer #{bearer}"} | headers], else: headers

    Enum.reduce(headers, build_conn(), fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
  end

  # ── Records ───────────────────────────────────────────────────────────────

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "conflict-#{role}-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp mint(owner, access) do
    owner.id
    |> Accounts.mint_api_key!(
      "conflict",
      DateTime.add(DateTime.utc_now(), 1, :day),
      %{access: access},
      actor: user(:admin)
    )
    |> Ash.Resource.get_metadata(:plaintext_api_key)
  end

  defp slug, do: "conflict-#{System.unique_integer([:positive])}"
  defp unique(name), do: "#{name}#{System.unique_integer([:positive])}"

  defp post!(admin, state \\ "draft") do
    post = CMS.create_post!(%{title: "Raced", slug: slug()}, actor: admin)
    if state != "draft", do: set!(post, "state = '#{state}'")
    post
  end

  defp entry!(admin) do
    type =
      CMS.create_type_definition!(
        %{name: "conflict#{System.unique_integer([:positive])}", label: "Conflict"},
        actor: admin
      )

    CMS.create_field_definition!(
      %{
        type_definition_id: type.id,
        name: "secret",
        label: "Secret",
        field_type: :string,
        private: true
      },
      actor: admin
    )

    CMS.create_entry!(
      %{
        title: "Raced",
        slug: slug(),
        type_definition_id: type.id,
        custom_fields: %{"secret" => "kept"}
      },
      actor: admin
    )
  end

  # Raw SQL, written here and never input: nothing of the other writer's own
  # action runs inside the request.
  defp set!(%resource{} = record, set) do
    KilnCMS.Repo.query!("UPDATE #{table(resource)} SET #{set} WHERE id = $1", [dump(record)])
  end

  defp row(%resource{} = record, columns),
    do:
      KilnCMS.Repo.query!("SELECT #{columns} FROM #{table(resource)} WHERE id = $1", [
        dump(record)
      ])

  defp table(resource), do: AshPostgres.DataLayer.Info.table(resource)
  defp dump(record), do: Ecto.UUID.dump!(record.id)

  # Changes the row once the next request has read it, as
  # `KilnCMSWeb.WriteApiTest` does: the request runs in this process, and only
  # its first read of the resource counts.
  defp race(record, set) when is_binary(set), do: race(record, fn -> set!(record, set) end)

  defp race(%resource{}, change) when is_function(change, 0) do
    test_pid = self()
    handler = "conflict-mid-request-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:ash, Ash.Domain.Info.short_name(CMS), :read, :stop],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and metadata.resource == resource and !Process.get(handler) do
          Process.put(handler, true)
          change.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end
end
