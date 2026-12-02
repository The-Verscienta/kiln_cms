defmodule KilnCMS.Backups.Restore.NoDatabaseTest do
  @moduledoc """
  `KilnCMS.Release.preflight/3` with a database that can't be used (part of
  #2226): a closed port, and a server that accepts connections and never
  answers. Each runs in a VM of its own with a real connection pool, since
  this suite's sandbox has a working one. It connects only to a local port
  the test chose, never to a database.
  """
  use ExUnit.Case, async: true

  import KilnCMS.Test.RestoreFixtures

  # A hung server takes about 15 seconds: 10 for the first read, and 5 for
  # the repo to stop.
  @moduletag timeout: 180_000

  for how <- [:closed, :hung] do
    test "#{how}: the files are still checked, within the deadlines" do
      dir = backup_dir!()
      dump!(dir)
      stub = pg_restore!(backup_dir!())
      script = Path.join(dir, "run.exs")

      File.write!(script, """
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      if #{inspect(unquote(how))} == :closed, do: :gen_tcp.close(listener)

      for {key, value} <- #{inspect(config(), limit: :infinity)},
          do: Application.put_env(:kiln_cms, key, value)

      Application.put_env(:kiln_cms, KilnCMS.Repo,
        hostname: "127.0.0.1", port: port, username: "made_up", password: "MADEUPMARK",
        database: "made_up", pool: DBConnection.ConnectionPool,
        show_sensitive_data_on_connection_error: true)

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
      refute output =~ "MADEUPMARK"
      assert [_, json] = Regex.run(~r/^RESULT (.*)$/m, output), output

      assert %{"ok" => false, "error" => nil, "checks_finished" => false} =
               report = Jason.decode!(json)

      assert Enum.any?(report["checks"], &(&1["code"] == "checksum_matches"))

      for {_name, fact} <- report["facts"]["database"],
          do: assert(%{"known" => false} = fact)
    end
  end

  defp config,
    do: [ash_domains: Application.fetch_env!(:kiln_cms, :ash_domains), ecto_repos: [KilnCMS.Repo]]
end
