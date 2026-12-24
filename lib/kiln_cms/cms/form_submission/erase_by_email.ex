defmodule KilnCMS.CMS.FormSubmission.EraseByEmail do
  @moduledoc """
  `FormSubmission`'s `:erase_by_email` (#2265): an erasure request. Deletes
  every entry of every form of the caller's site that holds `email` as the
  value of any of its fields, and returns how many went.

  A value matches when it equals `email` once both are trimmed and compared
  case-insensitively; only top-level values are compared (`jsonb_each_text`),
  which is every value a form stores. Statuses are not looked at: spam goes
  too. Entries that hold the address inside a longer value (a message that
  quotes it) are not matched.

  Admin-only under `FormSubmission`'s policy, and scoped to the caller's site:
  a call with no tenant is refused. The `DELETE` is one Ecto statement in the
  action's transaction, with a `form_entries_deleted` security event
  (`reason` `"erasure"`) naming the admin and the count, written even when
  nothing matched, so the request itself is on record. The address is never
  logged or recorded.

  The files attached to those entries are deleted too, by a job queued in the
  same transaction (`KilnCMS.Forms.Files.sweep_released/1`). What is **inside** a
  file is not searched: an entry whose only mention of the address is in its
  attached document is not matched.

  What it does not reach: a mail job still queued for one of these entries
  (it then finds no entry and sends nothing), a webhook delivery already
  made, and any CSV an admin exported earlier.
  """
  use Ash.Resource.Actions.Implementation

  import Ecto.Query, only: [from: 2]

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Invalid.TenantRequired
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.Security.Recorder

  # The same shape `Form.notify_email` is held to: something, an `@`,
  # something. Enough to keep a stray word ("yes") from matching every
  # checkbox answer on the site.
  @email ~r/\A[^\s@]+@[^\s@]+\z/

  @impl true
  def run(input, _opts, context) do
    email = String.trim(input.arguments.email)

    with :ok <- check_email(email),
         {:ok, org_id} <- tenant(context),
         {:ok, deleted} <- delete(email, org_id),
         :ok <- KilnCMS.Forms.Files.sweep_released(org_id),
         :ok <- audit(deleted, org_id, context) do
      {:ok, deleted}
    end
  end

  defp check_email(email) do
    if Regex.match?(@email, email),
      do: :ok,
      else:
        {:error, InvalidArgument.exception(field: :email, message: "must be an email address")}
  end

  defp tenant(%{tenant: nil}), do: {:error, TenantRequired.exception(resource: FormSubmission)}

  defp tenant(%{tenant: tenant}),
    do: {:ok, Ash.ToTenant.to_tenant(tenant, FormSubmission)}

  defp delete(email, org_id) do
    {deleted, _rows} =
      from(s in "form_submissions",
        where:
          s.org_id == type(^org_id, Ecto.UUID) and
            fragment(
              "EXISTS (SELECT 1 FROM jsonb_each_text(?) AS v WHERE lower(btrim(v.value)) = lower(?))",
              s.data,
              ^email
            )
      )
      |> KilnCMS.Repo.delete_all()

    {:ok, deleted}
  end

  defp audit(deleted, org_id, context) do
    :form_entries_deleted
    |> Recorder.record(
      tenant: org_id,
      user: person(context.actor),
      request: (context.source_context || %{})[Recorder.context_key()],
      metadata: %{"deleted" => deleted, "reason" => "erasure"}
    )
    |> case do
      {:error, error} -> {:error, error}
      _recorded_or_skipped -> :ok
    end
  end

  defp person(%User{} = user), do: user
  defp person(_other), do: nil
end
