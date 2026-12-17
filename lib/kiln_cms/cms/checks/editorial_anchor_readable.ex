defmodule KilnCMS.CMS.Checks.EditorialAnchorReadable do
  @moduledoc """
  Matches a comment or task whose content type the actor reads editorially
  (`KilnCMS.CMS.EditorialReadScope`): every type for an admin, the types of
  their `readable_types` scope (plus explicit `editable_types`) for an editor,
  none for anyone else.

  The editor grant on `KilnCMS.CMS.Comment` and `KilnCMS.CMS.Task`: an
  editor reads, adds to and acts on the discussion and tasks of the types
  their scope covers, and of no other.

  ## A FilterCheck, decided statically on create

  A read or an update is filtered per row (`content_type in ^names`), so a
  list returns what the actor may read and an update of anything else is
  refused. A create has no row yet: an expression would be left undecided
  before the insert, and `Ash.can?/3` (the content editor's
  `can_add_comment?`/`can_assign_task?`) would answer yes for a write the
  action then refuses. So a create is decided here, from the changeset's own
  `content_type`, as `true` or `false`.
  """
  use Ash.Policy.FilterCheck

  alias KilnCMS.CMS.EditorialReadScope

  @impl true
  def describe(_opts), do: "a comment or task on a content type the actor reads editorially"

  @impl true
  def filter(actor, context, _opts) do
    # `context` is the `Ash.Policy.Authorizer` struct: `Map.get/3`, as
    # `InAudience` does, not Access.
    subject = Map.get(context, :subject)

    case {EditorialReadScope.allowed(actor, subject), subject} do
      {:all, _subject} ->
        true

      {:none, _subject} ->
        false

      {{:only, names}, %Ash.Changeset{action_type: :create} = changeset} ->
        Ash.Changeset.get_attribute(changeset, :content_type) in names

      {{:only, names}, _subject} ->
        expr(content_type in ^names)
    end
  end
end
