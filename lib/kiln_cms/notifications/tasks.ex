defmodule KilnCMS.Notifications.Tasks do
  @moduledoc """
  Outbound notifications for editorial tasks (#501) — the task-domain
  counterpart to `KilnCMS.Notifications` (content-workflow events).

  Kept separate rather than folded into `KilnCMS.Notifications.dispatch/3`:
  that module's recipient resolution and mail-worker payload are shaped
  around a *content* record (`record.title`, `__kiln_content_type__`); a
  task's single, already-known recipient (the assignee) and its own
  fields (due date, note) don't fit that shape.
  """
  require Logger

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.TaskMailWorker
  alias KilnCMS.Webhooks

  @doc """
  A task was assigned (or reassigned): email the assignee, record it in their
  in-app inbox (#1320), and fire the `task.assigned` automation/webhook event.
  Never raises — a notification failure must not roll back the assignment that
  triggered it.

  ## Both channels off the same decision, which here is "always"

  Unlike the content-workflow events, task assignment has **no** per-user
  preference to consult: there is no `User.notify_on_task_assigned`, so the
  mail has always gone to the assignee unconditionally. The in-app row
  follows the same rule, for the same reason the other channels share
  the private `notify` in `KilnCMS.Notifications` — one decision per event, whatever that
  decision is. If a preference is ever added it is added once, here, and both
  channels move together.

  The in-app row is written even when the assignee has no deliverable address:
  a missing email is a missing *channel*, not an opt-out.
  """
  @spec dispatch_assigned(struct(), map() | nil) :: :ok
  def dispatch_assigned(task, actor) do
    # authorize?: false — the assignee is an `Accounts.User` (self-only read
    # policy), and a system grant there would cover every account on the
    # deployment to learn one address the assignment already decided (#1659).
    task = Ash.load!(task, [:assignee], authorize?: false)

    # No editorial read scope check here: an assignment only exists once
    # `Validations.AssigneeReadsContentType` accepted this assignee for the
    # task's type, in the same write. A scope narrowed later is caught when
    # the mail is sent (`TaskMailWorker`).

    # An erased assignee is told nothing (#2774): no inbox row, no mail to the
    # tombstone address. The `task.assigned` event below still fires — it is
    # the task's, not the person's.
    task = if erased?(task.assignee), do: %{task | assignee: nil}, else: task

    if task.assignee do
      Notifications.record_in_app(%{
        user_id: task.assignee_id,
        org_id: task.org_id,
        event: :task_assigned,
        content_type: task.content_type,
        content_id: task.content_id,
        block_id: task.block_id,
        title: content_title(task),
        # The assignment note is what the assignee needs to read, and it is
        # the task's own field rather than a comment body — the same value
        # the email's `note_line/1` renders.
        excerpt: task.note,
        actor_id: actor_id(actor),
        actor_name: actor_name(actor)
      })
    end

    if task.assignee && task.assignee.email do
      # Ids only (#3019): the worker reads the assignee, the task (its note,
      # due date and block) and the assigner's name back when it runs. See
      # `TaskMailWorker` for why there is no `"kind"` and no `"to"` here.
      %{
        "event" => "assigned",
        "user_id" => task.assignee_id,
        "task_id" => task.id,
        "org_id" => task.org_id,
        "actor_id" => actor_id(actor)
      }
      |> TaskMailWorker.new()
      |> Oban.insert!()
    end

    Webhooks.dispatch("task.assigned", payload(task), task.org_id)

    :ok
  rescue
    error ->
      Logger.error("Notifications.Tasks.dispatch_assigned failed: #{inspect(error)}")
      :ok
  end

  @doc """
  Fire the `task.overdue` automation/webhook event for a task that just
  crossed into overdue (called once per task — see
  `KilnCMS.CMS.Task`'s `:mark_overdue_notified`).
  """
  @spec dispatch_overdue(struct()) :: :ok
  def dispatch_overdue(task) do
    Webhooks.dispatch("task.overdue", payload(task), task.org_id)
    :ok
  end

  defp payload(task) do
    %{
      "id" => task.id,
      "content_type" => task.content_type,
      "content_id" => task.content_id,
      "block_id" => task.block_id,
      "assignee_id" => task.assignee_id,
      "due_on" => task.due_on && Date.to_iso8601(task.due_on)
    }
  end

  defp erased?(%{anonymized_at: %DateTime{}}), do: true
  defp erased?(_assignee), do: false

  defp actor_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp actor_name(_actor), do: nil

  # Only a real account has an id erasure can later find — see
  # `KilnCMS.Notifications.anonymize_actor/1`.
  defp actor_id(%KilnCMS.Accounts.User{id: id}), do: id
  defp actor_id(_actor), do: nil

  # The title of the content the task hangs off, for the inbox row — the same
  # resolution (and the same `content_type` fallback when the record is gone)
  # `TaskMailWorker.content_title/3` uses for the email subject. A system read:
  # the assignee's own read policy governs what they may open in the editor,
  # not whether they may be told the name of the thing they were assigned.
  #
  # The rescue is load-bearing. `ContentTypes.get_record/3` *raises* for a
  # `content_type` the registry does not know (a dynamic type since deleted,
  # say), and this runs first in `dispatch_assigned/2` — so without it the
  # function-wide rescue there swallowed the email and the `task.assigned`
  # webhook too, for want of an inbox row's title.
  defp content_title(task) do
    case ContentTypes.get_record(task.content_type, task.content_id,
           # authorize?: false — only the title, for a recipient already decided;
           # the assignee's read policy governs the editor, not the inbox row.
           authorize?: false,
           tenant: task.org_id,
           query: [select: [:id, :title]]
         ) do
      {:ok, %{title: title}} when is_binary(title) -> title
      _unreadable -> task.content_type
    end
  rescue
    _unknown_type -> task.content_type
  end
end
