defmodule Example.Catalog.ProductTrashedWritesTest do
  @moduledoc """
  An overlay's own update action may write a trashed row only when it says
  so at the action (#2530).

  `KilnCMS.CMS.Changes.RefuseTrashed` is registered on every update action
  `use KilnCMS.CMS.Content` generates, an overlay's own included, and its
  whole effect is a row filter, `is_nil(archived_at)`: a write to a trashed
  row matches no row and fails with `StaleRecord`
  (`KilnCMS.CMS.TrashedRowGuardTest` pins that against the database). So the
  question per action is whether the change adds that filter, and that is
  what this asks, without a database: the example catalog has no tables in a
  core build (`Kiln.CoreAgnosticTest`), but `projects/` compiles in every env.

  `Example.Catalog.Product.:retag` carries `Changes.AllowTrashedWrites`;
  everything else on the resource, the generated `:update` included, does not.
  """
  use ExUnit.Case, async: true

  alias Example.Catalog.Product
  alias KilnCMS.CMS.Changes.AllowTrashedWrites
  alias KilnCMS.CMS.Changes.RefuseTrashed

  # The changeset `RefuseTrashed` leaves for `action`: the filter it adds is
  # the only thing it does.
  defp guarded(resource, name, context \\ %{}) do
    resource
    |> Ash.Changeset.new()
    |> Map.put(:action, Ash.Resource.Info.action(resource, name))
    |> Map.put(:context, context)
    |> RefuseTrashed.change([], %{})
  end

  defp archived_at_filtered?(%{filter: nil}), do: false

  defp archived_at_filtered?(%{filter: filter}) do
    filter
    |> Ash.Filter.list_refs()
    |> Enum.any?(fn
      %{attribute: %{name: :archived_at}} -> true
      %{attribute: :archived_at} -> true
      _other -> false
    end)
  end

  test "the overlay's resource carries the trash guard like core's do" do
    modules =
      for %{change: {module, _}} <- Ash.Resource.Info.changes(Product, :update), do: module

    assert RefuseTrashed in modules
  end

  test ":retag, marked with AllowTrashedWrites, gets no trash filter" do
    assert RefuseTrashed.exempt?(Ash.Resource.Info.action(Product, :retag))
    refute archived_at_filtered?(guarded(Product, :retag))
  end

  test "the generated :update, not marked, is still refused a trashed row" do
    refute RefuseTrashed.exempt?(Ash.Resource.Info.action(Product, :update))
    assert archived_at_filtered?(guarded(Product, :update))
  end

  test "a product's exempt actions are core's and :retag, nothing else" do
    assert Enum.sort(RefuseTrashed.exempt_actions(Product)) ==
             Enum.sort([:retag | RefuseTrashed.exempt_actions()])
  end

  # The marker is read off the action definition. A caller cannot opt an
  # action out by naming the marker, or anything else, in the context.
  test "nothing in the caller's context switches the guard off" do
    context = %{allow_trashed_writes: true, private: %{allow_trashed_writes: true}}
    assert archived_at_filtered?(guarded(Product, :update, context))
  end

  # Ash checks a change's options only when the action runs, so the build
  # check is `Verifiers.AllowTrashedWritesMarker`, on every content resource
  # through `TrashedWritesExtension`. Spark reports a verifier's error as a
  # compile warning, which `--warnings-as-errors` fails.
  describe "the build check on the marker" do
    test "is on every content resource, the overlay's included" do
      for resource <- [Product, KilnCMS.CMS.Page, KilnCMS.CMS.Post, KilnCMS.CMS.Entry] do
        assert KilnCMS.CMS.TrashedWritesExtension in Spark.extensions(resource)
      end
    end

    test "passes the example's :retag" do
      assert :ok =
               KilnCMS.CMS.Verifiers.AllowTrashedWritesMarker.verify(Product.spark_dsl_config())
    end

    test "warns about a marker with no reason" do
      assert compile_warning("""
             actions do
               update :sweep do
                 change KilnCMS.CMS.Changes.AllowTrashedWrites
               end
             end
             """) =~ "required :reason option not found"
    end

    test "warns about a marker in the changes block, where it exempts nothing" do
      assert compile_warning("""
             actions do
               update :sweep
             end

             changes do
               change {KilnCMS.CMS.Changes.AllowTrashedWrites, reason: "r"}, on: [:update]
             end
             """) =~ "where it exempts nothing"
    end

    test "warns about a marker on an action that is not an update" do
      assert compile_warning("""
             actions do
               create :make do
                 change {KilnCMS.CMS.Changes.AllowTrashedWrites, reason: "r"}
               end
             end
             """) =~ "a create action"
    end

    test "warns about a marker with a where:, which would still exempt every call" do
      assert compile_warning("""
             actions do
               update :sweep do
                 change {KilnCMS.CMS.Changes.AllowTrashedWrites, reason: "r"},
                   where: [attribute_equals(:id, nil)]
               end
             end
             """) =~ "has a `where:`"
    end
  end

  # A bare resource carrying only the extension, not a content type: what is
  # checked is the verifier, and a content resource needs tables.
  defp compile_warning(body) do
    name = "Example.Catalog.ProductTrashedWritesTest.Probe#{System.unique_integer([:positive])}"

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      Code.compile_string("""
      defmodule #{name} do
        use Ash.Resource,
          domain: nil,
          validate_domain_inclusion?: false,
          extensions: [KilnCMS.CMS.TrashedWritesExtension]

        attributes do
          uuid_primary_key :id
        end

        #{body}
      end
      """)
    end)
  end

  describe "AllowTrashedWrites.init/1" do
    test "takes a reason" do
      assert {:ok, [reason: "a sweep"]} = AllowTrashedWrites.init(reason: "a sweep")
    end

    test "refuses a marker with no reason, or a blank one" do
      assert {:error, _} = AllowTrashedWrites.init([])
      assert {:error, _} = AllowTrashedWrites.init(reason: "  ")
      assert {:error, _} = AllowTrashedWrites.init(reason: :sweep)
    end
  end
end
