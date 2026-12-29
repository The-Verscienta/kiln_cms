defmodule KilnCMS.CMS.Validations.AssigneeReadsContentType do
  @moduledoc """
  A task's assignee must read the task's content type editorially
  (`KilnCMS.CMS.EditorialReadScope.reader?/3`): an admin, or an editor whose
  `readable_types` scope (or explicit `editable_types`) covers it.

  The sibling of `AssigneeIsEditor`, which asks only for the tier. An editor
  scoped to posts cannot open a task on a page (`Task`'s read policy), so
  handing them one would put it in nobody's queue while mailing them the
  page's title and the task's note. On `:assign`, and on `:update` only when
  the assignee changes: a scope narrowed after the assignment must not stop
  someone else from moving the due date or completing the task.

  Judged on the org the task is written under (the changeset's tenant, the
  default org when tenant-less), as `AssigneeIsEditor` is. An assignee who
  cannot be read is that error, as there.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.EditorialReadScope

  @impl true
  def validate(changeset, _opts, _context) do
    assignee_id = Ash.Changeset.get_attribute(changeset, :assignee_id)
    content_type = Ash.Changeset.get_attribute(changeset, :content_type)

    case assignee_id && reads(assignee_id, changeset, content_type) do
      nil ->
        :ok

      {:ok, true} ->
        :ok

      {:ok, false} ->
        {:error, field: :assignee_id, message: "can't open tasks on this content type"}

      {:error, error} ->
        {:error, error}
    end
  end

  defp reads(user_id, changeset, content_type) do
    # authorize?: false — as in `AssigneeIsEditor`: the caller assigns a task
    # to someone else, and `User` is readable only by its owner. A system
    # grant on `User` would be a standing read of every account. It cannot
    # fail open: a miss is a rejection and an error an error.
    case Ash.get(User, user_id, authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:ok, false}
      {:ok, user} -> {:ok, EditorialReadScope.reader?(user, changeset, content_type)}
      {:error, error} -> {:error, error}
    end
  end
end
