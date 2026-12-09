defmodule KilnCMS.CMS.ContentDestroyInputTest do
  @moduledoc """
  Trashing takes no content input (#3579).

  `:destroy` used to inherit the resource's `default_accept`, so GraphQL's
  `deletePage`/`deleteEntry` input required `title`, `slug` (and
  `typeDefinitionId`), and whatever a caller sent was written onto the row as
  it was trashed, past every check `:update` runs, to come back on restore.
  Now the delete takes only `id` (and the optional `expectedLockVersion`), and
  a write that still names a content attribute is refused and trashes nothing.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "destroy-input-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slug, do: "destroy-input-#{System.unique_integer([:positive])}"

  defp page!(admin), do: CMS.create_page!(%{title: "Original", slug: slug()}, actor: admin)

  defp trashed_page(id) do
    CMS.list_trashed_pages!(authorize?: false, query: [filter: [id: id]])
  end

  defp key(admin) do
    admin.id
    |> Accounts.mint_api_key!(
      "destroy-input",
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

  describe "the code interface" do
    test "refuses a content attribute and leaves the row live and unchanged" do
      admin = admin()
      page = page!(admin)

      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.destroy_page(page, %{title: "Changed", slug: slug()}, actor: admin)

      assert Exception.message(error) =~ "title"
      assert trashed_page(page.id) == []

      live = CMS.get_page!(page.id, actor: admin)
      assert {live.title, live.slug} == {"Original", page.slug}
    end

    test "trashes with no input, keeping title and slug" do
      admin = admin()
      page = page!(admin)

      CMS.destroy_page!(page, actor: admin)

      assert [trashed] = trashed_page(page.id)
      assert {trashed.title, trashed.slug} == {"Original", page.slug}
    end
  end

  describe "GraphQL" do
    test "deletePage(id:) trashes without an input" do
      admin = admin()
      page = page!(admin)

      body =
        gql(
          """
          mutation ($id: ID!) {
            deletePage(id: $id) { result { id } errors { message } }
          }
          """,
          %{id: page.id},
          key(admin)
        )

      assert %{"data" => %{"deletePage" => %{"errors" => [], "result" => %{"id" => id}}}} =
               body

      assert id == page.id
      assert [trashed] = trashed_page(page.id)
      assert {trashed.title, trashed.slug} == {"Original", page.slug}
    end

    test "deletePage's input carries no content attributes" do
      admin = admin()
      page = page!(admin)

      body =
        gql(
          """
          mutation ($id: ID!) {
            deletePage(id: $id, input: {title: "Changed", slug: "changed"}) {
              result { id } errors { message }
            }
          }
          """,
          %{id: page.id},
          key(admin)
        )

      assert %{"errors" => [_ | _]} = body
      refute get_in(body, ["data", "deletePage", "result"])
      assert trashed_page(page.id) == []
      assert CMS.get_page!(page.id, actor: admin).title == "Original"
    end

    test "deleteEntry(id:) trashes without an input" do
      admin = admin()

      type =
        CMS.create_type_definition!(
          %{name: "destroyinput#{System.unique_integer([:positive])}", label: "Destroy input"},
          actor: admin
        )

      entry = ContentTypes.create!(type.name, %{title: "Entry", slug: slug()}, actor: admin)

      body =
        gql(
          """
          mutation ($id: ID!) {
            deleteEntry(id: $id) { result { id } errors { message } }
          }
          """,
          %{id: entry.id},
          key(admin)
        )

      assert %{"data" => %{"deleteEntry" => %{"errors" => [], "result" => %{"id" => id}}}} =
               body

      assert id == entry.id
    end
  end
end
