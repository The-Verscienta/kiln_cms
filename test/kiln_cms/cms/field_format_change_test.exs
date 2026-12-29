defmodule KilnCMS.CMS.FieldFormatChangeTest do
  @moduledoc """
  Making a plain text field formatted text (#3944): what it holds goes through
  the cast a save of the new field would use, at every depth, under the rules of
  a change of type (`field_retype_values_test.exs`).
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Errors.FieldValuesWouldBeLost
  alias KilnCMS.CMS.FieldSync
  alias KilnCMS.CMS.TextFormat

  doctest KilnCMS.CMS.FormattedValues

  @password "password123456"
  @typed "<p>Hi<script>alert(1)</script></p>"
  @all %{rewrite_at_most: 100, remove_at_most: 100}

  defp uniq(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
  defp slug, do: "ffc-#{System.unique_integer([:positive])}"

  defp field!(ctx, attrs) do
    base = %{label: "Field", field_type: :text, format: :plain}
    CMS.create_field_definition!(Map.merge(base, attrs), ctx.opts)
  end

  defp top!(ctx, attrs \\ %{}),
    do: field!(ctx, Map.merge(%{content_type: :post, name: uniq("body")}, attrs))

  defp post!(ctx, fields),
    do: CMS.create_post!(%{title: "Post", slug: slug(), custom_fields: fields}, ctx.opts)

  defp fields(ctx, post), do: CMS.get_post!(post.id, ctx.opts).custom_fields

  defp format(ctx, field, attrs \\ %{}),
    do: CMS.update_field_definition(field, Map.put(attrs, :format, :rich), ctx.opts)

  setup do
    email = "#{uniq("ffc")}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })

    {:ok, admin} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    %{admin: admin, opts: [actor: admin], clean: TextFormat.sanitize(@typed)}
  end

  test "asks with the numbers, then stores what a save would", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    same = post!(ctx, %{body.name => "<p>Fine</p>"})
    assert fields(ctx, post)[body.name] == @typed

    assert {:error, %{errors: [%FieldValuesWouldBeLost{removed: 0, rewritten: 1}]}} =
             format(ctx, body)

    assert fields(ctx, post)[body.name] == @typed

    assert {:ok, %{format: :rich}} = format(ctx, body, %{rewrite_at_most: 1})
    assert fields(ctx, post)[body.name] == ctx.clean
    refute ctx.clean =~ "script"
    assert fields(ctx, same)[body.name] == "<p>Fine</p>"
  end

  test "the other way round changes nothing", ctx do
    body = top!(ctx, %{format: :rich})
    post = post!(ctx, %{body.name => "<p>Hi</p>"})
    before = CMS.get_post!(post.id, ctx.opts).lock_version

    assert {:ok, _} = CMS.update_field_definition(body, %{format: :plain}, ctx.opts)
    assert CMS.get_post!(post.id, ctx.opts).lock_version == before
    assert fields(ctx, post)[body.name] == "<p>Hi</p>"
  end

  test "reaches unpublished changes", ctx do
    body = top!(ctx)
    post = ctx |> post!(%{body.name => "one"}) |> CMS.publish_post!(%{}, ctx.opts)
    held = %{"custom_fields" => %{body.name => @typed}}
    {:ok, _} = CMS.save_post_working_copy(post, %{fields: held}, ctx.opts)

    assert {:ok, _} = format(ctx, body, @all)
    working = CMS.get_post!(post.id, ctx.opts).working_fields
    assert working["custom_fields"][body.name] == ctx.clean
  end

  test "reaches a group's rows, an item, its settings, a nested item and a link", ctx do
    group = top!(ctx, %{field_type: :group, multiple: true})
    row = field!(ctx, %{group_of_id: group.id, name: "note"})

    flexible = top!(ctx, %{field_type: :flexible})
    card = field!(ctx, %{flex_of_id: flexible.id, name: "card", field_type: :group})
    text = field!(ctx, %{group_of_id: card.id, name: "note"})
    setting = field!(ctx, %{group_of_id: card.id, name: "hint", item_setting: true})
    inner = field!(ctx, %{group_of_id: card.id, name: "inner", field_type: :flexible})
    cell = field!(ctx, %{flex_of_id: inner.id, name: "cell", field_type: :group})
    nested = field!(ctx, %{group_of_id: cell.id, name: "note"})

    reference = top!(ctx, %{field_type: :reference, target_type: "page", multiple: true})
    link = field!(ctx, %{link_of_id: reference.id, name: "note"})
    target = CMS.create_page!(%{title: "Target", slug: slug()}, ctx.opts)

    post =
      post!(ctx, %{
        group.name => [%{"note" => @typed}],
        flexible.name => [
          %{
            "_type" => "card",
            "note" => @typed,
            "_settings" => %{"hint" => @typed},
            "inner" => [%{"_type" => "cell", "note" => @typed}]
          }
        ],
        reference.name => [%{"id" => target.id, "link" => %{"note" => @typed}}]
      })

    for field <- [row, text, setting, nested, link] do
      assert {:error, %{errors: [%FieldValuesWouldBeLost{}]}} = format(ctx, field)
      assert {:ok, _} = format(ctx, field, @all)
    end

    stored = fields(ctx, post)
    refute Jason.encode!(stored) =~ "script"
    assert [%{"note" => clean}] = stored[group.name]
    assert clean == ctx.clean
    assert [%{"_settings" => %{"hint" => ^clean}}] = stored[flexible.name]

    [edge] =
      KilnCMS.CMS.ContentLink
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&(&1.source_id == post.id))

    assert edge.metadata == %{"note" => clean}
  end

  test "a published record's artifact follows", ctx do
    body = top!(ctx)
    post = ctx |> post!(%{body.name => @typed}) |> CMS.publish_post!(%{}, ctx.opts)
    KilnCMS.DataCase.drain_oban()

    served = fn ->
      ctx.conn |> get("/api/content/post/#{post.slug}") |> json_response(200)
    end

    assert served.()["custom_fields"][body.name] == @typed
    assert {:ok, _} = format(ctx, body, @all)
    KilnCMS.DataCase.drain_oban()
    assert served.()["custom_fields"][body.name] == ctx.clean
  end

  test "a point-in-time read of a version from before", ctx do
    body = top!(ctx)
    post = ctx |> post!(%{body.name => @typed}) |> CMS.publish_post!(%{}, ctx.opts)
    then = DateTime.utc_now()
    assert {:ok, _} = format(ctx, body, @all)

    assert {:ok, artifact, _} =
             KilnCMS.Firing.PointInTime.read(post.org_id, CMS.Post, post.id, :json, then)

    refute Jason.encode!(artifact) =~ "script"
  end

  test "an artifact never holds what a formatted field should not", ctx do
    body = top!(ctx, %{format: :rich})
    post = post!(ctx, %{})

    # As a release that did not convert it left it.
    KilnCMS.Repo.query!("UPDATE posts SET custom_fields = $1 WHERE id = $2", [
      %{body.name => @typed},
      Ecto.UUID.dump!(post.id)
    ])

    post = CMS.get_post!(post.id, ctx.opts)
    assert KilnCMS.Firing.CustomFields.resolve(post).values[body.name] == ctx.clean
  end

  test "a former name another field has now is that field's", _ctx do
    now = ~U[2026-05-01 00:00:00Z]
    rich = %{name: "intro", former_names: ["body"], field_type: :text, format: :rich}
    plain = %{name: "body", field_type: :text, format: :plain, inserted_at: now}
    sanitize = &KilnCMS.CMS.FormattedValues.sanitize(%{"body" => @typed}, [rich, plain], &1)

    assert sanitize.(DateTime.add(now, 1)) == %{"body" => @typed}
    assert sanitize.(nil) == %{"body" => @typed}
    refute sanitize.(DateTime.add(now, -1))["body"] =~ "script"
  end

  test "a definition that became text since it was read is refused", ctx do
    stale = top!(ctx, %{field_type: :string})
    post = post!(ctx, %{stale.name => @typed})
    {:ok, _} = CMS.update_field_definition(stale, %{field_type: :text}, ctx.opts)

    assert {:error, %{errors: errors}} = format(ctx, stale)
    assert Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))
    assert CMS.get_field_definition!(stale.id, ctx.opts).format == :plain
    assert fields(ctx, post)[stale.name] == @typed
  end

  test "a save built before it is refused", ctx do
    body = top!(ctx)
    post = post!(ctx, %{})

    save =
      Ash.Changeset.for_update(post, :update, %{custom_fields: %{body.name => @typed}}, ctx.opts)

    assert {:ok, _} = format(ctx, body)
    assert {:error, %{errors: [%Ash.Error.Changes.StaleRecord{}]}} = Ash.update(save)
    refute Map.has_key?(fields(ctx, post), body.name)
  end

  test "a field definitions file is blocked with the numbers, and the flag allows it", ctx do
    body = top!(ctx)
    post = post!(ctx, %{body.name => @typed})
    {:ok, doc} = FieldSync.export(ctx.opts)

    doc =
      update_in(
        doc,
        ["owners", Access.all(), "fields", Access.filter(&(&1["name"] == body.name))],
        &Map.put(&1, "format", "rich")
      )

    assert {:error, %{blocked: [%{reason: reason}]}} =
             FieldSync.import_doc(doc, ctx.opts ++ [apply?: true])

    assert reason =~ "making it formatted text would rewrite 1 "

    assert {:ok, %{applied?: true}} =
             FieldSync.import_doc(doc, ctx.opts ++ [apply?: true, allow_data_loss?: true])

    assert fields(ctx, post)[body.name] == ctx.clean
  end

  describe "in the fields admin" do
    defp open(ctx) do
      {:ok, lv, _html} =
        ctx.conn
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(ctx.admin)
        |> live(~p"/editor/fields")

      lv
    end

    test "a field of the record asks first", ctx do
      body = top!(ctx)
      post = post!(ctx, %{body.name => @typed})
      lv = open(ctx)
      lv |> element("#field-#{body.id}-edit") |> render_click()
      form = "#edit-field-#{body.id}"

      lv |> form(form, field_definition: %{format: "rich"}) |> render_submit()
      render_async(lv, 2_000)

      dialog = "#retype-#{body.id}"
      assert has_element?(lv, "#{dialog}-title", "formatted text?")
      assert has_element?(lv, "#{dialog}-rewritten", "1 value")
      assert fields(ctx, post)[body.name] == @typed

      lv |> element("#{dialog}-confirm", "Make it formatted") |> render_click()
      assert render_async(lv, 2_000) =~ "Saved."
      assert fields(ctx, post)[body.name] == ctx.clean
    end

    test "a sub-field's form offers the choice, and one line only for plain text", ctx do
      group = top!(ctx, %{field_type: :group, multiple: true})
      lv = open(ctx)
      lv |> element("#field-#{group.id}-sub-fields-add") |> render_click()
      form = "#link-field-form-new-#{group.id}"

      lv |> form(form, link_field: %{label: "Note", field_type: "string"}) |> render_change()
      refute has_element?(lv, "#{form}-format-plain")

      lv |> form(form, link_field: %{label: "Note", field_type: "text"}) |> render_change()
      assert has_element?(lv, "#{form}-format-rich[checked]")
      refute has_element?(lv, "#{form}-widget")

      lv |> form(form, link_field: %{format: "plain"}) |> render_change()
      assert has_element?(lv, "#{form}-widget input[value=single_line]")

      lv
      |> form(form, link_field: %{format: "plain", widget: "single_line"})
      |> render_submit()

      assert [%{name: "note", format: :plain, widget: "single_line"}] =
               CMS.get_field_definition!(group.id, authorize?: false, load: [:group_fields])
               |> KilnCMS.CMS.FieldDefinition.group_fields()
    end

    test "a link field's too, and formatting it asks first", ctx do
      reference = top!(ctx, %{field_type: :reference, target_type: "page", multiple: true})
      link = field!(ctx, %{link_of_id: reference.id, name: "note"})
      target = CMS.create_page!(%{title: "Target", slug: slug()}, ctx.opts)

      post =
        post!(ctx, %{reference.name => [%{"id" => target.id, "link" => %{"note" => @typed}}]})

      lv = open(ctx)
      lv |> element("#link-field-#{link.id} button[phx-click=link_edit]") |> render_click()
      form = "#link-field-form-#{link.id}"
      assert has_element?(lv, "#{form}-format-plain[checked]")

      lv |> form(form, link_field: %{format: "rich"}) |> render_submit()
      render_async(lv, 2_000)
      lv |> element("#retype-#{link.id}-confirm") |> render_click()
      render_async(lv, 2_000)
      assert [%{"link" => %{"note" => clean}}] = fields(ctx, post)[reference.name]
      assert clean == ctx.clean
    end
  end
end
