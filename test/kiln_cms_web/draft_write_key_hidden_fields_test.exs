defmodule KilnCMSWeb.DraftWriteKeyHiddenFieldsTest do
  @moduledoc """
  A `:draft_write` key's writes and the custom fields its owner, below editor,
  cannot see: a write keeps what the key is not shown, its response shows no more
  than a read would, and a private field cannot be named in it
  (`Changes.RestoreHiddenFields`, `Changes.MaskHiddenFields`,
  `Changes.ApplyCustomFields`).
  """
  # async: false — turns on the type-registry cache, a VM-global switch, and
  # the keys it fills live in the shared Cachex instance.
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMSWeb.McpHelpers, only: [user: 1, mint: 2, call: 3, text: 1, refused?: 1]

  alias KilnCMS.Cache
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.PrivateFields

  @canary "CANARY-7e90"

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{content_type: :post, label: "Field", field_type: :string}, attrs),
      actor: admin
    )
  end

  defp stored(id) do
    %{rows: [[fields]]} =
      KilnCMS.Repo.query!("SELECT custom_fields FROM posts WHERE id = $1", [Ecto.UUID.dump!(id)])

    fields
  end

  defp create(key, custom_fields) do
    input = %{title: "Mine", slug: "mine-#{uniq()}", custom_fields: custom_fields}
    {call(key, "create_post", %{input: input}), input.slug}
  end

  defp update(key, post, input), do: call(key, "update_post", %{id: post.id, input: input})

  defp refusal_text(%{"result" => %{"isError" => true, "content" => [%{"text" => text}]}}),
    do: text

  defp draft!(ctx, custom_fields \\ %{"motto" => "SHOWN"}) do
    {resp, slug} = create(ctx.key, custom_fields)
    refute refused?(resp), inspect(resp)
    [post] = CMS.list_posts!(actor: ctx.admin, query: [filter: [slug: slug]])
    post
  end

  defp filled!(post, ctx, custom_fields),
    do: CMS.update_post!(post, %{custom_fields: custom_fields}, actor: ctx.admin)

  setup do
    admin = user(:admin)
    field!(admin, %{name: "motto"})
    secret = field!(admin, %{name: "secret", private: true})

    %{admin: admin, secret: secret, key: mint(user(:viewer), :draft_write)}
  end

  test "a write keeps a private value the key was not shown", ctx do
    post = ctx |> draft!() |> filled!(ctx, %{"secret" => @canary})

    resp = update(ctx.key, post, %{title: "Edited", custom_fields: %{motto: "CHANGED"}})
    refute refused?(resp), inspect(resp)

    assert stored(post.id) == %{"motto" => "CHANGED", "secret" => @canary}
    refute text(resp) =~ @canary
    assert text(resp) =~ "CHANGED"
  end

  test "a write keeps a value the cache does not list as public yet", ctx do
    org_id = KilnCMS.Accounts.default_org_id()
    Application.put_env(:kiln_cms, ContentTypes, cache_registry?: true)
    Cache.bust_type_registry(org_id)

    on_exit(fn ->
      Application.put_env(:kiln_cms, ContentTypes, cache_registry?: false)
      Cache.bust_type_registry(org_id)
    end)

    post = draft!(ctx)

    # Put back what the cache held before the write: a node that missed the bust.
    PrivateFields.all(org_id)
    cache_key = Cache.private_fields_key(org_id)
    {:ok, before} = Cachex.get(Cache.cache_name(), cache_key)
    field!(ctx.admin, %{name: "late"})
    filled!(post, ctx, %{"late" => "LATE"})
    {:ok, true} = Cachex.put(Cache.cache_name(), cache_key, before)

    resp = update(ctx.key, post, %{custom_fields: %{motto: "CHANGED"}})
    refute refused?(resp), inspect(resp)
    assert %{"late" => "LATE", "motto" => "CHANGED"} = stored(post.id)
  end

  test "a write keeps a reference the key's owner cannot read", ctx do
    field!(ctx.admin, %{name: "see", field_type: :reference, target_type: "post"})
    other = CMS.create_post!(%{title: "DRAFT-TITLE", slug: "o-#{uniq()}"}, actor: ctx.admin)
    post = ctx |> draft!() |> filled!(ctx, %{"see" => other.id})
    before = stored(post.id)["see"]
    assert inspect(before) =~ other.id

    resp = update(ctx.key, post, %{custom_fields: %{motto: "CHANGED"}})
    refute refused?(resp), inspect(resp)

    assert inspect(stored(post.id)["see"]) =~ other.id
    refute text(resp) =~ "DRAFT-TITLE"
    refute text(resp) =~ other.id
  end

  test "naming a private field is answered as an unknown field is", ctx do
    post = ctx |> draft!() |> filled!(ctx, %{"secret" => @canary})

    refusal = fn key, value ->
      resp = update(ctx.key, post, %{custom_fields: %{key => value}})
      assert refused?(resp), inspect(resp)
      body = refusal_text(resp)
      assert body =~ "is not a defined custom field"
      # The names it lists are the ones the key can see.
      assert body =~ "motto"
      String.replace(body, key, "KEY")
    end

    unknown = refusal.("nothing", "guess")
    assert refusal.("secret", "guess") == unknown
    # Not even the right value is told apart from a wrong one.
    assert refusal.("secret", @canary) |> String.replace(@canary, "guess") == unknown

    assert stored(post.id)["secret"] == @canary
    refute update(ctx.key, post, %{custom_fields: %{secret: nil}}) |> refused?()
    assert stored(post.id)["secret"] == @canary

    {resp, _slug} = create(ctx.key, %{secret: "mine"})
    assert refused?(resp)
    assert refusal_text(resp) =~ "is not a defined custom field"
  end

  test "a private unique value cannot be found by offering guesses", ctx do
    field!(ctx.admin, %{name: "code", private: true, validation: %{"unique" => true}})

    CMS.create_post!(
      %{title: "T", slug: "t-#{uniq()}", custom_fields: %{"code" => "TAKEN"}},
      actor: ctx.admin
    )

    [taken, free] =
      for guess <- ["TAKEN", "FREE"] do
        {resp, _slug} = create(ctx.key, %{code: guess})
        assert refused?(resp)
        String.replace(refusal_text(resp), guess, "GUESS")
      end

    assert taken == free
  end

  test "a private field's default is stored and not shown", ctx do
    field!(ctx.admin, %{name: "level", private: true, default: @canary})
    {resp, slug} = create(ctx.key, %{motto: "SHOWN"})

    refute refused?(resp), inspect(resp)
    assert text(resp) =~ "SHOWN"
    refute text(resp) =~ @canary

    [post] = CMS.list_posts!(actor: ctx.admin, query: [filter: [slug: slug]])
    assert post.custom_fields["level"] == @canary

    refute ctx.key |> update(post, %{title: "Edited"}) |> text() =~ @canary
    assert stored(post.id)["level"] == @canary
  end

  test "a required private field is not asked of the key", ctx do
    CMS.update_field_definition!(ctx.secret, %{required: true}, actor: ctx.admin)
    post = draft!(ctx)

    refute refused?(update(ctx.key, post, %{custom_fields: %{motto: "CHANGED"}}))

    # An editor's save of the field still is.
    assert {:error, _} =
             CMS.update_post(post, %{custom_fields: %{"motto" => "X", "secret" => ""}},
               actor: ctx.admin
             )
  end

  test "an editor's own write is unchanged", ctx do
    post = draft!(ctx)
    written = filled!(post, ctx, %{"secret" => @canary})
    assert written.custom_fields == %{"motto" => "SHOWN", "secret" => @canary}
  end
end
