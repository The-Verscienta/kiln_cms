defmodule KilnCMS.CMS.FieldValueLockTest do
  @moduledoc """
  `KilnCMS.CMS.FieldValueLock` without a second connection: what a write costs,
  which definition changes refuse it, which actions carry the guard, and the
  order a several-field write takes its locks in. The interleavings are in
  `field_value_lock_race_test.exs`.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.Test.QueryCounting, only: [queries: 1]

  require Ash.Query

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes
  alias KilnCMS.CMS.FieldSync
  alias KilnCMS.I18n.SharedFields

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "value-lock-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    opts = [actor: admin]
    %{opts: opts, subtitle: field!(opts), summary: field!(opts)}
  end

  defp unique(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp slug, do: "value-lock-#{System.unique_integer([:positive])}"

  defp field!(opts, attrs \\ %{}) do
    %{content_type: :post, name: unique("field"), label: "Field", field_type: :string}
    |> Map.merge(attrs)
    |> CMS.create_field_definition!(opts)
  end

  defp post!(fields, opts),
    do: CMS.create_post!(%{title: "Cost", slug: slug(), custom_fields: fields}, opts)

  defp guards(queries) do
    Enum.count(queries, fn %{sql: sql} ->
      sql =~ "advisory_xact_lock_shared" or sql =~ "statement_timeout"
    end)
  end

  # `{guard queries, all queries}` of one ordinary save.
  defp cost(post, attrs, opts) do
    {_saved, queries} = queries(fn -> CMS.update_post!(post, attrs, opts) end)
    {guards(queries), length(queries)}
  end

  describe "what an ordinary save pays" do
    test "nothing for the title or a value already set, two queries for a new one", ctx do
      %{subtitle: subtitle, summary: summary, opts: opts} = ctx
      [a, b, c, d] = for _ <- 1..4, do: post!(%{subtitle.name => "Set"}, opts)
      CMS.update_post!(a, %{custom_fields: %{subtitle.name => "Warm"}}, opts)

      assert {0, _all} = cost(b, %{title: "Retitled"}, opts)
      assert {0, editing} = cost(c, %{custom_fields: %{subtitle.name => "Edited"}}, opts)
      assert {2, introducing} = cost(d, %{custom_fields: %{summary.name => "First"}}, opts)
      assert introducing == editing + 2
    end

    test "two queries however many fields are new, and for a changed group", ctx do
      box = field!(ctx.opts, %{field_type: :group})
      width = field!(ctx.opts, %{content_type: nil, group_of_id: box.id, name: "width"})
      post = post!(%{box.name => %{width.name => "1"}}, ctx.opts)

      both = %{ctx.subtitle.name => "First", ctx.summary.name => "First"}
      assert {2, _all} = cost(post, %{custom_fields: both}, ctx.opts)

      post = CMS.get_post!(post.id, ctx.opts)
      same = %{box.name => %{width.name => "1"}, ctx.subtitle.name => "Edited"}
      assert {0, _all} = cost(post, %{custom_fields: same}, ctx.opts)

      post = CMS.get_post!(post.id, ctx.opts)
      assert {2, _all} = cost(post, %{custom_fields: %{box.name => %{"width" => "2"}}}, ctx.opts)
    end

    test "a working copy pays against what the record and its draft hold", ctx do
      post = post!(%{ctx.subtitle.name => "Live"}, ctx.opts)
      post = CMS.publish_post!(post, %{}, ctx.opts)

      hold = fn fields ->
        post = CMS.get_post!(post.id, ctx.opts)
        held = %{fields: %{"custom_fields" => fields}}
        {_saved, queries} = queries(fn -> CMS.save_post_working_copy!(post, held, ctx.opts) end)
        guards(queries)
      end

      assert hold.(%{ctx.subtitle.name => "Held"}) == 0
      assert hold.(%{ctx.summary.name => "New"}) == 2
      assert hold.(%{ctx.summary.name => "Newer"}) == 0
    end

    test "a create with no fields pays nothing, one with fields two", ctx do
      create = fn fields ->
        {_post, queries} = queries(fn -> post!(fields, ctx.opts) end)
        guards(queries)
      end

      assert create.(%{}) == 0
      assert create.(%{ctx.subtitle.name => "a", ctx.summary.name => "b"}) == 2
    end
  end

  describe "a definition changed between building a save and running it" do
    defp build(post, fields, opts),
      do: Ash.Changeset.for_update(post, :update, %{custom_fields: fields}, opts)

    test "a new label, or a new field beside it, lets the save through", ctx do
      save = build(post!(%{}, ctx.opts), %{ctx.subtitle.name => "First"}, ctx.opts)
      CMS.update_field_definition!(ctx.subtitle, %{label: "Other", required: true}, ctx.opts)
      field!(ctx.opts)

      assert Ash.update!(save).custom_fields[ctx.subtitle.name] == "First"
    end

    test "a new sub-field lets a first value of its group through", ctx do
      box = field!(ctx.opts, %{field_type: :group})
      field!(ctx.opts, %{content_type: nil, group_of_id: box.id, name: "width"})
      save = build(post!(%{}, ctx.opts), %{box.name => %{"width" => "1"}}, ctx.opts)
      field!(ctx.opts, %{content_type: nil, group_of_id: box.id, name: "height"})

      assert Ash.update!(save).custom_fields[box.name] == %{"width" => "1"}
    end

    test "a new name or type, a list in place of one value, or a delete refuses it", ctx do
      terms = field!(ctx.opts, %{field_type: :select, options: ["a"]})

      for {field, value, change} <- [
            {ctx.subtitle, "x",
             &CMS.update_field_definition!(&1, %{name: unique("to")}, ctx.opts)},
            {terms, "a", &CMS.update_field_definition!(&1, %{multiple: true}, ctx.opts)},
            {field!(ctx.opts), "5",
             &CMS.update_field_definition!(&1, %{field_type: :integer}, ctx.opts)},
            {ctx.summary, "x", &CMS.destroy_field_definition!(&1, ctx.opts)}
          ] do
        save = build(post!(%{}, ctx.opts), %{field.name => value}, ctx.opts)
        change.(field)
        assert {:error, %{errors: [%StaleRecord{}]}} = Ash.update(save)
      end
    end

    test "a deleted item type refuses the first item of it", ctx do
      sections = field!(ctx.opts, %{field_type: :flexible})

      hero =
        field!(ctx.opts, %{
          content_type: nil,
          flex_of_id: sections.id,
          name: "hero",
          field_type: :group
        })

      field!(ctx.opts, %{content_type: nil, group_of_id: hero.id, name: "headline"})
      item = %{"_type" => "hero", "headline" => "Late"}
      save = build(post!(%{}, ctx.opts), %{sections.name => [item]}, ctx.opts)

      CMS.destroy_field_definition!(hero, %{purge_items?: true}, ctx.opts)
      assert {:error, %{errors: [%StaleRecord{}]}} = Ash.update(save)
    end

    test "refuses a shared-field copy planned from the old definitions", ctx do
      shared =
        field!(ctx.opts, %{content_type: :page, name: unique("price"), localization: :shared})

      slug = slug()
      page = &CMS.create_page!(Map.merge(%{title: "P", slug: slug}, &1), ctx.opts)
      source = page.(%{locale: "en", custom_fields: %{shared.name => "10"}})
      source = CMS.publish_page!(source, %{}, ctx.opts)
      sibling = page.(%{locale: "fr"})

      CMS.update_field_definition!(shared, %{name: unique("cost")}, ctx.opts)

      assert {:error, %{errors: [%StaleRecord{}]}} =
               SharedFields.sync(source, [shared], attributes: %{shared: [], fallback: []})

      assert CMS.get_page!(sibling.id, ctx.opts).custom_fields == %{}
    end
  end

  # An action that builds the custom fields and forgets the guard would strand
  # a value again, silently.
  test "every content action that builds custom fields is guarded" do
    builders = [
      Changes.ApplyCustomFields,
      Changes.StageWorkingFields,
      Changes.PromoteWorkingCopy,
      KilnCMS.I18n.Changes.ApplySharedFields
    ]

    guards = [Changes.GuardNewFieldValues, Changes.RefreshCustomFields]

    for resource <- [CMS.Page, CMS.Post, CMS.Entry],
        action <- Ash.Resource.Info.actions(resource),
        action.type in [:create, :update] do
      modules = for %{change: {module, _opts}} <- action.changes, do: module

      if Enum.any?(builders, &(&1 in modules)) do
        assert Enum.any?(guards, &(&1 in modules)),
               "#{inspect(resource)}.#{action.name} builds custom fields without a guard"
      end
    end
  end

  # What a `PATCH` to the API runs, a bulk write of one: its unique values are
  # locked before its record's own hooks, where the field's lock is taken in any
  # other write.
  test "a bulk write of one locks the field before its unique value, and once", ctx do
    code = field!(ctx.opts, %{validation: %{"unique" => true}})
    post = post!(%{}, ctx.opts)

    {result, queries} =
      queries(fn ->
        KilnCMS.CMS.Post
        |> Ash.Query.filter(id == ^post.id)
        |> Ash.bulk_update(
          :update,
          %{custom_fields: %{code.name => "one"}},
          [strategy: [:atomic, :stream], return_errors?: true] ++ ctx.opts
        )
      end)

    assert %Ash.BulkResult{status: :success} = result
    assert guards(queries) == 2

    sql = Enum.map(queries, & &1.sql)
    field = Enum.find_index(sql, &(&1 =~ "advisory_xact_lock_shared"))
    value = Enum.find_index(sql, &(&1 =~ "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))"))
    assert field < value
  end

  describe "an import" do
    # Field by field in the file's order, and the file names them in the
    # opposite order to the one their locks are taken in.
    test "locks every field it rewrites first, sorted, before any value", ctx do
      terms = for _ <- 1..3, do: field!(ctx.opts, %{field_type: :select, options: ["a"]})
      post!(Map.new(terms, &{&1.name, "a"}), ctx.opts)
      sorted = terms |> Enum.map(&Changes.SyncFieldValues.lock_key("posts", &1)) |> Enum.sort()
      key = Map.new(terms, &{&1.name, Changes.SyncFieldValues.lock_key("posts", &1)})

      document =
        edited(ctx.opts, fn fields ->
          fields
          |> Enum.map(&if(key[&1["name"]], do: Map.put(&1, "multiple", true), else: &1))
          |> Enum.sort_by(&(key[&1["name"]] || ""), :desc)
        end)

      queries = import!(document, ctx.opts)
      {keys, locked} = first_locks(queries)
      assert Enum.take_every(keys, 2) == sorted
      assert locked < Enum.find_index(queries, &(&1.sql =~ "WITH c AS"))
    end

    # Label edits, and the rules phase after every field, write a definition
    # too: one locked after values were rewritten could wait for a rename that
    # waits for those values.
    test "locks the definitions of every field it writes first, sorted", ctx do
      terms = field!(ctx.opts, %{field_type: :select, options: ["a"]})
      post!(%{terms.name => "a"}, ctx.opts)

      changes = %{
        terms.name => %{"multiple" => true},
        ctx.subtitle.name => %{"label" => "Other"},
        ctx.summary.name => %{
          "visible_when" => %{"field" => terms.name, "op" => "eq", "value" => "a"}
        }
      }

      document =
        edited(ctx.opts, fn fields ->
          Enum.map(fields, &Map.merge(&1, Map.get(changes, &1["name"], %{})))
        end)

      queries = import!(document, ctx.opts)

      rows = Enum.find_index(queries, &(&1.sql =~ ~r/FROM field_definitions.*FOR UPDATE/s))
      %{sql: sql, params: [ids]} = Enum.at(queries, rows)
      assert sql =~ ~r/ORDER BY id\s+FOR UPDATE/

      assert MapSet.new(ids, &Ecto.UUID.load!/1) ==
               MapSet.new([terms, ctx.subtitle, ctx.summary], & &1.id)

      # And the field locks of only the one whose values it rewrites.
      {keys, locked} = first_locks(queries)
      assert hd(keys) == Changes.SyncFieldValues.lock_key("posts", terms)
      assert length(keys) == 2
      assert rows < locked
    end
  end

  defp edited(opts, fun) do
    {:ok, document} = FieldSync.export(opts)
    update_in(document, ["owners", Access.all(), "fields"], fun)
  end

  defp import!(document, opts) do
    {result, queries} = queries(fn -> FieldSync.import_doc(document, [apply?: true] ++ opts) end)
    assert {:ok, %{applied?: true}} = result
    queries
  end

  # The keys of the first exclusive field lock taken, and where it was.
  defp first_locks(queries) do
    at = Enum.find_index(queries, &(&1.sql =~ "SELECT pg_advisory_xact_lock(hash"))

    case Enum.at(queries, at).params do
      [keys] when is_list(keys) -> {keys, at}
      keys -> {keys, at}
    end
  end
end
