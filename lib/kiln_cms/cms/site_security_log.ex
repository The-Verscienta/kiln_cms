defmodule KilnCMS.CMS.SiteSecurityLog do
  @moduledoc """
  How long a site keeps its security audit log (#2241): `security_log_retention_days`,
  default 365, where `0` means keep forever.

  `KilnCMS.Security.retention_days/1` resolves it (this row, else the default)
  and `KilnCMS.Security.PruneWorker` applies it daily.

  One row per organization, created lazily by `:save`, admin-only to read and
  write: the `KilnCMS.CMS.SitePasswordPolicy` shape. There is no `paper_trail`
  history and nothing here is delivered to a visitor. The prune worker reads it
  as `KilnCMS.OrgSettings.system(:security)`; `system_actions:` admits `read`
  and nothing else, so changing the window stays an admin act.

  ## The floor

  A site's window is `0` or at least the operator's minimum, `min_days/0`
  (`KILN_SECURITY_LOG_MIN_RETENTION_DAYS`, 90 when unset). Only the operator
  sets the minimum; no actor can save below it
  (`KilnCMS.CMS.Validations.SecurityLogRetentionFloor`, on every create and
  update, whoever the actor). A row stored below it is read as the minimum
  (`effective_days/1`), and `KilnCMS.Security.prune/1` never deletes an
  event younger than it.

  Every write records `security_log_retention_changed`, and one that
  shortens the effective window also tells the site's administrators and,
  when the site has member admins, the platform admins
  (`KilnCMS.CMS.Changes.RecordSecurityLogRetentionChange`).
  """
  use KilnCMS.CMS.OrgSettings,
    table: "site_security_log",
    accept: [:security_log_retention_days],
    read: :admin,
    audit: {:change, KilnCMS.CMS.Changes.RecordSecurityLogRetentionChange},
    admin_columns: [:security_log_retention_days, :updated_at],
    system_actions: [read: :security]

  # A century. A bound rather than a policy: it keeps `days * 86_400` and the
  # cutoff arithmetic far from anything absurd.
  @max_days 36_500

  @default_min_days 90

  @doc "The retention window a site without a row gets."
  @spec default_days() :: pos_integer()
  def default_days, do: 365

  @doc "The largest accepted value."
  @spec max_days() :: pos_integer()
  def max_days, do: @max_days

  @doc """
  The fewest days a window other than `0` may be: the operator's
  `KILN_SECURITY_LOG_MIN_RETENTION_DAYS`, else #{@default_min_days}. Read at
  runtime, so it is the running server's value.
  """
  @spec min_days() :: pos_integer()
  def min_days,
    do: Application.get_env(:kiln_cms, :security_log_min_retention_days, @default_min_days)

  @doc """
  The window a stored value actually gives: `0` stays `0` (forever), and
  anything else is raised to `min_days/0`.
  """
  @spec effective_days(non_neg_integer()) :: non_neg_integer()
  def effective_days(0), do: 0
  def effective_days(days) when is_integer(days), do: max(days, min_days())

  validations do
    validate KilnCMS.CMS.Validations.SecurityLogRetentionFloor, on: [:create, :update]
  end

  attributes do
    # Days to keep security events; `0` keeps them forever. Otherwise at
    # least `min_days/0`, which is a validation: it is the operator's runtime
    # value, which a constraint cannot read.
    attribute :security_log_retention_days, :integer do
      default 365
      allow_nil? false
      public? true
      constraints min: 0, max: @max_days
    end
  end
end
