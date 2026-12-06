defmodule KilnCMS.CMS.ContentLifecycleBroadcastTest do
  @moduledoc """
  `KilnCMS.CMS.Changes.BroadcastContentLifecycle` (#2529): trash, purge and
  restore announce themselves on the document's collab topic, whichever
  surface ran them, so an open editor learns it without a write.

  The surfaces below are the ones that never pass through an editor: the
  JSON:API and GraphQL deletes (bulk destroys with a narrow select) and the
  AshOban triggers. A refused or stale write must announce nothing, or an
  editor would re-read for no reason at best.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Page
  alias KilnCMS.Collab

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "lifecycle-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp slug, do: "lifecycle-#{System.unique_integer([:positive])}"

  defp page!(admin), do: CMS.create_page!(%{title: "Lifecycle", slug: slug()}, actor: admin)

  defp trashed(page) do
    [trashed] = CMS.list_trashed_pages!(authorize?: false, query: [filter: [id: page.id]])
    trashed
  end

  defp subscribe(kind, id), do: :ok = Collab.subscribe(kind, id)

  defp define_type!(admin) do
    CMS.create_type_definition!(
      %{name: "lifecycle#{System.unique_integer([:positive])}", label: "Lifecycle"},
      actor: admin
    )
  end

  defp key(admin) do
    admin.id
    |> Accounts.mint_api_key!(
      "lifecycle",
      DateTime.add(DateTime.utc_now(), 1, :day),
      %{access: :read_write},
      actor: admin
    )
    |> Ash.Resource.get_metadata(:plaintext_api_key)
  end

  defp gql(query, variables, key) do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", "Bearer #{key}")
    |> post("/gql", Jason.encode!(%{query: query, variables: variables}))
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  describe "through the code interface" do
    test "trash, purge and restore each announce on the document's topic" do
      admin = user(:admin)
      page = page!(admin)
      id = page.id
      subscribe(:page, id)

      CMS.destroy_page!(page, actor: admin)
      assert_receive {:content_lifecycle, :trashed, ^id}

      CMS.restore_page!(trashed(page), actor: admin)
      assert_receive {:content_lifecycle, :restored, ^id}

      CMS.destroy_page!(CMS.get_page!(id, actor: admin), actor: admin)
      assert_receive {:content_lifecycle, :trashed, ^id}

      :ok = CMS.purge_page(trashed(page), actor: admin)
      assert_receive {:content_lifecycle, :purged, ^id}
    end

    test "a dynamic entry announces on its type's name, archived type or not" do
      admin = user(:admin)
      type = define_type!(admin)
      entry = ContentTypes.create!(type.name, %{title: "Entry", slug: slug()}, actor: admin)
      id = entry.id
      subscribe(type.name, id)

      :ok = ContentTypes.destroy(type.name, entry, actor: admin)
      assert_receive {:content_lifecycle, :trashed, ^id}

      [in_trash] = ContentTypes.list_trashed!(type.name, actor: admin)
      {:ok, _restored} = ContentTypes.restore(type.name, in_trash, actor: admin)
      assert_receive {:content_lifecycle, :restored, ^id}

      # An archived type keeps its entries, and their editors keep the name
      # they subscribed with: not the generic "entry".
      CMS.destroy_type_definition!(type, actor: admin)
      CMS.destroy_entry!(CMS.get_entry!(id, actor: admin), actor: admin)
      assert_receive {:content_lifecycle, :trashed, ^id}
    end

    test "a refused actor announces nothing" do
      admin = user(:admin)
      editor = user(:editor)
      page = page!(admin)
      id = page.id
      subscribe(:page, id)

      assert {:error, %Ash.Error.Forbidden{}} = CMS.destroy_page(page, actor: editor)
      refute_receive {:content_lifecycle, _, ^id}, 200

      CMS.destroy_page!(page, actor: admin)
      assert_receive {:content_lifecycle, :trashed, ^id}

      assert {:error, %Ash.Error.Forbidden{}} = CMS.restore_page(trashed(page), actor: editor)
      assert {:error, %Ash.Error.Forbidden{}} = CMS.purge_page(trashed(page), actor: editor)
      refute_receive {:content_lifecycle, _, ^id}, 200
    end

    test "a second trash of a held struct is refused and announces nothing" do
      admin = user(:admin)
      page = page!(admin)
      id = page.id
      subscribe(:page, id)

      CMS.destroy_page!(page, actor: admin)
      assert_receive {:content_lifecycle, :trashed, ^id}

      assert {:error, _stale} = CMS.destroy_page(page, actor: admin)
      refute_receive {:content_lifecycle, _, ^id}, 200
    end
  end

  describe "surfaces that never pass through an editor" do
    test "a JSON:API DELETE announces the trash" do
      admin = user(:admin)
      page = page!(admin)
      id = page.id
      subscribe(:page, id)

      conn =
        build_conn()
        |> put_req_header("accept", "application/vnd.api+json")
        |> put_req_header("authorization", "Bearer #{key(admin)}")
        |> delete("/api/json/pages/#{id}")

      assert conn.status in [200, 204]
      assert_receive {:content_lifecycle, :trashed, ^id}
    end

    test "GraphQL deletePage announces the trash" do
      admin = user(:admin)
      page = page!(admin)
      id = page.id
      subscribe(:page, id)

      body =
        gql(
          """
          mutation ($id: ID!, $input: DeletePageInput!) {
            deletePage(id: $id, input: $input) { result { id } errors { message } }
          }
          """,
          # The delete input inherits the action's accepted attributes, so
          # the required ones are sent unchanged.
          %{id: id, input: %{title: page.title, slug: page.slug}},
          key(admin)
        )

      assert %{"data" => %{"deletePage" => %{"errors" => []}}} = body
      assert_receive {:content_lifecycle, :trashed, ^id}
    end

    # The entry's topic is its type definition's name, read from the row the
    # bulk destroy hands back; a generic "entry" topic would reach nobody.
    test "GraphQL deleteEntry announces on the entry's type name" do
      admin = user(:admin)
      type = define_type!(admin)
      entry = ContentTypes.create!(type.name, %{title: "Entry", slug: slug()}, actor: admin)
      id = entry.id
      subscribe(type.name, id)

      body =
        gql(
          """
          mutation ($id: ID!, $input: DeleteEntryInput!) {
            deleteEntry(id: $id, input: $input) { result { id } errors { message } }
          }
          """,
          %{
            id: id,
            input: %{title: entry.title, slug: entry.slug, typeDefinitionId: type.id}
          },
          key(admin)
        )

      assert %{"data" => %{"deleteEntry" => %{"errors" => []}}} = body
      assert_receive {:content_lifecycle, :trashed, ^id}
    end

    test "the sweep_untitled trigger announces the trash" do
      page =
        Ash.Seed.seed!(Page, %{
          title: "Untitled page",
          slug: slug(),
          state: :draft,
          updated_at: DateTime.add(DateTime.utc_now(), -30, :day)
        })

      id = page.id
      subscribe(:page, id)

      AshOban.schedule_and_run_triggers({Page, :sweep_untitled}, drain_queues?: true)

      assert_receive {:content_lifecycle, :trashed, ^id}
    end

    test "the purge_trashed trigger announces the purge" do
      page =
        Ash.Seed.seed!(Page, %{
          title: "Old trash",
          slug: slug(),
          state: :draft,
          archived_at: DateTime.add(DateTime.utc_now(), -31, :day)
        })

      id = page.id
      subscribe(:page, id)

      AshOban.schedule_and_run_triggers({Page, :purge_trashed}, drain_queues?: true)

      assert_receive {:content_lifecycle, :purged, ^id}
    end
  end
end
