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

  test "translates the values whose meaning depends on the type" do
    assert SecurityLog.metadata_value_label(:second_factor_policy_changed, "via", "console") ==
             "server console"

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
end
