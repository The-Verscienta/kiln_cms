defmodule KilnCMS.Backups.Restore.NoDatabaseTest do
  @moduledoc """
  `KilnCMS.Release.preflight/3` with a database that can't be used (part of
  #2226): a closed port, a server that accepts connections and never
  answers, a login the server refuses, and a database name it doesn't have.
  Each runs in a VM of its own with a real connection pool, since this
  suite's sandbox has a working one.

  The last two connect to this suite's own server: one as a role, and one
  to a database name, that the server's own lists show don't exist. Nothing
  is created. The output must name none of the connection's details.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.Test.RestoreFixtures

  alias KilnCMS.Repo

  # A hung server takes about 15 seconds: 10 for the first read, and 5 for
  # the repo to stop.
  @moduletag timeout: 180_000

  for how <- [:closed, :hung, :login_refused, :no_such_database] do
    test "#{how}: the files are still checked, and no connection detail is shown" do
      how = unquote(how)
      dir = backup_dir!()
      dump!(dir)
      stub = pg_restore!(backup_dir!())
      settings = settings(how)
      script = Path.join(dir, "run.exs")

      File.write!(script, """
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      if #{inspect(how)} == :closed, do: :gen_tcp.close(listener)

      for {key, value} <- #{inspect(config(), limit: :infinity)},
          do: Application.put_env(:kiln_cms, key, value)

      settings = #{inspect(settings)}
      settings = if settings[:port], do: settings, else: Keyword.put(settings, :port, port)
      IO.puts("PORT \#{settings[:port]}")

      Application.put_env(:kiln_cms, KilnCMS.Repo,
        settings ++ [pool: DBConnection.ConnectionPool,
                     show_sensitive_data_on_connection_error: true])

      {code, output} =
        KilnCMS.Release.preflight(
          ["preflight", #{inspect(stamp())}, "--json"],
          [mode: :eval, dir: #{inspect(dir)}, pg_restore: #{inspect(stub)}],
          logger_to_stderr: fn -> :ok end
        )

      IO.puts("RESULT " <> IO.iodata_to_binary(output))
      System.halt(code)
      """)

      paths = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])
      started = System.monotonic_time(:millisecond)

      {output, status} =
        System.cmd(System.find_executable("elixir"), paths ++ [script], stderr_to_stdout: true)

      assert System.monotonic_time(:millisecond) - started < 120_000
      assert status == 1, output
      assert [_, port] = Regex.run(~r/^PORT (\d+)$/m, output), output
      assert [_, json] = Regex.run(~r/^RESULT (.*)$/m, output), output
      shown = String.replace(output, ~r/^PORT \d+\n/m, "")

      for detail <- [
            settings[:password],
            settings[:username],
            settings[:database],
            settings[:hostname],
            "#{settings[:hostname]}:#{port}",
            ":" <> port
          ],
          do: refute(shown =~ detail, "#{how}: #{inspect(detail)} is shown")

      assert %{"ok" => false, "error" => nil, "checks_finished" => false} =
               report = Jason.decode!(json)

      assert Enum.any?(report["checks"], &(&1["code"] == "checksum_matches"))

      for {_name, fact} <- report["facts"]["database"],
          do: assert(%{"known" => false} = fact)
    end
  end

  # What the VM's repo is given. A `nil` port is the test's own listener.
  defp settings(how) when how in [:closed, :hung] do
    [
      hostname: "127.0.0.1",
      port: nil,
      username: "made_up_role",
      password: "MADEUPMARK",
      database: "made_up_database"
    ]
  end

  defp settings(how) do
    own = Repo.config()
    role = "kiln_r226_absent_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    db = "kiln_cms_r226_absent_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

    # The server's own lists say neither exists.
    assert %{rows: []} =
             Repo.query!("SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = $1", [role])

    assert %{rows: []} =
             Repo.query!("SELECT 1 FROM pg_catalog.pg_database WHERE datname = $1", [db])

    {username, database} =
      case how do
        :login_refused -> {role, own[:database]}
        :no_such_database -> {own[:username], db}
      end

    [
      hostname: own[:hostname],
      port: own[:port] || 5432,
      username: username,
      password: "MADEUPMARK",
      database: database
    ]
  end

  defp config,
    do: [ash_domains: Application.fetch_env!(:kiln_cms, :ash_domains), ecto_repos: [KilnCMS.Repo]]
end
