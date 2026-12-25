defmodule KilnCMS.Config.RuntimeAntivirusEnvTest do
  @moduledoc """
  The `CLAMAV_*` variables, read by `config/runtime/media.exs` (part of #2263):
  off when unset, and refused, with a warning, when they contradict each other.
  """
  # Process environment is VM-global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Config.Env

  @fragment Path.expand("../../config/runtime/media.exs", __DIR__)
  @vars ~w(CLAMAV_HOST CLAMAV_SOCKET CLAMAV_PORT CLAMAV_TIMEOUT_MS)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)
    end)
  end

  # The scanner's config, and the variables that were warned about.
  defp read(vars, env \\ :prod) do
    Enum.each(@vars, &System.delete_env/1)
    System.put_env(vars)
    Env.take_collected()
    parent = self()

    capture_io(:stderr, fn ->
      config =
        @fragment |> Config.Reader.read!(env: env) |> get_in([:kiln_cms, KilnCMS.AntiVirus])

      send(parent, {:config, config})
    end)

    assert_received {:config, config}
    {config, Enum.map(Env.take_collected(), &elem(&1, 0))}
  end

  test "unset or blank is off" do
    assert read(%{}) == {nil, []}
    assert read(%{"CLAMAV_HOST" => "", "CLAMAV_SOCKET" => " "}) == {nil, []}
  end

  test "a host or a socket turns it on, in every environment but :test" do
    assert read(%{"CLAMAV_HOST" => " clamav "}) == {[host: "clamav"], []}
    assert read(%{"CLAMAV_SOCKET" => "/run/clamd.sock"}) == {[socket: "/run/clamd.sock"], []}
    assert read(%{"CLAMAV_HOST" => "clamav"}, :dev) == {[host: "clamav"], []}
    assert read(%{"CLAMAV_HOST" => "clamav"}, :test) == {nil, []}
  end

  test "both is refused, not decided, and so is a relative socket path" do
    assert read(%{"CLAMAV_HOST" => "clamav", "CLAMAV_SOCKET" => "/run/clamd.sock"}) ==
             {[invalid: :host_and_socket], ["CLAMAV_SOCKET"]}

    assert read(%{"CLAMAV_SOCKET" => "clamd.sock"}) ==
             {[invalid: :socket_path], ["CLAMAV_SOCKET"]}
  end

  test "the port and the timeout keep their defaults when unusable" do
    assert {config, []} =
             read(%{
               "CLAMAV_HOST" => "clamav",
               "CLAMAV_PORT" => "3311",
               "CLAMAV_TIMEOUT_MS" => "100000"
             })

    assert Enum.sort(config) == [host: "clamav", port: 3311, timeout_ms: 100_000]

    # 120 s is clamd's own limit, past which it answers OK to an unfinished scan.
    assert read(%{
             "CLAMAV_HOST" => "clamav",
             "CLAMAV_PORT" => "0",
             "CLAMAV_TIMEOUT_MS" => "120000"
           }) == {[host: "clamav"], ["CLAMAV_PORT", "CLAMAV_TIMEOUT_MS"]}
  end
end
