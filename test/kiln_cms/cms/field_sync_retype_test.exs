defmodule KilnCMS.CMS.FieldSyncRetypeTest do
  @moduledoc """
  A field definitions file that changes a field's type (#3881): the plan counts
  what the conversion would lose, by running it without storing anything.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog

  alias KilnCMS.CMS
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.CMS.FieldSync
  alias KilnCMS.FixturePlugin.FieldTypes.Exploding
  alias KilnCMS.OrgFixtures

  defp uniq(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"
  defp slug, do: "fsr-#{System.unique_integer([:positive])}"

  defp field!(ctx, attrs) do
    base = %{label: "Field", field_type: :string}
    CMS.create_field_definition!(Map.merge(base, attrs), ctx.opts)
  end

  defp post!(ctx, fields),
    do: CMS.create_post!(%{title: "Post", slug: slug(), custom_fields: fields}, ctx.opts)

  defp export!(ctx) do
    {:ok, doc} = FieldSync.export(ctx.opts)
    doc
  end

  defp plan(ctx, doc, opts \\ []), do: FieldSync.import_doc(doc, ctx.opts ++ opts)

  # The file with `change` applied to every field of that name, at any depth.
  defp change(doc, name, change) do
    update_in(doc, ["owners", Access.all(), "fields"], &change_fields(&1, name, change))
  end

  defp change_fields(fields, name, change) do
    Enum.map(fields, fn field ->
      field = if field["name"] == name, do: Map.merge(field, change), else: field

      field
      |> Map.take(["link_fields", "group_fields", "item_types"])
      |> Map.reject(fn {_key, nested} -> is_nil(nested) end)
      |> Map.new(fn {key, nested} -> {key, change_fields(nested, name, change)} end)
      |> then(&Map.merge(field, &1))
    end)
  end

  defp stored(post) do
    %{rows: [row]} =
      KilnCMS.Repo.query!("SELECT custom_fields, lock_version FROM posts WHERE id = $1", [
        Ecto.UUID.dump!(post.id)
      ])

    row
  end

  defp type_of(definition),
    do:
      CMS.get_field_definition!(definition.id, authorize?: false, tenant: definition.org_id).field_type

  setup do
    org = OrgFixtures.org("fsr")

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "#{uniq("fsr")}@example.com",
        hashed_password: "x",
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    ctx = %{org: org, opts: [actor: admin, tenant: org.id]}
    Map.put(ctx, :count, field!(ctx, %{content_type: :post, name: uniq("count")}))
  end

  test "one that loses nothing goes ahead without a flag", ctx do
    post = post!(ctx, %{ctx.count.name => "5"})
    before = stored(post)
    doc = ctx |> export!() |> change(ctx.count.name, %{"field_type" => "integer"})

    assert {:ok, %{dry_run?: true, blocked: []}} = plan(ctx, doc)
    assert stored(post) == before

    assert {:ok, %{applied?: true, blocked: []}} = plan(ctx, doc, apply?: true)
    assert [%{} = fields, _version] = stored(post)
    assert fields == %{ctx.count.name => 5}
  end

  test "one that loses values is blocked with the numbers, and the flag allows them", ctx do
    posts = for value <- ["5", "five", "007"], do: post!(ctx, %{ctx.count.name => value})
    before = Enum.map(posts, &stored/1)
    doc = ctx |> export!() |> change(ctx.count.name, %{"field_type" => "integer"})
    path = "post.#{ctx.count.name}"

    for opts <- [[], [apply?: true]] do
      assert {:error, %{blocked: [%{path: ^path, reason: reason}]}} = plan(ctx, doc, opts)

      assert reason ==
               "changing its type would remove 1 stored value(s) the new type can't hold and " <>
                 "rewrite 1 that can't be converted back, on 2 record(s) (0 in the trash)"
    end

    # The dry run of what was allowed says the same, and stores nothing.
    assert {:ok, %{blocked: [%{path: ^path}]}} = plan(ctx, doc, allow_data_loss?: true)
    assert Enum.map(posts, &stored/1) == before
    assert type_of(ctx.count) == :string

    assert {:ok, %{applied?: true}} = plan(ctx, doc, apply?: true, allow_data_loss?: true)
    assert type_of(ctx.count) == :integer

    assert Enum.map(posts, &hd(stored(&1))) ==
             [%{ctx.count.name => 5}, %{}, %{ctx.count.name => 7}]
  end

  test "a plan with other numbers than the one shown is stale", ctx do
    post!(ctx, %{ctx.count.name => "five"})
    doc = ctx |> export!() |> change(ctx.count.name, %{"field_type" => "integer"})

    assert {:ok, shown} = plan(ctx, doc, allow_data_loss?: true)
    apply = [apply?: true, allow_data_loss?: true, expect_digest: FieldSync.digest(shown)]

    more = post!(ctx, %{ctx.count.name => "six"})
    assert {:error, :stale} = plan(ctx, doc, apply)
    assert type_of(ctx.count) == :string

    CMS.update_post!(more, %{custom_fields: %{ctx.count.name => "6"}}, ctx.opts)
    assert {:ok, %{applied?: true}} = plan(ctx, doc, apply)
  end

  test "more to lose by the time it runs than was planned refuses the import", ctx do
    posts = for value <- ["one", "two"], do: post!(ctx, %{ctx.count.name => value})
    before = Enum.map(posts, &stored/1)
    doc = ctx |> export!() |> change(ctx.count.name, %{"field_type" => "exploding"})

    # The count is told that one of them can't be cast, the conversion both.
    Process.put(Exploding.cast_key(), fn value ->
      asked = Process.put(:asked, Process.get(:asked, 0) + 1) || 0
      if asked == 0, do: {:ok, value}, else: {:error, "no"}
    end)

    assert {:error, %{errors: [%{messages: [message]}]}} =
             plan(ctx, doc, apply?: true, allow_data_loss?: true)

    assert message =~ "would remove 2 stored value(s)"
    assert Enum.map(posts, &stored/1) == before
    assert type_of(ctx.count) == :string
  end

  test "it is counted as the definition the import would store", ctx do
    # The file switches the list off and offers other options in one go.
    terms =
      field!(ctx, %{
        content_type: :post,
        name: uniq("terms"),
        field_type: :string,
        multiple: true
      })

    post = post!(ctx, %{terms.name => ["Red", "blue"]})

    doc =
      ctx
      |> export!()
      |> change(terms.name, %{
        "field_type" => "select",
        "options" => ["red", "blue"],
        "option_labels" => %{"red" => "Red"},
        "multiple" => true
      })

    assert {:error, %{blocked: [%{reason: reason}]}} = plan(ctx, doc)
    assert reason =~ "rewrite 1 that"
    refute reason =~ "remove"

    single = change(doc, terms.name, %{"multiple" => false})
    assert {:error, %{blocked: [%{reason: reason}]}} = plan(ctx, single)
    assert reason =~ "remove 1 stored value(s) the new type can't hold and rewrite 1 that"

    assert {:ok, _report} = plan(ctx, single, apply?: true, allow_data_loss?: true)
    assert hd(stored(post)) == %{terms.name => "red"}
  end

  test "nested fields are counted and converted by the same rules", ctx do
    box = field!(ctx, %{content_type: :post, name: uniq("box"), field_type: :group})
    size = field!(ctx, %{group_of_id: box.id, name: uniq("size")})
    field!(ctx, %{group_of_id: box.id, name: "unit"})
    sections = field!(ctx, %{content_type: :post, name: uniq("sec"), field_type: :flexible})
    hero = field!(ctx, %{flex_of_id: sections.id, name: "hero", field_type: :group})
    width = field!(ctx, %{group_of_id: hero.id, name: uniq("width")})

    post =
      post!(ctx, %{
        box.name => %{size.name => "5", "unit" => "m"},
        sections.name => [%{"_type" => "hero", width.name => "wide"}]
      })

    integer = %{"field_type" => "integer"}
    doc = ctx |> export!() |> change(size.name, integer)

    # Another value in the same group is no reason to block it.
    assert {:ok, %{blocked: []}} = plan(ctx, doc)

    doc = change(doc, width.name, integer)
    path = "post.#{sections.name}.hero.#{width.name}"
    assert {:error, %{blocked: [%{path: ^path, reason: reason}]}} = plan(ctx, doc)
    assert reason =~ "remove 1 stored"

    assert {:ok, _report} = plan(ctx, doc, apply?: true, allow_data_loss?: true)
    assert hd(stored(post)) == %{box.name => %{size.name => 5, "unit" => "m"}}
  end

  test "one that can't be counted is refused with the flag too, naming no value", ctx do
    post = post!(ctx, %{ctx.count.name => "sentinel words"})
    before = stored(post)
    doc = ctx |> export!() |> change(ctx.count.name, %{"field_type" => "exploding"})
    Process.put(Exploding.cast_key(), fn value -> raise ArgumentError, "bad #{value}" end)

    log =
      capture_log(fn ->
        for opts <- [[], [allow_data_loss?: true], [allow_data_loss?: true, apply?: true]] do
          assert {:error, %{applied?: false, errors: [%{messages: [message]}]} = report} =
                   plan(ctx, doc, opts)

          assert message =~ "can't be told"
          assert message =~ "raised ArgumentError"
          refute FieldSync.describe(report) =~ "sentinel"
        end
      end)

    refute log =~ "sentinel"
    assert stored(post) == before
    assert type_of(ctx.count) == :string
  end

  test "values that can't be reached are taken for stored ones", ctx do
    sections = field!(ctx, %{content_type: :post, name: uniq("sec"), field_type: :flexible})
    hero = field!(ctx, %{flex_of_id: sections.id, name: "hero", field_type: :group})

    cta =
      field!(ctx, %{
        group_of_id: hero.id,
        name: "cta",
        field_type: :reference,
        target_type: "page"
      })

    # Such a reference has no link fields: no write through the resource stores one.
    stray =
      Ash.Seed.seed!(
        FieldDefinition,
        %{link_of_id: cta.id, name: "stray", label: "S", field_type: :string, org_id: ctx.org.id},
        tenant: ctx.org.id
      )

    doc = export!(ctx)
    retyped = change(doc, "stray", %{"field_type" => "integer"})

    assert {:error, %{errors: [%{messages: [message]}]}} =
             plan(ctx, retyped, apply?: true, allow_data_loss?: true)

    assert message =~ "no longer resolves"
    assert type_of(stray) == :string

    without = change(doc, "cta", %{"link_fields" => []})
    path = "post.#{sections.name}.hero.cta.stray"
    assert {:error, %{blocked: [%{path: ^path}]}} = plan(ctx, without, prune?: true)
  end

  test "an import that changes a type has as long as the change itself", ctx do
    post!(ctx, %{ctx.count.name => "5"})
    test = self()

    Process.put(Exploding.cast_key(), fn value ->
      send(test, {:limit, KilnCMS.Repo.default_options(:transaction)})
      {:ok, value}
    end)

    doc = ctx |> export!() |> change(ctx.count.name, %{"field_type" => "exploding"})
    assert {:ok, _report} = plan(ctx, doc, apply?: true)

    # Once for the count, once for the conversion.
    limit = CMS.Changes.SyncFieldValues.retype_timeout()
    assert_received {:limit, [{:timeout, ^limit} | _]}
    assert_received {:limit, [{:timeout, ^limit} | _]}
    refute_received {:limit, _other}
    assert KilnCMS.Repo.default_options(:transaction) == []
  end
end
