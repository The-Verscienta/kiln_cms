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
  deleted, whatever its status (`:new`, `:reviewed` or `:spam`). The cutoff
  is read from the database once, at the start of the call, so every batch
  of one call is judged against the same instant.

  ## Batches (#3813)

  The rows go in batches of 1,000: a loop of
  `DELETE … WHERE id IN (SELECT id … LIMIT n)`, scoped to the form and to the
  caller's site, each batch its own transaction. A first run over years of
  entries therefore never holds one huge statement against the Repo timeout:
  a batch that fails leaves every earlier batch deleted, and the next daily
  run carries on from there. The action itself is not transactional for that
  reason.

  A batch that left attached files behind queues their deletion in its own
  transaction (`KilnCMS.Forms.Files.sweep_released/1`).

  It runs only after this action's own policy admitted the caller (admins,
  and the retention prune's `:form_retention` system actor). When anything
  was deleted, **one** `form_entries_deleted` security event (`reason`
  `"retention"`) records the form and the sum of every batch, never an
  entry's data. It is written after the last batch, and also when a batch
  fails part-way, with what was deleted before it; the call then returns the
  batch's error. Deleted batches are committed before the event is written,
  so two cases leave them without one: a node that dies between batches,
  and an event that fails to write. The second is logged as a warning with
  the count and the call returns an error. A run that overlaps another on
  the same form can stop early, since rows the other deletes leave its batch
  short; the next run carries on. A call with no tenant is refused, so a
  prune is never site-less.
  """
  use Ash.Resource.Actions.Implementation

  import Ecto.Query, only: [from: 2]

  alias Ash.Error.Invalid.TenantRequired
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.Forms.Files
  alias KilnCMS.Forms.Retention
  alias KilnCMS.Security.Recorder

  require Logger

  @batch_size 1000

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
    cutoff = cutoff(days)
    {deleted, outcome} = delete_batches(form.id, cutoff, org_id, batch_size(context), 0)

    case {audit(form, deleted, org_id, context), outcome} do
      {:ok, :ok} ->
        {:ok, deleted}

      {:ok, {:error, error}} ->
        {:error, error}

      {{:error, audit_error}, outcome} ->
        Logger.warning(
          "form retention: form_id=#{form.id} org_id=#{org_id} deleted #{deleted} entries " <>
            "but their form_entries_deleted event was not recorded: " <>
            Exception.message(Ash.Error.to_error_class(audit_error))
        )

        # The batch's own failure, when there was one, is the cause to log.
        case outcome do
          {:error, error} -> {:error, error}
          :ok -> {:error, audit_error}
        end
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

  # The database's clock, read once, so every batch shares one cutoff.
  defp cutoff(days) do
    %{rows: [[cutoff]]} =
      KilnCMS.Repo.query!(
        "SELECT (now() AT TIME ZONE 'utc') - make_interval(days => $1::integer)",
        [days]
      )

    cutoff
  end

  # `{deleted, :ok | {:error, error}}`: the rows deleted by every batch that
  # committed, and how the loop ended. A batch shorter than `size` was the
  # last one.
  defp delete_batches(form_id, cutoff, org_id, size, total) do
    case delete_batch(form_id, cutoff, org_id, size) do
      {:ok, deleted} when deleted < size -> {total + deleted, :ok}
      {:ok, deleted} -> delete_batches(form_id, cutoff, org_id, size, total + deleted)
      {:error, error} -> {total, {:error, error}}
    end
  end

  defp delete_batch(form_id, cutoff, org_id, size) do
    due =
      from(s in "form_submissions",
        where:
          s.org_id == type(^org_id, Ecto.UUID) and s.form_id == type(^form_id, Ecto.UUID) and
            s.inserted_at <= ^cutoff,
        select: s.id,
        limit: ^size
      )

    KilnCMS.Repo.transaction(fn ->
      {deleted, _rows} =
        from(s in "form_submissions", where: s.id in subquery(due))
        |> KilnCMS.Repo.delete_all()

      :ok = Files.sweep_released(org_id)
      deleted
    end)
  rescue
    # Any failure ends the loop with what earlier batches committed, so their
    # event is still written.
    error -> {:error, error}
  end

  # Tests pass a small size in the action's context to exercise several
  # batches; clamped, so a caller can neither stall the loop nor go back to
  # one unbounded statement.
  defp batch_size(context) do
    case (context.source_context || %{})[:kiln_form_retention_batch_size] do
      size when is_integer(size) -> size |> max(1) |> min(@batch_size)
      _default -> @batch_size
    end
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
