defmodule KilnCMS.Backups.Restore.DatabaseFacts do
  @moduledoc """
  What the restore preflight reads from the app's database (part of #2226):
  its version, encoding and locale, extensions, size, replica state, the
  app role's rights, and the migrations it has applied. It reads nothing
  about sessions, grants or replication slots.

  ## How it keeps to reading

  Every read is in a transaction of its own (`read_only/2`), and so are the
  preflight's reads of the run and the backup lock:

    * `SET TRANSACTION READ ONLY` comes first. Postgres must report the
      transaction as read-only before the read runs. From then on it refuses
      anything that writes, and a transaction can't go back to read-write.
    * It's always rolled back, even when the read works.
    * The statements here are fixed at compile time and take no parameters.

  A read-only transaction doesn't stop advisory locks, so nothing here takes
  one. Like any read, these can change Postgres's own statistics.

  Each read stands alone, so one that fails doesn't stop the others.

  ## Deadlines

  A statement gets 5 seconds, and a wait for a lock 2. The whole read,
  including the waits for a connection and to connect, gets 10 (`Bounded`).
  If the first read can't reach the database or runs out of time, the others
  aren't tried.

  ## What comes back

  Typed values or a fixed code, never an error's text. The queries aren't
  logged.
  """

  alias KilnCMS.Backups.Restore.Bounded
  alias KilnCMS.Repo

  @deadline_ms 10_000
  @statement_ms 5_000
  @lock_ms 2_000
  # How long this side waits for one statement: past the server's own limit.
  @query_ms @statement_ms + 1_000

  @max_versions 100_000
  @name ~r/\A[A-Za-z0-9_-]{1,63}\z/
  @locale ~r/\A[A-Za-z0-9_.@ -]{1,64}\z/

  @server "SELECT pg_catalog.current_setting('server_version_num')"

  # The first read decides whether the others are tried.
  @reads [
    encoding:
      "SELECT pg_catalog.pg_encoding_to_char(d.encoding), d.datcollate, d.datctype " <>
        "FROM pg_catalog.pg_database d WHERE d.datname = pg_catalog.current_database()",
    extensions_installed: "SELECT e.extname::text FROM pg_catalog.pg_extension e",
    extensions_available: "SELECT a.name::text FROM pg_catalog.pg_available_extensions a",
    size_bytes: "SELECT pg_catalog.pg_database_size(pg_catalog.current_database())",
    role:
      "SELECT r.rolsuper, r.rolcreatedb, pg_catalog.pg_get_userbyid(d.datdba) = current_user " <>
        "FROM pg_catalog.pg_roles r, pg_catalog.pg_database d " <>
        "WHERE r.rolname = current_user AND d.datname = pg_catalog.current_database()",
    replica: "SELECT pg_catalog.pg_is_in_recovery()",
    migrations: "SELECT m.version FROM public.schema_migrations m LIMIT #{@max_versions + 1}"
  ]

  @type error ::
          :unreachable
          | :timeout
          | :refused
          | :no_privilege
          | :table_missing
          | :locked
          | :query_failed
          | :read_failed
          | :unexpected_value

  @type fact(value) :: {:ok, value} | {:error, error()}

  @type t :: %{
          server: fact(%{major: pos_integer(), version: String.t()}),
          encoding: fact(%{encoding: String.t(), collate: String.t(), ctype: String.t()}),
          extensions_installed: fact([String.t()]),
          extensions_available: fact([String.t()]),
          size_bytes: fact(non_neg_integer()),
          role: fact(%{superuser: boolean(), createdb: boolean(), owner: boolean()}),
          replica: fact(boolean()),
          migrations: fact(MapSet.t(integer()))
        }

  @doc "Every fact, each read on its own."
  @spec read() :: t()
  def read do
    server = fact(:server, @server)

    others =
      case server do
        {:error, code} when code in [:unreachable, :timeout] ->
          for {name, _sql} <- @reads, do: {name, {:error, code}}

        _read ->
          for {name, sql} <- @reads, do: {name, fact(name, sql)}
      end

    Map.new([{:server, server} | others])
  end

  @doc "Every fact as unread, for a caller that has no database to read."
  @spec unread(error()) :: t()
  def unread(code),
    do: Map.new([:server | Keyword.keys(@reads)], &{&1, {:error, code}})

  @doc false
  # The statements `read/0` sends, for the tests that check what they call.
  @spec statements() :: [String.t()]
  def statements, do: [@server | Keyword.values(@reads)]

  @doc """
  Run `fun` in a read-only transaction that is always rolled back (see the
  moduledoc), and return `{:ok, result}` or `{:error, code}`.

  `fun` runs in another process, on that transaction's connection. `:deadline`
  (milliseconds, default 10 seconds) limits the whole call.
  """
  @spec read_only((-> result), keyword()) :: {:ok, result} | {:error, error()}
        when result: term()
  def read_only(fun, opts \\ []) when is_function(fun, 0) do
    deadline = Keyword.get(opts, :deadline, @deadline_ms)

    case Bounded.run(fn -> transaction(fun, deadline) end, deadline) do
      {:ok, result} -> result
      {:error, :timeout} -> {:error, :timeout}
      {:error, :crashed} -> {:error, :read_failed}
    end
  end

  # `sql` is one of `@reads`, fixed at compile time.
  # sobelow_skip ["SQL.Query"]
  defp fact(name, sql) do
    with {:ok, rows} <- read_only(fn -> query!(sql).rows end), do: value(name, rows)
  end

  # Always rolled back, so a result comes back as the rollback's reason.
  defp transaction(fun, deadline) do
    read = fn ->
      query!("SET TRANSACTION READ ONLY")
      query!("SET LOCAL statement_timeout = #{@statement_ms}")
      query!("SET LOCAL lock_timeout = #{@lock_ms}")
      # Nothing is read unless Postgres says so itself.
      %{rows: [["on"]]} = query!("SHOW transaction_read_only")
      Repo.rollback({:read, fun.()})
    end

    case Repo.transaction(read, timeout: deadline, log: false) do
      {:error, {:read, result}} -> {:ok, result}
      _never -> {:error, :read_failed}
    end
  rescue
    # A boundary: only an error's kind leaves.
    error -> {:error, code(error)}
  end

  # Every caller passes a statement fixed at compile time, with no parameters.
  # sobelow_skip ["SQL.Query"]
  defp query!(sql), do: Repo.query!(sql, [], timeout: @query_ms, log: false)

  defp code(%Postgrex.Error{postgres: %{code: :undefined_table}}), do: :table_missing
  defp code(%Postgrex.Error{postgres: %{code: :insufficient_privilege}}), do: :no_privilege
  defp code(%Postgrex.Error{postgres: %{code: :lock_not_available}}), do: :locked
  defp code(%Postgrex.Error{postgres: %{code: :query_canceled}}), do: :timeout
  defp code(%Postgrex.Error{}), do: :query_failed
  defp code(%DBConnection.ConnectionError{}), do: :unreachable
  defp code(%Ash.Error.Forbidden{}), do: :refused
  defp code(_error), do: :read_failed

  ## Values

  # A value in an unexpected shape is unknown, not shown.
  defp value(:server, [[<<version::binary-size(6)>>]]) do
    case Integer.parse(version) do
      {number, ""} -> {:ok, %{major: div(number, 10_000), version: version}}
      _other -> {:error, :unexpected_value}
    end
  end

  defp value(:encoding, [[encoding, collate, ctype]])
       when is_binary(encoding) and is_binary(collate) and is_binary(ctype) do
    if Enum.all?([encoding, collate, ctype], &(&1 =~ @locale)),
      do: {:ok, %{encoding: encoding, collate: collate, ctype: ctype}},
      else: {:error, :unexpected_value}
  end

  # A name no checked dump extension can have is left out.
  defp value(name, rows) when name in [:extensions_installed, :extensions_available],
    do: {:ok, Enum.sort(for [extension] <- rows, extension =~ @name, do: extension)}

  defp value(:size_bytes, [[bytes]]) when is_integer(bytes) and bytes >= 0, do: {:ok, bytes}

  defp value(:role, [[superuser, createdb, owner]])
       when is_boolean(superuser) and is_boolean(createdb) and is_boolean(owner),
       do: {:ok, %{superuser: superuser, createdb: createdb, owner: owner}}

  defp value(:replica, [[replica]]) when is_boolean(replica), do: {:ok, replica}

  defp value(:migrations, rows) when length(rows) <= @max_versions do
    versions = for [version] when is_integer(version) <- rows, do: version

    if length(versions) == length(rows),
      do: {:ok, MapSet.new(versions)},
      else: {:error, :unexpected_value}
  end

  defp value(_name, _rows), do: {:error, :unexpected_value}
end
