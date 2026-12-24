defmodule KilnCMS.Security.Posture.Checks.AntiVirusTest do
  @moduledoc """
  `core.antivirus` (part of #2263): silent while no scanner is set up, Review
  when one is but would refuse files or miss new malware.

  `async: false`: one test sets the scanner's application env.
  """
  use ExUnit.Case, async: false

  import KilnCMS.PostureFixtures, only: [context: 2]

  alias KilnCMS.AntiVirus, as: Scanner
  alias KilnCMS.Security.Posture.Checks.AntiVirus

  @now ~N[2026-12-24 12:00:00]

  defp info(at), do: {:ok, %{version: "ClamAV 1.4.1", signatures_at: at}}

  test "not configured does not count against the installation" do
    assert %{status: :n_a, facts: %{configured: false}} =
             AntiVirus.assess({:error, :not_configured}, @now)
  end

  test "every other error is a warning, never a pass" do
    for reason <- Scanner.reasons() -- [:not_configured] do
      assert %{status: :warn} = AntiVirus.assess({:error, reason}, @now)
    end

    assert %{summary: summary} = AntiVirus.assess({:error, :invalid_config}, @now)
    assert summary =~ "CLAMAV_HOST"
  end

  test "signatures up to 7 days old pass; older or undated ones warn" do
    assert %{status: :pass, facts: %{version: "ClamAV 1.4.1", signatures_date: "2026-12-24"}} =
             AntiVirus.assess(info(~N[2026-12-24 08:00:00]), @now)

    assert %{status: :pass} = AntiVirus.assess(info(~N[2026-12-17 08:00:00]), @now)

    assert %{status: :warn, facts: %{signatures_age_days: 8}} =
             AntiVirus.assess(info(~N[2026-12-16 08:00:00]), @now)

    assert %{status: :warn} = AntiVirus.assess(info(nil), @now)
    # A daemon in a time zone ahead of this node.
    assert %{status: :pass, facts: %{signatures_age_days: 0}} =
             AntiVirus.assess(info(~N[2026-12-24 20:00:00]), @now)
  end

  test "a daemon that accepts and says nothing is a warning, within the check's deadline" do
    original = Application.get_env(:kiln_cms, Scanner)

    on_exit(fn ->
      if original,
        do: Application.put_env(:kiln_cms, Scanner, original),
        else: Application.delete_env(:kiln_cms, Scanner)
    end)

    clamd = KilnCMS.FakeClamd.start(:tcp, on_accept: fn _socket -> Process.sleep(:infinity) end)
    Application.put_env(:kiln_cms, Scanner, clamd.config)

    {micros, result} =
      :timer.tc(fn -> AntiVirus.run(context(nil, build_env: :prod)) end)

    assert %{status: :warn, facts: %{reachable: false, reason: "timeout"}} = result
    assert div(micros, 1000) < AntiVirus.timeout()
  end
end
