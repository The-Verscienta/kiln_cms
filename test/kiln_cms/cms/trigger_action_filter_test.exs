defmodule KilnCMS.CMS.TriggerActionFilterTest do
  @moduledoc """
  ADR 0074 (#3132): the action a trigger runs filters its write on the
  trigger's `where`, so a record that changed after AshOban's worker read it is
  left alone.

  The nightly purge ran `:purge`, which checks only that the row is trashed: a
  record restored and trashed again as the job ran was deleted for good with
  its whole retention window ahead of it. The untitled sweep ran `:destroy`,
  which trashes any live row: a draft edited or published as the job ran went
  to the trash.
  """
  use KilnCMS.DataCase, async: true

  use Oban.Testing, repo: KilnCMS.Repo

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS
  alias KilnCMS.Firing.PointInTime
  alias KilnCMS.PostureFixtures
  alias KilnCMS.SystemActorGrants

  @kinds [:page, :post, :entry]

  defp content_resources do
    :kiln_cms
    |> Application.fetch_env!(:ash_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.uniq()
    |> Enum.filter(&SystemActorGrants.content_type?/1)
  end

  defp resource(:page), do: CMS.Page
  defp resource(:post), do: CMS.Post
  defp resource(:entry), do: CMS.Entry

  # The domain's interface for `kind`: `call(:page, "restore", [page, opts])`.
  defp call(kind, verb, args, bang \\ ""), do: apply(CMS, :"#{verb}_#{kind}#{bang}", args)

  defp slug, do: "taf-#{System.unique_integer([:positive])}"
  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days, :day)
  defp admin, do: PostureFixtures.user(:admin)

  defp seed(kind, attrs) do
    Ash.Seed.seed!(resource(kind), Map.merge(type_attrs(kind), Map.put(attrs, :slug, slug())))
  end

  defp type_attrs(:entry) do
    type =
      CMS.create_type_definition!(
        %{name: "taf#{System.unique_integer([:positive])}", label: "Raced"},
        actor: admin()
      )

    %{type_definition_id: type.id}
  end

  defp type_attrs(_kind), do: %{}

  defp old_trash(kind),
    do: seed(kind, %{title: "Old trash", state: :draft, archived_at: days_ago(31)})

  defp scaffold(kind),
    do: seed(kind, %{title: "Untitled #{kind}", state: :draft, updated_at: days_ago(30)})

  # The row as stored, trashed or not; `nil` once hard-deleted.
  defp row(kind, id) do
    call(kind, "get", [id, [authorize?: false, not_found_error?: false]], "!") ||
      Enum.find(trashed(kind), &(&1.id == id))
  end

  defp trashed(:page), do: CMS.list_trashed_pages!(authorize?: false)
  defp trashed(:post), do: CMS.list_trashed_posts!(authorize?: false)
  defp trashed(:entry), do: CMS.list_trashed_entries!(authorize?: false)

  defp endpoint!(kind_events) do
    CMS.create_webhook_endpoint!(%{url: "https://example.test/hook", events: kind_events},
      actor: admin()
    )
  end

  # Runs `trigger`'s scheduler and worker inline, with `interleave` called once
  # between the worker's read of the record and the action's hooks. A soft
  # destroy runs as an update, so both spans are watched. Fails if the
  # interleave never ran: the race would not have been one.
  defp race(kind, trigger, action, interleave) do
    id = "taf-race-#{System.unique_integer([:positive])}"
    domain = Ash.Domain.Info.short_name(CMS)

    :ok =
      :telemetry.attach_many(
        id,
        [[:ash, domain, :update, :start], [:ash, domain, :destroy, :start]],
        &__MODULE__.interleave/4,
        %{pid: self(), action: action, interleave: interleave, id: id}
      )

    result =
      try do
        run(kind, trigger)
      after
        :telemetry.detach(id)
      end

    assert Process.get(id), "#{action} never started, so nothing was raced"
    result
  end

  @doc false
  # Telemetry handlers are global: act only in the test's own process, once.
  def interleave(_event, _measurements, %{action: action}, %{action: action} = config) do
    if self() == config.pid and not Process.get(config.id, false) do
      Process.put(config.id, true)
      config.interleave.()
    end
  end

  def interleave(_event, _measurements, _metadata, _config), do: :ok

  defp run(kind, trigger) do
    AshOban.schedule_and_run_triggers({resource(kind), trigger},
      drain_queues?: true,
      with_recursion: true,
      with_scheduled: true
    )
  end

  describe "every content trigger" do
    test "runs an action that filters on the trigger's where" do
      resources = content_resources()
      for kind <- @kinds, do: assert(resource(kind) in resources)

      for resource <- resources, trigger <- AshOban.Info.oban_triggers(resource) do
        action = Ash.Resource.Info.action(resource, trigger.action)

        filters =
          for %{change: {Ash.Resource.Change.Filter, opts}} <- action.changes,
              do: inspect(opts[:filter])

        assert inspect(trigger.where) in filters,
               "#{inspect(resource)}'s trigger #{trigger.name} runs #{action.name}, which " <>
                 "does not filter on the trigger's `where` (ADR 0074)"
      end
    end

    test "purge_expired is a hard delete and sweep_untitled a soft one" do
      for resource <- content_resources() do
        assert %{soft?: false} = Ash.Resource.Info.action(resource, :purge_expired)
        assert %{soft?: true, accept: []} = Ash.Resource.Info.action(resource, :sweep_untitled)
      end
    end
  end

  for kind <- @kinds do
    describe "the nightly purge of a #{kind}" do
      @kind kind

      test "deletes one still past the window" do
        old = old_trash(@kind)
        assert %{failure: 0, cancelled: 0} = run(@kind, :purge_trashed)
        assert row(@kind, old.id) == nil
      end

      test "leaves one restored and trashed again as the job ran" do
        old = old_trash(@kind)
        actor = admin()

        result =
          race(@kind, :purge_trashed, :purge_expired, fn ->
            {:ok, live} = call(@kind, "restore", [old, [actor: actor]])
            :ok = call(@kind, "destroy", [live, [actor: actor]])
          end)

        assert %{cancelled: 1, failure: 0} = result
        assert %{archived_at: %DateTime{} = trashed_at} = row(@kind, old.id)
        assert DateTime.diff(DateTime.utc_now(), trashed_at, :hour) == 0
      end

      # A control: the worker's locked re-read sees this one without the filter.
      test "leaves one restored as the job ran" do
        old = old_trash(@kind)

        result =
          race(@kind, :purge_trashed, :purge_expired, fn ->
            {:ok, _} = call(@kind, "restore", [old, [actor: admin()]])
          end)

        assert %{cancelled: 1, failure: 0} = result
        assert %{archived_at: nil} = row(@kind, old.id)
      end

      test "refuses a direct call inside the window, which :purge does not" do
        recent = seed(@kind, %{title: "Recent", state: :draft, archived_at: days_ago(5)})
        actor = admin()

        assert {:error, %Ash.Error.Invalid{errors: [%StaleRecord{}]}} =
                 call(@kind, "purge_expired", [recent, [actor: actor]])

        assert row(@kind, recent.id)
        assert :ok = call(@kind, "purge", [recent, [actor: actor]])
        assert row(@kind, recent.id) == nil
      end
    end

    describe "the untitled sweep of a #{kind}" do
      @kind kind

      test "trashes a scaffold still untouched, restorably" do
        draft = scaffold(@kind)
        assert %{failure: 0, cancelled: 0} = run(@kind, :sweep_untitled)

        assert %{archived_at: %DateTime{}} = swept = row(@kind, draft.id)
        assert {:ok, %{archived_at: nil}} = call(@kind, "restore", [swept, [actor: admin()]])
      end

      for {name, attrs} <- [
            {"retitled", %{title: "A real title"}},
            {"given a body", %{block_tree: [%{"_type" => "heading", "text" => "Words"}]}},
            {"saved under the same title", %{seo_description: "Touched"}}
          ] do
        test "leaves one #{name} as the job ran" do
          draft = scaffold(@kind)
          endpoint!(["#{@kind}.deleted"])

          result =
            race(@kind, :sweep_untitled, :sweep_untitled, fn ->
              {:ok, _} =
                call(@kind, "update", [draft, unquote(Macro.escape(attrs)), [actor: admin()]])
            end)

          assert %{cancelled: 1, failure: 0} = result
          assert %{archived_at: nil} = row(@kind, draft.id)
          refute_enqueued(worker: KilnCMS.Webhooks.DeliveryWorker)
        end
      end

      test "leaves one published as the job ran, artifacts and all" do
        draft = scaffold(@kind)

        result =
          race(@kind, :sweep_untitled, :sweep_untitled, fn ->
            {:ok, _} = call(@kind, "publish", [draft, %{}, [actor: admin()]])
          end)

        assert %{cancelled: 1, failure: 0} = result
        assert %{archived_at: nil, state: :published} = row(@kind, draft.id)
      end

      test "refuses a direct call on a draft with a title, which :destroy does not" do
        draft = seed(@kind, %{title: "Mine", state: :draft, updated_at: days_ago(30)})
        actor = admin()

        assert {:error, %Ash.Error.Invalid{errors: [%StaleRecord{}]}} =
                 call(@kind, "sweep_untitled", [draft, [actor: actor]])

        assert %{archived_at: nil} = row(@kind, draft.id)
        assert :ok = call(@kind, "destroy", [draft, [actor: actor]])
      end
    end
  end

  test "a sweep still sends the deleted webhook" do
    endpoint!(["page.deleted"])
    scaffold(:page)
    run(:page, :sweep_untitled)
    assert [_one] = all_enqueued(worker: KilnCMS.Webhooks.DeliveryWorker)
  end

  # History reads a trashing off the version's action name.
  test "history counts a sweep as a trashing" do
    draft = scaffold(:post)
    run(:post, :sweep_untitled)

    versions = CMS.list_post_versions!(authorize?: false)

    assert %{version_action_type: :destroy, version_action_name: :sweep_untitled} =
             Enum.find(versions, &(&1.version_source_id == draft.id))

    assert :sweep_untitled in PointInTime.trash_actions()
    assert PointInTime.trash_actions() -- PointInTime.withdraw_actions() == []
  end

  describe "who may run the two actions by hand" do
    test "an admin, and no editor or viewer" do
      for {kind, action, record} <- subjects() do
        assert Ash.can?({record, action}, admin()), "admin refused #{action} on #{kind}"

        for role <- [:editor, :viewer] do
          refute Ash.can?({record, action}, PostureFixtures.user(role)),
                 "#{role} may run #{action} on #{kind}"
        end

        refute Ash.can?({record, action}, nil), "anonymous may run #{action} on #{kind}"
      end
    end

    # An admin's `:read_write` key may run `:destroy`, so for the sweep only the
    # key policy above the admin bypass stops it.
    test "no API key, whatever its scope, even an admin's" do
      for access <- [:read, :read_write, :draft_write] do
        actor = promoted_key_actor(access)

        for {kind, action, record} <- subjects() do
          refute Ash.can?({record, action}, actor),
                 "an admin's #{access} key may run #{action} on #{kind}"
        end
      end
    end

    test "no public API routes either" do
      for resource <- content_resources(), name <- [:purge_expired, :sweep_untitled] do
        refute name in Enum.map(AshJsonApi.Resource.Info.routes(resource), & &1.action)
        refute name in Enum.map(AshGraphql.Resource.Info.mutations(resource), & &1.action)
        refute name in AshAdmin.Resource.destroy_actions(resource)
      end
    end
  end

  # The actor of an API key whose owner is an admin by the time it is used,
  # shaped as the API-key sign-in makes one. A `:draft_write` key is minted on
  # a viewer, so every scope is.
  defp promoted_key_actor(access) do
    owner = PostureFixtures.user(:viewer)

    key =
      KilnCMS.Accounts.mint_api_key!(
        owner.id,
        "nightly",
        DateTime.add(DateTime.utc_now(), 7, :day),
        %{access: access},
        actor: admin()
      )

    owner
    |> Ash.Seed.update!(%{role: :admin})
    |> Ash.Resource.set_metadata(%{using_api_key?: true, api_key: key})
  end

  defp subjects do
    for kind <- @kinds,
        {action, record} <- [
          {:purge_expired, old_trash(kind)},
          {:sweep_untitled, scaffold(kind)}
        ],
        do: {kind, action, record}
  end
end
