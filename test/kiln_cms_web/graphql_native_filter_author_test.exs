defmodule KilnCMSWeb.GraphqlNativeFilterAuthorTest do
  @moduledoc """
  `customFilter`'s `_native` is parsed against the resource, not against the
  GraphQL filter type, so it reaches every public relationship, `author`
  included, and through it the public attributes of `KilnCMS.Accounts.User`
  that a field policy hides (`email`, `role`). This pins that such a filter
  tells an anonymous caller nothing: the user read policy leaves them no author
  row to match, so no guess changes which published rows come back.
  """
  # async: false — the documents go through the shared endpoint.
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.CMS

  @schema KilnCMSWeb.GraphqlSchema

  @query """
  query ($f: JsonString) {
    publishedPosts(limit: 100, customFilter: $f) { results { id } }
  }
  """

  defp user(email, role \\ :admin) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: email,
      name: "Author #{System.unique_integer([:positive])}",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp published(actor) do
    %{
      title: "Post #{System.unique_integer([:positive])}",
      slug: "gnfa-#{System.unique_integer([:positive])}"
    }
    |> CMS.create_post!(actor: actor)
    |> then(&CMS.publish_post!(&1, %{}, actor: actor))
  end

  defp ids(native, actor \\ nil) do
    assert {:ok, result} =
             Absinthe.run(@query, @schema,
               variables: %{"f" => Jason.encode!(%{"_native" => native})},
               context: %{actor: actor}
             )

    refute Map.has_key?(result, :errors), inspect(result[:errors])
    result.data["publishedPosts"]["results"] |> Enum.map(& &1["id"]) |> Enum.sort()
  end

  setup do
    n = System.unique_integer([:positive])
    alice = user("alice-#{n}@example.com")
    bob = user("bob-#{n}@example.com")
    by_alice = published(alice)
    by_bob = published(bob)

    assert by_alice.author_id == alice.id
    %{alice: alice, bob: bob, both: Enum.sort([by_alice.id, by_bob.id]), by_alice: by_alice}
  end

  test "an anonymous guess at an author's email, role or name matches nothing", ctx do
    email = to_string(ctx.alice.email)

    assert ids(%{"title" => %{"contains" => "Post"}}) == ctx.both

    for guess <- [
          %{"email" => %{"eq" => email}},
          %{"email" => %{"eq" => "nobody@example.com"}},
          %{"email" => %{"contains" => "alice"}},
          %{"email" => %{"greater_than" => "a"}},
          %{"role" => %{"eq" => "admin"}},
          %{"role" => %{"eq" => "editor"}},
          %{"name" => %{"eq" => ctx.alice.name}},
          %{"id" => %{"eq" => ctx.alice.id}}
        ] do
      assert ids(%{"author" => guess}) == [], inspect(guess)
      assert ids(%{"or" => [%{"author" => guess}]}) == [], inspect(guess)
    end
  end

  test "a negated guess is as blind: the same rows whatever is guessed", ctx do
    email = to_string(ctx.alice.email)

    answers =
      for guess <- [email, "nobody@example.com"] do
        {ids(%{"not" => %{"author" => %{"email" => %{"eq" => guess}}}}),
         ids(%{"author" => %{"email" => %{"not_eq" => guess}}}),
         ids(%{"author" => %{"email" => %{"is_nil" => true}}})}
      end

    assert [same, same] = answers
  end

  test "a signed-in viewer learns no more than an anonymous caller", ctx do
    viewer = user("viewer-#{System.unique_integer([:positive])}@example.com", :viewer)

    for guess <- [to_string(ctx.alice.email), "nobody@example.com"] do
      assert ids(%{"author" => %{"email" => %{"eq" => guess}}}, viewer) == []
      assert ids(%{"author" => %{"email" => %{"contains" => "alice"}}}, viewer) == []
    end
  end
end
