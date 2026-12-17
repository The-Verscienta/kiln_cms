defmodule KilnCMS.CMS.Validations.McpDraftOnly do
  @moduledoc """
  Keeps `/mcp` content writes (`kiln_surface: :mcp`, set by
  `KilnCMSWeb.Plugs.McpSurface`) off anything that reaches readers without a
  person publishing it. On `:create` and `:update`:

    * **No schedule.** An MCP write never sets a publish date: a tool call
      may not set or change `scheduled_at`, whoever owns the key. Scheduling
      stays in the console and the JSON:API, where a person sets it.
    * **No edit of a live or about-to-be-live record** (`:update`). A record
      that is published, has a `scheduled_at`, or is pending in a content
      release that is scheduled or publishing
      (`KilnCMS.CMS.Checks.LiveOrScheduled.live_scheduled_or_released?/2`):
      an MCP write never edits a record scheduled to go live. That also
      covers `unpublish_at` and `expiry_action` on such a record.

  A published record is edited through `save_*_working_copy` instead, which
  holds the change until a person clicks *Publish changes*
  (docs/working-copy.md). A scheduled or release-held draft has no working
  copy: a person takes it off the schedule or out of the release first.

  Only MCP. JSON:API `PATCH`, GraphQL and in-context editing still edit a live
  record directly, and schedule within the policies, on purpose
  (docs/working-copy.md, "Not in this change").

  A validation rather than a policy, so the `OrgAdmin` rule does not skip it.
  The state is read from `changeset.data`, the row as it was read: an
  `:update` never changes `state`, so that is also the state it writes.
  AshAi's tool-listing probe asks about a blank changeset, which passes.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidChanges
  alias KilnCMS.CMS.Checks.LiveOrScheduled

  @impl true
  def validate(changeset, _opts, _context) do
    cond do
      not mcp?(changeset) ->
        :ok

      scheduling?(changeset) ->
        {:error,
         InvalidChanges.exception(
           fields: [:scheduled_at],
           message:
             "MCP writes cannot set a publish date (scheduled_at): a scheduled record goes " <>
               "live with no one publishing it. Leave it unset and ask a person to schedule it"
         )}

      changeset.action_type == :update and Map.get(changeset.data, :state) == :published ->
        {:error,
         InvalidChanges.exception(
           message:
             "this record is published, and MCP edits never go live directly; " <>
               "use the save_*_working_copy tool to stage the change for a person to publish"
         )}

      changeset.action_type == :update and
          LiveOrScheduled.live_scheduled_or_released?(
            changeset.data,
            changeset.to_tenant || changeset.tenant
          ) ->
        {:error,
         InvalidChanges.exception(
           message:
             "this record is scheduled to go live (a publish date or a scheduled release), " <>
               "and MCP edits never reach readers without a person publishing them; " <>
               "ask a person to take it off the schedule first"
         )}

      true ->
        :ok
    end
  end

  # A publish date set on a create, or moved or cleared on an update. Ash
  # drops a write equal to the stored value, so re-sending a draft's `nil`
  # is no change.
  defp scheduling?(%{action_type: :create} = changeset),
    do: not is_nil(Ash.Changeset.get_attribute(changeset, :scheduled_at))

  defp scheduling?(changeset), do: Ash.Changeset.changing_attribute?(changeset, :scheduled_at)

  defp mcp?(%{context: %{kiln_surface: :mcp}}), do: true
  defp mcp?(_changeset), do: false
end
