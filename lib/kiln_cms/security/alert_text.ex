defmodule KilnCMS.Security.AlertText do
  @moduledoc """
  The one-line wording of a security alert (#2245, #2642): the kind and
  change labels, and the headline built from them. The bell and inbox excerpt
  (`KilnCMSWeb.NotificationText.excerpt/1`) and the email
  (`KilnCMS.Security.AlertMail`) both say it through here, so they cannot
  drift apart.

  Every label goes through `KilnCMSWeb.Gettext`, so the caller's locale
  decides the language. The inbox renders in the reader's locale; the email
  pins English (see `KilnCMS.Security.AlertMail`).

  ## Details, not the payload

  `details/1` reduces an alert's payload (the map its webhooks carry,
  `KilnCMS.Security.Changes.DeliverAlert`) to the few values a headline is
  made of: `phase`, `kind`, `channel`, `change`, `kinds`, `count`, the
  display `ip`, the display block `rule` (a `blocked_ip` alert's, which
  carries no address), the `event_type`, and the `destination` name of an
  SFTP `backup_host_key_changed` alert (#2222), and the `form` slug of a
  `form_held_wrong_host` alert (#2503) or a `form_check_unusable` one (#4017). That map is stored on the bell row as
  `Notification.details`, with string keys, so the inbox can say the line
  again in another language. It holds nothing the English excerpt did not
  already say: the address and rule are the ones the site's settings allow
  (`KilnCMS.Security.Alerts.display_ip/2`, `display_rule/2`), never the user
  agent, an email address or a URL.

  A kind or change this release does not know (a newer node wrote the row
  during a rolling deploy) falls back to a neutral label rather than raising.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  @typedoc "What `details/1` returns and `headline/1` reads: string keys only."
  @type details :: %{optional(String.t()) => term()}

  @doc """
  The values a headline is made of, from an alert's payload. String keys,
  because the map is stored as JSON and read back that way.

  The payload may have atom keys (as `KilnCMS.Security.Changes.DeliverAlert`
  builds it) or string keys (as the webhook ledger hands it back to
  `KilnCMS.Webhooks.SlackFormat`).
  """
  @spec details(map()) :: details()
  def details(data) when is_map(data) do
    event = field(data, :event) || %{}

    %{
      "phase" => field(data, :phase),
      "kind" => field(data, :kind),
      "channel" => field(data, :channel),
      "change" => field(data, :change),
      "kinds" => List.wrap(field(data, :kinds)),
      "count" => field(data, :count),
      "ip" => field(event, :ip),
      "rule" => field(field(event, :metadata), :rule),
      "event_type" => field(event, :type),
      "destination" => field(data, :destination),
      "via" => reset_via(event),
      "form" => held_form(event)
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_value, _key), do: nil

  # How a reset was done (#3844): "release" when on the server. Only for a
  # reset, so no other event's details change shape.
  defp reset_via(event) do
    if field(event, :type) in [:second_factor_reset, "second_factor_reset"],
      do: field(field(event, :metadata), :via)
  end

  # The form a wrong-host hold was on (#2503), or that a site's unusable check
  # was noticed on (#4017), by slug. Only for those events, so no other event's
  # details change shape.
  defp held_form(event) do
    if field(event, :type) in [
         :form_entry_held_wrong_host,
         "form_entry_held_wrong_host",
         :form_check_unusable,
         "form_check_unusable"
       ],
       do: field(field(event, :metadata), :form_slug)
  end

  @doc """
  One line saying what happened, in the current locale, from `details/1`'s
  map.
  """
  @spec headline(details()) :: String.t()
  def headline(%{"phase" => "notice"} = details), do: change_label(details["change"])

  def headline(%{"phase" => "summary", "count" => count} = details),
    do:
      gettext("%{label}: %{count} in this alert window",
        label: kind_label(details["kind"]),
        count: count
      )

  # A `blocked_ip` event records no address (`KilnCMS.Security.BlockedIpAlert`):
  # the rule that matched is all the headline names.
  def headline(%{"kind" => "blocked_ip", "rule" => rule} = details) when is_binary(rule),
    do: gettext("%{label} (rule %{rule})", label: kind_label(details["kind"]), rule: rule)

  # A changed SFTP host key names the backup destination (#2222).
  def headline(%{"kind" => "backup_host_key_changed", "destination" => name} = details)
      when is_binary(name),
      do:
        gettext("%{label}: %{destination}", label: kind_label(details["kind"]), destination: name)

  # A form's first wrong-host hold (#2503) names the form.
  def headline(%{"kind" => kind, "form" => form} = details)
      when kind in [:form_held_wrong_host, "form_held_wrong_host"] and is_binary(form),
      do: gettext("%{label}: form %{form}", label: kind_label(details["kind"]), form: form)

  # The settings are the site's; the form is where it was noticed (#4017).
  def headline(%{"kind" => kind, "form" => form} = details)
      when kind in [:form_check_unusable, "form_check_unusable"] and is_binary(form),
      do:
        gettext("%{label} (noticed on form %{form})",
          label: kind_label(details["kind"]),
          form: form
        )

  # A reset (#2536) raises the same kind as a factor removed; it says which,
  # and whether it was done on the server rather than by an administrator
  # in the console (#3844).
  def headline(%{"kind" => kind, "event_type" => type, "via" => "release"})
      when kind in [:two_factor_disabled, "two_factor_disabled"] and
             type in [:second_factor_reset, "second_factor_reset"],
      do: gettext("Someone's two-step sign-in was reset on the server")

  def headline(%{"kind" => kind, "event_type" => type})
      when kind in [:two_factor_disabled, "two_factor_disabled"] and
             type in [:second_factor_reset, "second_factor_reset"],
      do: gettext("An administrator reset someone's two-step sign-in")

  def headline(%{"ip" => ip} = details) when is_binary(ip),
    do: gettext("%{label} (from %{ip})", label: kind_label(details["kind"]), ip: ip)

  def headline(details) when is_map(details), do: kind_label(details["kind"])

  @doc "The label of an alert kind, in the current locale."
  @spec kind_label(String.t() | atom() | nil) :: String.t()
  def kind_label(kind) when is_atom(kind) and not is_nil(kind), do: kind_label(to_string(kind))
  def kind_label("new_admin"), do: gettext("A new administrator")
  def kind_label("role_elevation"), do: gettext("A role was raised")
  def kind_label("failed_sign_ins"), do: gettext("Failed sign-ins reached the alert threshold")
  def kind_label("lockout"), do: gettext("An account was locked out")
  def kind_label("two_factor_disabled"), do: gettext("A second factor was removed")
  def kind_label("sso_config_changed"), do: gettext("Single sign-on settings changed")
  def kind_label("platform_role_changed"), do: gettext("A platform administrator lost the role")
  def kind_label("new_api_key"), do: gettext("An API key was created")
  def kind_label("api_key_abuse"), do: gettext("A rotated API key was used again")
  def kind_label("api_key_rate_limited"), do: gettext("An API key hit a rate limit")
  def kind_label("blocked_ip"), do: gettext("A blocked address was refused")
  def kind_label("registration_pending"), do: gettext("Someone is waiting for approval")

  def kind_label("form_held_wrong_host"),
    do: gettext("A form entry was held because it was verified on another site")

  def kind_label("form_check_unusable"),
    do: gettext("This site's human-verification settings can't be used")

  def kind_label("backup_host_key_changed"),
    do: gettext("A backup server's host key changed")

  def kind_label("sign_in_velocity"),
    do: gettext("Failed sign-ins on many accounts across the installation")

  def kind_label(_unknown), do: gettext("Security alert")

  @doc """
  The name of an alert kind as its setting's checkbox says it, in the current
  locale (#3495): "Account locked out", not "An account was locked out". The
  one source for the checkboxes on the security alerts page and for a notice
  that names the kinds turned off (its email, `KilnCMS.Security.AlertMail`,
  and its Slack message, `KilnCMS.Webhooks.SlackFormat`), so the reader can
  find the box that was cleared. A kind with no setting, or one this release
  does not know, falls back to `kind_label/1`.
  """
  @spec setting_label(String.t() | atom() | nil) :: String.t()
  def setting_label(kind) when is_atom(kind) and not is_nil(kind),
    do: setting_label(to_string(kind))

  def setting_label("new_admin"), do: gettext("New admin")
  def setting_label("role_elevation"), do: gettext("Role raised")
  def setting_label("failed_sign_ins"), do: gettext("Failed sign-ins")
  def setting_label("lockout"), do: gettext("Account locked out")
  def setting_label("two_factor_disabled"), do: gettext("Second factor removed")
  def setting_label("sso_config_changed"), do: gettext("Single sign-on changed")
  # Not "Blocked addresses": that is the block list's own page (#2810).
  def setting_label("blocked_ip"), do: gettext("Requests from blocked addresses")
  def setting_label("form_held_wrong_host"), do: gettext("Form entries held for another host")
  def setting_label("form_check_unusable"), do: gettext("Human verification can't be used")
  def setting_label("registration_pending"), do: gettext("Registration waiting")
  def setting_label("api_key_rate_limited"), do: gettext("API keys over a rate limit")
  def setting_label("sign_in_velocity"), do: gettext("Failed sign-ins across many accounts")
  def setting_label(kind), do: kind_label(kind)

  @doc "The label of an `alerts_silenced` notice's change, in the current locale."
  @spec change_label(String.t() | nil) :: String.t()
  def change_label("kind_disabled"), do: gettext("Some security alerts were turned off")

  def change_label("admin_notifications_off"),
    do: gettext("Security alert notifications and emails were turned off")

  def change_label("webhook_changed"),
    do: gettext("A webhook that receives security alerts was changed")

  def change_label("webhook_removed"),
    do: gettext("A webhook that receives security alerts was deleted")

  def change_label("webhook_secret_rotated"),
    do: gettext("A webhook that receives security alerts got a new signing secret")

  def change_label("webhook_auto_disabled"),
    do:
      gettext("A webhook that receives security alerts was switched off after failed deliveries")

  def change_label("admin_removed"), do: gettext("An administrator was removed")
  def change_label("admin_demoted"), do: gettext("An administrator was demoted")

  def change_label("admin_grant_revoked"),
    do: gettext("A temporary administrator role was ended early")

  def change_label("mail_relay_changed"), do: gettext("The site's mail relay was changed")

  def change_label("security_log_retention_lowered"),
    do: gettext("The security log now keeps events for less time")

  def change_label("platform_kind_disabled"),
    do: gettext("Some platform security alerts were turned off")

  def change_label("all_sessions_revoked_everywhere"),
    do: gettext("Everyone on every site was signed out")

  def change_label("second_factor_reset_from_server"),
    do: gettext("An account's two-step sign-in was reset on the server")

  def change_label("site_security_log_retention_lowered"),
    do: gettext("A site's security log now keeps events for less time")

  def change_label(_unknown), do: gettext("Security alerts were made quieter")
end
