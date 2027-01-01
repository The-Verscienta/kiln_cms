defmodule KilnCMSWeb.SecurityLog do
  @moduledoc """
  What the security log page (`KilnCMSWeb.SecurityLogLive`) and its CSV
  download (`KilnCMSWeb.SecurityLogExportController`) share (#2241): reading
  the filter params, resolving them to `Security.list_events` arguments, and
  the display labels. The instance log (`KilnCMSWeb.InstanceSecurityLogLive`,
  #2541) shares them too: every function that depends on which log takes the
  scope, `:instance` for it, and a site (org) for a site's log.

  ## Filters

  `type`, `actor` (an email address), `from` and `to` (`YYYY-MM-DD`, UTC, both
  days included). Anything malformed is dropped rather than raised on: the
  params are a URL a person can edit.

  ## The actor filter is not a user search

  The address is matched, case-insensitively, against the **actor labels in
  this site's own log**, read as the signed-in admin in this site's tenant. So
  it only ever resolves an address the admin could already read in a row. An
  address with no such row is reported as "no such member" and the log is shown
  empty; it never falls back to an unfiltered list and never looks at the
  accounts table or another site, so the field cannot be used to learn who
  exists. A person with no recorded event cannot be filtered on (there would be
  nothing to show), and one whose account was erased has no label left.

  ## Metadata (#2843)

  An event's `metadata` is shown under its row (`event_metadata/1`) and written
  to the CSV's last column as a JSON object (`metadata_json/2`). Both read it
  through `metadata/2`, which keeps only the keys the log's resource allows for
  the event's type today (`KilnCMS.Security.Event.metadata_keys/1`, or
  `KilnCMS.Security.InstanceEvent.metadata_keys/1` for the instance log), and
  only scalar values, strings cut at `max_metadata_value/0`. A key a row kept
  from an older allowlist, or a type this release does not know, shows nothing.
  The page renders every value as text through HEEx, so it is escaped.
  """
  use Gettext, backend: KilnCMSWeb.Gettext
  use Phoenix.Component

  require Ash.Query

  alias KilnCMS.Security.Event
  alias KilnCMS.Security.InstanceEvent
  alias KilnCMS.Types.UnknownAtom

  @type filters :: %{
          required(String.t()) => String.t()
        }

  @keys ~w(type actor from to)

  @typedoc "Which log: `:instance`, or anything else for a site's (#2541)."
  @type scope :: :instance | :site | struct() | String.t() | nil

  @doc """
  The filter params this page understands, as a string-keyed map of non-blank
  strings. A `type` must be one of `scope`'s log.
  """
  @spec parse(map(), scope()) :: filters()
  def parse(params, scope \\ :site)

  def parse(params, scope) when is_map(params) do
    params
    |> Map.take(@keys)
    |> Enum.flat_map(fn
      {key, value} when is_binary(value) ->
        case String.trim(value) do
          "" -> []
          trimmed -> [{key, String.slice(trimmed, 0, 254)}]
        end

      _other ->
        []
    end)
    |> Map.new()
    |> drop_invalid(scope)
  end

  def parse(_params, _scope), do: %{}

  defp drop_invalid(filters, scope) do
    filters
    |> then(fn f ->
      if f["type"] && is_nil(type(f["type"], scope)), do: Map.delete(f, "type"), else: f
    end)
    |> then(fn f ->
      if f["from"] && is_nil(date(f["from"])), do: Map.delete(f, "from"), else: f
    end)
    |> then(fn f -> if f["to"] && is_nil(date(f["to"])), do: Map.delete(f, "to"), else: f end)
  end

  @doc """
  The `Security.list_events` arguments for `filters`, as `org`'s admin `actor`;
  with `org` `:instance`, the `Security.list_instance_events` arguments, as a
  platform admin.

  `{:ok, args}`, or `:no_such_actor` when the actor filter names nobody in
  this log (see the moduledoc).
  """
  @spec arguments(filters(), map(), scope()) :: {:ok, map()} | :no_such_actor
  def arguments(filters, actor, org) do
    base =
      %{}
      |> put(:type, type(filters["type"], org))
      |> put(:since, filters["from"] |> date() |> start_of_day())
      |> put(:until, filters["to"] |> date() |> end_of_day())

    case filters["actor"] do
      nil ->
        {:ok, base}

      email ->
        case actor_id(email, actor, org) do
          nil -> :no_such_actor
          id -> {:ok, Map.put(base, :actor_id, id)}
        end
    end
  end

  defp put(map, _key, nil), do: map
  defp put(map, key, value), do: Map.put(map, key, value)

  # Matched against the known list: never `String.to_atom/1` on a URL.
  defp type(value, scope) when is_binary(value),
    do: Enum.find(types(scope), &(Atom.to_string(&1) == value))

  defp type(_value, _scope), do: nil

  defp types(:instance), do: InstanceEvent.types()
  defp types(_site), do: Event.types()

  # The log's resource, and the tenant its reads take (none for the instance's).
  defp source(:instance), do: {InstanceEvent, nil}
  defp source(org), do: {Event, org}

  defp date(value) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, date} -> date
      _invalid -> nil
    end
  end

  defp date(_value), do: nil

  defp start_of_day(nil), do: nil
  defp start_of_day(%Date{} = date), do: DateTime.new!(date, ~T[00:00:00.000000], "Etc/UTC")
  defp end_of_day(nil), do: nil
  defp end_of_day(%Date{} = date), do: DateTime.new!(date, ~T[23:59:59.999999], "Etc/UTC")

  # Looked up in the log itself, as the admin and in this site's tenant: the
  # only addresses that resolve are ones already in rows this admin may read.
  # (An org admin cannot list a site's memberships - that read is the platform
  # operator's - and `Accounts` has no per-site user search to reuse.)
  defp actor_id(email, actor, scope) do
    wanted = String.downcase(email)
    {resource, tenant} = source(scope)

    resource
    |> Ash.Query.filter(not is_nil(actor_id) and string_downcase(actor_label) == ^wanted)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.Query.select([:actor_id])
    |> Ash.read!(actor: actor, tenant: tenant, authorize_with: :error)
    |> case do
      [%{actor_id: id}] -> id
      [] -> nil
    end
  end

  @doc """
  The label for one event's row: its type's (`type_label/1`), except a
  two-step sign-in reset done on the server (#3844, `via: "release"`), which
  says so rather than "by an admin", and a content health download (#3816),
  which is no trail.
  """
  @spec event_label(%{type: atom() | UnknownAtom.t()}) :: String.t()
  def event_label(%{type: :second_factor_reset, metadata: %{"via" => "release"}}),
    do: gettext("Two-step sign-in reset on the server")

  def event_label(%{type: :governance_exported, metadata: %{"kind" => "health"}}),
    do: gettext("Content health list exported")

  def event_label(%{type: type}), do: type_label(type)

  @doc """
  The label for an event type. A type this release does not know (one a newer
  release recorded, #2509) is labeled with its stored name.
  """
  @spec type_label(atom() | UnknownAtom.t()) :: String.t()
  def type_label(:sign_in), do: gettext("Sign-in")
  def type_label(:sign_in_failed), do: gettext("Failed sign-in")
  def type_label(:sign_in_locked), do: gettext("Sign-in locked out")
  def type_label(:second_factor_enrolled), do: gettext("Second factor added")
  def type_label(:second_factor_removed), do: gettext("Second factor removed")
  def type_label(:recovery_code_used), do: gettext("Recovery code used")
  def type_label(:passkey_added), do: gettext("Passkey added")
  def type_label(:passkey_removed), do: gettext("Passkey removed")
  def type_label(:second_factor_reset), do: gettext("Two-step sign-in reset by an admin")
  def type_label(:role_granted), do: gettext("Role granted")
  def type_label(:role_revoked), do: gettext("Role revoked")
  def type_label(:audiences_changed), do: gettext("Audiences changed")
  def type_label(:member_invited), do: gettext("Member invited")
  def type_label(:invitation_revoked), do: gettext("Invitation revoked")
  def type_label(:invitation_accepted), do: gettext("Invitation accepted")
  def type_label(:elevation_granted), do: gettext("Temporary elevation granted")
  def type_label(:api_key_created), do: gettext("API key created")
  def type_label(:api_key_revoked), do: gettext("API key revoked")
  def type_label(:sso_config_changed), do: gettext("Single sign-on changed")
  def type_label(:org_setting_changed), do: gettext("Site setting changed")

  def type_label(:security_log_retention_changed),
    do: gettext("Security log retention changed")

  def type_label(:ip_auto_blocked), do: gettext("Address blocked automatically")
  def type_label(:session_idle_expired), do: gettext("Signed out after inactivity")
  def type_label(:socket_session_ended), do: gettext("Signed-out socket closed")
  def type_label(:all_sessions_revoked), do: gettext("Everyone signed out")

  def type_label(:all_sessions_revoked_by_platform),
    do: gettext("Everyone signed out on every site")

  def type_label(:admin_access_refused), do: gettext("Refused outside the admin allowlist")
  def type_label(:admin_allowlist_changed), do: gettext("Admin allowlist changed")
  def type_label(:admin_allowlist_confirmed), do: gettext("Admin allowlist confirmed")

  def type_label(:admin_allowlist_overridden),
    do: gettext("Admin allowlist changed from the server")

  def type_label(:sign_in_unlock_requested), do: gettext("Sign-in unlock link sent")
  def type_label(:sign_in_unlocked), do: gettext("Sign-in pause lifted by email")
  def type_label(:sign_in_unlock_refused), do: gettext("Sign-in unlock link refused")
  def type_label(:sign_in_pause_lifted), do: gettext("Sign-in pause lifted by an admin")
  def type_label(:registration_queued), do: gettext("Registration awaiting approval")
  def type_label(:registration_approved), do: gettext("Registration approved")
  def type_label(:registration_rejected), do: gettext("Registration rejected")
  def type_label(:registration_confirmed), do: gettext("Registration waiting: address confirmed")
  def type_label(:member_registered), do: gettext("Signed up on this site")
  def type_label(:backup_canceled), do: gettext("Backup canceled")
  def type_label(:backup_downloaded), do: gettext("Backup downloaded")
  def type_label(:backup_rescanned), do: gettext("Backups rescanned")
  def type_label(:backup_hold_released), do: gettext("Backup hold released")
  def type_label(:backup_schedule_created), do: gettext("Backup schedule created")
  def type_label(:backup_schedule_changed), do: gettext("Backup schedule changed")
  def type_label(:backup_schedule_deleted), do: gettext("Backup schedule deleted")
  def type_label(:backup_destination_created), do: gettext("Backup destination added")
  def type_label(:backup_destination_changed), do: gettext("Backup destination changed")
  def type_label(:backup_destination_deleted), do: gettext("Backup destination deleted")
  def type_label(:backup_destination_tested), do: gettext("Backup destination tested")

  def type_label(:backup_destination_adoptions_changed),
    do: gettext("Backup destination's adopted backup directories changed")

  def type_label(:backup_destination_host_key_trusted),
    do: gettext("Backup server host key trusted")

  def type_label(:backup_destination_host_key_mismatch),
    do: gettext("Backup server host key changed")

  def type_label(:platform_alerts_changed), do: gettext("Platform security alerts changed")

  def type_label(:sign_in_velocity_exceeded),
    do: gettext("Failed sign-ins across many accounts")

  def type_label(:all_sessions_revoked_everywhere),
    do: gettext("Everyone signed out on every site")

  def type_label(:restore_hold_approved), do: gettext("Account approved after a restore")

  def type_label(:upgrade_requested), do: gettext("Upgrade requested")
  def type_label(:upgrade_request_cancelled), do: gettext("Upgrade request canceled")
  def type_label(:upgrade_request_claimed), do: gettext("Upgrade request claimed by the updater")
  def type_label(:upgrade_request_closed), do: gettext("Upgrade request closed by a report")
  def type_label(:upgrade_request_expired), do: gettext("Upgrade request expired")
  def type_label(:upgrade_report_received), do: gettext("Upgrade report received")
  def type_label(:updater_credential_minted), do: gettext("Updater credential created")
  def type_label(:updater_credential_revoked), do: gettext("Updater credential revoked")

  def type_label(:updater_credential_network_refused),
    do: gettext("Updater credential refused outside its networks")

  def type_label(:provenance_key_rotated), do: gettext("Provenance signing key rotated")
  def type_label(:provenance_key_forgotten), do: gettext("Retired provenance signing key deleted")
  def type_label(:provenance_key_trusted), do: gettext("Stored provenance signing key accepted")

  def type_label(:api_key_reuse_detected), do: gettext("Rotated API key used again")
  def type_label(:ip_block_refused), do: gettext("Blocked address refused")
  def type_label(:api_key_rate_limited), do: gettext("API key hit a rate limit")
  def type_label(:api_key_network_refused), do: gettext("API key refused outside its networks")

  def type_label(:second_factor_policy_changed),
    do: gettext("Two-step sign-in requirement changed")

  def type_label(:second_factor_required), do: gettext("Held for two-step sign-in setup")
  def type_label(:webhook_secret_rotated), do: gettext("Webhook signing secret rotated")
  def type_label(:webhook_endpoint_changed), do: gettext("Webhook endpoint changed")
  def type_label(:role_field_grants_changed), do: gettext("Role field grants changed")
  def type_label(:member_field_grants_changed), do: gettext("Member field grants changed")
  def type_label(:member_custom_role_changed), do: gettext("Member custom role changed")
  def type_label(:translations_exported), do: gettext("Translation file exported")
  def type_label(:security_log_exported), do: gettext("Security log exported")
  def type_label(:form_entries_exported), do: gettext("Form entries exported")
  def type_label(:governance_exported), do: gettext("Governance trail exported")
  def type_label(:content_exported), do: gettext("Content exported")
  def type_label(:form_entries_deleted), do: gettext("Form entries deleted")
  def type_label(:api_key_live_write), do: gettext("Live change made with an API key")

  def type_label(:form_entry_held_wrong_host),
    do: gettext("Form entry held: verified on another host")

  def type_label(:form_file_downloaded), do: gettext("Form entry file downloaded")

  def type_label(:form_check_unusable),
    do: gettext("Human-verification settings can't be used")

  def type_label(%UnknownAtom{value: value}),
    do: gettext("Unrecognized event (%{type})", type: value)

  def type_label(other), do: to_string(other)

  @doc "`{label, value}` options for `scope`'s type filter, in its `types/0` order."
  @spec type_options(scope()) :: [{String.t(), String.t()}]
  def type_options(scope \\ :site),
    do: Enum.map(types(scope), &{type_label(&1), Atom.to_string(&1)})

  @doc """
  The label for a `second_factor` metadata value (#2826): which second factor a
  sign-in passed, or which channel a refused one came through. `nil` for a value
  this release does not know.
  """
  @spec second_factor_label(String.t() | nil) :: String.t() | nil
  def second_factor_label("totp"), do: gettext("Authenticator app")
  def second_factor_label("passkey"), do: gettext("Passkey")
  def second_factor_label("recovery"), do: gettext("Recovery code")
  def second_factor_label("sso"), do: gettext("Second step at the single sign-on provider")
  def second_factor_label(_other), do: nil

  @doc """
  The line under a `content_exported` event (#2377): format, type scope, rows
  written, the size of a selection, whether a private field was among the
  columns and, unless it finished, how it ended — then the field columns. `nil` for any other event, or one with no
  metadata to show.
  """
  @spec export_summary(map()) :: String.t() | nil
  def export_summary(%{type: :content_exported, metadata: %{} = metadata}) do
    parts =
      [
        metadata["format"] && String.upcase(to_string(metadata["format"])),
        export_scope(metadata["type"]),
        is_integer(metadata["rows"]) &&
          ngettext("%{count} row", "%{count} rows", metadata["rows"]),
        is_integer(metadata["selected"]) &&
          gettext("selection of %{count}", count: metadata["selected"]),
        metadata["include_private"] == true && gettext("private fields included"),
        export_outcome(metadata["outcome"]),
        export_columns(metadata["columns"], metadata["column_count"])
      ]
      |> Enum.filter(&is_binary/1)

    if parts == [], do: nil, else: Enum.join(parts, " · ")
  end

  def export_summary(_event), do: nil

  defp export_scope("all"), do: gettext("all types")
  defp export_scope(type) when is_binary(type), do: type
  defp export_scope(_type), do: nil

  defp export_outcome("complete"), do: nil
  defp export_outcome("disconnected"), do: gettext("download stopped by the browser")
  defp export_outcome("time_limit"), do: gettext("stopped at the time limit")
  defp export_outcome("row_limit"), do: gettext("stopped at the row limit")
  defp export_outcome("failed"), do: gettext("stopped by an error")
  defp export_outcome(_other), do: nil

  defp export_columns(columns, count) when is_binary(columns) do
    shown = columns |> String.split(",") |> length()

    if is_integer(count) and count > shown,
      do: gettext("columns: %{names}, and %{more} more", names: columns, more: count - shown),
      else: gettext("columns: %{names}", names: columns)
  end

  defp export_columns(_columns, count) when is_integer(count) and count > 0,
    do: ngettext("%{count} field column", "%{count} field columns", count)

  defp export_columns(_columns, _count), do: nil

  @doc """
  The `{label, explanation}` a refused sign-in unlock link's `reason` metadata
  reads as in the log (#2511), or nil for a reason this release does not know.
  The explanation is the row's tooltip: what the refusal means, and whether the
  person can still use the link.
  """
  @spec unlock_refusal_reason(String.t() | nil) :: {String.t(), String.t()} | nil
  def unlock_refusal_reason("invalid"),
    do:
      {gettext("Not a valid link"),
       gettext(
         "The link was made up, damaged in transit, or is not an unlock link. Nothing was lifted."
       )}

  def unlock_refusal_reason("expired"),
    do:
      {gettext("Link expired"),
       gettext("The link was opened after it expired. The person can ask for a new one.")}

  def unlock_refusal_reason("used"),
    do:
      {gettext("Link already used"),
       gettext(
         "The link was redeemed before, or a password change or reset cancelled it. A mail scanner clicking through can look like this too."
       )}

  def unlock_refusal_reason("wrong_site"),
    do:
      {gettext("Opened on another site"),
       gettext(
         "The link was asked for on a different site and opened here. It is not used up, and still works on its own site."
       )}

  def unlock_refusal_reason("account_changed"),
    do:
      {gettext("Account changed"),
       gettext(
         "The account's email address changed, or the account was erased, after the link was sent."
       )}

  def unlock_refusal_reason("unavailable"),
    do:
      {gettext("Couldn't lift the pause"),
       gettext(
         "The link was valid, but the sign-in counters could not be reached. The link is not used up; the person can try it again."
       )}

  def unlock_refusal_reason(_other), do: nil

  @doc """
  The metadata `event` carries that its type allows in `scope`'s log (#2843),
  as `{key, value}` pairs in the allowlist's order. Values are strings
  (trimmed, cut at the stored cap), integers or booleans; anything else, a key
  the allowlist no longer names, and a type this release does not know are
  left out.
  """
  @spec metadata(map(), scope()) :: [{String.t(), String.t() | integer() | boolean()}]
  def metadata(event, scope \\ :site)

  def metadata(%{type: type, metadata: %{} = metadata}, scope) do
    max = Event.max_metadata_value()

    scope
    |> metadata_keys(type)
    |> Enum.flat_map(fn key ->
      case metadata_value(Map.get(metadata, key), max) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  def metadata(_event, _scope), do: []

  defp metadata_keys(:instance, type), do: InstanceEvent.metadata_keys(type)
  defp metadata_keys(_site, type), do: Event.metadata_keys(type)

  defp metadata_value(value, max) when is_binary(value) do
    case value |> String.trim() |> String.slice(0, max) do
      "" -> nil
      value -> value
    end
  end

  defp metadata_value(value, _max) when is_integer(value) or is_boolean(value), do: value
  defp metadata_value(_value, _max), do: nil

  @doc """
  `metadata/2` as a JSON object, for the CSV's `metadata` column: `{}` when
  there is none.
  """
  @spec metadata_json(map(), scope()) :: String.t()
  def metadata_json(event, scope \\ :site),
    do: event |> metadata(scope) |> Map.new() |> Jason.encode!()

  @doc """
  The metadata lines under `event`'s row, as `{key, label, text}`: `metadata/2`
  without what the row already shows another way (a known `second_factor`, the
  `content_exported` summary, a known unlock refusal `reason`, a reset's
  `via: "release"`, which is in its label).
  """
  @spec metadata_items(map(), scope()) :: [{String.t(), String.t(), String.t()}]
  def metadata_items(event, scope \\ :site) do
    event
    |> metadata(scope)
    |> Enum.reject(fn {key, value} -> shown_elsewhere?(event.type, key, value) end)
    |> Enum.map(fn {key, value} ->
      {key, metadata_key_label(key), metadata_value_label(event.type, key, value)}
    end)
  end

  defp shown_elsewhere?(:content_exported, _key, _value), do: true

  defp shown_elsewhere?(_type, "second_factor", value),
    do: not is_nil(second_factor_label(value))

  defp shown_elsewhere?(:sign_in_unlock_refused, "reason", value),
    do: not is_nil(unlock_refusal_reason(value))

  defp shown_elsewhere?(:second_factor_reset, "via", "release"), do: true
  defp shown_elsewhere?(_type, _key, _value), do: false

  attr :event, :map, required: true, doc: "the event (`Event` or `InstanceEvent`)"
  attr :scope, :any, default: :site, doc: "the log: `:instance`, or the site's"
  attr :id, :string, required: true

  @doc "The event's metadata lines (`metadata_items/2`) as a small `<dl>` (#2843)."
  def event_metadata(assigns) do
    assigns = assign(assigns, :items, metadata_items(assigns.event, assigns.scope))

    ~H"""
    <dl
      :if={@items != []}
      id={@id}
      class="mt-1 max-w-xs space-y-0.5 text-xs text-base-content/70"
    >
      <div :for={{key, label, text} <- @items} class="flex flex-wrap gap-x-1" data-key={key}>
        <dt class="font-medium">{label}:</dt>
        <dd class="min-w-0 break-words">{text}</dd>
      </div>
    </dl>
    """
  end

  @doc """
  The label for a metadata key (#2843). A key with no label here (one a newer
  type added) reads as its name with spaces.

  Every key the two logs' allowlists name has a clause of its own (#3943):
  `KilnCMSWeb.SecurityLogMetadataTest` reads this file for them, because the
  fallback's text can equal a real label and so can't tell the two apart.
  """
  @spec metadata_key_label(String.t()) :: String.t()
  def metadata_key_label("action"), do: gettext("Action")
  def metadata_key_label("added"), do: gettext("Added")
  def metadata_key_label("adopted"), do: gettext("Adopted")
  def metadata_key_label("algorithm"), do: gettext("Algorithm")
  def metadata_key_label("audiences"), do: gettext("Audiences")
  def metadata_key_label("block_minutes"), do: gettext("Blocked for (minutes)")
  def metadata_key_label("bucket"), do: gettext("Limit")
  def metadata_key_label("bulk"), do: gettext("Bulk")
  def metadata_key_label("bytes"), do: gettext("Bytes")
  def metadata_key_label("challenge"), do: gettext("Challenge")
  def metadata_key_label("change"), do: gettext("Change")
  def metadata_key_label("cidrs"), do: gettext("Networks")
  def metadata_key_label("changed"), do: gettext("Changed")
  def metadata_key_label("claim_id"), do: gettext("Claim ID")
  def metadata_key_label("closed_request"), do: gettext("Closed the request")
  def metadata_key_label("column_count"), do: gettext("Column count")
  def metadata_key_label("columns"), do: gettext("Columns")
  def metadata_key_label("components"), do: gettext("Components")
  def metadata_key_label("count"), do: gettext("Count")
  def metadata_key_label("created"), do: gettext("Created")
  def metadata_key_label("credential_id"), do: gettext("Credential ID")
  def metadata_key_label("custom_role"), do: gettext("Custom role")
  def metadata_key_label("data_loss"), do: gettext("Data loss confirmed")
  def metadata_key_label("days"), do: gettext("Days")
  def metadata_key_label("deleted"), do: gettext("Deleted")
  def metadata_key_label("destinations"), do: gettext("Destinations")
  def metadata_key_label("destinations_failed"), do: gettext("Destinations that failed")
  def metadata_key_label("disabled_kinds"), do: gettext("Turned off")
  def metadata_key_label("distinct"), do: gettext("Distinct addresses")
  def metadata_key_label("effective_days"), do: gettext("Days in effect")
  def metadata_key_label("enabled"), do: gettext("Enabled")
  def metadata_key_label("entry_id"), do: gettext("Entry ID")
  def metadata_key_label("except_self"), do: gettext("Kept own session")
  def metadata_key_label("expired"), do: gettext("Turned away by the expiry")
  def metadata_key_label("failures"), do: gettext("Failures")
  def metadata_key_label("fetch_metadata"), do: gettext("Fetch Metadata sent")
  def metadata_key_label("file"), do: gettext("File")
  def metadata_key_label("file_id"), do: gettext("File ID")
  def metadata_key_label("fingerprint"), do: gettext("Fingerprint")
  def metadata_key_label("form_events"), do: gettext("Form answer events added")
  def metadata_key_label("form_id"), do: gettext("Form ID")
  def metadata_key_label("form_slug"), do: gettext("Form")
  def metadata_key_label("format"), do: gettext("Format")
  def metadata_key_label("from"), do: gettext("Previous key")
  def metadata_key_label("from_label"), do: gettext("Previous label")
  def metadata_key_label("from_name"), do: gettext("Previous name")
  def metadata_key_label("from_slug"), do: gettext("Previous slug")
  def metadata_key_label("from_version"), do: gettext("From version")
  def metadata_key_label("grace_days"), do: gettext("Grace days")
  def metadata_key_label("held_since"), do: gettext("Held since")
  def metadata_key_label("how"), do: gettext("How")
  def metadata_key_label("imported"), do: gettext("Imported from the server")
  def metadata_key_label("include_private"), do: gettext("Private fields")
  def metadata_key_label("installation_challenge"), do: gettext("Challenge everywhere")
  def metadata_key_label("interval"), do: gettext("Interval")
  def metadata_key_label("keep_count"), do: gettext("Keep count")
  def metadata_key_label("keep_count_after"), do: gettext("Keep count after")
  def metadata_key_label("keep_count_before"), do: gettext("Keep count before")
  def metadata_key_label("keep_days"), do: gettext("Keep days")
  def metadata_key_label("keep_days_after"), do: gettext("Keep days after")
  def metadata_key_label("keep_days_before"), do: gettext("Keep days before")
  def metadata_key_label("key_id"), do: gettext("Key ID")
  def metadata_key_label("key_name"), do: gettext("Key")
  def metadata_key_label("kind"), do: gettext("Kind")
  def metadata_key_label("known"), do: gettext("Already in history")
  def metadata_key_label("level"), do: gettext("Level")
  def metadata_key_label("live_writes"), do: gettext("Live writes")
  def metadata_key_label("method"), do: gettext("Method")
  def metadata_key_label("minutes"), do: gettext("Minutes")
  def metadata_key_label("name"), do: gettext("Name")
  def metadata_key_label("new_key_id"), do: gettext("New key ID")
  def metadata_key_label("node"), do: gettext("Node")
  def metadata_key_label("not_recorded"), do: gettext("Found, not added")
  def metadata_key_label("offered_fingerprint"), do: gettext("Offered fingerprint")
  def metadata_key_label("ok"), do: gettext("Succeeded")
  def metadata_key_label("old_key_id"), do: gettext("Previous key ID")
  def metadata_key_label("operation"), do: gettext("Operation")
  def metadata_key_label("outcome"), do: gettext("Outcome")
  def metadata_key_label("passkeys"), do: gettext("Passkeys")
  def metadata_key_label("previous_audiences"), do: gettext("Previous audiences")
  def metadata_key_label("previous_days"), do: gettext("Previous days")
  def metadata_key_label("previous_effective_days"), do: gettext("Previous days in effect")
  def metadata_key_label("previous_fingerprint"), do: gettext("Previous fingerprint")
  def metadata_key_label("previous_required_for"), do: gettext("Previously required for")
  def metadata_key_label("previous_role_id"), do: gettext("Previous custom role ID")
  def metadata_key_label("previous_role"), do: gettext("Previous role")
  def metadata_key_label("proof"), do: gettext("Proof")
  def metadata_key_label("provider"), do: gettext("Provider")
  def metadata_key_label("prune"), do: gettext("Prune")
  def metadata_key_label("read_types"), do: gettext("Types with changed read grants")
  def metadata_key_label("reason"), do: gettext("Reason")
  def metadata_key_label("recovery_codes"), do: gettext("Recovery codes")
  def metadata_key_label("registered"), do: gettext("Added to history")
  def metadata_key_label("remaining"), do: gettext("Remaining")
  def metadata_key_label("removed"), do: gettext("Removed")
  def metadata_key_label("request_id"), do: gettext("Request ID")
  def metadata_key_label("requeued"), do: gettext("Waiting again")
  def metadata_key_label("required_for"), do: gettext("Required for")
  def metadata_key_label("resend"), do: gettext("Re-send")
  def metadata_key_label("resent"), do: gettext("Resent")
  def metadata_key_label("resume"), do: gettext("Resume")
  def metadata_key_label("revoked"), do: gettext("Revoked")
  def metadata_key_label("role"), do: gettext("Role")
  def metadata_key_label("role_id"), do: gettext("Custom role ID")
  def metadata_key_label("rows"), do: gettext("Rows")
  def metadata_key_label("rule"), do: gettext("Rule")
  def metadata_key_label("scope"), do: gettext("Scope")
  def metadata_key_label("second_factor"), do: gettext("Second factor")
  def metadata_key_label("secrets_changed"), do: gettext("Secrets changed")
  def metadata_key_label("selected"), do: gettext("Selected")
  def metadata_key_label("setting"), do: gettext("Setting")
  def metadata_key_label("sign_in"), do: gettext("Sign-in")
  def metadata_key_label("source"), do: gettext("Source")
  def metadata_key_label("source_state"), do: gettext("Source state")
  def metadata_key_label("stamp"), do: gettext("Backup")
  def metadata_key_label("starts_on"), do: gettext("Starts on")
  def metadata_key_label("state"), do: gettext("State")
  def metadata_key_label("step"), do: gettext("Step")
  def metadata_key_label("surface"), do: gettext("Surface")
  def metadata_key_label("target_locale"), do: gettext("Target language")
  def metadata_key_label("target_version"), do: gettext("Target version")
  def metadata_key_label("tier"), do: gettext("Tier")
  def metadata_key_label("time_of_day"), do: gettext("Time of day")
  def metadata_key_label("time_zone"), do: gettext("Time zone")
  def metadata_key_label("timeout_minutes"), do: gettext("Timeout (minutes)")
  def metadata_key_label("to"), do: gettext("New key")
  def metadata_key_label("to_label"), do: gettext("New label")
  def metadata_key_label("to_name"), do: gettext("New name")
  def metadata_key_label("to_slug"), do: gettext("New slug")
  def metadata_key_label("to_version"), do: gettext("To version")
  def metadata_key_label("totp"), do: gettext("Authenticator app")
  def metadata_key_label("trigger"), do: gettext("Trigger")
  def metadata_key_label("trusted_fingerprint"), do: gettext("Trusted fingerprint")
  def metadata_key_label("type"), do: gettext("Type")
  def metadata_key_label("unpublished_events"), do: gettext("Unpublished content events added")
  def metadata_key_label("updated"), do: gettext("Updated")
  def metadata_key_label("via"), do: gettext("Via")
  def metadata_key_label("was"), do: gettext("Was")
  def metadata_key_label("was_locked"), do: gettext("Was locked")
  def metadata_key_label("widened"), do: gettext("Allows more than before")
  def metadata_key_label("window_minutes"), do: gettext("Window (minutes)")
  def metadata_key_label("write_types"), do: gettext("Types with changed write grants")

  def metadata_key_label(key) when is_binary(key),
    do: key |> String.replace("_", " ") |> String.capitalize()

  @doc """
  The text for one metadata value of a `type` event (#2843): `via`, `change`,
  `level`, `required_for`, an allowlist event's `state` and a refused key's
  `surface` are translated where this release knows the value, booleans read
  Yes or No, and anything else is shown as stored.

  A value's meaning can depend on the type, so those clauses name it: `state`
  is an allowlist's here, and a form export's status filter elsewhere.
  """
  @policy_keys ~w(required_for previous_required_for)
  @allowlist_types [:admin_allowlist_changed, :admin_allowlist_confirmed]

  @spec metadata_value_label(atom() | UnknownAtom.t(), String.t(), term()) :: String.t()
  def metadata_value_label(_type, _key, true), do: gettext("Yes")
  def metadata_value_label(_type, _key, false), do: gettext("No")

  # `via: "console"` means the server's release console here, but the
  # audiences panel on `audiences_changed`. Worded as a person, because the
  # two-step sign-in page reads "changed by …" with it (#3943).
  def metadata_value_label(:second_factor_policy_changed, "via", "console"),
    do: gettext("the server operator")

  def metadata_value_label(:audiences_changed, "via", "console"),
    do: gettext("audiences panel")

  def metadata_value_label(:audiences_changed, "via", "edit"), do: gettext("membership edit")
  def metadata_value_label(:audiences_changed, "via", "create"), do: gettext("new membership")
  def metadata_value_label(:audiences_changed, "via", "billing"), do: gettext("billing")

  def metadata_value_label(:upgrade_request_expired, "reason", "credential_revoked"),
    do: gettext("the credential that claimed it was revoked")

  def metadata_value_label(_type, "via", "admin"), do: gettext("an admin")
  def metadata_value_label(_type, "via", "server"), do: gettext("the server")
  def metadata_value_label(_type, "via", "release"), do: gettext("the server")
  def metadata_value_label(_type, "via", "rotate"), do: gettext("key rotation")

  def metadata_value_label(_type, "via", "legacy_carry"),
    do: gettext("legacy account carried over")

  def metadata_value_label(_type, "via", "link"), do: gettext("emailed link")
  def metadata_value_label(_type, "via", "sso"), do: gettext("single sign-on")
  def metadata_value_label(_type, "via", "invitation"), do: gettext("invitation")

  def metadata_value_label(_type, "change", "strengthened"), do: gettext("strengthened")
  def metadata_value_label(_type, "change", "weakened"), do: gettext("weakened")
  def metadata_value_label(_type, "change", "unchanged"), do: gettext("unchanged")
  def metadata_value_label(_type, "change", "lowered"), do: gettext("lowered")
  def metadata_value_label(_type, "change", "raised"), do: gettext("raised")
  # Role changes only: `sso_config_changed` stores `change: "removed"` too.
  def metadata_value_label(:role_revoked, "change", "removed"),
    do: gettext("membership removed")

  def metadata_value_label(:role_revoked, "change", "demoted"), do: gettext("role lowered")

  def metadata_value_label(:role_revoked, "change", "grant_revoked"),
    do: gettext("temporary role cleared early")

  def metadata_value_label(:webhook_endpoint_changed, "change", "created"),
    do: gettext("endpoint added")

  def metadata_value_label(:webhook_endpoint_changed, "change", "repointed"),
    do: gettext("URL changed")

  def metadata_value_label(:webhook_endpoint_changed, "change", "updated"),
    do: gettext("endpoint edited")

  def metadata_value_label(:webhook_endpoint_changed, "change", "removed"),
    do: gettext("endpoint deleted")

  def metadata_value_label(:role_field_grants_changed, "change", "created"),
    do: gettext("role added")

  def metadata_value_label(:role_field_grants_changed, "change", "updated"),
    do: gettext("role edited")

  def metadata_value_label(:role_field_grants_changed, "change", "deleted"),
    do: gettext("role deleted")

  def metadata_value_label(:invitation_accepted, "custom_role", "not_applied"),
    do: gettext("not applied")

  def metadata_value_label(:member_field_grants_changed, "change", "created"),
    do: gettext("new membership")

  def metadata_value_label(:member_field_grants_changed, "change", "updated"),
    do: gettext("grants edited")

  def metadata_value_label(:member_field_grants_changed, "change", "deleted"),
    do: gettext("membership removed")

  def metadata_value_label(:member_custom_role_changed, "change", "assigned"),
    do: gettext("assigned")

  def metadata_value_label(:member_custom_role_changed, "change", "changed"),
    do: gettext("replaced by another")

  def metadata_value_label(:member_custom_role_changed, "change", "removed"),
    do: gettext("taken away")

  def metadata_value_label(:member_custom_role_changed, "via", "membership_removed"),
    do: gettext("membership removed")

  def metadata_value_label(:member_custom_role_changed, "via", "role_deleted"),
    do: gettext("role deleted")

  # Who has to set up a second factor (#3943), in the words of the two-step
  # sign-in page, which takes its choices' labels from here.
  def metadata_value_label(:second_factor_policy_changed, key, "off") when key in @policy_keys,
    do: gettext("Off")

  def metadata_value_label(:second_factor_policy_changed, key, "admins")
      when key in @policy_keys,
      do: gettext("Administrators")

  def metadata_value_label(:second_factor_policy_changed, key, "editors")
      when key in @policy_keys,
      do: gettext("Editors and administrators")

  def metadata_value_label(:second_factor_policy_changed, key, "everyone")
      when key in @policy_keys,
      do: gettext("Everyone")

  # An admin allowlist's `state` (#3943). `form_entries_exported` has a
  # `state` too, the status its download was filtered by, shown as stored.
  def metadata_value_label(type, "state", "on") when type in @allowlist_types,
    do: gettext("on")

  def metadata_value_label(type, "state", "off") when type in @allowlist_types,
    do: gettext("off")

  def metadata_value_label(type, "state", "pending") when type in @allowlist_types,
    do: gettext("new list waiting for confirmation")

  def metadata_value_label(type, "state", "discarded") when type in @allowlist_types,
    do: gettext("new list discarded")

  def metadata_value_label(type, "state", "lapsed") when type in @allowlist_types,
    do: gettext("new list lapsed unconfirmed")

  # Where a key was refused outside its networks (#3943). Other types'
  # surfaces ("browser", "socket", "mcp", ...) are shown as stored.
  def metadata_value_label(:api_key_network_refused, "surface", "api"), do: gettext("API")

  def metadata_value_label(:api_key_network_refused, "surface", "rotate"),
    do: gettext("key rotation")

  def metadata_value_label(:api_key_network_refused, "surface", "bridge"),
    do: gettext("live preview connection")

  def metadata_value_label(_type, "level", "site"), do: gettext("this site")
  def metadata_value_label(_type, "level", "platform"), do: gettext("platform")

  def metadata_value_label(:ip_block_refused, "source", "scanner_guard"),
    do: gettext("scanner guard")

  def metadata_value_label(:form_check_unusable, "reason", "secret_unreadable"),
    do: gettext("the saved secret key can't be read")

  def metadata_value_label(:form_check_unusable, "reason", "secret_refused"),
    do: gettext("the provider refuses the secret key")

  def metadata_value_label(:form_check_unusable, "reason", "provider_gone"),
    do: gettext("the provider is no longer available")

  def metadata_value_label(_type, _key, value), do: to_string(value)
end
