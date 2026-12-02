defmodule KilnCMS.Test.ScratchDatabase do
  @moduledoc """
  Throwaway PostgreSQL databases for tests that need a real server rather than
  the sandbox: a restore, a dump, separate connections.

  Every name starts with `prefix/0` and a random suffix, is checked to be free
  before it is created, and is dropped by the test that created it. Writers
  call `assert_connected!/2` first, so a connection that somehow reached
  another database refuses before it changes anything.
  """
  import ExUnit.Assertions

  @prefix "kiln_pqb_"

  @doc "The prefix every scratch database name starts with."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc """
  Creates a new database named `prefix/0` + `tag` + a random suffix, after
  checking that no database has that name, and drops it when the test exits.
  Returns the name.
  """
  @spec create!(String.t()) :: String.t()
  def create!(tag) do
    name = @prefix <> tag <> "_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    true = Regex.match?(~r/\A[a-z0-9_]+\z/, name)

    admin!(fn conn ->
      %{rows: []} = Postgrex.query!(conn, "SELECT 1 FROM pg_database WHERE datname = $1", [name])
      Postgrex.query!(conn, ~s(CREATE DATABASE "#{name}"), [])
    end)

    ExUnit.Callbacks.on_exit(fn -> drop!(name) end)
    name
  end

  @doc "Drops a database this module created."
  @spec drop!(String.t()) :: :ok
  def drop!(name) do
    true = String.starts_with?(name, @prefix)
    admin!(&Postgrex.query!(&1, ~s[DROP DATABASE IF EXISTS "#{name}" WITH (FORCE)], []))
    :ok
  end

  @doc "Asserts that `conn` is connected to `name`."
  @spec assert_connected!(GenServer.server(), String.t()) :: :ok
  def assert_connected!(conn, name) do
    assert %{rows: [[^name]]} = Postgrex.query!(conn, "SELECT current_database()", [])
    :ok
  end

  @doc "Postgrex options for `database`, on the test Repo's server."
  @spec conn_opts(String.t()) :: keyword()
  def conn_opts(database) do
    config = KilnCMS.Repo.config()

    [
      hostname: config[:hostname] || "localhost",
      port: config[:port] || 5432,
      username: config[:username],
      password: config[:password],
      database: database
    ]
  end

  @doc "A `postgres://` URL for `database`, on the test Repo's server."
  @spec url(String.t()) :: String.t()
  def url(database) do
    opts = conn_opts(database)

    userinfo =
      case {opts[:username], opts[:password]} do
        {nil, _} -> ""
        {user, nil} -> "#{encode(user)}@"
        {user, password} -> "#{encode(user)}:#{encode(password)}@"
      end

    "postgres://#{userinfo}#{opts[:hostname]}:#{opts[:port]}/#{database}"
  end

  @doc "Runs `fun` with a connection to the server's maintenance database."
  @spec admin!((pid() -> result)) :: result when result: term()
  def admin!(fun) do
    {:ok, conn} = Postgrex.start_link(conn_opts("postgres"))

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end

  defp encode(value), do: URI.encode(to_string(value), &URI.char_unreserved?/1)
end
