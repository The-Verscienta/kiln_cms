defmodule KilnCMSWeb.WriteApiTest do
  @moduledoc """
  Write-capable headless API (#330 — the deliberate reversal of D7). Exercises
  the JSON:API write routes and GraphQL mutations end-to-end: API-key auth and
  the `:read_write` scope, the role gates (editor authors, admin publishes), the
  hard-delete ban, headless block-body writes via `block_tree`, and the re-fire
  that keeps in-place edits of already-published content from going stale.

  Counts/reads are always scoped to records seeded by the test (shared-sandbox
  safety).
  """
  use KilnCMSWeb.ConnCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query

  alias KilnCMS.Accounts
  alias KilnCMS.CMS

  @accept "application/vnd.api+json"
  @password "password123456"

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "write-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # A plaintext `kiln_…` API key owned by `owner`, minted with the given scope.
  defp mint(owner, access) do
    key =
      Accounts.mint_api_key!(
        owner.id,
        "write-api",
        DateTime.add(DateTime.utc_now(), 30, :day),
        %{access: access},
        actor: user(:admin)
      )

    Ash.Resource.get_metadata(key, :plaintext_api_key)
  end

  # A JWT bearer for the non-key (session/headless-login) path.
  defp token(user) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => user.email,
          "password" => @password
        },
        []
      )

    signed_in.__metadata__.token
  end

  defp slug, do: "w-#{System.unique_integer([:positive])}"

  defp current_tags(post_id, admin) do
    post_id
    |> CMS.get_post!(actor: admin, load: [:tags])
    |> Map.fetch!(:tags)
    |> MapSet.new(& &1.id)
  end

  # --- JSON:API request helpers -------------------------------------------

  defp req(method, path, opts) do
    conn =
      build_conn()
      |> put_req_header("accept", @accept)
      |> put_req_header("content-type", @accept)

    conn =
      case opts[:bearer] do
        nil -> conn
        tok -> put_req_header(conn, "authorization", "Bearer #{tok}")
      end

    conn =
      case opts[:body] do
        nil -> dispatch(conn, @endpoint, method, path)
        body -> dispatch(conn, @endpoint, method, path, Jason.encode!(body))
      end

    {conn.status, safe_decode(conn.resp_body)}
  end

  defp safe_decode(""), do: %{}
  defp safe_decode(body), do: Jason.decode!(body)

  defp post_json(path, attrs, opts),
    do:
      req(:post, path, Keyword.put(opts, :body, %{data: %{type: opts[:type], attributes: attrs}}))

  defp patch_json(path, id, attrs, opts) do
    body = %{data: %{type: opts[:type], id: id, attributes: attrs}}
    req(:patch, path, Keyword.put(opts, :body, body))
  end

  # --- GraphQL request helper ---------------------------------------------

  defp gql(query, variables, opts) do
    conn =
      build_conn()
      |> put_req_header("content-type", "application/json")

    conn =
      case opts[:bearer] do
        nil -> conn
        tok -> put_req_header(conn, "authorization", "Bearer #{tok}")
      end

    conn = post(conn, "/gql", Jason.encode!(%{query: query, variables: variables}))
    Jason.decode!(conn.resp_body)
  end

  describe "JSON:API — authentication & write scope" do
    test "a read-only API key is forbidden from creating content" do
      key = mint(user(:editor), :read)
      s = slug()

      assert {status, _body} =
               post_json("/api/json/posts", %{title: "Nope", slug: s}, type: "post", bearer: key)

      assert status == 403
      assert [] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
    end

    test "a :read_write key on an editor account creates a draft, attributed to the owner" do
      owner = user(:editor)
      key = mint(owner, :read_write)
      s = slug()

      assert {201, body} =
               post_json("/api/json/posts", %{title: "Via API", slug: s},
                 type: "post",
                 bearer: key
               )

      assert body["data"]["attributes"]["title"] == "Via API"

      [post] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
      assert post.state == :draft
      assert post.author_id == owner.id
    end

    test "an anonymous write is forbidden (no editor role)" do
      s = slug()
      assert {status, _} = post_json("/api/json/posts", %{title: "Anon", slug: s}, type: "post")
      assert status in [401, 403]
      assert [] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
    end

    test "a JWT-bearer editor (non-key path) can also create" do
      editor = user(:editor)
      s = slug()

      assert {201, _} =
               post_json("/api/json/posts", %{title: "JWT", slug: s},
                 type: "post",
                 bearer: token(editor)
               )

      assert [_] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
    end
  end

  describe "JSON:API — workflow transitions & role gates" do
    setup do
      owner = user(:editor)
      key = mint(owner, :read_write)
      post = CMS.create_post!(%{title: "WF", slug: slug()}, actor: owner)
      %{owner: owner, key: key, post: post}
    end

    test "submit-for-review moves a draft to in_review", %{key: key, post: post} do
      assert {200, _} =
               patch_json("/api/json/posts/#{post.id}/submit-for-review", post.id, %{},
                 type: "post",
                 bearer: key
               )

      assert CMS.get_post!(post.id, actor: user(:admin)).state == :in_review
    end

    test "publish is forbidden to an editor key but allowed to an admin key", %{post: post} do
      # Editor may not publish (admin approval step).
      editor_key = mint(user(:editor), :read_write)

      assert {403, _} =
               patch_json("/api/json/posts/#{post.id}/publish", post.id, %{},
                 type: "post",
                 bearer: editor_key
               )

      # An admin :read_write key can.
      admin_key = mint(user(:admin), :read_write)

      assert {200, _} =
               patch_json("/api/json/posts/#{post.id}/publish", post.id, %{},
                 type: "post",
                 bearer: admin_key
               )

      assert CMS.get_post!(post.id, actor: user(:admin)).state == :published

      assert_enqueued(
        worker: KilnCMS.Firing.FireWorker,
        args: %{"type" => "post", "id" => post.id}
      )
    end

    # #626: only half the approve/return pair was routed, so a headless reviewer
    # could approve content but had to switch to the web editor to send anything
    # back. The action, its state-machine transition and its `OrgAdmin` policy
    # all already existed — it was simply never routed.
    test "return-to-draft sends in-review content back to its author", %{post: post} do
      admin = user(:admin)
      in_review = CMS.submit_post_for_review!(post, %{}, actor: admin)
      assert in_review.state == :in_review

      assert {200, _} =
               patch_json("/api/json/posts/#{post.id}/return-to-draft", post.id, %{},
                 type: "post",
                 bearer: mint(admin, :read_write)
               )

      assert CMS.get_post!(post.id, actor: admin).state == :draft
    end

    test "return-to-draft is forbidden to an editor key", %{post: post} do
      # The gate is `policy action(:return_to_draft)` → `Checks.OrgAdmin`, the
      # same one `publish` has. Routing the action must not re-derive it: an
      # editor may submit for review, not decide the outcome.
      admin = user(:admin)
      _in_review = CMS.submit_post_for_review!(post, %{}, actor: admin)

      assert {403, _} =
               patch_json("/api/json/posts/#{post.id}/return-to-draft", post.id, %{},
                 type: "post",
                 bearer: mint(user(:editor), :read_write)
               )

      assert CMS.get_post!(post.id, actor: admin).state == :in_review
    end

    test "return-to-draft is forbidden to a read-only key, admin or not", %{post: post} do
      # A `:read` key can never mutate content, whatever its owner's role —
      # `Checks.ApiKeyWithoutWriteAccess` runs before the admin bypass.
      admin = user(:admin)
      _in_review = CMS.submit_post_for_review!(post, %{}, actor: admin)

      assert {403, _} =
               patch_json("/api/json/posts/#{post.id}/return-to-draft", post.id, %{},
                 type: "post",
                 bearer: mint(admin, :read)
               )

      assert CMS.get_post!(post.id, actor: admin).state == :in_review
    end

    test "return-to-draft writes no content attributes", %{post: post} do
      # `docs/json-api.md` has always said the workflow routes "carry no
      # attributes". Without `accept []` the action inherits `default_accept`, so
      # a populated `attributes` object would write content here while skipping
      # everything `:update` attaches — the optimistic lock, the slug/alias/SEO
      # validations, the redirect record, search text and embeddings.
      admin = user(:admin)
      _in_review = CMS.submit_post_for_review!(post, %{}, actor: admin)

      {status, _body} =
        patch_json(
          "/api/json/posts/#{post.id}/return-to-draft",
          post.id,
          %{
            title: "Rewritten by the transition",
            slug: "smuggled-#{System.unique_integer([:positive])}"
          },
          type: "post",
          bearer: mint(admin, :read_write)
        )

      reloaded = CMS.get_post!(post.id, actor: admin)

      # Either the write is refused outright or the transition happens and the
      # attributes are ignored — never "200 and the title changed".
      assert status in [200, 400]
      assert reloaded.title == "WF"
      refute reloaded.slug =~ "smuggled"
    end

    test "return-to-draft from the wrong state is a clean 4xx, not a 500", %{post: post} do
      # The case a review client hits constantly: double-tap Return, or return
      # something already returned. The record is still `:draft` here.
      admin = user(:admin)

      {status, _body} =
        patch_json("/api/json/posts/#{post.id}/return-to-draft", post.id, %{},
          type: "post",
          bearer: mint(admin, :read_write)
        )

      assert status in 400..499
      assert CMS.get_post!(post.id, actor: admin).state == :draft
    end

    test "unpublish takes published content back down", %{post: post} do
      admin = user(:admin)
      published = CMS.publish_post!(post, %{}, actor: admin)
      admin_key = mint(admin, :read_write)

      assert {200, _} =
               patch_json("/api/json/posts/#{published.id}/unpublish", published.id, %{},
                 type: "post",
                 bearer: admin_key
               )

      assert CMS.get_post!(published.id, actor: admin).state == :draft
    end

    # #879: the other three routed transitions inherited `default_accept` (17
    # content attributes) just as `:return_to_draft` did before #873 — a
    # populated `attributes` object would write content while skipping the
    # optimistic lock, slug/SEO validations, redirect record, search text and
    # embeddings. Each now carries `accept []`. Same shape as the return-to-draft
    # case above: refused outright, or transitions with the attributes ignored —
    # never "200 and the title changed".
    test "submit-for-review writes no content attributes (#879)", %{key: key, post: post} do
      {status, _} =
        patch_json(
          "/api/json/posts/#{post.id}/submit-for-review",
          post.id,
          %{title: "Smuggled", slug: "smuggled-#{System.unique_integer([:positive])}"},
          type: "post",
          bearer: key
        )

      reloaded = CMS.get_post!(post.id, actor: user(:admin))
      assert status in [200, 400]
      assert reloaded.title == "WF"
      refute reloaded.slug =~ "smuggled"
    end

    test "publish writes no content attributes (#879)", %{post: post} do
      {status, _} =
        patch_json(
          "/api/json/posts/#{post.id}/publish",
          post.id,
          %{title: "Smuggled", slug: "smuggled-#{System.unique_integer([:positive])}"},
          type: "post",
          bearer: mint(user(:admin), :read_write)
        )

      reloaded = CMS.get_post!(post.id, actor: user(:admin))
      assert status in [200, 400]
      assert reloaded.title == "WF"
      refute reloaded.slug =~ "smuggled"
    end

    # Taking content down needs the publish permission (#2134): an editor's
    # `:read_write` key on a site where only admins publish is refused, and the
    # page stays up.
    test "unpublish with an editor's key is forbidden while publishing needs an admin",
         %{post: post} do
      admin = user(:admin)
      published = CMS.publish_post!(post, %{}, actor: admin)

      assert {403, _body} =
               patch_json("/api/json/posts/#{published.id}/unpublish", published.id, %{},
                 type: "post",
                 bearer: mint(user(:editor), :read_write)
               )

      assert CMS.get_post!(published.id, actor: admin).state == :published
    end

    test "unpublish writes no content attributes (#879)", %{post: post} do
      admin = user(:admin)
      published = CMS.publish_post!(post, %{}, actor: admin)

      {status, _} =
        patch_json(
          "/api/json/posts/#{published.id}/unpublish",
          published.id,
          %{title: "Smuggled", slug: "smuggled-#{System.unique_integer([:positive])}"},
          type: "post",
          bearer: mint(admin, :read_write)
        )

      reloaded = CMS.get_post!(published.id, actor: admin)
      assert status in [200, 400]
      assert reloaded.title == "WF"
      refute reloaded.slug =~ "smuggled"
    end
  end

  # #880: a workflow transition on a record in the wrong state (double-tapping
  # "Return", approving what a colleague just approved) raises
  # `AshStateMachine.Errors.NoMatchingTransition`. Without a `ToJsonApiError`
  # impl it fell through to an opaque `something_went_wrong` 400 plus a
  # per-request stacktrace in the logs. It is now a clean 409 the client can act
  # on, and the log line is silenced (the warning fired *because* the protocol
  # was unimplemented).
  describe "JSON:API — wrong-state workflow transitions (#880)" do
    setup do
      admin = user(:admin)
      %{admin: admin, admin_key: mint(admin, :read_write)}
    end

    test "publishing already-published content is a 409, not an opaque fault", ctx do
      published =
        CMS.create_post!(%{title: "WS", slug: slug()}, actor: ctx.admin)
        |> then(&CMS.publish_post!(&1, %{}, actor: ctx.admin))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {409, body} =
                   patch_json("/api/json/posts/#{published.id}/publish", published.id, %{},
                     type: "post",
                     bearer: ctx.admin_key
                   )

          # Default config (compliance/consent/alt-text gates off), so the only
          # error is the transition one. The 409 and the log line below are the
          # two halves of the SAME branch in AshJsonApi — impl present → this
          # structured error; impl absent → warn + something_went_wrong/400 — so
          # asserting the 409+code already proves the fallback wasn't taken.
          assert [error] = body["errors"]
          assert error["code"] == "invalid_state_transition"
          refute error["code"] == "something_went_wrong"
          # The client can tell "already published" from a server fault, and can
          # reconcile off the machine-readable state without parsing the prose.
          assert error["meta"]["current_state"] == "published"
          assert error["detail"] =~ "published"
        end)

      # The per-request stacktrace warning is gone. Scoped to this error type
      # rather than the generic "not implemented" text so a concurrent async
      # test hitting some *other* unimplemented error can't bleed into the refute
      # — with the fix in place nothing logs a NoMatchingTransition at all.
      refute log =~ "NoMatchingTransition"
    end

    test "submit-for-review from in_review is a 409", ctx do
      in_review =
        CMS.create_post!(%{title: "WS2", slug: slug()}, actor: ctx.admin)
        |> then(&CMS.submit_post_for_review!(&1, %{}, actor: ctx.admin))

      assert {409, body} =
               patch_json("/api/json/posts/#{in_review.id}/submit-for-review", in_review.id, %{},
                 type: "post",
                 bearer: ctx.admin_key
               )

      assert [
               %{
                 "code" => "invalid_state_transition",
                 "meta" => %{"current_state" => "in_review"}
               }
             ] =
               body["errors"]
    end

    test "unpublishing a draft is a 409", ctx do
      draft = CMS.create_post!(%{title: "WS3", slug: slug()}, actor: ctx.admin)

      assert {409, body} =
               patch_json("/api/json/posts/#{draft.id}/unpublish", draft.id, %{},
                 type: "post",
                 bearer: ctx.admin_key
               )

      assert [%{"code" => "invalid_state_transition", "meta" => %{"current_state" => "draft"}}] =
               body["errors"]
    end
  end

  # #923: every transition above also carries a CAS filter (#879) — two actors
  # racing the same transition leaves the loser's UPDATE matching no rows,
  # raising `Ash.Error.Changes.StaleRecord` rather than `NoMatchingTransition`
  # (that one fires when the state was already wrong before the request; this
  # one fires when it becomes wrong DURING it). Reproduced deterministically,
  # without real concurrency: mutate the DB row directly out from under an
  # in-memory struct that still shows the old state, then transition from
  # that stale struct — its CAS filter's WHERE clause matches nothing, same
  # as a genuinely concurrent loser's would.
  describe "StaleRecord from a racing transition (#923)" do
    test "raises Ash.Error.Changes.StaleRecord, and the protocol impls translate it to a 409" do
      admin = user(:admin)
      stale = CMS.create_post!(%{title: "Race", slug: slug()}, actor: admin)

      KilnCMS.Repo.update_all(
        from(p in "posts", where: p.id == type(^stale.id, Ecto.UUID)),
        set: [state: "in_review"]
      )

      # `Ash.update!/1` always wraps into `Ash.Error.Invalid` (Splode classes
      # every `class: :invalid` error the same way `StaleRecord` declares
      # itself) — confirmed against `deps/ash`, and it's also exactly the
      # shape AshJsonApi/AshGraphql unwrap before calling the protocol
      # functions below, so asserting on it here matches production's own
      # dispatch, not a narrower shape.
      error =
        try do
          stale
          |> Ash.Changeset.for_update(:submit_for_review, %{}, actor: admin)
          |> Ash.update!()

          flunk("expected the stale CAS filter to raise")
        rescue
          e in Ash.Error.Invalid ->
            assert [%Ash.Error.Changes.StaleRecord{} = stale_record] = e.errors
            stale_record
        end

      assert %AshJsonApi.Error{status_code: 409, code: "invalid_state_transition"} =
               AshJsonApi.ToJsonApiError.to_json_api_error(error)

      assert %{code: "invalid_state_transition", short_message: "invalid state transition"} =
               AshGraphql.Error.to_error(error)
    end
  end

  describe "JSON:API — block-body writes & re-fire" do
    test "block_tree writes the body through the sanitizing union cast" do
      owner = user(:editor)
      key = mint(owner, :read_write)
      s = slug()

      blocks =
        KilnCMS.TypedFixtures.typed_blocks([
          %{"type" => "rich_text", "content" => "<p>Hello body</p>", "order" => 1}
        ])

      assert {201, _} =
               post_json("/api/json/posts", %{title: "Body", slug: s, block_tree: blocks},
                 type: "post",
                 bearer: key
               )

      [post] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
      assert length(post.blocks) == 1
    end

    test "body_markdown writes the body as typed blocks, its raw HTML sanitized" do
      key = mint(user(:editor), :read_write)
      s = slug()

      markdown =
        "## Hello\n\nBody <script>alert(1)</script>text.\n\n![Map](https://img.example.com/m.png)"

      assert {201, _} =
               post_json(
                 "/api/json/posts",
                 %{title: "From Markdown", slug: s, body_markdown: markdown},
                 type: "post",
                 bearer: key
               )

      [post] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])

      assert [
               %Ash.Union{value: %KilnCMS.Blocks.RichText{body: [heading, para]}},
               %Ash.Union{value: %KilnCMS.Blocks.Image{url: "https://img.example.com/m.png"}}
             ] = post.blocks

      assert heading["style"] == "h2"
      assert KilnCMS.Blocks.PortableText.to_plain_text([para]) == "Body text."
    end

    test "block_tree and body_markdown together are refused" do
      key = mint(user(:editor), :read_write)

      assert {400, body} =
               post_json(
                 "/api/json/posts",
                 %{title: "Both", slug: slug(), block_tree: [], body_markdown: "Hi"},
                 type: "post",
                 bearer: key
               )

      assert [%{"detail" => "send either block_tree or body_markdown, not both"}] = body["errors"]
    end

    # `block_tree` is exactly the path the content editor's field filtering
    # never covered: `Kiln.Block.Policy` was enforced only by the LiveView
    # declining to render an admin-only field, so a key-authenticated editor
    # could set one straight through the API (#51).
    test "an editor cannot set an admin-only block field through block_tree" do
      key = mint(user(:editor), :read_write)
      featured = [%{"_type" => "quote", "text" => "Pull me", "featured" => true}]

      assert {status, body} =
               post_json("/api/json/posts", %{title: "Q", slug: slug(), block_tree: featured},
                 type: "post",
                 bearer: key
               )

      # 400/InvalidAttribute rather than 403: the rule is enforced by a change
      # on the write path, so it surfaces as a rejected attribute rather than a
      # policy Forbidden.
      assert status == 400
      assert [%{"source" => %{"pointer" => "/data/attributes/blocks"}} = error] = body["errors"]
      assert error["detail"] =~ "cannot change `featured`"
    end

    test "an admin may set the same admin-only block field" do
      key = mint(user(:admin), :read_write)
      s = slug()
      featured = [%{"_type" => "quote", "text" => "Pull me", "featured" => true}]

      assert {201, _} =
               post_json("/api/json/posts", %{title: "Q", slug: s, block_tree: featured},
                 type: "post",
                 bearer: key
               )

      [post] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
      assert [%Ash.Union{value: %{featured: true}}] = post.blocks
    end

    test "editing already-published content re-fires its artifact" do
      admin = user(:admin)
      admin_key = mint(admin, :read_write)

      published =
        CMS.publish_post!(CMS.create_post!(%{title: "Live", slug: slug()}, actor: admin), %{},
          actor: admin
        )

      # Draining the publish's own firing first would leave only the update's
      # job; instead assert the update enqueues a fresh FireWorker for the id.
      assert {200, _} =
               patch_json(
                 "/api/json/posts/#{published.id}",
                 published.id,
                 %{title: "Live edited"},
                 type: "post",
                 bearer: admin_key
               )

      assert CMS.get_post!(published.id, actor: admin).title == "Live edited"

      assert_enqueued(
        worker: KilnCMS.Firing.FireWorker,
        args: %{"type" => "post", "id" => published.id}
      )
    end

    test "editing a draft does NOT re-fire (draft edits stay silent)" do
      owner = user(:editor)
      key = mint(owner, :read_write)
      draft = CMS.create_post!(%{title: "Draft", slug: slug()}, actor: owner)

      assert {200, _} =
               patch_json("/api/json/posts/#{draft.id}", draft.id, %{title: "Draft edited"},
                 type: "post",
                 bearer: key
               )

      refute_enqueued(
        worker: KilnCMS.Firing.FireWorker,
        args: %{"type" => "post", "id" => draft.id}
      )
    end
  end

  # #521 — `tag_ids` is the complete set, so a partial PATCH detaches by
  # omission. The merge verbs have to be reachable over the wire, not just from
  # the code interface, because the API is where partial writers live.
  describe "JSON:API / GraphQL — tag merge verbs (#521)" do
    setup do
      admin = user(:admin)
      key = mint(admin, :read_write)
      a = CMS.create_tag!(%{name: "a", slug: slug()}, actor: admin)
      b = CMS.create_tag!(%{name: "b", slug: slug()}, actor: admin)
      c = CMS.create_tag!(%{name: "c", slug: slug()}, actor: admin)
      post = CMS.create_post!(%{title: "T", slug: slug(), tag_ids: [a.id, b.id]}, actor: admin)
      %{admin: admin, key: key, a: a, b: b, c: c, post: post}
    end

    defp patch_tags(ctx, attrs) do
      patch_json("/api/json/posts/#{ctx.post.id}", ctx.post.id, attrs,
        type: "post",
        bearer: ctx.key
      )
    end

    test "PATCH with tag_ids alone still replaces (unchanged contract)", ctx do
      assert {200, _} = patch_tags(ctx, %{tag_ids: [ctx.c.id]})
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.c.id])
    end

    test "PATCH with add_tag_ids merges instead of replacing", ctx do
      assert {200, _} = patch_tags(ctx, %{add_tag_ids: [ctx.c.id]})

      assert current_tags(ctx.post.id, ctx.admin) ==
               MapSet.new([ctx.a.id, ctx.b.id, ctx.c.id])
    end

    test "PATCH with remove_tag_ids detaches only what is listed", ctx do
      assert {200, _} = patch_tags(ctx, %{remove_tag_ids: [ctx.a.id]})
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.b.id])
    end

    test "PATCH combining tag_ids with a merge verb is rejected, tags untouched", ctx do
      assert {status, body} = patch_tags(ctx, %{tag_ids: [ctx.c.id], add_tag_ids: [ctx.c.id]})

      assert status == 400
      assert Enum.any?(body["errors"], &(&1["detail"] =~ "cannot be combined"))
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.a.id, ctx.b.id])
    end

    # `"tag_ids": null` is legal JSON that a client serializing its whole model
    # emits without meaning anything by it — and it CLEARS the set. If the guard
    # read null as "absent", this request would 200 and detach a and b, which is
    # the exact #521 data loss reappearing through the fix for it.
    test "PATCH with tag_ids: null alongside a merge verb is rejected", ctx do
      assert {status, body} = patch_tags(ctx, %{tag_ids: nil, add_tag_ids: [ctx.c.id]})

      assert status == 400
      assert Enum.any?(body["errors"], &(&1["detail"] =~ "cannot be combined"))
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.a.id, ctx.b.id])
    end

    # The mirror: a client that fills every attribute in the schema sends empty
    # merge lists on a plain replace, and must not be locked out by them.
    test "PATCH with empty merge lists still takes the replace path", ctx do
      assert {200, _} =
               patch_tags(ctx, %{tag_ids: [ctx.c.id], add_tag_ids: [], remove_tag_ids: []})

      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.c.id])
    end

    # Documented in docs/json-api.md as a 404 rather than a 400 — it is the tag
    # lookup that fails, and the status is worth pinning because it is easy to
    # misread as "the post does not exist".
    test "PATCH with an unknown add_tag_ids id is a 404 and changes nothing", ctx do
      assert {status, _body} = patch_tags(ctx, %{add_tag_ids: [Ash.UUID.generate()]})

      assert status == 404
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.a.id, ctx.b.id])
    end

    test "a read-only key cannot reach the merge verbs", ctx do
      key = mint(user(:editor), :read)

      assert {status, _} =
               patch_json(
                 "/api/json/posts/#{ctx.post.id}",
                 ctx.post.id,
                 %{add_tag_ids: [ctx.c.id]},
                 type: "post",
                 bearer: key
               )

      assert status in [403, 404]
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.a.id, ctx.b.id])
    end

    test "updatePost exposes addTagIds/removeTagIds on the GraphQL input", ctx do
      query = """
      mutation ($id: ID!, $input: UpdatePostInput!) {
        updatePost(id: $id, input: $input) { result { id } errors { message } }
      }
      """

      body =
        gql(query, %{id: ctx.post.id, input: %{addTagIds: [ctx.c.id]}}, bearer: ctx.key)

      assert body["errors"] == nil, inspect(body["errors"])
      assert body["data"]["updatePost"]["errors"] == []

      assert current_tags(ctx.post.id, ctx.admin) ==
               MapSet.new([ctx.a.id, ctx.b.id, ctx.c.id])

      body =
        gql(query, %{id: ctx.post.id, input: %{removeTagIds: [ctx.a.id]}}, bearer: ctx.key)

      assert body["data"]["updatePost"]["errors"] == []
      assert current_tags(ctx.post.id, ctx.admin) == MapSet.new([ctx.b.id, ctx.c.id])
    end
  end

  describe "JSON:API — deletion" do
    test "a read-only key cannot delete" do
      admin = user(:admin)
      post = CMS.create_post!(%{title: "Del", slug: slug()}, actor: admin)
      key = mint(admin, :read)

      assert {403, _} = req(:delete, "/api/json/posts/#{post.id}", bearer: key)
      assert CMS.get_post!(post.id, actor: admin)
    end

    test "an admin :read_write key can soft-delete (reversible)" do
      admin = user(:admin)
      post = CMS.create_post!(%{title: "Del", slug: slug()}, actor: admin)
      key = mint(admin, :read_write)

      assert {status, _} = req(:delete, "/api/json/posts/#{post.id}", bearer: key)
      assert status in [200, 204]

      # Soft-deleted: hidden from the normal read, still present in trash.
      assert [] = CMS.list_posts!(actor: admin, query: [filter: [id: post.id]])
    end

    test "an editor :read_write key cannot delete (role has no delete right)" do
      editor = user(:editor)
      post = CMS.create_post!(%{title: "Del", slug: slug()}, actor: editor)
      key = mint(editor, :read_write)

      assert {403, _} = req(:delete, "/api/json/posts/#{post.id}", bearer: key)
      assert CMS.get_post!(post.id, actor: user(:admin))
    end
  end

  # Regression pins for #2332, not proof of it: these already passed before
  # the fix, because an API write re-reads the record through the trash-
  # filtered read and answers not-found. What #2332 closed is the race
  # between that read and the write, which the domain guard
  # (`KilnCMS.CMS.TrashedRowGuardTest`) covers. These hold the answer an API
  # client sees for a trashed id.
  describe "a trashed post (regression pins, #2332)" do
    setup do
      admin = user(:admin)
      post = CMS.create_post!(%{title: "Trashed", slug: slug()}, actor: admin)
      CMS.destroy_post!(post, actor: admin)
      %{post: post, key: mint(admin, :read_write)}
    end

    # Raw, so the trash's read filter does not hide the row.
    defp post_row(post) do
      %{rows: [row]} =
        KilnCMS.Repo.query!(
          "SELECT title, state, lock_version, updated_at, archived_at FROM posts WHERE id = $1",
          [Ecto.UUID.dump!(post.id)]
        )

      row
    end

    test "PATCH is a 404 and writes nothing", %{post: post, key: key} do
      before = post_row(post)

      assert {404, _} =
               patch_json("/api/json/posts/#{post.id}", post.id, %{title: "Into the trash"},
                 type: "post",
                 bearer: key
               )

      assert post_row(post) == before
    end

    test "PATCH …/publish is a 404 and writes nothing", %{post: post, key: key} do
      before = post_row(post)

      assert {404, _} =
               patch_json("/api/json/posts/#{post.id}/publish", post.id, %{},
                 type: "post",
                 bearer: key
               )

      assert post_row(post) == before
      refute_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"id" => post.id})
    end

    test "GraphQL updatePost answers not-found and writes nothing", %{post: post, key: key} do
      before = post_row(post)

      query = """
      mutation ($id: ID!, $input: UpdatePostInput!) {
        updatePost(id: $id, input: $input) { result { id } errors { message code } }
      }
      """

      body = gql(query, %{id: post.id, input: %{title: "Into the trash"}}, bearer: key)

      assert %{"updatePost" => %{"result" => nil, "errors" => [error | _]}} = body["data"]
      assert error["code"] == "not_found"
      assert post_row(post) == before
    end
  end

  # #2891: `:update_metadata` refuses a trashed row. A media item trashed
  # before the request is a 404, because the route's own read hides it (as
  # for content above). The race this closes is an item trashed between that
  # read and the write. That is a 404 too, not the 409 a `StaleRecord` maps
  # to: JSON:API runs a PATCH as a bulk update, and Ash's stream strategy
  # drops a record whose `UPDATE` matched nothing instead of raising, so the
  # route sees no record. What matters is that nothing is written.
  describe "a media item someone trashed (#2891)" do
    setup do
      admin = user(:admin)
      item = Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{filename: "held.png", url: "/u/#{slug()}"})
      %{admin: admin, item: item, key: mint(user(:editor), :read_write)}
    end

    defp media_row(item) do
      %{rows: [row]} =
        KilnCMS.Repo.query!(
          "SELECT alt, caption, updated_at, archived_at FROM media_items WHERE id = $1",
          [Ecto.UUID.dump!(item.id)]
        )

      row
    end

    defp patch_media(item, key),
      do:
        patch_json("/api/json/media-items/#{item.id}", item.id, %{alt: "Into the trash"},
          type: "media_item",
          bearer: key
        )

    test "PATCH of an item trashed before the request is a 404", ctx do
      CMS.destroy_media_item!(ctx.item, actor: ctx.admin)
      before = media_row(ctx.item)

      assert {404, _} = patch_media(ctx.item, ctx.key)
      assert media_row(ctx.item) == before
    end

    test "PATCH of an item trashed after the request read it is a 404 and writes nothing",
         ctx do
      trash_after_the_request_reads(ctx.item)

      assert {404, %{"errors" => [error]}} = patch_media(ctx.item, ctx.key)
      assert error["code"] == "not_found"

      assert [nil, nil, _updated_at, archived_at] = media_row(ctx.item)
      assert archived_at
    end

    # #3900: a write that carries only tags changes no column, and Ash's bulk
    # path then skipped the filtered `UPDATE` and wrote the tags anyway. Each
    # attribute set below is one that used to change the trashed item's tags.
    test "a PATCH carrying only tags, trashed after the read, is a 404 and writes no tag",
         ctx do
      %{kept: kept, other: other} = tags = tagged(ctx)

      for attributes <- [
            %{add_tag_ids: [other.id]},
            %{remove_tag_ids: [kept.id]},
            %{tag_ids: [other.id]},
            %{tag_ids: []},
            %{tag_ids: nil}
          ] do
        trash_after_the_request_reads(ctx.item)
        before = media_row(ctx.item)

        assert {404, %{"errors" => [%{"code" => "not_found"}]}} =
                 patch_json("/api/json/media-items/#{ctx.item.id}", ctx.item.id, attributes,
                   type: "media_item",
                   bearer: ctx.key
                 ),
               "#{inspect(attributes)} was not refused"

        assert Enum.take(media_row(ctx.item), 3) == Enum.take(before, 3)
        assert tag_ids_of(ctx.item) == [tags.kept.id], "#{inspect(attributes)} wrote tags"
        untrash(ctx.item)
      end
    end

    test "updateMediaItem carrying only tags, trashed after the read, writes no tag", ctx do
      %{kept: kept, other: other} = tagged(ctx)
      trash_after_the_request_reads(ctx.item)

      query = """
      mutation ($id: ID!, $input: UpdateMediaItemInput!) {
        updateMediaItem(id: $id, input: $input) { result { id } errors { code } }
      }
      """

      body = gql(query, %{id: ctx.item.id, input: %{addTagIds: [other.id]}}, bearer: ctx.key)

      assert %{"updateMediaItem" => %{"result" => nil, "errors" => [%{"code" => "not_found"}]}} =
               body["data"]

      assert tag_ids_of(ctx.item) == [kept.id]
    end

    # The control: the same request on a live item tags it.
    test "a PATCH carrying only tags still tags a live item, and stamps updated_at", ctx do
      %{kept: kept, other: other} = tagged(ctx)
      [_, _, updated_at, _] = media_row(ctx.item)

      assert {200, _} =
               patch_json(
                 "/api/json/media-items/#{ctx.item.id}",
                 ctx.item.id,
                 %{add_tag_ids: [other.id]},
                 type: "media_item",
                 bearer: ctx.key
               )

      assert tag_ids_of(ctx.item) == Enum.sort([kept.id, other.id])
      assert [_, _, later, nil] = media_row(ctx.item)
      assert NaiveDateTime.compare(later, updated_at) == :gt
    end

    defp tagged(ctx) do
      [kept, other] =
        for name <- ["Kept", "Other"],
            do: CMS.create_tag!(%{name: name, slug: slug()}, actor: ctx.admin)

      CMS.update_media_item!(ctx.item, %{tag_ids: [kept.id]}, actor: ctx.admin)
      %{kept: kept, other: other}
    end
  end

  # #3900 asked whether content has the media gap above. It doesn't: `:update`
  # carries `optimistic_lock`, which changes `lock_version` on every write, so
  # the filtered `UPDATE` always runs. This pins it.
  test "a tag-only PATCH of a post trashed after the request read it writes no tag" do
    admin = user(:admin)
    post = CMS.create_post!(%{title: "Raced", slug: slug()}, actor: admin)
    tag = CMS.create_tag!(%{name: "Raced", slug: slug()}, actor: admin)
    trash_after_the_request_reads(post)

    assert {status, _} =
             patch_json("/api/json/posts/#{post.id}", post.id, %{add_tag_ids: [tag.id]},
               type: "post",
               bearer: mint(admin, :read_write)
             )

    assert status == 404
    assert tag_ids_of(post) == []

    # The trash did land mid-request, not before or never.
    assert %{rows: [[true]]} =
             KilnCMS.Repo.query!("SELECT archived_at IS NOT NULL FROM posts WHERE id = $1", [
               Ecto.UUID.dump!(post.id)
             ])
  end

  # #3901: ADR 0052 said a content write caught in the race answers a 409.
  # It doesn't: both APIs run an update as a bulk update, and Ash's stream
  # strategy drops a record whose `UPDATE` matched nothing (`StaleRecord`), so
  # the caller is told the record was not found.
  describe "a post that moves between the request's read and its write (#3901)" do
    setup do
      admin = user(:admin)
      post = CMS.create_post!(%{title: "Raced", slug: slug()}, actor: admin)
      %{post: post, key: mint(admin, :read_write)}
    end

    defp raced_row(post) do
      %{rows: [row]} =
        KilnCMS.Repo.query!(
          "SELECT title, state, lock_version, archived_at IS NOT NULL FROM posts WHERE id = $1",
          [Ecto.UUID.dump!(post.id)]
        )

      row
    end

    defp patch_title(post, key),
      do:
        patch_json("/api/json/posts/#{post.id}", post.id, %{title: "Late"},
          type: "post",
          bearer: key
        )

    defp gql_title(post, key) do
      query = """
      mutation ($id: ID!, $input: UpdatePostInput!) {
        updatePost(id: $id, input: $input) { result { id } errors { code } }
      }
      """

      gql(query, %{id: post.id, input: %{title: "Late"}}, bearer: key)["data"]
    end

    test "a title PATCH of one trashed meanwhile is a 404 and writes nothing", ctx do
      trash_after_the_request_reads(ctx.post)

      assert {404, %{"errors" => [%{"code" => "not_found"}]}} = patch_title(ctx.post, ctx.key)
      assert raced_row(ctx.post) == ["Raced", "draft", ctx.post.lock_version, true]
    end

    test "updatePost of one trashed meanwhile is not_found and writes nothing", ctx do
      trash_after_the_request_reads(ctx.post)

      assert %{"updatePost" => %{"result" => nil, "errors" => [%{"code" => "not_found"}]}} =
               gql_title(ctx.post, ctx.key)

      assert raced_row(ctx.post) == ["Raced", "draft", ctx.post.lock_version, true]
    end

    # The post is live all along: only someone else's save landed first. These
    # record what the APIs answer today, not what they should.
    test "a title PATCH of a live one saved meanwhile is a 404 too", ctx do
      save_after_the_request_reads(ctx.post)

      assert {404, %{"errors" => [%{"code" => "not_found"}]}} = patch_title(ctx.post, ctx.key)
      assert raced_row(ctx.post) == ["Raced", "draft", ctx.post.lock_version + 1, false]
    end

    test "updatePost of a live one saved meanwhile is not_found too", ctx do
      save_after_the_request_reads(ctx.post)

      assert %{"updatePost" => %{"result" => nil, "errors" => [%{"code" => "not_found"}]}} =
               gql_title(ctx.post, ctx.key)

      assert raced_row(ctx.post) == ["Raced", "draft", ctx.post.lock_version + 1, false]
    end

    test "a publish of one someone published meanwhile is a 404 too", ctx do
      after_the_request_reads(ctx.post, "state = 'published'")

      assert {404, %{"errors" => [%{"code" => "not_found"}]}} =
               patch_json("/api/json/posts/#{ctx.post.id}/publish", ctx.post.id, %{},
                 type: "post",
                 bearer: ctx.key
               )

      assert raced_row(ctx.post) == ["Raced", "published", ctx.post.lock_version, false]
    end
  end

  # Raw: the join rows themselves, whatever a read would hide.
  defp tag_ids_of(%{id: id}) do
    %{rows: rows} =
      KilnCMS.Repo.query!("SELECT tag_id FROM taggings WHERE subject_id = $1", [
        Ecto.UUID.dump!(id)
      ])

    rows |> Enum.map(fn [tag_id] -> Ecto.UUID.load!(tag_id) end) |> Enum.sort()
  end

  defp untrash(item) do
    KilnCMS.Repo.query!("UPDATE media_items SET archived_at = NULL WHERE id = $1", [
      Ecto.UUID.dump!(item.id)
    ])
  end

  defp trash_after_the_request_reads(item),
    do: after_the_request_reads(item, "archived_at = now()")

  # What a colleague's save leaves behind, as far as the lock can see.
  defp save_after_the_request_reads(item),
    do: after_the_request_reads(item, "lock_version = lock_version + 1")

  # Change the row once the request has read it: JSON:API runs a PATCH as a
  # bulk update that streams the record through `:read`, then writes it. Raw
  # SQL (`set`, written here, never input), so nothing of the trash action runs
  # inside the request. The request runs in this process, and only its first
  # read of the resource counts.
  defp after_the_request_reads(%resource{} = item, set) do
    test_pid = self()
    handler = "change-mid-request-#{System.unique_integer([:positive])}"
    table = AshPostgres.DataLayer.Info.table(resource)

    :telemetry.attach(
      handler,
      [:ash, Ash.Domain.Info.short_name(CMS), :read, :stop],
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid and metadata.resource == resource and
             !Process.get(handler) do
          Process.put(handler, true)

          KilnCMS.Repo.query!("UPDATE #{table} SET #{set} WHERE id = $1", [
            Ecto.UUID.dump!(item.id)
          ])
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  describe "GraphQL mutations" do
    test "createPost with a :read_write editor key creates a draft" do
      owner = user(:editor)
      key = mint(owner, :read_write)
      s = slug()

      query = """
      mutation ($input: CreatePostInput!) {
        createPost(input: $input) { result { id slug } errors { message } }
      }
      """

      body = gql(query, %{input: %{title: "GQL", slug: s}}, bearer: key)
      assert body["data"]["createPost"]["result"]["slug"] == s
      assert body["data"]["createPost"]["errors"] == []

      [post] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
      assert post.state == :draft
      assert post.author_id == owner.id
    end

    test "createPost with a read-only key is not authorized" do
      key = mint(user(:editor), :read)
      s = slug()

      query = """
      mutation ($input: CreatePostInput!) {
        createPost(input: $input) { result { id } errors { message } }
      }
      """

      body = gql(query, %{input: %{title: "No", slug: s}}, bearer: key)

      # No record created; the mutation surfaces an authorization error rather
      # than a result.
      assert is_nil(get_in(body, ["data", "createPost", "result"]))
      assert [] = CMS.list_posts!(actor: user(:admin), query: [filter: [slug: s]])
    end

    test "returnPostToDraft is routed and admin-gated (#626)" do
      admin = user(:admin)
      post = CMS.create_post!(%{title: "GQL return", slug: slug()}, actor: admin)
      _in_review = CMS.submit_post_for_review!(post, %{}, actor: admin)

      query = """
      mutation ($id: ID!) {
        returnPostToDraft(id: $id) { result { id state } errors { message } }
      }
      """

      # An editor key cannot: the `OrgAdmin` gate is the whole point of the
      # action, and it must survive being exposed here.
      #
      # Asserted on the error, not on `result` being nil: a mutation that did not
      # exist would return `%{"errors" => …}` with no `"data"` key at all, so
      # `get_in(…, ["data", …])` is nil either way and proves nothing.
      refused = gql(query, %{id: post.id}, bearer: mint(user(:editor), :read_write))

      assert %{"returnPostToDraft" => %{"result" => nil, "errors" => [_ | _] = errors}} =
               refused["data"]

      assert Enum.any?(errors, &(&1["message"] =~ "forbidden" or &1["message"] =~ "authorized")),
             "expected an authorization error, got #{inspect(errors)}"

      assert CMS.get_post!(post.id, actor: admin).state == :in_review

      body = gql(query, %{id: post.id}, bearer: mint(admin, :read_write))
      assert body["data"]["returnPostToDraft"]["result"]["state"] == "draft"
      assert CMS.get_post!(post.id, actor: admin).state == :draft
    end

    test "publishPost is admin-gated and re-fires on success" do
      admin = user(:admin)
      admin_key = mint(admin, :read_write)
      post = CMS.create_post!(%{title: "GQL pub", slug: slug()}, actor: admin)

      query = """
      mutation ($id: ID!) {
        publishPost(id: $id) { result { id state } errors { message } }
      }
      """

      body = gql(query, %{id: post.id}, bearer: admin_key)
      assert body["data"]["publishPost"]["result"]["state"] == "published"
      assert CMS.get_post!(post.id, actor: admin).state == :published

      assert_enqueued(
        worker: KilnCMS.Firing.FireWorker,
        args: %{"type" => "post", "id" => post.id}
      )
    end

    # #2134: the same gate as `publishPost`. An editor's key on a site where
    # only admins publish cannot take the page down.
    test "unpublishPost is refused to an editor's key while publishing needs an admin" do
      admin = user(:admin)

      published =
        CMS.create_post!(%{title: "GQL unpub", slug: slug()}, actor: admin)
        |> then(&CMS.publish_post!(&1, %{}, actor: admin))

      query = """
      mutation ($id: ID!) {
        unpublishPost(id: $id) { result { id state } errors { message } }
      }
      """

      refused = gql(query, %{id: published.id}, bearer: mint(user(:editor), :read_write))

      assert %{"unpublishPost" => %{"result" => nil, "errors" => [_ | _] = errors}} =
               refused["data"]

      assert Enum.any?(errors, &(&1["message"] =~ "forbidden" or &1["message"] =~ "authorized")),
             "expected an authorization error, got #{inspect(errors)}"

      assert CMS.get_post!(published.id, actor: admin).state == :published

      body = gql(query, %{id: published.id}, bearer: mint(admin, :read_write))
      assert body["data"]["unpublishPost"]["result"]["state"] == "draft"
    end

    test "a wrong-state mutation surfaces invalid_state_transition, not a masked error (#880)" do
      admin = user(:admin)
      admin_key = mint(admin, :read_write)

      published =
        CMS.create_post!(%{title: "GQL WS", slug: slug()}, actor: admin)
        |> then(&CMS.publish_post!(&1, %{}, actor: admin))

      query = """
      mutation ($id: ID!) {
        publishPost(id: $id) { result { id } errors { message code } }
      }
      """

      body = gql(query, %{id: published.id}, bearer: admin_key)

      assert is_nil(get_in(body, ["data", "publishPost", "result"]))
      assert [error] = body["data"]["publishPost"]["errors"]
      assert error["code"] == "invalid_state_transition"
      assert error["message"] =~ "published"
    end
  end
end
