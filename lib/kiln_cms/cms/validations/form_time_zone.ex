defmodule KilnCMS.CMS.Validations.FormTimeZone do
  @moduledoc """
  A form's `time_zone` must be one the time zone database knows
  (`KilnCMS.Events.known_time_zone?/1`), or empty for the deployment's.

  Checked only when it changes: if the database later drops a zone, the
  form's other settings can still be saved, and `KilnCMS.Forms.DateLimits`
  uses the deployment's zone instead.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Ash.Error.Changes.InvalidAttribute

  @impl true
  def validate(changeset, _opts, _context) do
    zone = Ash.Changeset.get_attribute(changeset, :time_zone)

    if is_nil(zone) or not Ash.Changeset.changing_attribute?(changeset, :time_zone) or
         KilnCMS.Events.known_time_zone?(zone),
       do: :ok,
       else:
         {:error,
          InvalidAttribute.exception(
            field: :time_zone,
            message: gettext("is not a known time zone, such as Europe/London")
          )}
  end
end
