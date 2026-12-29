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

  # The domains whose reads a test can fail.
  @events for domain <- [:cms, :accounts, :security],
              type <- [:start, :stop, :exception],
              do: [:ash, domain, :read, type]

  @doc """
  Runs `fun` with the database gone during every read of `resource` (its short
  name): the process doing the read is pointed at a repo that doesn't exist.

  The read **raises** (`Ash.Error.Unknown`), whoever the actor is. A database
  that is down answers `{:error, _}` instead: `error_reads/3`.

  `action:` fails only that action's reads, and `only: n` only the nth of the
  reads that count (from 1), for a failure that is over by the next one. `if:` is
  asked before each read, in the process doing it.
  """
  @spec fail_reads(atom(), (-> result), keyword()) :: result when result: term()
  def fail_reads(resource, fun, opts \\ []),
    do: with_repo(resource, :kiln_test_repo_that_is_gone, fun, opts)

  @doc """
  `fail_reads/3`, but as when the database is down: the process doing the read
  is pointed at a repo nothing listens behind, so AshPostgres answers the read
  with `{:error, _}`. Takes the same options.
  """
  @spec error_reads(atom(), (-> result), keyword()) :: result when result: term()
  def error_reads(resource, fun, opts \\ []) do
    # Its own pool, not the sandbox's; a read is dropped from its queue at once.
    {:ok, repo} =
      Repo.start_link(
        name: nil,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        hostname: "127.0.0.1",
        port: 1,
        queue_target: 1,
        queue_interval: 1,
        log: false
      )

    try do
      with_repo(resource, repo, fun, opts)
    after
      Supervisor.stop(repo)
    end
  end

  defp with_repo(resource, repo, fun, opts) do
    key = {__MODULE__, make_ref()}
    only = opts[:only]
    now? = opts[:if] || fn -> true end
    count = :atomics.new(1, [])

    before = fn ->
      if (:atomics.add_get(count, 1, 1) == only or is_nil(only)) and now?.() do
        Process.put(key, Repo.get_dynamic_repo())
        Repo.put_dynamic_repo(repo)
      end
    end

    restore = fn ->
      if repo = Process.delete(key), do: Repo.put_dynamic_repo(repo)
    end

    around_reads(resource, before, restore, fun, opts)
  end

  @doc """
  How many reads of `resource` `fun` makes: what `only:` can go up to.
  """
  @spec count_reads(atom(), (-> term()), keyword()) :: pos_integer()
  def count_reads(resource, fun, opts \\ []) do
    count = :atomics.new(1, [])
    around_reads(resource, fn -> :atomics.add(count, 1, 1) end, fn -> :ok end, fun, opts)
    :atomics.get(count, 1)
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
  def handle([:ash, _domain, :read, event], _measurements, metadata, config) do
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
