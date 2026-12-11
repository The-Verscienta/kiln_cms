defmodule KilnCMS.CMS.FormSubmission.PruneExpired do
  @moduledoc """
  `FormSubmission`'s `:prune_expired` (#2265): delete one form's entries that
  are past its retention, and return how many went.

  The cutoff is worked out here, never taken from the caller: the form is
  read as the caller, in the caller's site, and its days come from
  `KilnCMS.Forms.Retention.effective_days/2` (its own `retention_days`, else
  the site default). A form that keeps its entries forever deletes nothing,
  and a site default that cannot be read fails the call rather than reading
  as "forever" or as some other number.

  An entry is due once `days` have passed since it arrived: one whose
  `inserted_at` is at or before the database's `now()` less `days` is
  deleted, whatever its status (`:new`, `:reviewed` or `:spam`). `now()` is
  the transaction's start, so every row of one call is judged against the
  same instant.

  The `DELETE` is one Ecto statement scoped to the form and to the caller's
  site, run only after this action's own policy admitted the caller (admins,
  and the retention prune's `:form_retention` system actor) and in the
  action's transaction with its audit entry: when anything was deleted, a
  `form_entries_deleted` security event (`reason` `"retention"`) records the
  count and the form, never an entry's data. A call with no tenant is
  refused, so a prune is never site-less.
  """
  use Ash.Resource.Actions.Implementation

  import Ecto.Query, only: [from: 2]

  alias Ash.Error.Invalid.TenantRequired
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.Forms.Retention
  alias KilnCMS.Security.Recorder

  @impl true
  def run(input, _opts, context) do
    form_id = input.arguments.form_id

    with {:ok, org_id} <- tenant(context),
         {:ok, form} <- read_form(form_id, context),
         {:ok, days} <- days(form, org_id) do
      prune(form, days, org_id, context)
    end
  end

  defp prune(_form, nil, _org_id, _context), do: {:ok, 0}

  defp prune(form, days, org_id, context) do
    with {:ok, deleted} <- delete(form.id, days, org_id),
         :ok <- audit(form, deleted, org_id, context) do
      {:ok, deleted}
    end
  end

  defp tenant(%{tenant: nil}), do: {:error, TenantRequired.exception(resource: FormSubmission)}

  defp tenant(%{tenant: tenant}),
    do: {:ok, Ash.ToTenant.to_tenant(tenant, FormSubmission)}

  # As the caller, with `authorize_with: :error`, so a caller without the
  # form `read` grant fails here instead of finding no form.
  defp read_form(form_id, context) do
    CMS.get_form(form_id, Ash.Context.to_opts(context, authorize_with: :error))
  end

  defp days(form, org_id) do
    case Map.get(form, :retention_days) do
      nil ->
        case Retention.site_days(org_id) do
          {:ok, site_days} -> {:ok, Retention.effective_days(form, site_days)}
          :error -> {:error, "the site's form retention default could not be read"}
        end

      _own ->
        {:ok, Retention.effective_days(form, nil)}
    end
  end

  defp delete(form_id, days, org_id) do
    {deleted, _rows} =
      from(s in "form_submissions",
        where:
          s.org_id == type(^org_id, Ecto.UUID) and s.form_id == type(^form_id, Ecto.UUID) and
            s.inserted_at <=
              fragment("(now() AT TIME ZONE 'utc') - make_interval(days => ?::integer)", ^days)
      )
      |> KilnCMS.Repo.delete_all()

    {:ok, deleted}
  end

  defp audit(_form, 0, _org_id, _context), do: :ok

  defp audit(form, deleted, org_id, context) do
    :form_entries_deleted
    |> Recorder.record(
      tenant: org_id,
      user: person(context.actor),
      request: (context.source_context || %{})[Recorder.context_key()],
      target_type: "form",
      target_id: form.id,
      metadata: %{
        "deleted" => deleted,
        "form_id" => form.id,
        "form_slug" => form.slug,
        "reason" => "retention"
      }
    )
    |> case do
      {:error, error} -> {:error, error}
      _recorded_or_skipped -> :ok
    end
  end

  # The scheduled prune names no one; an admin who ran it by hand is named.
  defp person(%User{} = user), do: user
  defp person(_system), do: nil
end
