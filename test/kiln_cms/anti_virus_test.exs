defmodule KilnCMS.AntiVirusTest do
  @moduledoc """
  `KilnCMS.AntiVirus` (part of #2263): only `:clean` lets a file through, and
  no setting, crash or crowd turns into one.

  `async: false`: the configuration is application env, and the gate is this
  node's own.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.AntiVirus
  alias KilnCMS.AntiVirus.Gate
  alias KilnCMS.AntiVirusStub
  alias KilnCMS.FakeClamd
  alias KilnCMS.Media.TransformGate

  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    original = Application.get_env(:kiln_cms, AntiVirus)

    on_exit(fn ->
      if original,
        do: Application.put_env(:kiln_cms, AntiVirus, original),
        else: Application.delete_env(:kiln_cms, AntiVirus)
    end)

    path = Path.join(dir, "secret-name.pdf")
    File.write!(path, "hello, world")
    %{path: path}
  end

  defp configure(config), do: Application.put_env(:kiln_cms, AntiVirus, config)
  defp stub(scan), do: configure(adapter: AntiVirusStub, host: "stub", scan: scan)

  defp hold_slot(test) do
    holder =
      spawn(fn ->
        Gate.run(
          fn ->
            send(test, {:holding, self()})
            Process.sleep(:infinity)
          end,
          timeout: 5_000
        )
      end)

    # Also when the test fails: a slot left held is every later test's problem.
    on_exit(fn -> Process.exit(holder, :kill) end)
    holder
  end

  test "ships off, and off refuses", %{path: path} do
    Application.delete_env(:kiln_cms, AntiVirus)
    refute AntiVirus.configured?()
    assert AntiVirus.scan(path) == {:error, :not_configured}
    assert AntiVirus.status() == {:error, :not_configured}
  end

  test "a refused configuration is off, whichever way it was set", %{path: path} do
    for config <- [
          [host: "a", socket: "/b"],
          [invalid: :host_and_socket],
          [invalid: :socket_path, host: "a"]
        ] do
      configure(config)
      refute AntiVirus.configured?()
      assert AntiVirus.scan(path) == {:error, :invalid_config}
      assert AntiVirus.status() == {:error, :invalid_config}
    end
  end

  test "scans with clamd by default", %{path: path} do
    configure(FakeClamd.start(:tcp, reply: "stream: OK\0").config)
    assert AntiVirus.configured?()
    assert AntiVirus.scan(path) == :clean

    configure(FakeClamd.start(:socket, reply: "stream: Eicar FOUND\0").config)
    assert AntiVirus.scan(path) == {:infected, "Eicar"}
  end

  test "the configured timeout bounds the scan", %{path: path} do
    clamd = FakeClamd.start(:tcp, reply: fn _socket -> Process.sleep(:infinity) end)
    configure(Keyword.put(clamd.config, :timeout_ms, 200))
    assert AntiVirus.scan(path) == {:error, :timeout}
  end

  test "a step that ignores the deadline, as a name lookup does, is killed at it",
       %{path: path} do
    test = self()

    hang = fn _path ->
      send(test, {:scanning, self()})
      Process.sleep(:infinity)
    end

    configure(adapter: AntiVirusStub, host: "stub", scan: hang, timeout_ms: 100)
    assert AntiVirus.scan(path) == {:error, :timeout}
    assert_received {:scanning, scanner}
    refute Process.alive?(scanner)
  end

  test "an adapter that raises, exits, throws or breaks its contract refuses", %{path: path} do
    for scan <- [
          fn path -> raise "could not read #{path}" end,
          fn _path -> exit(:boom) end,
          fn _path -> throw(:clean) end,
          fn _path -> :ok end,
          true,
          nil,
          {:ok, :clean},
          {:error, :something_new},
          {:infected, nil}
        ] do
      stub(scan)
      log = capture_log(fn -> assert AntiVirus.scan(path) == {:error, :failed} end)
      refute log =~ "secret-name"
    end

    # A socket path too long for the system exits inside `:gen_tcp`.
    configure(socket: "/" <> String.duplicate("a", 300))
    assert AntiVirus.scan(path) == {:error, :failed}
    assert AntiVirus.status() == {:error, :failed}
  end

  test "status answers only what the contract allows" do
    for {status, expected} <- [
          {{:ok, %{version: "v", signatures_at: nil}},
           {:ok, %{version: "v", signatures_at: nil}}},
          {{:ok, %{}}, {:error, :failed}},
          {:up, {:error, :failed}},
          {{:error, :unreachable}, {:error, :unreachable}}
        ] do
      configure(adapter: AntiVirusStub, host: "stub", status: status)
      assert AntiVirus.status() == expected
    end
  end

  describe "the cap on scans at once" do
    test "a full node answers busy, and a killed caller frees its slot", %{path: path} do
      stub(:clean)
      configure(adapter: AntiVirusStub, host: "stub", scan: :clean, timeout_ms: 100)
      test = self()

      holders = for _slot <- 1..4, do: hold_slot(test)
      for _slot <- 1..4, do: assert_receive({:holding, _pid})
      assert TransformGate.stats(Gate) == %{busy: 4, waiting: 0}

      assert AntiVirus.scan(path) == {:error, :busy}

      [killed | _rest] = holders
      Process.exit(killed, :kill)
      configure(adapter: AntiVirusStub, host: "stub", scan: :clean, timeout_ms: 5_000)
      assert AntiVirus.scan(path) == :clean
    end

    test "a request killed mid-scan takes its scan with it", %{path: path} do
      test = self()

      stub(fn _path ->
        send(test, {:scanning, self()})
        Process.sleep(:infinity)
      end)

      caller = spawn(fn -> AntiVirus.scan(path) end)
      assert_receive {:scanning, scanner}
      ref = Process.monitor(scanner)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      stub(:clean)
      assert AntiVirus.scan(path) == :clean
      assert TransformGate.stats(Gate).waiting == 0
    end

    test "is not the image renders' cap" do
      refute Process.whereis(Gate) == Process.whereis(TransformGate)
    end

    test "a gate that is not running refuses", %{path: path} do
      stub(:clean)
      :ok = Supervisor.terminate_child(KilnCMS.Supervisor, Gate)

      try do
        assert AntiVirus.scan(path) == {:error, :failed}
      after
        {:ok, _pid} = Supervisor.restart_child(KilnCMS.Supervisor, Gate)
      end
    end
  end

  test "each scan emits its outcome, and names no file or signature", %{path: path} do
    test = self()
    handler = "anti-virus-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :antivirus, :scan],
      fn _event, measurements, metadata, _config ->
        send(test, {:scan, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    for {scan, metadata} <- [
          {:clean, %{result: :clean, reason: :none}},
          {{:infected, "Eicar"}, %{result: :infected, reason: :none}},
          {{:error, :timeout}, %{result: :error, reason: :timeout}}
        ] do
      stub(scan)
      AntiVirus.scan(path)
      assert_receive {:scan, %{duration: duration}, ^metadata}
      assert is_integer(duration)
    end
  end
end
