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

  import KilnCMSWeb.McpHelpers,
    only: [user: 1, mint: 2, call: 3, text: 1, decoded: 1, refused?: 1]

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

  describe "sending back the map it read, with references it cannot see," do
    # Every place a reference is stored: alone, in a list, and in the items of
    # a flexible field, a nested one included.
    setup ctx do
      reference = %{field_type: :reference, target_type: "post"}
      child = &field!(ctx.admin, Map.put(&1, :content_type, nil))
      sub = fn parent, attrs -> child.(Map.put(attrs, :group_of_id, parent.id)) end
      type = fn parent, attrs -> child.(Map.put(attrs, :flex_of_id, parent.id)) end

      field!(ctx.admin, Map.put(reference, :name, "see"))
      field!(ctx.admin, Map.merge(reference, %{name: "sees", multiple: true}))

      rows = field!(ctx.admin, %{name: "rows", field_type: :flexible})
      row = type.(rows, %{name: "row", field_type: :group})
      sub.(row, %{name: "note"})
      sub.(row, Map.merge(reference, %{name: "link", required: true}))

      parts = field!(ctx.admin, %{name: "parts", field_type: :flexible})
      card = type.(parts, %{name: "card", field_type: :group})
      sub.(card, %{name: "note"})
      sub.(card, Map.put(reference, :name, "link"))
      sub.(card, %{name: "tone", item_setting: true})
      inner = sub.(card, %{name: "inner", field_type: :flexible})
      leaf = type.(inner, %{name: "leaf", field_type: :group})
      sub.(leaf, %{name: "note"})
      sub.(leaf, Map.put(reference, :name, "link"))

      [seen, more] = for title <- ~w(Seen More), do: draft_by_key!(ctx, title)
      hidden = CMS.create_post!(%{title: "HIDDEN", slug: "h-#{uniq()}"}, actor: ctx.admin)
      hidden2 = CMS.create_post!(%{title: "HIDDEN2", slug: "h-#{uniq()}"}, actor: ctx.admin)

      post =
        ctx
        |> draft!()
        |> filled!(ctx, %{
          "see" => hidden.id,
          "sees" => [seen.id, hidden.id, hidden2.id],
          "rows" => [
            %{"_type" => "row", "note" => "r1", "link" => hidden.id},
            %{"_type" => "row", "note" => "r2", "link" => seen.id},
            %{"_type" => "row", "note" => "r3", "link" => hidden2.id}
          ],
          "parts" => [
            %{
              "_type" => "card",
              "note" => "p1",
              "link" => hidden.id,
              "_settings" => %{"tone" => "calm"},
              "inner" => [%{"_type" => "leaf", "note" => "l1", "link" => hidden.id}]
            },
            %{"_type" => "card", "note" => "p2", "link" => seen.id}
          ]
        })

      %{post: post, before: stored(post.id), seen: seen, more: more, hidden: hidden}
      |> Map.put(:hidden2, hidden2)
    end

    defp draft_by_key!(ctx, title) do
      slug = "#{title}-#{uniq()}" |> String.downcase()
      refute refused?(call(ctx.key, "create_post", %{input: %{title: title, slug: slug}}))
      [post] = CMS.list_posts!(actor: ctx.admin, query: [filter: [slug: slug]])
      post
    end

    defp read!(ctx) do
      resp = call(ctx.key, "read_posts", %{filter: %{id: %{eq: ctx.post.id}}, limit: 5})
      refute text(resp) =~ "HIDDEN"
      refute text(resp) =~ ctx.hidden.id
      [%{"custom_fields" => fields}] = decoded(resp)["results"]
      fields
    end

    defp write!(ctx, fields) do
      resp = update(ctx.key, ctx.post, %{custom_fields: fields})
      refute refused?(resp), inspect(resp)
      refute text(resp) =~ "HIDDEN"
      stored(ctx.post.id)
    end

    defp ids(list), do: Enum.map(list, & &1["id"])

    test "keeps them all", ctx do
      assert write!(ctx, read!(ctx)) == ctx.before
      fields = Map.put(read!(ctx), "motto", "CHANGED")
      assert write!(ctx, fields) == Map.put(ctx.before, "motto", "CHANGED")
    end

    test "keeps them in a list it edits", ctx do
      %{hidden: hidden, hidden2: hidden2, seen: seen, more: more} = ctx
      fields = read!(ctx)
      assert ids(fields["sees"]) == [seen.id]

      after_add = write!(ctx, Map.update!(fields, "sees", &(&1 ++ [%{"id" => more.id}])))
      assert ids(after_add["sees"]) == [seen.id, hidden.id, hidden2.id, more.id]

      after_first = write!(ctx, Map.put(fields, "sees", [more.id]))
      assert ids(after_first["sees"]) == [hidden.id, hidden2.id, more.id]

      assert ids(write!(ctx, Map.put(fields, "sees", []))["sees"]) == [hidden.id, hidden2.id]
    end

    test "keeps them in items it sends without their ids", ctx do
      %{hidden: hidden, hidden2: hidden2, seen: seen} = ctx
      links = fn stored -> for row <- stored["rows"], do: {row["note"], row["link"]["id"]} end
      fields = read!(ctx)
      [r1, r2, r3] = Enum.map(fields["rows"], &Map.delete(&1, "_id"))
      assert r1["link"] == nil

      edited = write!(ctx, Map.put(fields, "rows", [Map.put(r1, "note", "e1"), r2, r3]))
      assert links.(edited) == [{"e1", hidden.id}, {"r2", seen.id}, {"r3", hidden2.id}]

      r1 = Map.put(r1, "note", "e1")
      row = %{"_type" => "row", "note" => "new", "link" => seen.id}
      added = write!(ctx, Map.put(fields, "rows", [r1, r2, row, r3]))
      assert length(links.(added)) == 4
      assert {"r3", hidden2.id} == added |> links.() |> List.last()

      removed = write!(ctx, Map.put(fields, "rows", [r2, r3]))
      assert links.(removed) == [{"r2", seen.id}, {"r3", hidden2.id}]
    end

    test "refuses items it cannot match to the stored ones", ctx do
      fields = read!(ctx)
      rows = for note <- ~w(x y), do: %{"_type" => "row", "note" => note, "link" => ctx.seen.id}
      resp = update(ctx.key, ctx.post, %{custom_fields: Map.put(fields, "rows", rows)})

      assert refused?(resp)
      assert refusal_text(resp) =~ "send each item with its _id"
      assert stored(ctx.post.id) == ctx.before
    end

    test "refuses an item that moved past another and hid a reference", ctx do
      %{seen: seen} = ctx
      fields = read!(ctx)
      [r1, r2, r3] = Enum.map(fields["rows"], &Map.delete(&1, "_id"))

      for rows <- [[r2, r1, r3], [r2, Map.put(r1, "link", seen.id), r3]] do
        resp = update(ctx.key, ctx.post, %{custom_fields: Map.put(fields, "rows", rows)})
        assert refused?(resp)
        assert refusal_text(resp) =~ "send each item with its _id"
        assert stored(ctx.post.id) == ctx.before
      end

      # With their ids they may move.
      [r1, r2, r3] = fields["rows"]
      moved = write!(ctx, Map.put(fields, "rows", [r2, r1, r3]))
      assert for(row <- moved["rows"], do: row["note"]) == ~w(r2 r1 r3)
      assert get_in(moved, ["rows", Access.at(1), "link", "id"]) == ctx.hidden.id
    end

    test "keeps them in items it edits", ctx do
      %{hidden: hidden} = ctx
      fields = read!(ctx)
      [p1, p2] = fields["parts"]
      assert p1["link"] == nil
      [leaf] = p1["inner"]

      p1 =
        p1 |> Map.put("note", "e1") |> Map.put("inner", [Map.put(leaf, "note", "m1")])

      # Items are told apart by their `_id`, so they may move.
      assert %{"parts" => [%{"note" => "p2"}, item]} =
               write!(ctx, Map.put(fields, "parts", [p2, p1]))

      assert %{"note" => "e1", "inner" => [%{"note" => "m1", "link" => inner_link}]} = item
      assert item["link"]["id"] == hidden.id
      assert item["_settings"] == %{"tone" => "calm"}
      assert inner_link["id"] == hidden.id
    end

    test "can still replace one, but not name one", ctx do
      fields = read!(ctx)
      assert write!(ctx, %{"see" => ctx.seen.id})["see"]["id"] == ctx.seen.id

      for name <- ["see", "sees"] do
        resp = update(ctx.key, ctx.post, %{custom_fields: Map.put(fields, name, ctx.hidden.id)})
        assert refused?(resp)
      end
    end
  end

  test "a private unique value is not named by a write that moves the record", ctx do
    field!(ctx.admin, %{
      name: "code",
      label: "Secret code",
      private: true,
      validation: %{"unique" => true}
    })

    CMS.create_post!(
      %{title: "T", slug: "t-#{uniq()}", locale: "es", custom_fields: %{"code" => @canary}},
      actor: ctx.admin
    )

    post = ctx |> draft!() |> filled!(ctx, %{"code" => @canary})
    resp = update(ctx.key, post, %{locale: "es"})

    assert refused?(resp)
    body = refusal_text(resp)
    assert body =~ "one of its values is already in use"
    refute body =~ "code"
    refute body =~ "Secret"
    refute body =~ @canary

    # An editor is told which.
    assert {:error, error} = CMS.update_post(post, %{locale: "es"}, actor: ctx.admin)
    assert Exception.message(error) =~ "Secret code (code) is already in use"
  end

  test "an editor's own write is unchanged", ctx do
    post = draft!(ctx)
    written = filled!(post, ctx, %{"secret" => @canary})
    assert written.custom_fields == %{"motto" => "SHOWN", "secret" => @canary}
  end
end
