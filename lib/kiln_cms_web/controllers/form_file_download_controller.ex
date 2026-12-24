defmodule KilnCMSWeb.FormFileDownloadController do
  @moduledoc """
  Downloads one file a visitor attached to a form entry (part of #2263):
  `GET /editor/forms/:id/entries/:entry_id/files/:file_id`.

  For site admins, who alone may read the entry. **Everything else is a plain
  404**: anyone else signed in or not, a file of another site, one that belongs
  to another form or entry than the address says, one that is gone from its
  store. A 403 would say that the file exists.

  A stranger sent this file, so it is never shown, only saved: always
  `attachment`, with `nosniff`, a policy that lets it run nothing if a browser
  opens it anyway, and `no-store`, so no cache keeps it past its deletion.

  Each download leaves a `form_file_downloaded` entry in the site's security log:
  who, from where, and the ids of the form, the entry and the file, never the
  file's name. Best-effort, like `form_entries_exported`. A refusal and a HEAD
  record nothing.
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.Security.Recorder
  alias KilnCMS.Storage

  def show(conn, %{"id" => form_id, "entry_id" => entry_id, "file_id" => file_id}) do
    actor = conn.assigns[:current_user]
    org_id = KilnCMSWeb.Tenant.current_org_id(conn)

    with :admin <- KilnCMSWeb.LiveUserAuth.effective_tier(conn),
         {:ok, %{} = file} <-
           CMS.get_form_file_for_download(form_id, entry_id, file_id,
             actor: actor,
             tenant: org_id
           ),
         {:ok, bytes} <- fetch(file) do
      record(conn, file, actor, org_id)

      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("content-security-policy", "sandbox; default-src 'none'")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> send_download({:binary, bytes},
        filename: file.filename,
        content_type: file.content_type,
        disposition: :attachment
      )
    else
      _refused_or_missing -> send_resp(conn, 404, "Not found")
    end
  end

  # At most 5 MB (`KilnCMS.Forms.Files.max_bytes/0`), so read whole.
  defp fetch(file) do
    with {:error, _reason} <- Storage.fetch_private(file.storage_key, file) do
      # Not the reason: a store's answer can name the key.
      Logger.warning(
        "form files: the file of row #{file.id} could not be read from " <>
          Storage.describe(file, :private)
      )

      :unreadable
    end
  end

  defp record(%{private: %{kiln_head?: true}}, _file, _actor, _org_id), do: :ok

  defp record(conn, file, actor, org_id) do
    Recorder.record_after_commit(:form_file_downloaded,
      tenant: org_id,
      user: actor,
      request: Recorder.request_context(conn),
      target_type: "form_file",
      target_id: file.id,
      metadata: %{
        "form_id" => file.form_id,
        "entry_id" => file.form_submission_id,
        "file_id" => file.id
      }
    )
  end
end
