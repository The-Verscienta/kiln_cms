defmodule KilnCMS.CMS.UnknownStateAndAudienceTest do
  @moduledoc """
  A content record whose `state` or `audience` a newer release wrote (#3508,
  part D): it loads, it is never public, no reader's audience opens it, no
  trigger or transition moves it, the authoring writes refuse an unknown
  state, and both APIs answer the stored text to staff.

  An unknown audience is also what a record holds after its audience is taken
  out of `config :kiln_cms, :audiences`.
  """
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.GuardedPage
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log

  setup do
    %{
      admin: user!(:admin),
      org: Accounts.get_organization!(Accounts.default_org_id(), authorize?: false)
    }
  end

  defp uniq, do: System.unique_integer([:positive])
  defp unknown, do: NewerReleaseRows.unknown()
  defp unknown_atom, do: %UnknownAtom{value: unknown()}

  defp user!(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "usa-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # A reader: a viewer of the default site holding `audiences` there.
  defp reader!(audiences) do
    user = user!(:viewer)

    membership =
      Ash.Seed.seed!(OrgMembership, %{
        user_id: user.id,
        organization_id: Accounts.default_org_id(),
        role: :viewer
      })

    NewerReleaseRows.audiences!("org_memberships", membership.id, audiences)
    user
  end

  defp page!(admin, attrs, column) do
    page = CMS.create_page!(%{title: "Held", slug: "usa-#{uniq()}"}, actor: admin)
    page = Ash.Seed.update!(page, attrs)
    NewerReleaseRows.triggered_column!("pages", page.id, column)
    CMS.get_page!(page.id, authorize?: false)
  end

  defp published!(admin, column),
    do: page!(admin, %{state: :published, published_at: DateTime.utc_now()}, column)

  defp run!(resource, trigger) do
    assert %{failure: 0, discard: 0} =
             AshOban.schedule_and_run_triggers({resource, trigger},
               drain_queues?: true,
               with_recursion: true,
               with_scheduled: true
             )
  end

  # Whether the unknown-state guard is among the errors of a changeset for
  # `action`, built with no input: other errors (a missing argument) may be
  # there too.
  defp refused_for_state?(resource, type, action, page) do
    record = struct(resource, Map.take(page, [:id, :state, :org_id, :lock_version]))

    changeset =
      case type do
        :update -> Ash.Changeset.for_update(record, action, %{}, authorize?: false)
        :destroy -> Ash.Changeset.for_destroy(record, action, %{}, authorize?: false)
      end

    Enum.any?(changeset.errors, &(Exception.message(&1) =~ "does not know, so the record"))
  end

  defp readable?(page, actor) do
    case CMS.get_page(page.id, actor: actor, not_found_error?: false) do
      {:ok, %{id: _}} -> true
      {:ok, nil} -> false
      {:error, _refused} -> false
    end
  end

  defp by_slug(page, actor, args \\ %{}) do
    CMS.get_published_page_by_slug(page.slug, "en", args, actor: actor, not_found_error?: false)
  end

  defp listed?(page, actor) do
    page.id in Enum.map(CMS.list_published_pages!(actor: actor), & &1.id)
  end

  describe "an unknown state" do
    setup ctx do
      %{page: published!(ctx.admin, "state")}
    end

    test "loads for a page, a post and an entry", ctx do
      assert ctx.page.state == unknown_atom()

      post = CMS.create_post!(%{title: "P", slug: "usa-#{uniq()}"}, actor: ctx.admin)
      NewerReleaseRows.triggered_column!("posts", post.id, "state")
      assert CMS.get_post!(post.id, authorize?: false).state == unknown_atom()

      n = uniq()

      type =
        CMS.create_type_definition!(%{name: "usa#{n}", label: "T", plural_label: "Ts"},
          actor: ctx.admin
        )

      entry =
        Ash.Seed.seed!(
          CMS.Entry,
          %{title: "E", slug: "usa-#{n}", type_definition_id: type.id, org_id: ctx.org.id},
          tenant: ctx.org.id
        )

      NewerReleaseRows.triggered_column!("entries", entry.id, "state")

      assert CMS.get_entry!(entry.id, authorize?: false, tenant: ctx.org.id).state ==
               unknown_atom()
    end

    test "is never public: not to a visitor, a viewer or a member", ctx do
      refute Audiences.public_to_anonymous?(ctx.page)

      for actor <- [nil, user!(:viewer), reader!(["member"])] do
        refute readable?(ctx.page, actor)
        assert {:ok, nil} = by_slug(ctx.page, actor)
        refute listed?(ctx.page, actor)
      end
    end

    test "is not delivered to an admin either, who still reads it in the console", ctx do
      assert {:ok, nil} = by_slug(ctx.page, ctx.admin)
      refute listed?(ctx.page, ctx.admin)
      assert readable?(ctx.page, ctx.admin)
      assert readable?(ctx.page, user!(:editor))
    end

    test "the reporting view's public rule leaves it out", ctx do
      %{rows: [[count]]} =
        KilnCMS.Repo.query!(
          "SELECT count(*)::int FROM pages WHERE id = $1 AND state = 'published'",
          [Ecto.UUID.dump!(ctx.page.id)]
        )

      assert count == 0
    end

    test "no trigger moves it", ctx do
      past = DateTime.add(DateTime.utc_now(), -3600)
      Ash.Seed.update!(ctx.page, %{scheduled_at: past, unpublish_at: past})
      before = NewerReleaseRows.stored_row("pages", ctx.page.id)

      for trigger <- [:publish_scheduled, :unpublish_scheduled, :archive_scheduled] do
        run!(CMS.Page, trigger)
      end

      assert NewerReleaseRows.stored_row("pages", ctx.page.id) == before
    end

    test "no transition leaves it", ctx do
      for transition <- [
            &CMS.publish_page/3,
            &CMS.unpublish_page/3,
            &CMS.archive_page/3,
            &CMS.submit_page_for_review/3,
            &CMS.return_page_to_draft/3,
            &CMS.unarchive_page/3
          ] do
        assert {:error, _refused} = transition.(ctx.page, %{}, actor: ctx.admin)
      end

      assert NewerReleaseRows.stored_row("pages", ctx.page.id)["state"] == unknown()
    end

    test "the authoring writes refuse it, and say why", ctx do
      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.update_page(ctx.page, %{title: "Edited"}, actor: ctx.admin)

      assert Exception.message(error) =~ "this release of Kiln does not know"

      assert {:error, _} =
               CMS.save_page_working_copy(ctx.page, %{fields: %{"title" => "Edited"}},
                 actor: ctx.admin
               )

      assert {:error, _} = CMS.publish_page_changes(ctx.page, %{}, actor: ctx.admin)
      assert {:error, _} = CMS.discard_page_changes(ctx.page, %{}, actor: ctx.admin)
      assert {:error, _} = CMS.mark_page_reviewed(ctx.page, %{}, actor: ctx.admin)

      assert NewerReleaseRows.stored_row("pages", ctx.page.id)["title"] == "Held"
    end

    # The guard refuses every write but the ones it names, so an action added
    # later is refused until someone decides it may run on such a row.
    test "every update and destroy is refused but the named bookkeeping writes", ctx do
      exempt = CMS.Content.unknown_state_writes()

      for resource <- [CMS.Page, CMS.Post, CMS.Entry],
          %{type: type, name: name} <- Ash.Resource.Info.actions(resource),
          type in [:update, :destroy] do
        assert exempt -- Enum.map(Ash.Resource.Info.actions(resource), & &1.name) == []
        refused? = refused_for_state?(resource, type, name, ctx.page)
        assert refused? == name not in exempt, "#{inspect(resource)}.#{name}"
      end
    end

    # An atomic write has no loaded record to look at, so the guard is in the
    # statement (#4084). `to_draft` sets a state this release knows, and must
    # not pass by doing so; the struct claims one, as a stale one would.
    test "the guard's atomic form reads the stored column", ctx do
      known = CMS.create_page!(%{title: "Known", slug: "usa-#{uniq()}"}, actor: ctx.admin)
      known = Ash.Seed.update!(known, %{state: :archived})
      before = NewerReleaseRows.stored_row("pages", ctx.page.id)
      only = fn page -> Ash.Query.do_filter(GuardedPage, id: page.id) end
      atomic = [strategy: :atomic, return_errors?: true]

      assert %{status: :error, errors: [error | _]} =
               Ash.bulk_update(only.(ctx.page), :to_draft, %{title: "Moved"}, atomic)

      assert Exception.message(error) =~ "this release of Kiln does not know"
      assert %{status: :error} = Ash.bulk_destroy(only.(ctx.page), :destroy, %{}, atomic)

      stale = struct(GuardedPage, id: ctx.page.id, title: "Held", state: :draft)
      stale = put_in(stale.__meta__.state, :loaded)

      assert {:error, %Ash.Error.Invalid{}} =
               stale |> Ash.Changeset.for_update(:to_draft, %{title: "Moved"}) |> Ash.update()

      assert NewerReleaseRows.stored_row("pages", ctx.page.id) == before

      assert %{status: :success} =
               Ash.bulk_update(only.(known), :to_draft, %{title: "Moved"}, atomic)

      assert %{"state" => "draft", "title" => "Moved"} =
               NewerReleaseRows.stored_row("pages", known.id)
    end

    # What keeps the above from changing how a content write runs: an action
    # that is not wholly atomic takes the path that loads the record.
    test "no guarded content action runs as one atomic statement", _ctx do
      for resource <- [CMS.Page, CMS.Post, CMS.Entry],
          %{type: type, name: name} <- Ash.Resource.Info.actions(resource),
          type in [:update, :destroy],
          name not in CMS.Content.unknown_state_writes() do
        assert {:not_atomic, _reason} =
                 Ash.Changeset.fully_atomic_changeset(resource, name, %{}, authorize?: false),
               "#{inspect(resource)}.#{name}"
      end
    end

    test "a bulk update and a bulk delete refuse it, and say why", ctx do
      query = Ash.Query.do_filter(CMS.Page, id: ctx.page.id)

      opts = [
        authorize?: false,
        strategy: [:atomic, :atomic_batches, :stream],
        return_errors?: true
      ]

      for result <- [
            Ash.bulk_update(query, :update, %{title: "Edited"}, opts),
            Ash.bulk_destroy(query, :destroy, %{}, opts)
          ] do
        assert %{status: :error, errors: [error | _]} = result
        assert Exception.message(error) =~ "this release of Kiln does not know"
      end

      row = NewerReleaseRows.stored_row("pages", ctx.page.id)
      assert row["title"] == "Held"
      assert row["state"] == unknown()
      assert row["archived_at"] == nil
    end

    test "it can't be trashed, restored or purged by a person", ctx do
      assert {:error, _} = CMS.destroy_page(ctx.page, actor: ctx.admin)
      assert {:error, _} = CMS.purge_page(ctx.page, actor: ctx.admin)
      assert NewerReleaseRows.stored_row("pages", ctx.page.id)["archived_at"] == nil
    end

    test "a bookkeeping write still runs", ctx do
      ctx.page
      |> Ash.Changeset.for_update(:reindex_search_text, %{search_text: "held"}, authorize?: false)
      |> Ash.update!()

      assert NewerReleaseRows.stored_row("pages", ctx.page.id)["search_text"] == "held"
      assert NewerReleaseRows.stored_row("pages", ctx.page.id)["state"] == unknown()
    end

    test "the same writes still work on every state this release knows", ctx do
      for state <- CMS.Content.states() -- [:published] do
        page = CMS.create_page!(%{title: "Known", slug: "usa-#{uniq()}"}, actor: ctx.admin)
        page = Ash.Seed.update!(page, %{state: state})

        assert {:ok, %{title: "Edited"}} =
                 CMS.update_page(page, %{title: "Edited"}, actor: ctx.admin),
               inspect(state)
      end
    end

    test "a filter that names it matches the stored text", ctx do
      assert [%{id: id}] =
               CMS.list_pages!(
                 actor: ctx.admin,
                 query: [filter_input: %{"state" => %{"eq" => unknown()}}]
               )

      assert id == ctx.page.id
    end

    test "a release that holds it fails as a whole, and is not shipped as already down", ctx do
      live = CMS.create_page!(%{title: "Live", slug: "usa-#{uniq()}"}, actor: ctx.admin)
      live = CMS.publish_page!(live, %{}, actor: ctx.admin)
      release = CMS.create_release!(%{name: "R #{uniq()}"}, actor: ctx.admin)

      CMS.add_release_item!(
        %{release_id: release.id, content_type: "page", content_id: live.id, action: :unpublish},
        actor: ctx.admin
      )

      NewerReleaseRows.triggered_column!("pages", live.id, "state")

      release = CMS.start_release!(release, %{}, actor: ctx.admin)
      KilnCMS.CMS.Releases.publish(release)

      assert CMS.get_release!(release.id, authorize?: false).state == :failed
      assert NewerReleaseRows.stored_row("pages", live.id)["state"] == unknown()
    end

    test "the ETag names the stored state", ctx do
      assert KilnCMSWeb.ContentETag.etag(ctx.page) ==
               ~s("#{ctx.page.lock_version}-#{unknown()}")
    end
  end

  describe "an unknown audience" do
    setup ctx do
      %{page: published!(ctx.admin, "audience")}
    end

    test "loads", ctx do
      assert ctx.page.audience == unknown_atom()
      assert ctx.page.state == :published
    end

    test "is not public", ctx do
      refute Audiences.public_to_anonymous?(ctx.page)
      refute readable?(ctx.page, nil)
      assert {:ok, nil} = by_slug(ctx.page, nil)
      refute listed?(ctx.page, nil)
    end

    test "no reader's audience opens it, not even the same stored text", ctx do
      for audiences <- [["member"], [unknown()], ["member", unknown()]] do
        reader = reader!(audiences)

        refute readable?(ctx.page, reader), inspect(audiences)
        assert {:ok, nil} = by_slug(ctx.page, reader), inspect(audiences)
        refute listed?(ctx.page, reader), inspect(audiences)
      end
    end

    test "the delivery read's own audiences argument does not open it", ctx do
      assert {:ok, nil} = by_slug(ctx.page, nil, %{audiences: Audiences.gated()})
      assert {:error, _invalid} = by_slug(ctx.page, nil, %{audiences: [unknown()]})
    end

    # The paywall teaser shows a gated record's title and summary to anyone.
    # An audience this release does not know may be one with no teaser.
    test "has no paywall teaser, by slug or by alias", ctx do
      assert build_conn() |> get("/#{ctx.page.slug}") |> Map.fetch!(:status) == 404

      Ash.Seed.update!(ctx.page, %{path_alias: "/usa-alias-#{uniq()}"})
      aliased = CMS.get_page!(ctx.page.id, authorize?: false)
      assert build_conn() |> get(aliased.path_alias) |> Map.fetch!(:status) == 404
    end

    test "a gated audience this release knows still has its teaser", ctx do
      page = CMS.create_page!(%{title: "Gated", slug: "usa-#{uniq()}"}, actor: ctx.admin)
      page = CMS.update_page!(page, %{audience: :member}, actor: ctx.admin)
      CMS.publish_page!(page, %{}, actor: ctx.admin)

      refute build_conn() |> get("/#{page.slug}") |> Map.fetch!(:status) == 404
    end

    test "staff read it, and expand it as the public sees it", ctx do
      assert readable?(ctx.page, ctx.admin)
      assert readable?(ctx.page, user!(:editor))
      assert KilnCMS.Firing.Engine.host_audiences(ctx.page) == []
    end

    test "an edit keeps it; input naming it is refused; a known one replaces it", ctx do
      edited = CMS.update_page!(ctx.page, %{title: "Edited"}, actor: ctx.admin)
      assert edited.audience == unknown_atom()
      assert NewerReleaseRows.stored_row("pages", ctx.page.id)["audience"] == unknown()

      assert {:error, _} = CMS.update_page(edited, %{audience: unknown()}, actor: ctx.admin)

      assert CMS.update_page!(edited, %{audience: :public}, actor: ctx.admin).audience ==
               :public
    end

    test "the readback of a withdrawal does not take it for public", ctx do
      assert %{kind: :withdraw, public?: false} =
               KilnCMS.Readback.transition(
                 Ash.Changeset.new(ctx.page),
                 %{ctx.page | state: :draft},
                 "unpublished"
               )
    end
  end

  describe "the APIs" do
    setup ctx do
      key =
        ctx.admin.id
        |> Accounts.mint_api_key!("usa", DateTime.add(DateTime.utc_now(), 1, :day), %{},
          actor: ctx.admin
        )
        |> Ash.Resource.get_metadata(:plaintext_api_key)

      %{key: key}
    end

    defp authed(key), do: put_req_header(build_conn(), "authorization", "Bearer #{key}")

    defp json_api(conn, page) do
      conn
      |> put_req_header("accept", "application/vnd.api+json")
      |> get("/api/json/pages?filter[slug]=#{page.slug}")
    end

    test "JSON:API answers the stored text to staff, and nothing to a visitor", ctx do
      for column <- ["state", "audience"] do
        page = published!(ctx.admin, column)

        assert %{"data" => [%{"attributes" => attributes}]} =
                 ctx.key |> authed() |> json_api(page) |> response(200) |> Jason.decode!()

        assert attributes[column] == unknown(), column

        assert %{"data" => []} =
                 build_conn() |> json_api(page) |> response(200) |> Jason.decode!()
      end
    end

    defp graphql(conn, query) do
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/gql", Jason.encode!(%{query: query}))
      |> response(200)
      |> Jason.decode!()
    end

    # #4084. A list, since the by-slug query answers published records only.
    test "GraphQL answers the stored text to staff, and nothing to a visitor", ctx do
      for column <- ["state", "audience"] do
        page = published!(ctx.admin, column)
        query = ~s|{ searchPages(query: "Held") { id state audience } }|

        assert %{"data" => %{"searchPages" => rows}} =
                 body = ctx.key |> authed() |> graphql(query)

        refute body["errors"], inspect(body)
        assert Enum.find(rows, &(&1["id"] == page.id))[column] == unknown(), inspect(body)

        visitor = graphql(build_conn(), query)
        refute page.id in Enum.map(visitor["data"]["searchPages"], & &1["id"]), inspect(visitor)
      end
    end

    test "GraphQL does not serve it by slug", ctx do
      for column <- ["state", "audience"] do
        page = published!(ctx.admin, column)

        conn =
          build_conn()
          |> put_req_header("content-type", "application/json")
          |> post(
            "/gql",
            Jason.encode!(%{
              query: ~s|{ pageBySlug(slug: "#{page.slug}", locale: "en") { id state audience } }|
            })
          )

        body = Jason.decode!(response(conn, 200))
        assert body["data"]["pageBySlug"] == nil, inspect(body)
      end
    end
  end

  test "the workflow states are exactly the state machine's" do
    assert Enum.sort(CMS.Content.states()) ==
             Enum.sort(AshStateMachine.Info.state_machine_all_states(CMS.Page))
  end
end
