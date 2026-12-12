defmodule KilnCMS.CMS.Verifiers.AllowTrashedWritesMarker do
  @moduledoc """
  Warns at compile time about a content resource whose
  `KilnCMS.CMS.Changes.AllowTrashedWrites` marker would not do what it says
  (#2530). Spark reports a verifier's error as a compile warning, so a
  `--warnings-as-errors` build (CI, `mix precommit`) fails on it.

  Ash validates a change's options only when the action runs, so without this
  a marker with no `:reason` would compile and the action would crash on its
  first call. And a marker anywhere but an update action's own `change` list
  exempts nothing, because `KilnCMS.CMS.Changes.RefuseTrashed` reads only
  that list; an author who put it in the resource's `changes` block would
  believe the action opted out when it did not. A marker with a `where:`
  reads as a conditional exemption but exempts every call. Each is reported
  here.

  Hung off every content resource by `KilnCMS.CMS.TrashedWritesExtension`.
  """
  use Spark.Dsl.Verifier

  alias KilnCMS.CMS.Changes.AllowTrashedWrites
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl_state) do
    module = Verifier.get_persisted(dsl_state, :module)

    errors =
      Enum.flat_map(Verifier.get_entities(dsl_state, [:actions]), &action_errors(module, &1)) ++
        global_errors(module, Verifier.get_entities(dsl_state, [:changes]))

    case errors do
      [] -> :ok
      [error | _] -> {:error, error}
    end
  end

  defp action_errors(module, %{name: name, type: type} = action) do
    for {opts, change} <- markers(Map.get(action, :changes, [])),
        error <- [where_error(module, name, change) || action_error(module, name, type, opts)],
        error != nil,
        do: error
  end

  # `RefuseTrashed` reads the marker off the action, not per changeset, so a
  # `where:` on it would read as "exempt only these rows" and exempt them all.
  defp where_error(module, name, %Ash.Resource.Change{where: where})
       when where not in [nil, []] do
    error(module, [:actions, name], """
    #{inspect(AllowTrashedWrites)} on #{inspect(module)}.#{name} has a `where:`.

    The marker exempts the whole action from `KilnCMS.CMS.Changes.RefuseTrashed`, \
    whatever the `where:` says, so it cannot be conditional. Remove the `where:`, \
    or split the action.
    """)
  end

  defp where_error(_module, _name, _change), do: nil

  defp action_error(module, name, :update, opts) do
    case AllowTrashedWrites.init(opts) do
      {:ok, _opts} ->
        nil

      {:error, message} ->
        error(module, [:actions, name], """
        #{inspect(AllowTrashedWrites)} on #{inspect(module)}.#{name}: #{message}.

        Say why the action must write rows in the trash, e.g.

            change {#{inspect(AllowTrashedWrites)}, reason: "..."}
        """)
    end
  end

  defp action_error(module, name, type, _opts) do
    error(module, [:actions, name], """
    #{inspect(AllowTrashedWrites)} is on #{inspect(module)}.#{name}, a #{type} action.

    Only an update action can write a trashed row, so the marker does nothing \
    there. Remove it.
    """)
  end

  defp global_errors(module, changes) do
    for {_opts, _change} <- markers(changes) do
      error(module, [:changes], """
      #{inspect(AllowTrashedWrites)} is in #{inspect(module)}'s `changes` block, \
      where it exempts nothing: `KilnCMS.CMS.Changes.RefuseTrashed` reads only an \
      update action's own `change` list.

      Move it into the update action that must write trashed rows.
      """)
    end
  end

  defp markers(changes) do
    for %Ash.Resource.Change{change: {AllowTrashedWrites, opts}} = change <- changes,
        do: {opts, change}
  end

  defp error(module, path, message),
    do: DslError.exception(module: module, path: path, message: message)
end
