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
  """
  use Gettext, backend: KilnCMSWeb.Gettext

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
  says so rather than "by an admin".
  """
  @spec event_label(%{type: atom() | UnknownAtom.t()}) :: String.t()
  def event_label(%{type: :second_factor_reset, metadata: %{"via" => "release"}}),
    do: gettext("Two-step sign-in reset on the server")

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
  def type_label(:backup_canceled), do: gettext("Backup canceled")
  def type_label(:backup_downloaded), do: gettext("Backup downloaded")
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

  def type_label(:api_key_reuse_detected), do: gettext("Rotated API key used again")
  def type_label(:ip_block_refused), do: gettext("Blocked address refused")
  def type_label(:api_key_rate_limited), do: gettext("API key hit a rate limit")
  def type_label(:api_key_network_refused), do: gettext("API key refused outside its networks")

  def type_label(:second_factor_policy_changed),
    do: gettext("Two-step sign-in requirement changed")

  def type_label(:second_factor_required), do: gettext("Held for two-step sign-in setup")
  def type_label(:webhook_secret_rotated), do: gettext("Webhook signing secret rotated")
  def type_label(:content_exported), do: gettext("Content exported")
  def type_label(:form_entries_deleted), do: gettext("Form entries deleted")
  def type_label(:api_key_live_write), do: gettext("Live change made with an API key")

  def type_label(:form_entry_held_wrong_host),
    do: gettext("Form entry held: verified on another host")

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
end
