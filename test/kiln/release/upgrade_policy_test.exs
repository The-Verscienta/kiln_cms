defmodule Kiln.Release.UpgradePolicyTest do
  @moduledoc """
  The rules an updater applies before it swaps an image (ADR 0121).

  The first release that ships this policy is the oldest one an updater can
  upgrade from, so each rule has a case that passes and a case that is
  refused, and the manifests are the ones `Kiln.Release.Manifest` builds.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Kiln.Release.Fixtures

  alias Kiln.Release.UpgradePolicy

  @output_keys ~w(version policy_level decision reason detail from_version to_version
                  operator_actions rollback_to_covers_running security_fix notes_url
                  warnings ignored retry_at)

  # A security patch that may be applied unattended, and rolled back.
  @patch %{"1.19.1" => %{auto_apply: true, rollback_to: ">= 1.19.0 and < 1.19.1"}}

  defp running(version \\ "1.19.0"), do: attested(version)
  defp patch, do: attested("1.19.1", @patch, security: true)

  defp decide!(input) do
    assert {:ok, output} = UpgradePolicy.decide(input)
    assert Enum.sort(Map.keys(output)) == Enum.sort(@output_keys)
    assert output["version"] == 1
    assert output["policy_level"] == 1
    assert is_binary(output["detail"]) and output["detail"] != ""
    output
  end

  defp applied!(input) do
    output = decide!(input)
    assert {output["decision"], output["reason"]} == {"apply", nil}
    output
  end

  defp refused!(input, reason) do
    output = decide!(input)
    assert {output["decision"], output["reason"]} == {"refuse", reason}
    assert output["retry_at"] == nil
    output
  end

  defp waiting!(input, reason, retry_at) do
    output = decide!(input)
    assert {output["decision"], output["reason"]} == {"wait", reason}
    assert output["retry_at"] == retry_at
    output
  end

  defp automatic(running, candidate, overrides \\ %{}),
    do: decide_input(running, candidate, Map.merge(%{"trigger" => "automatic"}, overrides))

  # The candidate's predicate, changed: what no builder emits.
  defp with_predicate(attestation, change),
    do: Map.update!(attestation, "predicate", &Map.merge(&1, change))

  defp settings(overrides),
    do: %{
      "settings" => Map.merge(%{"repository" => repository(), "auto_patches" => true}, overrides)
    }

  describe "an upgrade that is allowed" do
    test "a button press for the next patch is applied, with everything the script needs" do
      output = applied!(decide_input(running(), patch()))

      assert output == %{
               "version" => 1,
               "policy_level" => 1,
               "decision" => "apply",
               "reason" => nil,
               "detail" => "1.19.1 may be applied over 1.19.0.",
               "from_version" => "1.19.0",
               "to_version" => "1.19.1",
               "operator_actions" => [],
               "rollback_to_covers_running" => true,
               "security_fix" => true,
               "notes_url" => "https://github.com/The-Verscienta/kiln_cms/releases/tag/v1.19.1",
               "warnings" => [],
               "ignored" => [],
               "retry_at" => nil
             }
    end

    test "a later patch of the running minor and any release of the next minor" do
      for target <- ["1.19.3", "1.20.0", "1.20.2"] do
        output = applied!(decide_input(running(), attested(target)))
        assert output["to_version"] == target
        assert output["security_fix"] == false
      end
    end

    test "input keys this release does not know are ignored" do
      input =
        decide_input(running(), patch(), %{
          "acknowledged" => ["anything"],
          "future" => %{"a" => 1}
        })
        |> put_in(["settings", "self_refresh"], true)
        |> put_in(["candidate", "digest"], "sha256:abc")

      applied!(input)
    end
  end

  describe "the running image" do
    test "with no manifest is not a signed release" do
      output = refused!(decide_input([], patch()), "running_not_signed")
      assert output["from_version"] == nil
    end

    test "with a manifest whose certificate does not pass is not one either, and says why" do
      forged = attested("1.19.0", %{}, certificate: [environment: "hex"])
      output = refused!(decide_input(forged, patch()), "running_not_signed")

      assert output["ignored"] == [
               %{
                 "kind" => "manifest",
                 "of" => "running",
                 "index" => 0,
                 "why" => "the certificate's deployment environment is not release"
               }
             ]
    end

    test "with two passing manifests is refused, identical or not" do
      refused!(decide_input([running(), running()], patch()), "multiple_manifests")

      refused!(
        decide_input([running(), attested("1.19.0", %{}, security: true)], patch()),
        "multiple_manifests"
      )
    end

    test "one passing manifest beside ones that do not pass is one manifest" do
      forged = attested("1.18.0", %{}, certificate: [repository: "someone/else"])
      output = applied!(decide_input([forged, running(), %{"predicate" => 1}, "junk"], patch()))
      assert Enum.map(output["ignored"], & &1["index"]) == [0, 2, 3]
    end

    test "whose manifest names another version than its certificate's tag is refused" do
      mismatched = attested("1.19.0", %{}, certificate: [version: "1.18.0"])
      refused!(decide_input(mismatched, patch()), "manifest_mismatch")
    end

    test "whose manifest is not schema 1 is refused" do
      for schema <- [2, "1", nil] do
        odd = with_predicate(running(), %{"schema" => schema})
        refused!(decide_input(odd, patch()), "invalid_manifest")
      end
    end
  end

  describe "the candidate" do
    test "is never a pre-release" do
      candidate = attested("1.19.1-rc.1")
      output = refused!(decide_input(running(), candidate), "prerelease")
      assert output["to_version"] == "1.19.1-rc.1"
    end

    test "with no passing manifest is not signed" do
      refused!(
        decide_input(running(), [])
        |> put_in(["candidate", "version"], "1.19.1")
        |> Map.put("target_version", "1.19.1"),
        "not_signed"
      )

      for certificate <- [
            [repository: "someone/kiln_cms"],
            [workflow: ".github/workflows/ci.yml"],
            [workflow: :withdrawal],
            [environment: "npm"],
            [environment: nil],
            [ref: "refs/heads/main"]
          ] do
        candidate = attested("1.19.1", @patch, security: true, certificate: certificate)
        output = refused!(decide_input(running(), candidate), "not_signed")
        assert [%{"kind" => "manifest", "of" => "candidate", "index" => 0}] = output["ignored"]
      end
    end

    test "with two passing manifests is refused, identical or not" do
      refused!(decide_input(running(), [patch(), patch()]), "multiple_manifests")

      # The replay this rule exists for: an older, more permissive manifest.
      permissive =
        attested("1.19.1", %{"1.19.1" => %{auto_apply: %{delay_hours: 0}}}, security: true)

      refused!(decide_input(running(), [patch(), permissive]), "multiple_manifests")
    end

    test "whose manifest names another version than its certificate's tag is refused" do
      candidate = attested("1.19.1", @patch, security: true, certificate: [version: "1.19.2"])
      refused!(decide_input(running(), candidate), "manifest_mismatch")
    end

    test "resolved from a tag that names another version than its manifest is refused" do
      input =
        decide_input(running(), patch())
        |> put_in(["candidate", "version"], "1.19.2")
        |> Map.put("target_version", "1.19.2")

      refused!(input, "manifest_mismatch")
    end

    test "whose manifest is not schema 1 is refused" do
      refused!(
        decide_input(running(), with_predicate(patch(), %{"schema" => 2})),
        "invalid_manifest"
      )
    end

    test "with a malformed manifest is refused, never a crash" do
      malformed = [
        %{"released_at" => "yesterday"},
        %{"released_at" => "2027-01-06T14:00:00+02:00"},
        %{"released_at" => nil},
        %{"security" => true},
        %{"security" => %{"fix" => "yes"}},
        %{"operator_action" => nil},
        %{"operator_action" => "none"},
        %{"operator_action" => [%{"since" => "1.19", "summary" => "x"}]},
        %{"operator_action" => [%{"since" => "1.19.1-rc.1", "summary" => "x"}]},
        %{"operator_action" => [%{"since" => "1.19.1"}]},
        %{"operator_action" => ["Do something"]},
        %{"auto_apply" => true},
        %{"auto_apply" => %{"from" => ">= 1.19.0"}},
        %{"auto_apply" => %{"from" => 1, "not_before" => "2027-01-06T20:00:00Z"}},
        %{"auto_apply" => %{"from" => ">= 1.19.0", "not_before" => "soon"}},
        %{"rollback_to" => ["1.19.0"]},
        %{"notes_url" => 7},
        %{"requires" => "policy 1"},
        %{"requires" => %{"policy" => "1"}},
        %{"requires" => %{"policy" => 1.5}},
        %{"requires" => %{"policy" => -1}}
      ]

      for change <- malformed do
        output =
          refused!(decide_input(running(), with_predicate(patch(), change)), "invalid_manifest")

        assert output["detail"] =~ "malformed", inspect(change)
      end
    end

    test "manifest fields this release does not know are ignored" do
      candidate =
        with_predicate(patch(), %{"sbom" => %{"url" => "x"}, "requires" => %{"postgres" => 17}})

      applied!(decide_input(running(), candidate))
    end
  end

  describe "requires.policy" do
    test "at or below this release's level is allowed" do
      for level <- [0, 1] do
        candidate = with_predicate(patch(), %{"requires" => %{"policy" => level}})
        applied!(decide_input(running(), candidate))
      end
    end

    test "above this release's level is refused, whatever else the manifest holds" do
      assert UpgradePolicy.policy_level() == 1

      candidate = with_predicate(patch(), %{"requires" => %{"policy" => 2}})
      output = refused!(decide_input(running(), candidate), "policy_too_old")
      assert output["detail"] =~ "newest patch of the running minor"

      # A later policy may change what the other fields mean, so a manifest
      # this release could not read is still "too old" and not "malformed".
      reshaped = with_predicate(candidate, %{"operator_action" => %{"new" => "shape"}})
      refused!(decide_input(running(), reshaped), "policy_too_old")
    end
  end

  describe "the order of versions" do
    test "the same version is already running" do
      refused!(decide_input(running(), attested("1.19.0")), "already_running")
    end

    test "a lower version is a downgrade" do
      for target <- ["1.18.9", "1.19.0", "0.9.0"] do
        refused!(decide_input(running("1.19.1"), attested(target)), "downgrade")
      end
    end

    test "another major needs a person" do
      refused!(decide_input(running(), attested("2.0.0")), "major_upgrade")
    end

    test "more than one minor ahead is refused" do
      for target <- ["1.21.0", "1.22.3"] do
        refused!(decide_input(running(), attested(target)), "skipped_minor")
      end
    end
  end

  describe "a running release candidate" do
    test "goes to the final release of its own version by the button" do
      output = applied!(decide_input(running("1.19.0-rc.2"), attested("1.19.0")))
      assert output["from_version"] == "1.19.0-rc.2"
      assert output["rollback_to_covers_running"] == false
    end

    test "is never moved automatically" do
      candidate =
        with_predicate(attested("1.19.0"), %{
          "security" => %{"fix" => true, "advisories" => []},
          "auto_apply" => %{"from" => ">= 1.18.0", "not_before" => "2027-01-06T20:00:00Z"}
        })

      output = refused!(automatic(running("1.19.0-rc.2"), candidate), "prerelease")
      assert output["detail"] =~ "by the button only"
    end

    test "goes nowhere else" do
      for target <- ["1.19.1", "1.20.0", "1.18.4", "2.0.0"] do
        refused!(decide_input(running("1.19.0-rc.2"), attested(target)), "prerelease")
      end
    end

    test "needs a certificate for its own tag, like a final release" do
      forged = attested("1.19.0-rc.2", %{}, certificate: [version: "1.19.0"])
      refused!(decide_input(forged, attested("1.19.0")), "manifest_mismatch")
    end
  end

  describe "the button" do
    test "must name the candidate" do
      input = decide_input(running(), patch(), %{"target_version" => "1.19.2"})
      refused!(input, "target_mismatch")

      refused!(
        decide_input(running(), patch(), %{"target_version" => "v1.19.1"}),
        "target_mismatch"
      )
    end

    test "is not refused by a pending operator action, which is returned" do
      declarations = %{
        "1.20.0" => %{operator_action: ["Set NEW_SECRET", "Add the readback queue"]}
      }

      output = applied!(decide_input(running(), attested("1.20.0", declarations)))

      assert output["operator_actions"] == [
               %{"since" => "1.20.0", "summary" => "Set NEW_SECRET"},
               %{"since" => "1.20.0", "summary" => "Add the readback queue"}
             ]
    end

    test "is not held by the delay, the window or the automatic setting" do
      input =
        decide_input(running(), patch(), %{"now" => "2027-01-06T14:00:01Z"})
        |> Map.merge(
          settings(%{
            "auto_patches" => false,
            "maintenance_window" => %{"start" => "02:00", "end" => "03:00"}
          })
        )

      applied!(input)
    end
  end

  describe "operator actions" do
    setup do
      declarations = %{
        "1.19.0" => %{operator_action: ["Old: already done"]},
        "1.19.2" => %{operator_action: ["Reindex search"]},
        "1.20.0" => %{operator_action: ["Set NEW_SECRET"]},
        "1.20.1" => %{operator_action: ["Later: not yet"]}
      }

      %{declarations: declarations}
    end

    test "pending are the entries after the running version, up to the target", ctx do
      output = applied!(decide_input(running("1.19.1"), attested("1.20.0", ctx.declarations)))

      assert output["operator_actions"] == [
               %{"since" => "1.19.2", "summary" => "Reindex search"},
               %{"since" => "1.20.0", "summary" => "Set NEW_SECRET"}
             ]
    end

    test "none is pending once the running version has passed them", ctx do
      output = applied!(decide_input(running("1.19.2"), attested("1.19.3", ctx.declarations)))
      assert output["operator_actions"] == []
    end

    test "one pending refuses automatic application", ctx do
      declarations = Map.put(ctx.declarations, "1.19.3", %{auto_apply: true})
      candidate = attested("1.19.3", declarations, security: true)

      output = refused!(automatic(running("1.19.1"), candidate), "operator_action_required")
      assert output["operator_actions"] == [%{"since" => "1.19.2", "summary" => "Reindex search"}]

      applied!(automatic(running("1.19.2"), candidate))
    end
  end

  describe "rollback_to_covers_running" do
    test "is true when the range holds the running version" do
      assert applied!(decide_input(running(), patch()))["rollback_to_covers_running"]
    end

    test "is false when it does not, or when the release declares none" do
      narrow = attested("1.19.2", %{"1.19.2" => %{rollback_to: ">= 1.19.1 and < 1.19.2"}})
      refute applied!(decide_input(running(), narrow))["rollback_to_covers_running"]
      assert applied!(decide_input(running("1.19.1"), narrow))["rollback_to_covers_running"]

      refute applied!(decide_input(running(), attested("1.19.2")))["rollback_to_covers_running"]
    end

    test "a range that does not parse is read as none, with a warning" do
      candidate = with_predicate(patch(), %{"rollback_to" => "anything goes"})
      output = applied!(decide_input(running(), candidate))

      refute output["rollback_to_covers_running"]

      assert output["warnings"] == [
               "The release's rollback_to range does not parse, so there is no automatic way back."
             ]
    end
  end

  describe "a withdrawal" do
    test "refuses automatic application" do
      input =
        put_in(automatic(running(), patch()), ["candidate", "withdrawals"], [withdrawal("1.19.1")])

      output = refused!(input, "withdrawn")
      assert output["detail"] =~ "Breaks sign-in on sites with SSO"
      assert output["ignored"] == []
    end

    test "lets the button through, with the reason as a warning" do
      input =
        put_in(decide_input(running(), patch()), ["candidate", "withdrawals"], [
          withdrawal("1.19.1")
        ])

      output = applied!(input)

      assert output["warnings"] == [
               "1.19.1 was withdrawn from automatic application: Breaks sign-in on sites with SSO"
             ]
    end

    test "with a scope this release does not know refuses both triggers" do
      for scope <- ["all", "AUTO_APPLY", nil, 1] do
        withdrawals = [withdrawal("1.19.1"), withdrawal("1.19.1", scope: scope)]

        for input <- [decide_input(running(), patch()), automatic(running(), patch())] do
          output = refused!(put_in(input, ["candidate", "withdrawals"], withdrawals), "withdrawn")
          assert output["detail"] =~ "in a way this release does not know"
        end
      end
    end

    test "whose certificate does not pass is ignored, and listed" do
      for certificate <- [
            [workflow: :manifest],
            [environment: "hex"],
            [repository: "someone/else"],
            [ref: "refs/heads/main"],
            [version: "1.19.1-rc.1"]
          ] do
        withdrawals = [withdrawal("1.19.1", certificate: certificate)]
        input = put_in(automatic(running(), patch()), ["candidate", "withdrawals"], withdrawals)
        output = applied!(input)

        assert [%{"kind" => "withdrawal", "of" => "candidate", "index" => 0, "why" => why}] =
                 output["ignored"]

        assert why =~ "certificate"
        assert output["warnings"] == []
      end
    end

    test "tagged for the candidate always counts: a statement naming no such version refuses both triggers" do
      absent = update_in(withdrawal("1.19.1"), ["predicate"], &Map.delete(&1, "version"))

      different =
        for version <- ["1.19.0", "1.19.2", "v1.19.1", "1.19.1 ", "1.19.1-rc.1", "", nil, 1] do
          withdrawal("1.19.1", version: version)
        end

      for statement <- [absent | different],
          input <- [decide_input(running(), patch()), automatic(running(), patch())] do
        output = refused!(put_in(input, ["candidate", "withdrawals"], [statement]), "withdrawn")
        assert output["detail"] =~ "in a way this release does not know"
        assert output["ignored"] == []
      end
    end

    test "tagged for another version is ignored and listed, whatever its statement says" do
      # Signed from the tag of 1.19.0, saying 1.19.1.
      withdrawals = [withdrawal("1.19.1", certificate: [version: "1.19.0"])]
      input = put_in(automatic(running(), patch()), ["candidate", "withdrawals"], withdrawals)

      assert applied!(input)["ignored"] == [
               %{
                 "kind" => "withdrawal",
                 "of" => "candidate",
                 "index" => 0,
                 "why" => "its certificate's tag names another version than the candidate"
               }
             ]
    end

    missing = Enum.reject(["bash", "jq"], &System.find_executable/1)
    if missing != [], do: @tag(skip: "needs #{Enum.join(missing, ", ")} on PATH")

    test "the statement scripts/release/withdrawal.sh writes is one the policy reads" do
      script = Path.expand("../../../scripts/release/withdrawal.sh", __DIR__)
      reason = "Breaks sign-in on sites with SSO"

      assert {out, 0} =
               System.cmd("bash", [script, "1.19.1", reason],
                 env: [{"NOW_EPOCH", "1800000000"}],
                 stderr_to_stdout: true
               )

      statement = Jason.decode!(out)

      # The fixture the other tests use is this statement, but for its time.
      fixture = withdrawal("1.19.1", reason: reason)

      assert Map.delete(statement, "withdrawn_at") ==
               Map.delete(fixture["predicate"], "withdrawn_at")

      assert Map.keys(statement) == Map.keys(fixture["predicate"])

      signed = %{fixture | "predicate" => statement}

      automatic = put_in(automatic(running(), patch()), ["candidate", "withdrawals"], [signed])
      output = refused!(automatic, "withdrawn")
      assert output["detail"] == "1.19.1 was withdrawn from automatic application: #{reason}"
      assert output["ignored"] == []

      button = put_in(decide_input(running(), patch()), ["candidate", "withdrawals"], [signed])

      assert applied!(button)["warnings"] == [
               "1.19.1 was withdrawn from automatic application: #{reason}"
             ]
    end

    test "signed for another release is ignored, and listed" do
      withdrawals = [withdrawal("1.19.0"), %{"predicate" => "junk"}]
      input = put_in(automatic(running(), patch()), ["candidate", "withdrawals"], withdrawals)
      assert Enum.map(applied!(input)["ignored"], & &1["index"]) == [1, 0]
    end
  end

  describe "automatic application" do
    test "applies a security patch once every condition holds" do
      output = applied!(automatic(running(), patch()))
      assert output["security_fix"] == true
    end

    test "needs automatic patches on" do
      refused!(
        automatic(running(), patch(), settings(%{"auto_patches" => false})),
        "auto_patches_off"
      )
    end

    test "is for a later patch of the running minor only" do
      minor =
        with_predicate(attested("1.20.0"), %{
          "security" => %{"fix" => true, "advisories" => []},
          "auto_apply" => %{"from" => ">= 1.19.0", "not_before" => "2027-01-06T20:00:00Z"}
        })

      refused!(automatic(running(), minor), "not_a_patch")
    end

    test "needs the manifest to declare it" do
      refused!(
        automatic(running(), attested("1.19.1", %{}, security: true)),
        "not_auto_applicable"
      )
    end

    test "needs the running version inside the declared range" do
      declarations = %{"1.19.2" => %{auto_apply: %{from: ">= 1.19.1 and < 1.19.2"}}}
      candidate = attested("1.19.2", declarations, security: true)

      refused!(automatic(running("1.19.0"), candidate), "not_auto_applicable")
      applied!(automatic(running("1.19.1"), candidate))
    end

    test "needs the release to be a security fix" do
      candidate = with_predicate(patch(), %{"security" => %{"fix" => false, "advisories" => []}})
      refused!(automatic(running(), candidate), "not_auto_applicable")
    end

    test "a range that does not parse is read as none, with a warning" do
      candidate =
        with_predicate(patch(), %{
          "auto_apply" => %{"from" => "every version", "not_before" => "2027-01-06T20:00:00Z"}
        })

      warning =
        "The release's auto_apply range does not parse, so it is never applied automatically."

      assert refused!(automatic(running(), candidate), "not_auto_applicable")["warnings"] == [
               warning
             ]

      assert applied!(decide_input(running(), candidate))["warnings"] == [warning]
    end

    test "is refused while the clock is before the release" do
      input = automatic(running(), patch(), %{"now" => "2027-01-06T13:59:59Z"})
      refused!(input, "clock_before_release")
    end
  end

  describe "the timing of automatic application" do
    # `patch/0` is released at 14:00 and may spread from 20:00 on 2027-01-06.

    test "waits for not_before" do
      input = automatic(running(), patch(), %{"now" => "2027-01-06T14:00:00Z"})
      waiting!(input, "delay_not_elapsed", "2027-01-06T20:00:00Z")

      applied!(automatic(running(), patch(), %{"now" => "2027-01-06T20:00:00Z"}))
    end

    test "waits for the site's own offset in the spread" do
      spread = settings(%{"spread_offset_seconds" => 5400})

      input = automatic(running(), patch(), Map.put(spread, "now", "2027-01-06T21:29:59Z"))
      waiting!(input, "delay_not_elapsed", "2027-01-06T21:30:00Z")

      applied!(automatic(running(), patch(), Map.put(spread, "now", "2027-01-06T21:30:00Z")))
    end

    test "waits for the maintenance window" do
      window = settings(%{"maintenance_window" => %{"start" => "02:00", "end" => "04:00"}})
      at = fn now -> automatic(running(), patch(), Map.put(window, "now", now)) end

      waiting!(at.("2027-01-07T12:00:00Z"), "outside_maintenance_window", "2027-01-08T02:00:00Z")
      waiting!(at.("2027-01-07T01:59:59Z"), "outside_maintenance_window", "2027-01-07T02:00:00Z")
      # The end is not part of the window.
      waiting!(at.("2027-01-07T04:00:00Z"), "outside_maintenance_window", "2027-01-08T02:00:00Z")

      applied!(at.("2027-01-07T02:00:00Z"))
      applied!(at.("2027-01-07T03:59:59Z"))
    end

    test "a window may wrap midnight" do
      window = settings(%{"maintenance_window" => %{"start" => "22:00", "end" => "02:00"}})
      at = fn now -> automatic(running(), patch(), Map.put(window, "now", now)) end

      applied!(at.("2027-01-07T23:30:00Z"))
      applied!(at.("2027-01-08T00:00:00Z"))
      applied!(at.("2027-01-08T01:59:59Z"))

      waiting!(at.("2027-01-08T02:00:00Z"), "outside_maintenance_window", "2027-01-08T22:00:00Z")
      waiting!(at.("2027-01-07T21:59:59Z"), "outside_maintenance_window", "2027-01-07T22:00:00Z")
    end

    test "retry_at is the first moment the delay, the spread and the window all hold" do
      window = %{"maintenance_window" => %{"start" => "02:00", "end" => "04:00"}}

      # Before the delay: the first window after 20:00.
      input =
        automatic(running(), patch(), Map.put(settings(window), "now", "2027-01-06T15:00:00Z"))

      waiting!(input, "delay_not_elapsed", "2027-01-07T02:00:00Z")

      # The delay plus the spread ends inside a window: that moment itself.
      spread = Map.put(window, "spread_offset_seconds", 6 * 3600 + 1800)

      input =
        automatic(running(), patch(), Map.put(settings(spread), "now", "2027-01-06T15:00:00Z"))

      waiting!(input, "delay_not_elapsed", "2027-01-07T02:30:00Z")

      # It ends after a window closed: the next day's.
      spread = Map.put(window, "spread_offset_seconds", 8 * 3600)

      input =
        automatic(running(), patch(), Map.put(settings(spread), "now", "2027-01-07T03:00:00Z"))

      waiting!(input, "delay_not_elapsed", "2027-01-08T02:00:00Z")
    end
  end

  describe "retry_at" do
    @auto_from ">= 1.19.0 and < 1.19.1"

    defp patch_from(not_before),
      do:
        with_predicate(patch(), %{
          "auto_apply" => %{"from" => @auto_from, "not_before" => not_before}
        })

    defp at(candidate, now, settings \\ %{}),
      do: automatic(running(), candidate, Map.put(settings(settings), "now", now))

    test "is rounded up to the next whole second" do
      candidate = patch_from("2027-01-06T20:00:00.250Z")

      waiting!(at(candidate, "2027-01-06T19:00:00Z"), "delay_not_elapsed", "2027-01-06T20:00:01Z")

      waiting!(
        at(candidate, "2027-01-06T20:00:00.100Z"),
        "delay_not_elapsed",
        "2027-01-06T20:00:01Z"
      )

      # The moment itself, and the answer's own retry_at.
      applied!(at(candidate, "2027-01-06T20:00:00.250Z"))
      applied!(at(candidate, "2027-01-06T20:00:01Z"))
    end

    test "a whole second is not moved" do
      candidate = patch_from("2027-01-06T20:00:00.000Z")
      waiting!(at(candidate, "2027-01-06T19:00:00Z"), "delay_not_elapsed", "2027-01-06T20:00:00Z")
    end

    test "with the spread offset" do
      candidate = patch_from("2027-01-06T20:00:00.999Z")
      spread = %{"spread_offset_seconds" => 59}

      waiting!(
        at(candidate, "2027-01-06T20:00:59.998Z", spread),
        "delay_not_elapsed",
        "2027-01-06T20:01:00Z"
      )

      applied!(at(candidate, "2027-01-06T20:01:00Z", spread))
    end

    test "at the edges of the window" do
      window = %{"maintenance_window" => %{"start" => "02:00", "end" => "04:00"}}

      # A fraction of a second before the window opens, and before it closes.
      waiting!(
        at(patch(), "2027-01-07T01:59:59.500Z", window),
        "outside_maintenance_window",
        "2027-01-07T02:00:00Z"
      )

      applied!(at(patch(), "2027-01-07T03:59:59.900Z", window))

      # The delay ends in the window's last second: the next whole second is
      # outside it, so the next day's window is the first moment that holds.
      candidate = patch_from("2027-01-07T03:59:59.500Z")

      waiting!(
        at(candidate, "2027-01-07T03:00:00Z", window),
        "delay_not_elapsed",
        "2027-01-08T02:00:00Z"
      )

      applied!(at(candidate, "2027-01-07T03:59:59.500Z", window))
      applied!(at(candidate, "2027-01-08T02:00:00Z", window))
    end

    defp minute_of_day,
      do:
        map(integer(0..1439), fn minute ->
          String.pad_leading("#{div(minute, 60)}", 2, "0") <>
            ":" <> String.pad_leading("#{rem(minute, 60)}", 2, "0")
        end)

    defp window_setting do
      one_of([
        constant(%{}),
        {minute_of_day(), minute_of_day()}
        |> filter(fn {opens, closes} -> opens != closes end)
        |> map(fn {opens, closes} ->
          %{"maintenance_window" => %{"start" => opens, "end" => closes}}
        end)
      ])
    end

    defp instant(%DateTime{} = base, range),
      do: map(integer(range), &(base |> DateTime.add(&1, :millisecond) |> DateTime.to_iso8601()))

    property "deciding again at retry_at is never told to wait until then or earlier" do
      check all(
              not_before <- instant(~U[2027-01-06 20:00:00.000Z], 0..7_200_000),
              now <- instant(~U[2027-01-06 14:00:00.000Z], 0..172_800_000),
              spread <- one_of([constant(0), integer(0..21_600)]),
              window <- window_setting()
            ) do
        settings = Map.put(window, "spread_offset_seconds", spread)
        candidate = patch_from(not_before)

        case decide!(at(candidate, now, settings)) do
          %{"decision" => "wait", "retry_at" => retry_at} ->
            {:ok, retry, 0} = DateTime.from_iso8601(retry_at)
            {:ok, asked, 0} = DateTime.from_iso8601(now)

            assert retry.microsecond == {0, 0}
            assert DateTime.compare(retry, asked) == :gt

            again = decide!(at(candidate, retry_at, settings))
            assert again["decision"] == "apply", "#{inspect(again)} at #{retry_at}"

          %{"decision" => "apply", "retry_at" => nil} ->
            :ok
        end
      end
    end

    defp in_window?(_now, settings) when not is_map_key(settings, "maintenance_window"), do: true

    defp in_window?(now, %{"maintenance_window" => %{"start" => opens, "end" => closes}}) do
      {:ok, time, 0} = DateTime.from_iso8601(now)
      clock = time |> DateTime.to_time() |> Time.truncate(:second) |> Time.to_iso8601()
      opens = opens <> ":00"
      closes = closes <> ":00"

      if opens < closes,
        do: clock >= opens and clock < closes,
        else: clock >= opens or clock < closes
    end

    property "automatic application is applied exactly when every condition holds" do
      check all(
              auto_patches <- boolean(),
              fix <- boolean(),
              from <- member_of([@auto_from, ">= 1.19.1", "not a range"]),
              not_before <- instant(~U[2027-01-06 20:00:00.000Z], 0..7_200_000),
              now <- instant(~U[2027-01-06 14:00:00.000Z], 0..172_800_000),
              spread <- one_of([constant(0), integer(0..21_600)]),
              window <- window_setting()
            ) do
        candidate =
          with_predicate(patch(), %{
            "security" => %{"fix" => fix, "advisories" => []},
            "auto_apply" => %{"from" => from, "not_before" => not_before}
          })

        settings =
          window
          |> Map.put("spread_offset_seconds", spread)
          |> Map.put("auto_patches", auto_patches)

        {:ok, asked, 0} = DateTime.from_iso8601(now)
        {:ok, earliest, 0} = DateTime.from_iso8601(not_before)
        due? = DateTime.compare(asked, DateTime.add(earliest, spread, :second)) != :lt

        holds? = auto_patches and fix and from == @auto_from and due? and in_window?(now, window)

        output = decide!(at(candidate, now, settings))
        assert output["decision"] == "apply" == holds?, inspect(output)
      end
    end
  end

  describe "times" do
    test "now is written with T and Z, and no other way" do
      for now <- [
            "2027-01-08 12:00:00Z",
            "2027-01-08t12:00:00Z",
            "2027-01-08T12:00:00z",
            "2027-01-08T12:00:00+00:00",
            "2027-01-08T12:00:00-00:00",
            "2027-01-08T12:00:00",
            "2027-01-08T12:00Z",
            "20270108T120000Z",
            " 2027-01-08T12:00:00Z",
            "2027-01-08T12:00:00Z\n",
            "2027-01-08T24:00:00Z"
          ] do
        assert {:error, {:invalid_input, "now is not a UTC time written as YYYY-MM-DDTHH:MM:SSZ"}} =
                 UpgradePolicy.decide(decide_input(running(), patch(), %{"now" => now})),
               now
      end

      applied!(decide_input(running(), patch(), %{"now" => "2027-01-08T12:00:00.123456Z"}))
    end

    test "a manifest's times are held to the same form" do
      for {key, change} <- [
            {"released_at", %{"released_at" => "2027-01-06 14:00:00Z"}},
            {"released_at", %{"released_at" => "2027-01-06T14:00:00+00:00"}},
            {"auto_apply.not_before",
             %{"auto_apply" => %{"from" => ">= 1.19.0", "not_before" => "2027-01-06 20:00:00Z"}}},
            {"auto_apply.not_before",
             %{"auto_apply" => %{"from" => ">= 1.19.0", "not_before" => "2027-01-06t20:00:00z"}}}
          ] do
        output =
          refused!(decide_input(running(), with_predicate(patch(), change)), "invalid_manifest")

        assert output["detail"] =~ "#{key} is not a UTC time"
      end
    end
  end

  describe "text that reaches the output" do
    # C0, DEL, C1, the line and paragraph separators, and the characters
    # that reorder the text around them.
    @unsafe ~r/[\x{00}-\x{1f}\x{7f}-\x{9f}\x{061c}\x{200e}\x{200f}\x{2028}-\x{202e}\x{2066}-\x{2069}]/u

    @hostile [
               0x00,
               0x0A,
               0x1B,
               0x7F,
               0x80,
               0x85,
               0x9F,
               0x061C,
               0x200E,
               0x200F,
               0x2028,
               0x2029,
               0x202A,
               0x202B,
               0x202C,
               0x202D,
               0x202E,
               0x2066,
               0x2067,
               0x2068,
               0x2069
             ]
             |> Enum.map(&<<&1::utf8>>)

    test "an operator action's summary is one plain line" do
      for character <- @hostile do
        candidate =
          with_predicate(attested("1.20.0"), %{
            "operator_action" => [
              %{"since" => "1.20.0", "summary" => "Set#{character}NEW_SECRET#{character}"}
            ]
          })

        output = applied!(decide_input(running(), candidate))

        assert output["operator_actions"] == [
                 %{"since" => "1.20.0", "summary" => "Set NEW_SECRET"}
               ],
               inspect(character)
      end
    end

    test "text that is not hostile is left as it is" do
      summary = "Set NEW_SECRET — see the notes… café 日本 ‘quoted’"

      candidate =
        with_predicate(attested("1.20.0"), %{
          "operator_action" => [%{"since" => "1.20.0", "summary" => summary}]
        })

      assert [%{"summary" => ^summary}] =
               applied!(decide_input(running(), candidate))["operator_actions"]
    end

    test "nothing in a decision carries such a character, wherever it came in" do
      every = Enum.join(@hostile)

      candidate =
        with_predicate(patch(), %{
          "notes_url" => "https://example.com/#{every}",
          "operator_action" => [%{"since" => "1.19.1", "summary" => "a#{every}b"}],
          "rollback_to" => "#{every}"
        })

      withdrawals = [withdrawal("1.19.1", reason: "because#{every}of this")]

      for trigger <- ["button", "automatic"] do
        input =
          running()
          |> decide_input(candidate, %{"trigger" => trigger})
          |> put_in(["candidate", "withdrawals"], withdrawals)

        output = decide!(input)
        refute Jason.encode!(output) |> Jason.decode!() |> inspect(limit: :infinity) =~ @unsafe
        refute output["detail"] =~ @unsafe
        assert output["notes_url"] == nil
      end

      assert {:error, {:unsupported_version, detail}} =
               UpgradePolicy.decide(decide_input(running(), patch(), %{"version" => every}))

      refute detail =~ @unsafe
    end
  end

  describe "lists that are too long" do
    test "are input that cannot be used" do
      %{attestations: most} = UpgradePolicy.limits()
      junk = List.duplicate(%{"predicate" => %{}, "certificate" => "x"}, most)
      input = decide_input(running(), patch())

      for path <- [
            ["running", "attestations"],
            ["candidate", "attestations"],
            ["candidate", "withdrawals"]
          ] do
        name = Enum.join(path, ".")
        too_many = put_in(input, path, [hd(junk) | junk])

        assert {:error, {:invalid_input, "#{name} holds more than #{most} entries"}} ==
                 UpgradePolicy.decide(too_many)
      end

      # At the limit it is read: the junk is listed and the one that counts decides.
      output = applied!(put_in(input, ["candidate", "withdrawals"], junk))
      assert length(output["ignored"]) == most

      assert {:error, {:invalid_input, "running.attestations holds more than #{most} entries"}} ==
               UpgradePolicy.reach(%{
                 "version" => 1,
                 "settings" => %{"repository" => repository()},
                 "running" => %{"attestations" => [running() | junk]},
                 "candidates" => []
               })
    end

    test "reach reads so many candidates and no more" do
      %{candidates: most} = UpgradePolicy.limits()

      input = fn candidates ->
        %{
          "version" => 1,
          "settings" => %{"repository" => repository()},
          "running" => %{"attestations" => [running()]},
          "candidates" => candidates
        }
      end

      assert {:ok, %{"patch" => "1.19.1"}} =
               UpgradePolicy.reach(input.(List.duplicate("1.19.1", most)))

      assert {:error, {:invalid_input, "candidates holds more than #{most} entries"}} ==
               UpgradePolicy.reach(input.(List.duplicate("1.19.1", most + 1)))
    end
  end

  describe "input that cannot be used" do
    test "an input version this release does not know" do
      for version <- [2, 0, "1", 1.0, nil] do
        input = decide_input(running(), patch(), %{"version" => version})
        assert {:error, {:unsupported_version, _detail}} = UpgradePolicy.decide(input)
        assert {:error, {:unsupported_version, _detail}} = UpgradePolicy.reach(input)
      end
    end

    test "a missing required key" do
      input = decide_input(running(), patch())

      for key <- [
            "version",
            "settings",
            "now",
            "trigger",
            "target_version",
            "running",
            "candidate"
          ] do
        assert {:error, {:invalid_input, detail}} = UpgradePolicy.decide(Map.delete(input, key))
        assert is_binary(detail), key
      end

      for path <- [
            ["settings", "repository"],
            ["settings", "auto_patches"],
            ["running", "attestations"],
            ["candidate", "version"],
            ["candidate", "attestations"],
            ["candidate", "withdrawals"]
          ] do
        {_value, without} = pop_in(input, path)
        assert {:error, {:invalid_input, _detail}} = UpgradePolicy.decide(without), inspect(path)
      end
    end

    test "an automatic trigger needs no target_version" do
      applied!(Map.delete(automatic(running(), patch()), "target_version"))
    end

    test "a value of the wrong kind" do
      input = decide_input(running(), patch())

      wrong = [
        {["settings", "repository"], "not-a-repository"},
        {["settings", "repository"], "owner/name/extra"},
        {["settings", "auto_patches"], "true"},
        {["settings", "maintenance_window"], %{"start" => "02:00"}},
        {["settings", "maintenance_window"], %{"start" => "24:00", "end" => "02:00"}},
        {["settings", "maintenance_window"], %{"start" => "02:00", "end" => "02:00"}},
        {["settings", "maintenance_window"], %{"start" => "2:00", "end" => "4:00"}},
        {["settings", "maintenance_window"], "02:00-04:00"},
        {["settings", "spread_offset_seconds"], -1},
        {["settings", "spread_offset_seconds"], 1.5},
        {["settings", "spread_offset_seconds"], 10_000_000_000},
        {["now"], "2027-01-08"},
        {["now"], "2027-01-08T12:00:00+01:00"},
        {["now"], "12027-01-08T12:00:00Z"},
        {["now"], 1_800_000_000},
        {["trigger"], "timer"},
        {["target_version"], 1},
        {["running"], []},
        {["candidate", "version"], "latest"},
        {["candidate", "version"], "1.19.1+build"},
        {["candidate", "withdrawals"], nil}
      ]

      for {path, value} <- wrong do
        assert {:error, {:invalid_input, _detail}} =
                 UpgradePolicy.decide(put_in(input, path, value)),
               inspect({path, value})
      end

      assert {:error, {:invalid_input, _detail}} = UpgradePolicy.decide([])
      assert {:error, {:invalid_input, _detail}} = UpgradePolicy.decide(nil)
    end

    test "an absent window and offset mean none" do
      input =
        automatic(
          running(),
          patch(),
          settings(%{"maintenance_window" => nil, "spread_offset_seconds" => nil})
        )

      applied!(input)
    end
  end

  describe "reach/2" do
    @tags ~w(1.18.4 1.19.0 1.19.1 1.19.2 1.19.3-rc.1 1.20.0 1.20.1 1.21.0 1.22.0 2.0.0 2.1.0-rc.1)

    test "names the newest patch, the newest release of the next minor, and what is beyond" do
      assert UpgradePolicy.reach("1.19.0", @tags) ==
               {:ok, %{patch: "1.19.2", minor: "1.20.1", beyond: "2.0.0", rc_final: nil}}

      assert UpgradePolicy.reach(Version.parse!("1.21.0"), @tags) ==
               {:ok, %{patch: nil, minor: "1.22.0", beyond: "2.0.0", rc_final: nil}}

      assert UpgradePolicy.reach("1.20.1", @tags) ==
               {:ok, %{patch: nil, minor: "1.21.0", beyond: "2.0.0", rc_final: nil}}
    end

    test "one leading v is a tag; two are not a version" do
      assert {:ok, %{patch: "1.19.2"}} = UpgradePolicy.reach("1.19.0", ["v1.19.2", "vv1.19.5"])
      assert {:ok, %{patch: nil}} = UpgradePolicy.reach("1.19.0", ["vv1.19.5", "vvv1.19.6"])
    end

    test "nothing newer is nothing in reach" do
      assert UpgradePolicy.reach("2.0.0", @tags) ==
               {:ok, %{patch: nil, minor: nil, beyond: nil, rc_final: nil}}

      assert UpgradePolicy.reach("1.19.0", []) ==
               {:ok, %{patch: nil, minor: nil, beyond: nil, rc_final: nil}}
    end

    test "a release candidate reaches only its own final release" do
      assert UpgradePolicy.reach("1.19.0-rc.2", @tags) ==
               {:ok, %{patch: nil, minor: nil, beyond: "2.0.0", rc_final: "1.19.0"}}

      assert UpgradePolicy.reach("1.23.0-rc.1", @tags) ==
               {:ok, %{patch: nil, minor: nil, beyond: "2.0.0", rc_final: nil}}
    end

    test "entries that are not final versions are skipped" do
      junk = ["latest", "1", "1.19", "v1.19.4", "1.19.9-rc.1", "1.19.5+build", "", nil, 7, %{}]

      assert UpgradePolicy.reach("1.19.0", junk) ==
               {:ok, %{patch: "1.19.4", minor: nil, beyond: nil, rc_final: nil}}
    end

    test "what it offers is what decide/1 allows" do
      for {from, kinds} <- [{"1.19.0", [:patch, :minor]}, {"1.19.0-rc.2", [:rc_final]}] do
        {:ok, reach} = UpgradePolicy.reach(from, @tags)

        for kind <- kinds do
          applied!(decide_input(running(from), attested(Map.fetch!(reach, kind))))
        end

        output = decide!(decide_input(running(from), attested(reach.beyond)))
        assert output["decision"] == "refuse"
      end
    end

    test "a running version that is not one is an error" do
      assert UpgradePolicy.reach("latest", @tags) == :error
      assert UpgradePolicy.reach(nil, @tags) == :error
      assert UpgradePolicy.reach("1.19.0", "1.19.1") == :error
    end
  end

  describe "reach/1" do
    defp reach_input(running, candidates) do
      %{
        "version" => 1,
        "settings" => %{"repository" => repository()},
        "running" => %{"attestations" => List.wrap(running)},
        "candidates" => candidates
      }
    end

    test "answers from the running image's signed version" do
      assert {:ok, output} = UpgradePolicy.reach(reach_input(running(), @tags))

      assert output == %{
               "version" => 1,
               "policy_level" => 1,
               "reason" => nil,
               "detail" => "What is in reach of 1.19.0.",
               "running_version" => "1.19.0",
               "patch" => "1.19.2",
               "minor" => "1.20.1",
               "beyond" => "2.0.0",
               "rc_final" => nil,
               "ignored" => []
             }
    end

    test "a running release candidate reaches its final release" do
      assert {:ok, output} = UpgradePolicy.reach(reach_input(running("1.19.0-rc.2"), @tags))
      assert output["rc_final"] == "1.19.0"
      assert output["patch"] == nil
    end

    test "says why when the running image is not a signed release" do
      forged = attested("1.19.0", %{}, certificate: [environment: nil])
      assert {:ok, output} = UpgradePolicy.reach(reach_input(forged, @tags))

      assert %{"reason" => "running_not_signed", "running_version" => nil, "patch" => nil} =
               output

      assert [%{"why" => "the certificate names no deployment environment"}] = output["ignored"]

      assert {:ok, %{"reason" => "multiple_manifests"}} =
               UpgradePolicy.reach(reach_input([running(), running()], @tags))
    end

    test "input that cannot be used" do
      input = reach_input(running(), @tags)

      for key <- ["version", "settings", "running", "candidates"] do
        assert {:error, {:invalid_input, _detail}} = UpgradePolicy.reach(Map.delete(input, key))
      end

      assert {:error, {:invalid_input, _detail}} =
               UpgradePolicy.reach(%{input | "candidates" => "1.19.1"})
    end
  end

  describe "reasons/0" do
    test "every reason is one a report can store" do
      assert UpgradePolicy.reasons() -- KilnCMS.Security.UpgradeReport.reasons() == []
    end

    test "has no reason twice" do
      assert Enum.uniq(UpgradePolicy.reasons()) == UpgradePolicy.reasons()
    end
  end

  describe "junk" do
    # Values a JSON document can hold, with the policy's own key names among
    # the keys so that junk reaches the inner readers too.
    defp junk do
      keys =
        one_of([
          member_of(~w(version settings repository auto_patches maintenance_window start end
                       spread_offset_seconds now trigger target_version running candidate
                       attestations withdrawals predicate certificate schema released_at
                       security fix operator_action since summary auto_apply from not_before
                       rollback_to requires policy notes_url scope reason candidates)),
          string(:alphanumeric, max_length: 6)
        ])

      leaf =
        one_of([
          constant(nil),
          boolean(),
          integer(),
          float(),
          string(:printable, max_length: 12),
          member_of([
            "1.19.0",
            "1.19.1",
            "button",
            "automatic",
            "auto_apply",
            ">= 1.0.0",
            "02:00"
          ]),
          member_of([1, 2, "2027-01-06T20:00:00Z", repository()])
        ])

      tree(leaf, fn inner ->
        one_of([list_of(inner, max_length: 4), map_of(keys, inner, max_length: 6)])
      end)
    end

    defp never_applies(result) do
      case result do
        {:error, {code, detail}} ->
          assert code in [:unsupported_version, :invalid_input]
          assert is_binary(detail)

        {:ok, %{"decision" => "refuse", "reason" => reason}} ->
          assert reason in Enum.map(UpgradePolicy.reasons(), &Atom.to_string/1)
      end
    end

    property "decide/1 answers junk with a refusal or an input error, and never crashes" do
      check all(input <- junk(), max_runs: 500) do
        never_applies(UpgradePolicy.decide(input))

        never_applies(
          UpgradePolicy.decide(Map.put(if(is_map(input), do: input, else: %{}), "version", 1))
        )
      end
    end

    property "junk in any one place of a good input never crashes decide/1" do
      good = automatic(running(), patch())
      good = put_in(good, ["candidate", "withdrawals"], [withdrawal("1.19.1")])

      paths = [
        ["settings"],
        ["settings", "repository"],
        ["settings", "auto_patches"],
        ["settings", "maintenance_window"],
        ["settings", "spread_offset_seconds"],
        ["now"],
        ["trigger"],
        ["target_version"],
        ["running"],
        ["running", "attestations"],
        ["running", "attestations", Access.at(0)],
        ["running", "attestations", Access.at(0), "predicate"],
        ["running", "attestations", Access.at(0), "certificate"],
        ["candidate"],
        ["candidate", "version"],
        ["candidate", "attestations"],
        ["candidate", "attestations", Access.at(0)],
        ["candidate", "attestations", Access.at(0), "certificate"],
        ["candidate", "withdrawals"],
        ["candidate", "withdrawals", Access.at(0)],
        ["candidate", "withdrawals", Access.at(0), "predicate"],
        ["candidate", "withdrawals", Access.at(0), "predicate", "scope"],
        ["candidate", "withdrawals", Access.at(0), "predicate", "reason"]
      ]

      predicate = ["candidate", "attestations", Access.at(0), "predicate"]

      inner =
        for key <- ~w(schema version released_at security operator_action notes_url auto_apply
                      rollback_to requires),
            do: predicate ++ [key]

      check all(
              path <- member_of(paths ++ [predicate | inner]),
              value <- junk(),
              max_runs: 1000
            ) do
        case UpgradePolicy.decide(put_in(good, path, value)) do
          {:error, {:invalid_input, detail}} -> assert is_binary(detail)
          {:ok, %{"decision" => decision}} -> assert decision in ["apply", "refuse", "wait"]
        end
      end
    end

    property "reach/1 and reach/2 never crash on junk" do
      check all(input <- junk(), candidates <- list_of(junk(), max_length: 5), max_runs: 300) do
        case UpgradePolicy.reach(input) do
          {:error, {code, _detail}} -> assert code in [:unsupported_version, :invalid_input]
          {:ok, %{"reason" => reason}} -> assert is_binary(reason)
        end

        assert {:ok, %{}} = UpgradePolicy.reach("1.19.0", candidates)
      end
    end
  end
end
