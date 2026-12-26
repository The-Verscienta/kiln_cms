defmodule KilnCMS.CMS.Changes.AttachFormFiles do
  @moduledoc """
  Links the files a visitor sent to the entry being created (#2263), in the
  entry's own transaction: `KilnCMS.Forms.submit/3` stores them first and
  names their rows in the create's context (`form_files`).

  After the action, so a submission the form's limits refuse
  (`KilnCMS.CMS.Changes.EnforceFormEntryLimits`) attaches nothing, and an
  attach that fails takes the entry back with it: an entry never names a file
  it doesn't have. The rows of a refused entry stay unlinked, and the sweep
  removes them with their files (`KilnCMS.Forms.FileSweepWorker`).

  The link itself is `KilnCMS.CMS.FormFile`'s `:attach`, as the form pipeline's
  own actor. It takes only a stored, unclaimed, unlinked row of this entry's
  form, so no context could link anything else.
  """
  use Ash.Resource.Change

  alias KilnCMS.Forms.Files

  @impl true
  def change(changeset, _opts, _context) do
    case changeset.context[:form_files] do
      [_ | _] = files -> Ash.Changeset.after_action(changeset, &attach(&1, &2, files))
      _none -> changeset
    end
  end

  defp attach(_changeset, submission, files) do
    with {:ok, _attached} <- Files.attach(files, submission), do: {:ok, submission}
  end
end
