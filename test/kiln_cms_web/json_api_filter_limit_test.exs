defmodule KilnCMSWeb.JsonApiFilterLimitTest do
  @moduledoc """
  What a JSON:API request may filter built-in columns by
  (`KilnCMSWeb.Plugs.JsonApiFilterLimit`). GraphQL prices `filter` and
  `customFilter`'s `_native` into a query's complexity; JSON:API has no such
  budget, so `filter[...]` and `custom_filter[_native][...]` took as many
  predicates and relationship hops as a URL holds. They are now priced the same
  way and refused over the same cap.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS
  alias KilnCMSWeb.GraphqlLimits

  @accept "application/vnd.api+json"
  @cap GraphqlLimits.max_complexity()

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "jfl-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp api(path) do
    conn = build_conn() |> put_req_header("accept", @accept) |> get(path)
    {conn.status, conn.resp_body}
  end

  # `count` or-ed predicates on `field`, under `prefix`.
  defp wide(prefix, count, field \\ "title") do
    Enum.map_join(0..(count - 1), "&", &"#{prefix}[or][#{&1}][#{field}][eq]=t#{&1}")
  end

  defp assert_refused({status, body}, parameter) do
    assert status == 400, body
    assert %{"errors" => [error]} = Jason.decode!(body)
    assert error["status"] == "400"
    assert error["code"] == "filter_too_complex"
    assert error["source"] == %{"parameter" => parameter}
    assert error["detail"] =~ "at most #{@cap}"
    error
  end

  describe "a wide filter" do
    test "names the parameter that costs the most when both are given" do
      small = "filter[state][eq]=published"

      path = "/api/json/posts/published?" <> small <> "&" <> wide("custom_filter[_native]", 220)
      assert_refused(api(path), "custom_filter")

      path =
        "/api/json/posts/published?custom_filter[_native][state][eq]=published&" <>
          wide("filter", 220)

      assert_refused(api(path), "filter")
    end

    test "is refused on the published lists, under filter and under _native" do
      for route <- ~w(posts pages entries),
          {prefix, parameter} <- [
            {"filter", "filter"},
            {"custom_filter[_native]", "custom_filter"}
          ] do
        path = "/api/json/#{route}/published?" <> wide(prefix, 220)
        error = assert_refused(api(path), parameter)
        # One per predicate, and what 220 of them add in bytes.
        assert [_, cost] = Regex.run(~r/costs (\d+),/, error["detail"])
        assert String.to_integer(cost) in 220..230, path
      end
    end

    test "is refused on a list of terms and of media" do
      for route <- ~w(tags categories media-items) do
        assert_refused(api("/api/json/#{route}?" <> wide("filter", 220, "id")), "filter")
      end
    end

    test "is refused for a signed-in admin too" do
      strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)
      admin = user(:admin)

      {:ok, signed_in} =
        AshAuthentication.Strategy.action(
          strategy,
          :sign_in,
          %{"email" => admin.email, "password" => "password123456"},
          []
        )

      conn =
        build_conn()
        |> put_req_header("accept", @accept)
        |> put_req_header("authorization", "Bearer #{signed_in.__metadata__.token}")
        |> get("/api/json/posts?" <> wide("filter", 220))

      assert conn.status == 400
      assert conn.resp_body =~ "filter_too_complex"
    end

    test "is counted with what _native holds" do
      path =
        "/api/json/posts/published?" <>
          wide("filter", 110) <> "&" <> wide("custom_filter[_native]", 110, "slug")

      assert_refused(api(path), "filter")
    end
  end

  describe "a filter through relationships" do
    test "is refused past three hops" do
      deep = "filter[category][posts][category][posts][title][eq]=x"
      assert_refused(api("/api/json/posts/published?" <> deep), "filter")

      native = "custom_filter[_native][category][posts][category][posts][title][eq]=x"
      assert_refused(api("/api/json/posts/published?" <> native), "custom_filter")
    end

    test "answers at three hops" do
      assert {200, _} =
               api("/api/json/posts/published?filter[category][posts][category][name][eq]=x")
    end
  end

  describe "a list inside a list" do
    test "is priced as the group Ash reads it as" do
      # Plug decodes `[][]` to a list in a list.
      nested = Enum.map_join(0..219, "&", &"filter[and][][][or][#{&1}][title][eq]=t#{&1}")
      assert_refused(api("/api/json/posts/published?" <> nested), "filter")
    end
  end

  describe "predicates with nothing in their operand" do
    test "are counted: is_nil and an empty string" do
      for operand <- ["[is_nil]=true", "[eq]="] do
        path =
          "/api/json/posts/published?" <>
            Enum.map_join(0..219, "&", &"filter[or][#{&1}][title]#{operand}")

        assert_refused(api(path), "filter")
      end
    end
  end

  describe "filter_included" do
    test "is priced in its nested form" do
      path =
        "/api/json/posts/published?include=category&" <>
          Enum.map_join(0..219, "&", &"filter_included[category][or][#{&1}][name][eq]=n#{&1}")

      assert_refused(api(path), "filter_included")
    end

    test "is priced in its string form, which ash_json_api decodes itself" do
      encoded =
        0..219
        |> Enum.map_join("&", &"category[or][#{&1}][name][eq]=n#{&1}")
        |> URI.encode_www_form()

      path = "/api/json/posts/published?include=category&filter_included=" <> encoded
      assert_refused(api(path), "filter_included")
    end

    test "a path is split on spaces, as ash_json_api splits it" do
      # `category posts` leads back to a post; four relationships from there.
      deep = "filter_included[category%20posts][category][posts][category][posts][title][eq]=x"

      assert_refused(
        api("/api/json/posts/published?include=category.posts&" <> deep),
        "filter_included"
      )
    end

    test "a path that leads nowhere is still bound in depth" do
      deep = "filter_included[nowhere][a][b][c][d][title][eq]=x"
      assert_refused(api("/api/json/posts/published?" <> deep), "filter_included")
    end

    test "a small one answers" do
      path =
        "/api/json/posts/published?include=category&filter_included[category][name][eq]=x"

      assert {200, _} = api(path)
    end
  end

  describe "an ordinary request" do
    setup do
      admin = user(:admin)

      post =
        %{title: "Shown", slug: "jfl-#{System.unique_integer([:positive])}"}
        |> CMS.create_post!(actor: admin)
        |> CMS.publish_post!(%{}, actor: admin)

      %{post: post}
    end

    test "with a few predicates answers", %{post: post} do
      path =
        "/api/json/posts/published?filter[slug][eq]=#{post.slug}&filter[title][eq]=Shown" <>
          "&custom_filter[_native][state][eq]=published"

      assert {200, body} = api(path)
      assert body =~ post.id
    end

    test "with 150 or-ed predicates answers", %{post: post} do
      path =
        "/api/json/posts/published?filter[or][150][slug][eq]=#{post.slug}&" <> wide("filter", 150)

      assert {200, body} = api(path)
      assert body =~ post.id
    end

    test "with an in list of 150 values answers", %{post: post} do
      values = Enum.map_join(1..149, "&", &"filter[slug][in][]=s#{&1}")
      path = "/api/json/posts/published?filter[slug][in][]=#{post.slug}&" <> values

      assert {200, body} = api(path)
      assert body =~ post.id
    end

    test "with no filter, a single record and a string-form filter answer", %{post: post} do
      assert {200, _} = api("/api/json/posts/published")
      assert {200, _} = api("/api/json/posts/#{post.id}")
      assert {200, body} = api("/api/json/posts/published?filter=slug%3D#{post.slug}")
      assert body =~ post.id
    end

    # Not a built-in name: the alias moves it to `custom_filter`, whose own
    # caps answer for it. Counted here as it is spelt, which is under the cap.
    test "a custom field's alias in filter is left to the read" do
      assert {400, body} = api("/api/json/posts/published?filter[no_such_field]=1")
      refute body =~ "filter_too_complex"
    end
  end
end
