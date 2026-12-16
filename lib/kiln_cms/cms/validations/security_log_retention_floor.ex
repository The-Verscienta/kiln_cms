defmodule KilnCMS.CMS.Validations.SecurityLogRetentionFloor do
  @moduledoc """
  Refuses a `KilnCMS.CMS.SiteSecurityLog` window below the floor: the value
  must be `0` (keep forever) or at least
  `KilnCMS.CMS.SiteSecurityLog.min_days/0`.

  Whoever the actor is: a site admin, a platform admin and an actor-less
  write are refused alike. The minimum is the operator's,
  `KILN_SECURITY_LOG_MIN_RETENTION_DAYS`.

  The value is checked whether or not the write changes it, so a row stored
  below the minimum cannot be saved again as it is.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.CMS.SiteSecurityLog

  @field :security_log_retention_days

  @impl true
  def validate(changeset, _opts, _context) do
    days = Ash.Changeset.get_attribute(changeset, @field)
    min = SiteSecurityLog.min_days()

    if is_integer(days) and days != 0 and days < min do
      {:error,
       InvalidAttribute.exception(
         field: @field,
         message: "must be 0 (keep forever) or at least %{min} days",
         vars: [min: min]
       )}
    else
      :ok
    end
  end

  @impl true
  def describe(_opts),
    do: [message: "must be 0 or at least the server's minimum retention", vars: []]
end
