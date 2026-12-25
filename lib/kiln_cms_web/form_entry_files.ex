defmodule KilnCMSWeb.FormEntryFiles do
  @moduledoc """
  The files of the form entries a console page shows (#2263), for its download
  links (`KilnCMSWeb.FormFileDownloadController`).

  Read from the `KilnCMS.CMS.FormFile` rows themselves and never from the
  form's fields: the file of a field that was since deleted or renamed still
  belongs to its entry, and is still offered.

  Only a **site admin** gets any, the one person the download route serves.
  The tier is asked here, and the read is the acting user's on top of that
  (`FormFile` shows its rows to site admins only). A refused or failed read
  answers no files, so the page shows the names as plain text.
  """

  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS

  @typedoc "`%{entry id => %{the field name a file was sent under => its row}}`"
  @type t :: %{optional(Ash.UUID.t()) => %{optional(String.t()) => CMS.FormFile.t()}}

  @doc """
  The files of the entries `entry_ids` of the form `form_id`, for `actor` on
  the site `org_id`. Empty for anyone but a site admin.
  """
  @spec for_entries(Ash.UUID.t(), [Ash.UUID.t()], term(), Ash.UUID.t() | nil) :: t()
  def for_entries(_form_id, [], _actor, _org_id), do: %{}

  def for_entries(form_id, entry_ids, actor, org_id) when is_list(entry_ids) do
    with :admin <- Scoping.effective_tier(actor, org_id),
         {:ok, files} <- CMS.list_form_files(read_opts(form_id, entry_ids, actor, org_id)) do
      Enum.reduce(files, %{}, fn file, by_entry ->
        Map.update(
          by_entry,
          file.form_submission_id,
          %{file.field_name => file},
          &Map.put(&1, file.field_name, file)
        )
      end)
    else
      _not_admin_refused_or_failed -> %{}
    end
  end

  # `authorize_with: :error`: a refusal is an answer, not an empty list that
  # reads the same as "no files".
  defp read_opts(form_id, entry_ids, actor, org_id) do
    [
      actor: actor,
      tenant: org_id,
      authorize_with: :error,
      query: [
        filter: [form_id: form_id, form_submission_id: [in: entry_ids]],
        select: [:id, :form_id, :form_submission_id, :field_name, :filename]
      ]
    ]
  end
end
