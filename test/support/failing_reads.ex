defmodule KilnCMS.Test.FailingReads do
  @moduledoc """
  Makes one resource's reads fail, or be refused, **for the calling test
  only**, in the middle of something that otherwise works (#2264).

  Ash runs its telemetry handlers in the process doing the read, so a handler
  can change something just before that read and put it back right after. The
  writes before it have already worked, and everything after it works too.
  There's no DDL, which would lock the table for every other test.

  Covers the test's own process and the ones it started, such as a LiveView,
  which carry its pid in `$callers`.
  """

  alias KilnCMS.Repo

  @events for type <- [:start, :stop, :exception], do: [:ash, :cms, :read, type]

  @doc """
  Runs `fun` with the database gone during every read of `resource` (its short
  name): the process doing the read is pointed at a repo that doesn't exist.

  The read **raises** (`Ash.Error.Unknown`), whoever the actor is. To test a
  read that answers with an error instead, refuse it: with
  `KilnCMS.Forms.with_actor/2` for the form pipeline's own reads, or with
  `around_reads/5`.

  `action:` fails only that action's reads.
  """
  @spec fail_reads(atom(), (-> result), keyword()) :: result when result: term()
  def fail_reads(resource, fun, opts \\ []) do
    key = {__MODULE__, make_ref()}

    before = fn ->
      Process.put(key, Repo.get_dynamic_repo())
      Repo.put_dynamic_repo(:kiln_test_repo_that_is_gone)
    end

    restore = fn ->
      if repo = Process.delete(key), do: Repo.put_dynamic_repo(repo)
    end

    around_reads(resource, before, restore, fun, opts)
  end

  @doc """
  Runs `fun`, with `before` run just before each read of `resource` and
  `restore` just after it, both in the process doing the read. `restore` also
  runs once at the end, in the test's process.

  Raises if there was no such read, so a test can't pass because the code
  stopped doing it. `action:` covers only that action's reads.
  """
  @spec around_reads(atom(), (-> term()), (-> term()), (-> result), keyword()) :: result
        when result: term()
  def around_reads(resource, before, restore, fun, opts \\ []) do
    id = {__MODULE__, make_ref()}

    config = %{
      id: id,
      pid: self(),
      resource: resource,
      action: opts[:action],
      before: before,
      restore: restore
    }

    :ok = :telemetry.attach_many(id, @events, &__MODULE__.handle/4, config)

    try do
      result = fun.()

      receive do
        {^id, :read} -> result
      after
        0 -> raise "no read of #{inspect(resource)} happened"
      end
    after
      :telemetry.detach(id)
      restore.()
      flush(id)
    end
  end

  @doc false
  def handle([:ash, :cms, :read, event], _measurements, metadata, config) do
    if metadata.resource_short_name == config.resource and
         config.action in [nil, metadata.action] and ours?(config.pid) do
      if event == :start do
        send(config.pid, {config.id, :read})
        config.before.()
      else
        config.restore.()
      end
    end
  end

  defp ours?(pid), do: pid == self() or pid in Process.get(:"$callers", [])

  defp flush(id) do
    receive do
      {^id, :read} -> flush(id)
    after
      0 -> :ok
    end
  end
end
