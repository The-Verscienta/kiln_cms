defmodule KilnCMSWeb.RedirectApiTest do
  @moduledoc """
  Redirects over the JSON:API (`/api/json/redirects`) and GraphQL (`/gql`).

  Reads are open to anyone. Creating is an admin's, and a key must be
  `:read_write`. Deleting is an admin's and never a key's (hard deletes stay
  forbidden to every key); an admin's bearer token may. What the resource
  refuses (`Changes.CheckRedirect`) comes back as a 400 naming the field.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page

  @accept "application/vnd.api+json"
  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "redir-api-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp key(owner, access) do
    owner.id
    |> Accounts.mint_api_key!(
      "redirects",
      DateTime.add(DateTime.utc_now(), 1, :day),
      %{access: access},
      actor: user(:admin)
    )
    |> Ash.Resource.get_metadata(:plaintext_api_key)
  end

  defp token(user) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => user.email, "password" => @password},
        []
      )

    signed_in.__metadata__.token
  end

  defp page, do: Ash.Seed.seed!(Page, %{title: "T", slug: "ra-#{uniq()}", state: :published})

  defp json(conn, bearer) do
    conn
    |> put_req_header("accept", @accept)
    |> put_req_header("content-type", @accept)
    |> then(&if(bearer, do: put_req_header(&1, "authorization", "Bearer #{bearer}"), else: &1))
  end

  defp post_redirect(attrs, bearer) do
    build_conn()
    |> json(bearer)
    |> post("/api/json/redirects", Jason.encode!(%{data: %{type: "redirect", attributes: attrs}}))
  end

  defp delete_redirect(redirect, bearer) do
    build_conn() |> json(bearer) |> delete("/api/json/redirects/#{redirect.id}")
  end

  defp attrs(target, extra \\ %{}) do
    Map.merge(
      %{
        "path" => "/ra-old-#{uniq()}",
        "locale" => "en",
        "target_type" => "page",
        "target_id" => target.id
      },
      extra
    )
  end

  defp existing(target) do
    Ash.Seed.seed!(KilnCMS.CMS.Redirect, %{
      path: "/ra-seeded-#{uniq()}",
      locale: "en",
      target_type: "page",
      target_id: target.id,
      org_id: target.org_id
    })
  end

  defp exists?(redirect),
    do:
      match?({:ok, _}, CMS.get_redirect(redirect.id, authorize?: false, tenant: redirect.org_id))

  describe "JSON:API reads" do
    test "anyone may fetch one redirect by id" do
      redirect = existing(page())

      body =
        build_conn()
        |> json(nil)
        |> get("/api/json/redirects/#{redirect.id}")
        |> json_response(200)

      assert %{"id" => id, "attributes" => %{"path" => path}} = body["data"]
      assert id == redirect.id
      assert path == redirect.path
    end
  end

  describe "JSON:API create" do
    test "an admin's read_write key creates a redirect, with the path normalized" do
      target = page()

      body =
        target
        |> attrs(%{"path" => "/ra-created-#{uniq()}/"})
        |> post_redirect(key(user(:admin), :read_write))
        |> json_response(201)

      assert %{"attributes" => %{"path" => path, "target_id" => target_id}} = body["data"]
      refute String.ends_with?(path, "/")
      assert target_id == target.id
    end

    test "a null locale takes the default" do
      body =
        page()
        |> attrs(%{"locale" => nil})
        |> post_redirect(key(user(:admin), :read_write))
        |> json_response(201)

      assert body["data"]["attributes"]["locale"] == "en"
    end

    test "posting to a path that already redirects repoints it" do
      first = page()
      second = page()
      admin_key = key(user(:admin), :read_write)
      path = "/ra-moved-#{uniq()}"

      post_redirect(attrs(first, %{"path" => path}), admin_key) |> json_response(201)
      post_redirect(attrs(second, %{"path" => path}), admin_key) |> json_response(201)

      assert [%{target_id: id}] =
               CMS.list_redirects!(
                 tenant: second.org_id,
                 query: [filter: [path: path, locale: "en"]]
               )

      assert id == second.id
    end

    test "a read key, a draft-write key, an editor's key and no key are all refused" do
      target = page()

      for bearer <- [
            key(user(:admin), :read),
            key(user(:viewer), :draft_write),
            key(user(:editor), :read_write),
            nil
          ] do
        assert post_redirect(attrs(target), bearer).status == 403
      end
    end

    test "a refused target or path is a 400 naming the field" do
      target = page()
      admin_key = key(user(:admin), :read_write)

      for {extra, pointer} <- [
            {%{"target_id" => Ash.UUID.generate()}, "/data/attributes/target_id"},
            {%{"target_type" => "no-such-type"}, "/data/attributes/target_type"},
            {%{"path" => "no-slash"}, "/data/attributes/path"},
            {%{"path" => "/#{target.slug}"}, "/data/attributes/path"}
          ] do
        body = target |> attrs(extra) |> post_redirect(admin_key) |> json_response(400)

        assert Enum.any?(body["errors"], &(&1["source"]["pointer"] == pointer)),
               "#{inspect(extra)}: #{inspect(body)}"
      end
    end
  end

  describe "JSON:API delete" do
    test "an admin's bearer token deletes a redirect" do
      redirect = existing(page())

      assert delete_redirect(redirect, token(user(:admin))).status in [200, 204]
      refute exists?(redirect)
    end

    test "an editor's or a viewer's bearer token is refused, not a crash" do
      # The editor may write the target, which lets them delete this redirect
      # in the content editor. The API's bulk delete is authorized before the
      # row is loaded, where `WritesRedirectTarget` cannot match.
      redirect = existing(page())

      assert delete_redirect(redirect, token(user(:editor))).status == 403
      assert delete_redirect(redirect, token(user(:viewer))).status == 403
      assert exists?(redirect)
    end

    test "no API key may delete one, not even an admin's read_write key" do
      redirect = existing(page())

      assert delete_redirect(redirect, key(user(:admin), :read_write)).status == 403
      assert delete_redirect(redirect, nil).status == 403
      assert exists?(redirect)
    end
  end

  describe "GraphQL" do
    @list "query { redirects { id path locale targetType targetId } }"

    @create """
    mutation ($input: CreateRedirectInput!) {
      createRedirect(input: $input) {
        result { id path targetId }
        errors { message fields }
      }
    }
    """

    @destroy """
    mutation ($id: ID!) {
      destroyRedirect(id: $id) {
        result { id }
        errors { message }
      }
    }
    """

    defp gql(query, variables, bearer) do
      build_conn()
      |> put_req_header("content-type", "application/json")
      |> then(&if(bearer, do: put_req_header(&1, "authorization", "Bearer #{bearer}"), else: &1))
      |> post("/gql", Jason.encode!(%{query: query, variables: variables}))
      |> json_response(200)
    end

    defp input(target, extra \\ %{}) do
      Map.merge(
        %{
          "path" => "/ra-gql-#{uniq()}",
          "locale" => "en",
          "targetType" => "page",
          "targetId" => target.id
        },
        extra
      )
    end

    test "anyone may list redirects" do
      redirect = existing(page())

      assert %{"data" => %{"redirects" => rows}} = gql(@list, %{}, nil)
      assert Enum.any?(rows, &(&1["id"] == redirect.id and &1["path"] == redirect.path))
    end

    test "an admin's read_write key creates; a read key is refused" do
      target = page()

      assert %{"data" => %{"createRedirect" => %{"result" => nil, "errors" => [_ | _]}}} =
               gql(@create, %{"input" => input(target)}, key(user(:admin), :read))

      assert %{
               "data" => %{"createRedirect" => %{"errors" => [], "result" => %{"targetId" => id}}}
             } =
               gql(@create, %{"input" => input(target)}, key(user(:admin), :read_write))

      assert id == target.id
    end

    test "a refused target names its field" do
      input = input(page(), %{"targetId" => Ash.UUID.generate()})

      assert %{"data" => %{"createRedirect" => %{"result" => nil, "errors" => errors}}} =
               gql(@create, %{"input" => input}, key(user(:admin), :read_write))

      assert Enum.any?(errors, &("target_id" in (&1["fields"] || [])))
    end

    test "an admin's bearer token deletes; an API key may not" do
      redirect = existing(page())

      assert %{"data" => %{"destroyRedirect" => %{"result" => nil, "errors" => [_ | _]}}} =
               gql(@destroy, %{"id" => redirect.id}, key(user(:admin), :read_write))

      assert exists?(redirect)

      assert %{"data" => %{"destroyRedirect" => %{"errors" => []}}} =
               gql(@destroy, %{"id" => redirect.id}, token(user(:admin)))

      refute exists?(redirect)
    end
  end
end
