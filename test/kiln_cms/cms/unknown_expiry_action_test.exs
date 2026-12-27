defmodule KilnCMS.CMS.UnknownExpiryActionTest do
  @moduledoc """
  A record whose `expiry_action` a newer release wrote (#3508, part C): it
  loads, no trigger takes it down or archives it, and both APIs list it.
  """
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Calendar
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log

  setup do
    admin =
      Ash.Seed.seed!(Accounts.User, %{
        email: "unknown-expiry-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin, org: Accounts.get_organization!(Accounts.default_org_id(), authorize?: false)}
  end

  defp uniq, do: System.unique_integer([:positive])
  defp unknown, do: NewerReleaseRows.unknown()

  defp page!(admin, attrs) do
    page = CMS.create_page!(%{title: "Embargo", slug: "ue-#{uniq()}"}, actor: admin)
    page = Ash.Seed.update!(page, attrs)
    NewerReleaseRows.triggered_column!("pages", page.id, "expiry_action")
    CMS.get_page!(page.id, authorize?: false)
  end

  defp expired!(admin),
    do: page!(admin, %{state: :published, unpublish_at: DateTime.add(DateTime.utc_now(), -3600)})

  defp run!(resource, trigger) do
    assert %{failure: 0, discard: 0} =
             AshOban.schedule_and_run_triggers({resource, trigger},
               drain_queues?: true,
               with_recursion: true,
               with_scheduled: true
             )
  end

  test "loads for a page, a post and an entry", ctx do
    assert expired!(ctx.admin).expiry_action == %UnknownAtom{value: unknown()}

    post = CMS.create_post!(%{title: "P", slug: "ue-#{uniq()}"}, actor: ctx.admin)
    NewerReleaseRows.triggered_column!("posts", post.id, "expiry_action")
    assert CMS.get_post!(post.id, authorize?: false).expiry_action.value == unknown()

    n = uniq()

    type =
      CMS.create_type_definition!(%{name: "ue#{n}", label: "T", plural_label: "Ts"},
        actor: ctx.admin
      )

    entry =
      Ash.Seed.seed!(
        CMS.Entry,
        %{title: "E", slug: "ue-#{n}", type_definition_id: type.id, org_id: ctx.org.id},
        tenant: ctx.org.id
      )

    NewerReleaseRows.triggered_column!("entries", entry.id, "expiry_action")

    assert CMS.get_entry!(entry.id, authorize?: false, tenant: ctx.org.id).expiry_action.value ==
             unknown()
  end

  test "past its date, neither expiry trigger nor its action touches it", ctx do
    page = expired!(ctx.admin)
    before = NewerReleaseRows.stored_row("pages", page.id)

    for trigger <- [:unpublish_scheduled, :archive_scheduled] do
      run!(CMS.Page, trigger)

      for struct <- [page, %{page | expiry_action: :unpublish}, %{page | expiry_action: :archive}] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                 struct
                 |> Ash.Changeset.for_update(trigger, %{}, authorize?: false)
                 |> Ash.update()
      end
    end

    assert NewerReleaseRows.stored_row("pages", page.id) == before
    assert Ash.load!(page, :health, authorize?: false).health == :expired
  end

  test "a scheduled publish goes by its own date, and keeps the stored value", ctx do
    page = page!(ctx.admin, %{scheduled_at: DateTime.add(DateTime.utc_now(), -60)})
    run!(CMS.Page, :publish_scheduled)

    assert CMS.get_page!(page.id, authorize?: false).state == :published
    assert NewerReleaseRows.stored_row("pages", page.id)["expiry_action"] == unknown()
  end

  test "an edit, a version and a takedown by hand keep it; input naming it is refused", ctx do
    page = expired!(ctx.admin)
    edited = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
    assert edited.expiry_action.value == unknown()
    CMS.unpublish_page!(edited, %{}, actor: ctx.admin)
    assert NewerReleaseRows.stored_row("pages", page.id)["expiry_action"] == unknown()

    page = CMS.get_page!(page.id, authorize?: false)
    assert %{"expiry_action" => value} = KilnCMS.CMS.VersionSnapshot.current(page)
    assert value == unknown()

    assert {:error, _} = CMS.update_page(page, %{expiry_action: unknown()}, actor: ctx.admin)

    # A filter that names it matches the stored text.
    assert [%{id: id}] =
             CMS.list_pages!(
               actor: ctx.admin,
               query: [filter_input: %{"expiry_action" => %{"eq" => unknown()}}]
             )

    assert id == page.id

    assert CMS.update_page!(page, %{expiry_action: :flag}, actor: ctx.admin).expiry_action ==
             :flag
  end

  test "the calendar plots it as an expiry, not a takedown", ctx do
    page = expired!(ctx.admin)
    now = DateTime.utc_now()

    kinds =
      for event <-
            Calendar.events(
              ctx.admin,
              ctx.org,
              DateTime.add(now, -1, :day),
              DateTime.add(now, 1, :day)
            ),
          event.id == page.id,
          event.at == page.unpublish_at,
          do: event.kind

    assert kinds == [:expire]
    assert KilnCMSWeb.CoreComponents.expiry_verb(page.expiry_action) == unknown()
  end

  describe "the APIs" do
    setup ctx do
      key =
        ctx.admin.id
        |> Accounts.mint_api_key!("ue", DateTime.add(DateTime.utc_now(), 1, :day), %{},
          actor: ctx.admin
        )
        |> Ash.Resource.get_metadata(:plaintext_api_key)

      %{key: key, page: expired!(ctx.admin)}
    end

    defp authed(key), do: put_req_header(build_conn(), "authorization", "Bearer #{key}")

    test "JSON:API lists the record with the stored text", ctx do
      conn =
        ctx.key
        |> authed()
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/json/pages?filter[slug]=#{ctx.page.slug}")

      assert %{"data" => [%{"attributes" => %{"expiry_action" => value}}]} =
               Jason.decode!(response(conn, 200))

      assert value == unknown()
    end

    test "GraphQL serves the record with the stored text", ctx do
      conn =
        ctx.key
        |> authed()
        |> put_req_header("content-type", "application/json")
        |> post(
          "/gql",
          Jason.encode!(%{
            query: ~s|{ pageBySlug(slug: "#{ctx.page.slug}", locale: "en") { id expiryAction } }|
          })
        )

      body = Jason.decode!(response(conn, 200))
      assert body["data"]["pageBySlug"]["expiryAction"] == unknown(), inspect(body)
    end

    test "JSON:API lists a release in an unknown state with the stored text", ctx do
      release = CMS.create_release!(%{name: "R #{uniq()}"}, actor: ctx.admin)
      NewerReleaseRows.triggered_column!("content_releases", release.id, "state")

      conn =
        ctx.key
        |> authed()
        |> put_req_header("accept", "application/vnd.api+json")
        |> get("/api/json/releases")

      rows = Jason.decode!(response(conn, 200))["data"]
      assert %{"attributes" => %{"state" => state}} = Enum.find(rows, &(&1["id"] == release.id))
      assert state == unknown()
    end
  end
end
