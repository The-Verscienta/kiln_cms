defmodule KilnCMS.Accounts.ConsoleOrigin do
  @moduledoc """
  What a person's **platform-admin power** may still authorize while the
  console shares an origin with several organizations' sites (threat model,
  residual 16; ADR 0093).

  With `KILN_CONSOLE_HOST` unset and more than one organization, an org
  admin's code injection (`head_html` / `footer_html`) is same-origin with the
  console. Script on that org's pages can drive the console with the session
  of a platform admin who visits it: grant itself the platform `admin` role,
  mint an API key, repoint the mail relay. So while
  `KilnCMSWeb.Tenant.console_origin_refusal/0` is non-nil (fail-closed on a
  count it can't read), platform-admin power stops authorizing:

    * **every write**, except the closed list in `power_reducing/0`: actions
      that only take power away, so a script running them can't gain
      anything, and an operator under attack can still stop a backup, revoke
      a key or the updater's credential, end a grant or withdraw an upgrade
      request. A write added later is refused until someone adds
      it here on purpose;
    * **reads of personal data**, the resources in `personal_data/0`. A
      refused read falls through to the resource's own policies (a user still
      reads their own record). `OrgMembership` and `Invitation` rows of the
      request's own org stay readable
      (`KilnCMS.Accounts.Checks.PlatformAdminOnRequestOrg`): that org's admin
      already manages those people. Operational reads (backup history, schedules,
      mail and billing settings, plugin health) stay open: they carry no
      account's data, and the operator needs them to see what is wrong.

  A generic action counts as a write unless `operational_reads/0` names it, or
  the closed list `power_neutral/0` does: a trigger that gives a script nothing.
  An action this can't classify (no action in the context) counts as a write.

  Both platform-power routes ask `refuses?/1`:
  `KilnCMS.Accounts.Checks.PlatformAdmin` (the platform resources' check) and
  the `:platform` branch of `KilnCMS.Accounts.Scoping.tier_source/2` where a
  check decides on an org the row or an argument names rather than the
  request's (`KilnCMS.Accounts.Checks.AdminOfMembershipOrg`). The org admin
  checks on the request's own org (`KilnCMS.CMS.Checks.OrgAdmin`) are not
  gated: a script on org B's pages already has B's admin behind it, and the
  audit log names the operator whose session made the write.

  The rule is about a person's power: a `%KilnCMS.SystemActor{}` never
  matches `PlatformAdmin`, and system code runs `authorize?: false` or as its
  own subsystem's actor.

  Single-org installs, and installs with `KILN_CONSOLE_HOST` set, are
  unaffected.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Backups

  @doc """
  The writes platform-admin power still authorizes under a shared origin, as
  `{resource, action}` pairs. Each one only reduces what someone can do.
  Closed by design: pinned by a test, so adding one is a reviewed change.
  """
  @spec power_reducing() :: [{module(), atom()}]
  def power_reducing do
    [
      # Cancel a backup, a resume or a re-send.
      {Backups.Run, :cancel},
      {Backups.Run, :cancel_resume},
      {Backups.Run, :cancel_resend},
      # Revoke an API key.
      {Accounts.ApiKey, :revoke},
      # End a temporary role early, or clear a lapsed one.
      {Accounts.User, :revoke_temporary_role},
      {Accounts.User, :expire_role_grant},
      {Accounts.OrgMembership, :revoke_temporary_role},
      {Accounts.OrgMembership, :expire_role_grant},
      # Sign everyone out (#2491).
      {Accounts.InstanceSessions, :sign_out_everyone},
      # Remove a member; revoke an invitation.
      {Accounts.OrgMembership, :destroy},
      {Accounts.Invitation, :revoke},
      # Delete or reorder backup destinations.
      {Backups.DestinationConfig, :destroy},
      {Backups.DestinationConfig, :reorder},
      # Withdraw a pending upgrade request (ADR 0121). Asking for one stays
      # refused.
      {KilnCMS.Security.UpgradeRequest, :cancel},
      # Revoke the updater's credential. Minting one stays refused.
      {KilnCMS.Security.UpdaterCredential, :revoke}
    ]
  end

  @doc """
  The resources whose reads platform-admin power no longer authorizes under a
  shared origin: each holds accounts' personal data.
  """
  @spec personal_data() :: [module()]
  def personal_data do
    [
      Accounts.User,
      Accounts.OrgMembership,
      Accounts.Invitation,
      Accounts.ApiKey,
      Accounts.PushSubscription,
      Accounts.Passkey,
      KilnCMS.Mail.SuppressedRecipient,
      KilnCMS.Billing.WebhookEvent,
      # Names who did what, across every organization.
      KilnCMS.Security.InstanceEvent
    ]
  end

  @doc """
  Generic actions that only read operational state, so they are treated as the
  reads they are rather than as writes.
  """
  @spec operational_reads() :: [{module(), atom()}]
  def operational_reads do
    [
      {KilnCMS.Security.PluginHealthReport, :cached},
      {Backups.Run, :check_download}
    ]
  end

  @doc """
  Generic actions that are not reads, yet neither give power nor take it, so
  platform-admin power still authorizes them under a shared origin (#3863).

  `PluginHealthReport :check` makes the node ask hex.pm and the notices feed
  about its own plugins, now rather than when the cache runs out. A script
  that ran it would gain nothing: it learns only that a check started, chooses
  neither what is asked nor where, and can make a node ask at most once a
  minute. Opening System, or reading the security posture, starts the same
  round on a cold cache anyway. Its one endpoint takes a bearer token only,
  never the session a script on a site's pages could ride, but the rule is
  about the action, not the channel.

  Closed by design, as `power_reducing/0` is: pinned by a test. An action that
  sends what its caller says, or changes anything a person or a later action
  reads, does not belong here.
  """
  @spec power_neutral() :: [{module(), atom()}]
  def power_neutral, do: [{KilnCMS.Security.PluginHealthReport, :check}]

  @doc """
  Whether platform-admin power is refused for the action under authorization
  in `context` (a policy check's context: `resource` and `action`) on this
  node right now. Classifies first and counts organizations only for an
  action the refusal covers.
  """
  @spec refuses?(map()) :: boolean()
  def refuses?(context) when is_map(context) do
    covered?(Map.get(context, :resource), Map.get(context, :action)) and
      not is_nil(KilnCMSWeb.Tenant.console_origin_refusal())
  end

  def refuses?(_context), do: refuses?(%{})

  @doc """
  Whether `actor` is a platform admin whose power the refusal withholds on
  this node right now: for a caller that turns a policy's generic `Forbidden`
  back into the reason, as `KilnCMS.Backups` does, without telling anyone
  else anything about the origin.
  """
  @spec withholds?(term()) :: boolean()
  def withholds?(%{} = actor) do
    KilnCMS.Accounts.RoleGrant.effective_role(actor) == :admin and
      not is_nil(KilnCMSWeb.Tenant.console_origin_refusal())
  end

  def withholds?(_actor), do: false

  @doc """
  Whether the refusal covers `action` on `resource`, before asking whether it
  is on: a read of `personal_data/0`, or any write outside `power_reducing/0`
  and `power_neutral/0`.
  `action` is an action struct (or anything else, which counts as a write).
  """
  @spec covered?(module() | nil, term()) :: boolean()
  def covered?(resource, %{type: :read}), do: resource in personal_data()

  def covered?(resource, %{type: :action, name: name}),
    do: {resource, name} not in (operational_reads() ++ power_neutral() ++ power_reducing())

  def covered?(resource, %{type: type, name: name}) when type in [:create, :update, :destroy],
    do: {resource, name} not in power_reducing()

  def covered?(_resource, _unknown), do: true
end
