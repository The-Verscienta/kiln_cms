defmodule KilnCMS.Backups.Schedule.Changes.ResetPing do
  @moduledoc """
  Clears a schedule's last ping (`last_ping_at`, `last_ping_kind`,
  `last_ping_error`, #2229) when an update changes or clears its `ping_url`,
  compared by value with the stored row: what the card says about the last
  ping is about the URL it shows. `last_ping_run_finished_at` is kept, so a
  ping job of an older run that runs after the change still can't record
  over a newer one.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    if Ash.Changeset.get_attribute(changeset, :ping_url) == changeset.data.ping_url do
      changeset
    else
      Ash.Changeset.force_change_attributes(changeset, %{
        last_ping_at: nil,
        last_ping_kind: nil,
        last_ping_error: nil
      })
    end
  end
end
