defmodule KilnCMS.CMS.HiddenFieldsProbeTest do
  @moduledoc """
  `HiddenFields.touches_custom_fields?/1`: a query touches `custom_fields` when
  its caller named the column anywhere in a filter, sort or distinct, and when
  anyone compares or orders by the whole map. What
  `Preparations.CustomFieldQuery` builds for one declared field does not.
  """
  use ExUnit.Case, async: true

  import Ash.Expr

  alias Ash.Query.BooleanExpression
  alias Ash.Query.Ref
  alias KilnCMS.CMS.Category
  alias KilnCMS.CMS.HiddenFields
  alias KilnCMS.CMS.Post

  require Ash.Query
  require Ash.Sort

  defmodule Opaque do
    @moduledoc false
    defstruct [:held]
  end

  defmodule InElixir do
    @moduledoc false
    use Ash.Resource.Calculation

    @impl true
    def calculate(records, _opts, _context), do: Enum.map(records, fn _ -> nil end)
  end

  defmodule WithExpression do
    @moduledoc false
    use Ash.Resource.Calculation

    @impl true
    def expression(opts, _context), do: expr(get_path(^ref(opts[:column]), ["a"]))
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  # Calculations that reach the column without holding a reference to it.
  defmodule Indirect do
    @moduledoc false
    use Ash.Resource, domain: KilnCMS.CMS.HiddenFieldsProbeTest.Domain

    attributes do
      uuid_primary_key :id
      attribute :custom_fields, :map, public?: true
      attribute :slug, :string, public?: true
    end

    calculations do
      calculate :reads, :string, expr(get_path(custom_fields, ["secret"])), public?: true
      # Names a calculation that reads it, and one that names that.
      calculate :through, :string, expr(reads), public?: true
      calculate :twice_through, :boolean, expr(through == "x" or slug == "y"), public?: true
      # Names the column only in its SQL.
      calculate :in_sql, :boolean, expr(fragment("custom_fields->>'secret' = ?", "x")),
        public?: true

      calculate :round, :string, expr(about), public?: true
      calculate :about, :string, expr(round), public?: true
      calculate :plain, :boolean, expr(slug == "reads"), public?: true
    end
  end

  @path %{"custom_fields" => %{"at_path" => ["secret"], "eq" => "x"}}

  defp input(resource \\ Post, filter),
    do: resource |> Ash.Query.new() |> Ash.Query.filter_input(filter)

  defp with_expression(expression),
    do: %{Ash.Query.new(Post) | filter: %Ash.Filter{resource: Post, expression: expression}}

  defp touches?(query), do: HiddenFields.touches_custom_fields?(query)

  # A reference as `Ash.Filter.parse_input/2` leaves it.
  defp from_input(name \\ :custom_fields), do: %Ref{attribute: name, resource: Post, input?: true}

  defp calculation(module, opts, name) do
    %Ash.Query.Calculation{
      name: name,
      calc_name: name,
      module: module,
      opts: opts,
      context: %Ash.Resource.Calculation.Context{}
    }
  end

  describe "a filter from input" do
    test "on a path into the map" do
      assert touches?(input(@path))
      assert touches?(input(%{"custom_fields" => %{"at_path" => ["a", "b"], "is_nil" => true}}))
    end

    test "on the whole map" do
      assert touches?(input(%{"custom_fields" => %{"eq" => %{"a" => 1}}}))
      assert touches?(input(%{"custom_fields" => %{"is_nil" => false}}))
    end

    test "however deep the condition sits" do
      nested =
        Enum.reduce(1..12, @path, fn depth, inner ->
          case rem(depth, 3) do
            0 -> %{"not" => inner}
            1 -> %{"or" => [%{"slug" => "s#{depth}"}, inner]}
            2 -> %{"and" => [inner, %{"locale" => "en"}]}
          end
        end)

      assert touches?(input(nested))
    end

    test "through relationships" do
      assert touches?(input(%{"category" => %{"posts" => @path}}))
      assert touches?(input(Category, %{"posts" => @path}))

      assert touches?(
               input(Category, %{"not" => %{"posts" => %{"category" => %{"posts" => @path}}}})
             )
    end

    test "not when it names other columns, or only holds the name as a value" do
      refute touches?(
               input(%{"slug" => "custom_fields", "title" => %{"in" => ["custom_fields"]}})
             )

      refute touches?(input(%{"or" => [%{"published" => true}, %{"health" => "fresh"}]}))
      refute touches?(input(Category, %{"posts" => %{"slug" => "custom_fields"}}))
      refute touches?(Ash.Query.new(Post))
    end
  end

  describe "a filter written here" do
    test "does not touch the map by reading one key of it" do
      refute touches?(Ash.Query.filter(Post, get_path(custom_fields, ["motto"]) == "x"))
      refute touches?(Ash.Query.filter(Post, ilike(get_path(custom_fields, ["motto"]), "x%")))

      refute touches?(
               Ash.Query.filter(Post, fragment("? @> ?::jsonb", ^ref(:custom_fields), ^"{}"))
             )
    end

    test "does by comparing the whole map" do
      assert touches?(Ash.Query.filter(Post, custom_fields == ^%{"a" => 1}))
      assert touches?(Ash.Query.filter(Post, not is_nil(custom_fields)))
      assert touches?(Ash.Query.filter(Post, exists(category.posts, custom_fields == ^%{})))
    end

    test "is still refused beside a condition from input, and the other way round" do
      query = Post |> Ash.Query.filter(get_path(custom_fields, ["motto"]) == "x")
      refute touches?(Ash.Query.filter_input(query, %{"slug" => "s"}))
      assert touches?(Ash.Query.filter_input(query, @path))
    end
  end

  describe "a shape no parser gives today" do
    test "a reference from input inside any term is found" do
      for term <- [
            [from_input()],
            {:a, {:b, from_input()}},
            %{key: [%{deeper: from_input()}]},
            %{from_input() => true},
            [1, 2 | from_input()],
            %Opaque{held: [from_input()]},
            %Ash.Query.Call{name: :get_path, args: [from_input(), ["a"]]},
            %Ash.Query.Not{expression: %Ash.Query.Exists{path: [:category], expr: from_input()}},
            %Ash.Query.Parent{expr: from_input()},
            # The name alone, as a string.
            from_input("custom_fields")
          ] do
        assert touches?(with_expression(term)), inspect(term)

        assert touches?(
                 with_expression(%BooleanExpression{
                   op: :or,
                   left: from_input(:slug),
                   right: term
                 })
               )
      end
    end

    test "a reference that does not say where it came from counts as input" do
      unmarked = %Ref{attribute: :custom_fields, resource: Post}
      assert touches?(with_expression(%Ash.Query.Call{name: :get_path, args: [unmarked, ["a"]]}))

      written_here = %{unmarked | input?: false}

      refute touches?(
               with_expression(%Ash.Query.Call{name: :get_path, args: [written_here, ["a"]]})
             )
    end

    test "an expression node the walk does not know counts as touching" do
      # Any struct under `Ash.Query` or `Ash.Filter` not read above.
      unknown = %Ash.Query.Combination{}
      assert touches?(with_expression(unknown))
      assert touches?(with_expression(%BooleanExpression{op: :and, left: true, right: unknown}))
      assert touches?(with_expression([%{held: {unknown}}]))
    end

    test "values and terms no SQL is made from do not" do
      for term <- [
            %Opaque{held: [~D[2026-01-01], Decimal.new("1.5"), ~U[2026-01-01 00:00:00Z]]},
            %Opaque{held: fn -> :custom_fields end},
            %{"custom_fields" => "custom_fields"},
            [:slug, "custom_fields", 1.5, nil, self()],
            from_input(:slug)
          ] do
        refute touches?(with_expression(term)), inspect(term)
      end
    end

    test "a calculation named from input counts when anything in it reads the map" do
      reads =
        calculation(
          Ash.Resource.Calculation.Expression,
          [expr: expr(get_path(custom_fields, ["a"]))],
          :reads
        )

      other = calculation(Ash.Resource.Calculation.Expression, [expr: expr(slug == "a")], :other)

      assert touches?(with_expression(%Ref{attribute: reads, resource: Post, input?: true}))
      refute touches?(with_expression(%Ref{attribute: other, resource: Post, input?: true}))
      # Named by the code here, it is one this code vouches for.
      refute touches?(with_expression(%Ref{attribute: reads, resource: Post, input?: false}))

      given = calculation(WithExpression, [column: :custom_fields], :given)
      assert touches?(with_expression(%Ref{attribute: given, resource: Post, input?: true}))

      elsewhere = calculation(WithExpression, [column: :slug], :elsewhere)
      refute touches?(with_expression(%Ref{attribute: elsewhere, resource: Post, input?: true}))

      # Computed in Elixir, from fields this cannot see.
      unreadable = calculation(InElixir, [], :unreadable)
      assert touches?(with_expression(%Ref{attribute: unreadable, resource: Post, input?: true}))
    end

    test "a calculation named from input counts through the ones it names" do
      for {name, touches?} <- [
            reads: true,
            through: true,
            twice_through: true,
            in_sql: true,
            plain: false
          ] do
        filtered = input(Indirect, %{to_string(name) => %{"is_nil" => false}})
        assert touches?(filtered) == touches?, "filter on #{name}"

        assert touches?(Ash.Query.sort_input(Indirect, to_string(name))) == touches?,
               "sort on #{name}"

        assert touches?(Ash.Query.sort(Indirect, [{name, :desc}])) == touches?, "sort on #{name}"
      end

      # Written here, a name is not followed: this code vouches for it.
      refute touches?(Ash.Query.filter(Indirect, through == "x"))
    end

    # Ash itself follows such a pair without end when it builds a query (3.43.0),
    # so these are put together by hand: the walk must end by its own means.
    @tag timeout: 10_000
    test "calculations that name each other are followed once" do
      # `through` shows that a query put together this way is followed at all.
      for {name, touches?} <- [through: true, round: false, about: false] do
        calculation = Ash.Resource.Info.calculation(Indirect, name)
        ref = %Ref{attribute: calculation, resource: Indirect, input?: true}
        query = Ash.Query.new(Indirect)

        filtered = %{query | filter: %Ash.Filter{resource: Indirect, expression: ref}}
        assert touches?(filtered) == touches?, "filter on #{name}"
        assert touches?(%{query | sort: [{name, :desc}]}) == touches?, "sort on #{name}"
      end
    end

    test "an aggregate over a calculation that reads the map counts" do
      aggregate = fn field ->
        %Ash.Query.Aggregate{
          name: :agg,
          kind: :first,
          relationship_path: [:children],
          field: field,
          query: Ash.Query.new(Indirect)
        }
      end

      for {field, touches?} <- [
            reads: true,
            through: true,
            in_sql: true,
            plain: false,
            slug: false
          ] do
        ref = %Ref{attribute: aggregate.(field), resource: Indirect, input?: true}
        assert touches?(with_expression(ref)) == touches?, "aggregate of #{field}"
      end

      # The field is read on the resource the aggregate is over, not this one.
      over_posts = %Ash.Resource.Aggregate{
        name: :agg,
        kind: :first,
        relationship_path: [:posts],
        field: :health
      }

      category = %{Ash.Query.new(Category) | filter: %Ash.Filter{resource: Category}}
      ref = %Ref{attribute: over_posts, resource: Category, input?: true}
      refute touches?(%{category | filter: %Ash.Filter{resource: Category, expression: ref}})

      nowhere = %{over_posts | relationship_path: [:no_such_relationship]}
      ref = %Ref{attribute: nowhere, resource: Category, input?: true}
      assert touches?(%{category | filter: %Ash.Filter{resource: Category, expression: ref}})
    end

    test "an aggregate named from input counts when it reads the map" do
      aggregate = fn field, filter ->
        %Ash.Query.Aggregate{
          name: :agg,
          kind: :first,
          relationship_path: [:posts],
          field: field,
          query: Ash.Query.filter(Post, ^filter)
        }
      end

      over_map = aggregate.(:custom_fields, true)
      filtered = aggregate.(:slug, expr(get_path(custom_fields, ["a"]) == "x"))
      plain = aggregate.(:slug, expr(locale == "en"))

      assert touches?(
               with_expression(%Ref{attribute: over_map, resource: Category, input?: true})
             )

      assert touches?(
               with_expression(%Ref{attribute: filtered, resource: Category, input?: true})
             )

      refute touches?(with_expression(%Ref{attribute: plain, resource: Category, input?: true}))
    end
  end

  describe "a sort or a distinct" do
    test "on the map itself, whoever wrote it" do
      assert touches?(Ash.Query.sort(Post, custom_fields: :asc))
      assert touches?(Ash.Query.sort_input(Post, "-custom_fields"))
      assert touches?(Ash.Query.sort(Post, [:slug, {:custom_fields, :desc_nils_last}]))
      assert touches?(Ash.Query.distinct(Post, :custom_fields))
      assert touches?(Ash.Query.distinct_sort(Post, custom_fields: :asc))
    end

    test "not on an expression built here for one key" do
      key = expr(fragment("(? -> ?::text)", ^ref(:custom_fields), ^"motto"))
      refute touches?(Ash.Query.sort(Post, [{Ash.Sort.expr_sort(^key), :asc_nils_last}]))

      refute touches?(
               Ash.Query.sort(Post, [
                 {Ash.Sort.expr_sort(get_path(custom_fields, ["motto"])), :asc}
               ])
             )
    end

    test "not on other columns or on a calculation that reads other columns" do
      refute touches?(Ash.Query.sort_input(Post, "slug,-published_at,health,published"))
      refute touches?(Ash.Query.sort(Post, [:health, title: :desc]))
      refute touches?(Ash.Query.distinct(Post, [:slug]))
      refute touches?(Ash.Query.sort_input(Category, "-post_count"))
    end

    test "on a calculation of the resource that reads the map" do
      reads =
        calculation(
          Ash.Resource.Calculation.Expression,
          [expr: expr(get_path(custom_fields, ["a"]))],
          :reads
        )

      assert touches?(%{Ash.Query.new(Post) | sort: [{reads, :asc}]})

      assert touches?(%{
               Ash.Query.new(Post)
               | sort: [{:slug, :asc}, {%Opaque{held: from_input()}, :asc}]
             })
    end
  end

  # The walk follows a calculation or aggregate named from input. These hold it
  # to the resources the APIs serve: adding one that reaches `custom_fields`
  # would make it a filter or sort key for readers the map is masked for (it is
  # refused for them, so the read fails rather than leaks, but say so here
  # first).
  describe "the resources that hold or reach custom_fields" do
    @served [
      KilnCMS.CMS.Post,
      KilnCMS.CMS.Page,
      KilnCMS.CMS.Entry,
      KilnCMS.CMS.Category,
      KilnCMS.CMS.Tag,
      KilnCMS.CMS.TagGroup,
      KilnCMS.CMS.MediaItem
    ]

    defp reaches_content?(resource, seen \\ MapSet.new()) do
      cond do
        Ash.Resource.Info.attribute(resource, :custom_fields) ->
          true

        MapSet.member?(seen, resource) ->
          false

        true ->
          resource
          |> Ash.Resource.Info.public_relationships()
          |> Enum.any?(&reaches_content?(&1.destination, MapSet.put(seen, resource)))
      end
    end

    test "are these seven, of all that an API serves" do
      served =
        for domain <- Application.fetch_env!(:kiln_cms, :ash_domains),
            resource <- Ash.Domain.Info.resources(domain),
            AshJsonApi.Resource.Info.type(resource) || AshGraphql.Resource.Info.type(resource),
            reaches_content?(resource),
            do: resource

      assert Enum.sort(served) == Enum.sort(@served)
    end

    test "have no public calculation or aggregate that reaches the column" do
      for resource <- @served do
        computed =
          Ash.Resource.Info.public_calculations(resource) ++
            Ash.Resource.Info.public_aggregates(resource)

        assert computed != [] or resource == KilnCMS.CMS.TagGroup

        for %{name: name} = field <- computed, field.filterable? or field.sortable? do
          # As the parsers give it where they take it bare (`highlight` wants an
          # argument), and always as a reference to it by name.
          filtered = Ash.Query.filter_input(resource, %{to_string(name) => %{"is_nil" => false}})
          sorted = Ash.Query.sort_input(resource, to_string(name))
          named = %Ref{attribute: name, resource: resource, input?: true}

          by_name = %{
            Ash.Query.new(resource)
            | filter: %Ash.Filter{resource: resource, expression: named},
              sort: [{name, :asc}]
          }

          for query <- [filtered, sorted, by_name] do
            refute touches?(query), "#{inspect(resource)}.#{name} reads custom_fields"
          end
        end
      end
    end

    # AshJsonApi's `related` and `relationship` routes parse the request's
    # `filter` with `Ash.Query.filter/2` (`AshJsonApi.Controllers.Helpers
    # .fetch_related/2`): not as input, so its references are not marked as the
    # caller's and private attributes are accepted. A path into `custom_fields`
    # sent to such a route would look like one written here and pass. No
    # resource declares one today; one on a resource above needs that parse
    # closed first.
    test "serve no JSON:API route but the ones that parse a filter as input" do
      for resource <- @served, route <- AshJsonApi.Resource.Info.routes(resource) do
        assert route.type in [:get, :index, :post, :patch, :delete],
               "#{inspect(resource)} has a #{route.type} route at #{route.route}"
      end

      for domain <- Application.fetch_env!(:kiln_cms, :ash_domains),
          route <- AshJsonApi.Domain.Info.routes(domain) do
        refute route.type in [:get_related, :relationship],
               "#{inspect(domain)} has a #{route.type} route at #{route.route}"
      end
    end
  end
end
