defmodule KilnCMS.Security.Posture.Checks.AntiVirusTest do
  @moduledoc """
  `core.antivirus` (part of #2263): silent while no scanner is set up and no
  form asks for a file, Review once one does, and when a scanner is set up but
  would refuse files or miss new malware.

  `async: false`: two tests set the scanner's application env.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.PostureFixtures, only: [context: 2]

  alias KilnCMS.AntiVirus, as: Scanner
  alias KilnCMS.Security.Posture.Checks.AntiVirus

  @now ~N[2026-12-24 12:00:00]

  defp info(at), do: {:ok, %{version: "ClamAV 1.4.1", signatures_at: at}}

  test "not configured does not count against an installation whose forms take no files" do
    assert %{status: :n_a, facts: %{configured: false, file_fields: false}} =
             AntiVirus.assess({:error, :not_configured}, @now, false)
  end

  test "not configured is a warning once a form has a file field" do
    assert %{status: :warn, summary: summary, facts: %{configured: false, file_fields: true}} =
             AntiVirus.assess({:error, :not_configured}, @now, true)

    assert summary =~ "forms can't take files"
    assert summary =~ "required file upload is closed"
  end

  test "a form's file field changes only the answer for no scanner" do
    for file_fields? <- [true, false] do
      assert %{status: :warn} = AntiVirus.assess({:error, :timeout}, @now, file_fields?)
      assert %{status: :pass} = AntiVirus.assess(info(@now), @now, file_fields?)
    end
  end

  describe "run/1 with no scanner set up" do
    setup do
      original = Application.get_env(:kiln_cms, Scanner)
      Application.delete_env(:kiln_cms, Scanner)

      on_exit(fn ->
        if original, do: Application.put_env(:kiln_cms, Scanner, original)
      end)
    end

    test "looks for a file field on any site of the deployment" do
      assert %{status: :n_a} = AntiVirus.run(context(nil, build_env: :prod))

      org = KilnCMS.OrgFixtures.org("av-check")

      form =
        KilnCMS.CMS.create_form!(
          %{name: "Jobs", slug: "av-#{System.unique_integer([:positive])}"},
          authorize?: false,
          tenant: org.id
        )

      KilnCMS.CMS.create_form_field!(
        %{form_id: form.id, name: "letter", label: "Letter", field_type: :string},
        authorize?: false,
        tenant: org.id
      )

      assert %{status: :n_a} = AntiVirus.run(context(nil, build_env: :prod))

      KilnCMS.CMS.create_form_field!(
        %{form_id: form.id, name: "cv", label: "CV", field_type: :file},
        authorize?: false,
        tenant: org.id
      )

      assert %{status: :warn, facts: %{file_fields: true}} =
               AntiVirus.run(context(nil, build_env: :prod))
    end
  end

  test "every other error is a warning, never a pass" do
    for reason <- Scanner.reasons() -- [:not_configured] do
      assert %{status: :warn} = AntiVirus.assess({:error, reason}, @now, false)
    end

    assert %{summary: summary} = AntiVirus.assess({:error, :invalid_config}, @now, false)
    assert summary =~ "CLAMAV_HOST"
  end

  test "signatures up to 7 days old pass; older or undated ones warn" do
    assert %{status: :pass, facts: %{version: "ClamAV 1.4.1", signatures_date: "2026-12-24"}} =
             AntiVirus.assess(info(~N[2026-12-24 08:00:00]), @now, false)

    assert %{status: :pass} = AntiVirus.assess(info(~N[2026-12-17 08:00:00]), @now, false)

    assert %{status: :warn, facts: %{signatures_age_days: 8}} =
             AntiVirus.assess(info(~N[2026-12-16 08:00:00]), @now, false)

    assert %{status: :warn} = AntiVirus.assess(info(nil), @now, false)
    # A daemon in a time zone ahead of this node.
    assert %{status: :pass, facts: %{signatures_age_days: 0}} =
             AntiVirus.assess(info(~N[2026-12-24 20:00:00]), @now, false)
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
