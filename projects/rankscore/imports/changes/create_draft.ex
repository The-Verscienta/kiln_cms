defmodule Rankscore.Imports.Changes.CreateDraft do
  @moduledoc """
  Creates an article's post inside the action that records it.

  The post is written as the service account in the changeset's
  `:rankscore_author` context, never as the action's own actor, so that
  account's permissions decide. Runs after `get_and_lock_for_update/0`, so
  `changeset.data` is the locked row.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context),
    do: Ash.Changeset.before_action(changeset, &create_post/1)

  defp create_post(%{data: %{post_id: post_id}} = changeset) when not is_nil(post_id),
    do: Ash.Changeset.add_error(changeset, field: :post_id, message: "is already imported")

  defp create_post(changeset) do
    attrs = Ash.Changeset.get_argument(changeset, :post)
    author = Map.fetch!(changeset.context, :rankscore_author)

    status =
      if Ash.Changeset.get_argument(changeset, :publish?), do: :publishing, else: :drafted

    case KilnCMS.CMS.create_post(attrs, actor: author, tenant: changeset.tenant) do
      {:ok, post} ->
        Ash.Changeset.force_change_attributes(changeset, %{post_id: post.id, status: status})

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end
end
