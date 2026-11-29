defmodule KilnCMS.Backups.Before.MigrateBoundaryTest do
  @moduledoc """
  The pre-migrate backup runs with the new release's code on the old schema
  (#2228), so nothing it can reach may read an Ash resource or Oban: a pending
  migration may have changed exactly the table such a read needs.

  This walks the call graph, function by function, from `Release.migrate/0,1`
  and every function of `KilnCMS.Backups.Before.Migrate`, through each remote
  call into a `KilnCMS`/`Kiln` module and each local call inside one, reading
  the compiled abstract code. It fails on any call into `Ash`, `AshPostgres`,
  `AshOban`, `Oban`, or a resource module whose data layer is not embedded.
  `KilnCMS.Backups` is the domain module, so it is walked per function: the
  config readers it calls are fine, a code interface is not.

  Calls made through a function value (`apply/3`, a capture passed in) are
  not followed; the seams `Release.migrate/1` takes are test-only.
  """
  use ExUnit.Case, async: true

  @forbidden_prefixes [Ash, AshPostgres, AshOban, Oban] |> Enum.map(&inspect/1)

  test "nothing reachable from the pre-migrate path calls Ash, Oban or a stored resource" do
    roots =
      [{KilnCMS.Release, :migrate, 0}, {KilnCMS.Release, :migrate, 1}] ++
        for {name, arity} <- functions(KilnCMS.Backups.Before.Migrate),
            do: {KilnCMS.Backups.Before.Migrate, name, arity}

    {seen, violations} = walk(roots, MapSet.new(), [])

    assert violations == [],
           "forbidden calls reachable:\n" <> Enum.map_join(violations, "\n", &format/1)

    # The walk really went where the backup goes.
    for mfa <- [
          {KilnCMS.Backups.Before, :before, 2},
          {KilnCMS.Backups.Command, :cmd, 4},
          {KilnCMS.Backups.Manifest, :write, 3},
          {KilnCMS.Backups.Preflight, :check, 3},
          {KilnCMS.Backups, :pg_connection, 1}
        ],
        do: assert(mfa in seen, "the walk never reached #{format({mfa, mfa})}")
  end

  test "the walk catches an Ash call" do
    {_seen, violations} = walk([{KilnCMS.Backups, :list_runs!, 1}], MapSet.new(), [])
    assert violations != []
  end

  defp walk([], seen, violations), do: {seen, violations}

  defp walk([mfa | rest], seen, violations) do
    if MapSet.member?(seen, mfa) do
      walk(rest, seen, violations)
    else
      seen = MapSet.put(seen, mfa)
      {next, bad} = calls(mfa)
      walk(next ++ rest, seen, Enum.map(bad, &{mfa, &1}) ++ violations)
    end
  end

  # The calls in one function's body: those to follow, and those forbidden.
  defp calls({module, name, arity}) do
    case clauses(module, name, arity) do
      nil ->
        {[], []}

      clauses ->
        clauses
        |> collect(module, [])
        |> Enum.uniq()
        |> Enum.reduce({[], []}, &classify/2)
    end
  end

  defp classify({m, _f, _a} = callee, {follow, bad}) do
    cond do
      forbidden?(m) -> {follow, [callee | bad]}
      ours?(m) -> {[callee | follow], bad}
      true -> {follow, bad}
    end
  end

  defp collect({:call, _, {:remote, _, {:atom, _, m}, {:atom, _, f}}, args}, self, acc),
    do: collect(args, self, [{m, f, length(args)} | acc])

  defp collect({:call, _, {:atom, _, f}, args}, self, acc),
    do: collect(args, self, [{self, f, length(args)} | acc])

  defp collect(
         {:fun, _, {:function, {:atom, _, m}, {:atom, _, f}, {:integer, _, a}}},
         _self,
         acc
       ),
       do: [{m, f, a} | acc]

  defp collect({:fun, _, {:function, f, a}}, self, acc) when is_atom(f), do: [{self, f, a} | acc]

  defp collect(tuple, self, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> collect(self, acc)

  defp collect(list, self, acc) when is_list(list),
    do: Enum.reduce(list, acc, &collect(&1, self, &2))

  defp collect(_leaf, _self, acc), do: acc

  defp forbidden?(module) do
    name = inspect(module)

    Enum.any?(@forbidden_prefixes, &(name == &1 or String.starts_with?(name, &1 <> "."))) or
      stored_resource?(module)
  end

  defp ours?(module) do
    name = inspect(module)
    String.starts_with?(name, "KilnCMS.") or String.starts_with?(name, "Kiln.")
  end

  defp stored_resource?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :spark_dsl_config, 0) and
      Ash.Resource.Info.resource?(module) and
      Ash.DataLayer.data_layer(module) != Ash.DataLayer.Simple and
      not Ash.Resource.Info.embedded?(module)
  end

  defp functions(module) do
    for {:function, _, name, arity, _} <- forms(module), do: {name, arity}
  end

  defp clauses(module, name, arity) do
    Enum.find_value(forms(module), fn
      {:function, _, ^name, ^arity, clauses} -> clauses
      _other -> nil
    end)
  end

  defp forms(module) do
    key = {__MODULE__, module}

    case Process.get(key) do
      nil ->
        forms =
          with {_mod, beam, _path} <- :code.get_object_code(module),
               {:ok, {_, [abstract_code: {:raw_abstract_v1, forms}]}} <-
                 :beam_lib.chunks(beam, [:abstract_code]) do
            forms
          else
            _no_code -> []
          end

        Process.put(key, forms)
        forms

      forms ->
        forms
    end
  end

  defp format({{m, f, a}, {cm, cf, ca}}),
    do: "#{inspect(m)}.#{f}/#{a} -> #{inspect(cm)}.#{cf}/#{ca}"
end
