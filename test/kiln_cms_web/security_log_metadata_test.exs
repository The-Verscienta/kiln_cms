defmodule KilnCMSWeb.SecurityLogMetadataTest do
  @moduledoc """
  `KilnCMSWeb.SecurityLog`'s metadata helpers (#2843): only the keys the log's
  allowlist names for the type, scalars only, cut at the stored cap; key
  labels, and values translated by type.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Security.Event
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMSWeb.SecurityLog

  test "keeps the allowlist's keys in its order, scalars only" do
    event = %{
      type: :second_factor_policy_changed,
      metadata: %{
        "via" => "admin",
        "change" => "weakened",
        "grace_days" => 7,
        "token" => "nope",
        "required_for" => ["a"],
        "previous_required_for" => "  "
      }
    }

    assert SecurityLog.metadata(event) == [
             {"grace_days", 7},
             {"change", "weakened"},
             {"via", "admin"}
           ]
  end

  test "cuts a long string at the stored cap" do
    event = %{type: :api_key_revoked, metadata: %{"name" => String.duplicate("n", 500)}}
    assert [{"name", name}] = SecurityLog.metadata(event)
    assert String.length(name) == Event.max_metadata_value()
  end

  test "reads the instance log's allowlist for the instance scope" do
    event = %{type: :backup_destination_tested, metadata: %{"name" => "offsite", "ok" => true}}

    assert SecurityLog.metadata(event, :instance) == [{"name", "offsite"}, {"ok", true}]
    assert SecurityLog.metadata(event, :site) == []
  end

  test "a type this release does not know, or no metadata, gives nothing" do
    assert SecurityLog.metadata(%{type: %UnknownAtom{value: "later"}, metadata: %{"x" => 1}}) ==
             []

    assert SecurityLog.metadata(%{type: :sign_in, metadata: nil}) == []
    assert SecurityLog.metadata_json(%{type: :sign_in, metadata: %{}}) == "{}"
  end

  test "a key with no label reads as its name with spaces" do
    assert SecurityLog.metadata_key_label("via") == "Via"
    assert SecurityLog.metadata_key_label("brand_new_key") == "Brand new key"
  end

  test "the upgrade events' keys have labels of their own (ADR 0121)" do
    for {key, label} <- [
          {"target_version", "Target version"},
          {"claim_id", "Claim ID"},
          {"credential_id", "Credential ID"},
          {"was", "Was"},
          {"closed_request", "Closed the request"},
          {"from_version", "From version"},
          {"to_version", "To version"},
          {"trigger", "Trigger"},
          {"request_id", "Request ID"}
        ] do
      assert SecurityLog.metadata_key_label(key) == label
    end

    event = %{
      type: :upgrade_report_received,
      metadata: %{"outcome" => "upgraded", "trigger" => "button", "closed_request" => true}
    }

    assert SecurityLog.metadata(event, :instance) == [
             {"outcome", "upgraded"},
             {"trigger", "button"},
             {"closed_request", true}
           ]

    assert SecurityLog.metadata_value_label(:upgrade_report_received, "closed_request", true) ==
             "Yes"
  end

  test "a provenance key rotation shows both key ids, and the server when it was done there" do
    event = %{
      type: :provenance_key_rotated,
      metadata: %{"old_key_id" => "sha256:a", "new_key_id" => "sha256:b", "via" => "release"}
    }

    assert SecurityLog.metadata_items(event, :instance) == [
             {"old_key_id", "Previous key ID", "sha256:a"},
             {"new_key_id", "New key ID", "sha256:b"},
             {"via", "Via", "the server"}
           ]
  end

  test "translates the values whose meaning depends on the type" do
    assert SecurityLog.metadata_value_label(:second_factor_policy_changed, "via", "console") ==
             "the server operator"

    assert SecurityLog.metadata_value_label(:audiences_changed, "via", "console") ==
             "audiences panel"

    assert SecurityLog.metadata_value_label(:role_granted, "level", "platform") == "platform"

    assert SecurityLog.metadata_value_label(:role_revoked, "change", "removed") ==
             "membership removed"

    # An SSO config deleted is not a membership removed.
    assert SecurityLog.metadata_value_label(:sso_config_changed, "change", "removed") ==
             "removed"

    assert SecurityLog.metadata_value_label(:invitation_accepted, "custom_role", "not_applied") ==
             "not applied"

    assert SecurityLog.metadata_value_label(:sign_in, "method", "password") == "password"
    assert SecurityLog.metadata_value_label(:sign_in, "x", 3) == "3"
  end

  describe "labels and values (#3943)" do
    alias KilnCMS.Security.InstanceEvent

    @source File.read!("lib/kiln_cms_web/security_log.ex")
    @external_resource "lib/kiln_cms_web/security_log.ex"

    # The keys with a clause of their own, read from the source: the
    # fallback turns "name" into "Name" as a clause would, so the label's
    # text can't say which one answered.
    defp labeled_keys(source \\ @source) do
      ~r/^\s*def metadata_key_label\("([a-z0-9_]+)"\)/m
      |> Regex.scan(source, capture: :all_but_first)
      |> List.flatten()
    end

    defp allowlisted_keys do
      site = Enum.flat_map(Event.types(), &Event.metadata_keys/1)
      instance = Enum.flat_map(InstanceEvent.types(), &InstanceEvent.metadata_keys/1)
      Enum.uniq(site ++ instance)
    end

    test "every key either log allows has a label clause of its own" do
      labeled = labeled_keys()
      # Guards against the source check going blind (a renamed function, a
      # reformatted clause): it must be finding the clauses at all.
      assert length(labeled) > 100
      assert "via" in labeled

      assert Enum.sort(allowlisted_keys() -- labeled) == [],
             "add a `def metadata_key_label(\"key\")` clause in " <>
               "lib/kiln_cms_web/security_log.ex for each of these"

      # And a labeled key answers with text, never with nothing.
      for key <- allowlisted_keys() do
        assert SecurityLog.metadata_key_label(key) =~ ~r/\S/
      end
    end

    test "that check fails for a key without a clause" do
      refute "brand_new_key" in labeled_keys()

      # The fallback answers it all the same, which is why the text is no test.
      assert SecurityLog.metadata_key_label("brand_new_key") == "Brand new key"

      # One clause fewer in the source, one key reported.
      without = String.replace(@source, ~s|def metadata_key_label("cidrs")|, "def other()")
      assert allowlisted_keys() -- labeled_keys(without) == ["cidrs"]
    end

    test "no clause is left behind for a key neither log allows" do
      assert Enum.sort(labeled_keys() -- allowlisted_keys()) == []
    end

    test "no key has two clauses" do
      labeled = labeled_keys()
      assert labeled -- Enum.uniq(labeled) == []
    end

    test "the keys that had no label before have one" do
      assert SecurityLog.metadata_key_label("requeued") == "Waiting again"
      assert SecurityLog.metadata_key_label("expired") == "Turned away by the expiry"
      assert SecurityLog.metadata_key_label("entry_id") == "Entry ID"
      assert SecurityLog.metadata_key_label("file_id") == "File ID"
    end

    test "an admin allowlist's state is translated, on its own types only" do
      for type <- [:admin_allowlist_changed, :admin_allowlist_confirmed] do
        assert SecurityLog.metadata_value_label(type, "state", "on") == "on"
        assert SecurityLog.metadata_value_label(type, "state", "off") == "off"

        assert SecurityLog.metadata_value_label(type, "state", "pending") ==
                 "new list waiting for confirmation"

        assert SecurityLog.metadata_value_label(type, "state", "discarded") ==
                 "new list discarded"

        assert SecurityLog.metadata_value_label(type, "state", "later") == "later"
      end

      # A form export's `state` is the status its download was filtered by.
      assert SecurityLog.metadata_value_label(:form_entries_exported, "state", "pending") ==
               "pending"

      assert SecurityLog.metadata_value_label(:form_entries_exported, "state", "discarded") ==
               "discarded"
    end

    test "a refused key's surface is translated, and no other type's" do
      assert SecurityLog.metadata_value_label(:api_key_network_refused, "surface", "api") == "API"

      assert SecurityLog.metadata_value_label(:api_key_network_refused, "surface", "rotate") ==
               "key rotation"

      assert SecurityLog.metadata_value_label(:api_key_network_refused, "surface", "bridge") ==
               "live preview connection"

      assert SecurityLog.metadata_value_label(:api_key_network_refused, "surface", "later") ==
               "later"

      for type <- [:second_factor_required, :session_idle_expired, :api_key_live_write] do
        assert SecurityLog.metadata_value_label(type, "surface", "api") == "api"
      end
    end

    test "who two-step sign-in is required for reads as the settings page words it" do
      for key <- ~w(required_for previous_required_for),
          {value, label} <- [
            {"off", "Off"},
            {"admins", "Administrators"},
            {"editors", "Editors and administrators"},
            {"everyone", "Everyone"}
          ] do
        assert SecurityLog.metadata_value_label(:second_factor_policy_changed, key, value) ==
                 label
      end

      # Unknown to this release: as stored.
      assert SecurityLog.metadata_value_label(
               :second_factor_policy_changed,
               "previous_required_for",
               "contributors"
             ) == "contributors"

      # Another type's value under the same word is not this setting.
      assert SecurityLog.metadata_value_label(:sign_in, "required_for", "off") == "off"
    end

    test "an unknown second_factor value shows as stored, by design" do
      assert SecurityLog.second_factor_label("hardware_token") == nil

      event = %{type: :sign_in, metadata: %{"method" => "password", "second_factor" => "sms"}}

      assert {"second_factor", "Second factor", "sms"} in SecurityLog.metadata_items(event)

      # A known one is shown another way (in the row), so it has no line here.
      known = %{type: :sign_in, metadata: %{"method" => "password", "second_factor" => "totp"}}
      refute Enum.any?(SecurityLog.metadata_items(known), &(elem(&1, 0) == "second_factor"))
    end
  end
end
