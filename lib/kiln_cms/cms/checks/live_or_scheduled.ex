defmodule KilnCMS.CMS.Checks.LiveOrScheduled do
  @moduledoc """
  Matches an **update** of a content record that is live (`:published`) or
  already scheduled to go live (`scheduled_at` set), as the row was read
  (`changeset.data`), not the state the update moves it to. That is the row
  being written, too: `:update` refuses as stale one whose `state`
  (`KilnCMS.CMS.Changes.StateUnchangedSinceRead`) or `lock_version`, which
  setting `scheduled_at` moves, has changed since the read.

  A policy condition beside `changing_attributes/1` on the content resource's
  `unpublish_at` and `expiry_action` policies (#2134). On such a record those
  two fields are a takedown the AshOban scheduler runs through its bypass —
  for a scheduled draft, one that follows the scheduled publish without
  anybody approving it — so changing them takes the publish permission. On an
  unscheduled draft they do nothing until a publisher publishes (or schedules)
  the whole record, and on a create there is no record at all, so neither is
  gated there.

  Matches no struct but `Ash.Changeset` (a bare module is at most a runtime
  dependency): a check that pattern-matched the content resource's struct would
  be a compile-time cycle with the `policies` block that names it — see
  `KilnCMS.CMS.Checks.EditorMayPublish`.
  """
  use Ash.Policy.SimpleCheck

  @impl Ash.Policy.Check
  def describe(_opts), do: "updating a record that is published or scheduled to publish"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, %{subject: %Ash.Changeset{action_type: :update, data: data}}, _opts),
    do: live_or_scheduled?(data)

  def match?(_actor, _context, _opts), do: false

  @doc """
  Whether `record` is live or scheduled to go live: the condition the policy
  checks, for a UI that only offers what the policy allows.
  """
  @spec live_or_scheduled?(map()) :: boolean()
  def live_or_scheduled?(record),
    do: Map.get(record, :state) == :published or not is_nil(Map.get(record, :scheduled_at))

  @doc """
  `live_or_scheduled?/1`, or pending in a content release that is set to go
  live (any state but `KilnCMS.CMS.ContentRelease.not_going_live_states/0`):
  a record whose next edit reaches readers with no person looking at it again.

  The condition `KilnCMS.CMS.Validations.McpDraftOnly` refuses `/mcp`
  edits on. Not the policy condition above, which stays
  `live_or_scheduled?/1`: a person's edit is their own act. Reads the
  release items; a record that was never saved (no id) is in no release.
  """
  @spec live_scheduled_or_released?(map(), term()) :: boolean()
  def live_scheduled_or_released?(record, tenant) do
    live_or_scheduled?(record) or in_going_live_release?(Map.get(record, :id), tenant)
  end

  defp in_going_live_release?(nil, _tenant), do: false

  defp in_going_live_release?(id, tenant) do
    # authorize?: false — a yes/no about whether a release is about to
    # publish this record, used only to refuse an edit; no item is returned,
    # and the release-item read is editor-only while the caller may be a
    # drafts-only key.
    KilnCMS.CMS.list_pending_items_in_going_live_releases!(id,
      tenant: tenant,
      authorize?: false
    ) != []
  end
end
