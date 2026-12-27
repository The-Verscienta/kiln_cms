defmodule KilnCMS.CMS.FormSubmission.RenameKey do
  @moduledoc """
  `FormSubmission`'s `:rename_key` (#2344): after a form field's machine name
  changed from `from` to `to`, move the value every stored entry of that form
  holds under `from` to `to`, so the Entries tab and the CSV export read them
  under the field again.

  Before it writes, it checks the rename still stands, against the form's
  fields as they are now (read as the caller, in the caller's site):

    * The renamed field (`field_id`) must still belong to the form and be
      named `to`. A form of another site has no such field; a field renamed
      again, or deleted and replaced by a new one of the same name, fails
      too. The form's row and its fields' rows are locked for the rest of the
      transaction, so no field of the form can be renamed or added (adding
      one takes a key-share lock on the form) between the check and the
      write.
    * `from` must **not** be the machine name of one of its fields. A field
      that has taken the old name since (the middle step of swapping two
      names) owns the values stored under it now, and moving them would hand
      them to the wrong field.
    * `from` and `to` differ.

  A refused check is an `Ash.Error.Invalid` on that argument; nothing is
  written.

  Then, in the action's transaction:

    * Entries that hold both keys are **skipped** and counted (before the
      move): their value
      under `to` (from an earlier field of that name, or from a swap whose
      earlier step was not rewritten) is never overwritten.
    * Every other entry of the form that holds `from` is rewritten by one
      `UPDATE` statement, so the move is all or nothing whatever the number
      of entries. `renamed` is that statement's own row count, so an entry
      that arrived during the move is counted if it was moved. Spam entries are included, as they are in the count the
      builder showed.

  The `UPDATE` is SQL, not an Ash bulk update: `Ash.Type.Map` takes no
  expression in an atomic update, and the per-row strategies would load and
  write every entry. It runs only after this action's own policy admitted the
  caller (admin-only) and the checks above passed, scoped to the form and to
  the caller's site.
    * The files attached to the rewritten entries are moved to `to` as well
      (`KilnCMS.CMS.FormFile`).
    * When anything was renamed, an `org_setting_changed` security event
      records who did it (`setting` `"form_entries"`, `updated` the count,
      `from` and `to` the old and new key, target the form), in the same
      transaction: no rewrite without its audit entry. The two keys are the
      field's machine names (#3800), never an entry's values.

  Returns `%{renamed: n, skipped: m}`.
  """
  use Ash.Resource.Actions.Implementation

  import Ecto.Query, only: [from: 2, where: 3]

  require Ash.Query

  alias Ash.Error.Changes.InvalidArgument
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.Form
  alias KilnCMS.CMS.FormField
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.Security.Recorder

  @impl true
  def run(input, _opts, context) do
    %{form_id: form_id, field_id: field_id, from: from, to: to} = input.arguments
    opts = Ash.Context.to_opts(context)

    with :ok <- check_names(form_id, field_id, from, to, opts),
         {:ok, skipped} <- count(form_id, from, to, opts),
         {:ok, renamed} <- move(form_id, from, to, tenant(context)),
         {:ok, _files} <- move_files(form_id, from, to, tenant(context)),
         :ok <- audit(input.arguments, renamed, context) do
      {:ok, %{renamed: renamed, skipped: skipped}}
    end
  end

  defp check_names(_form_id, _field_id, same, same, _opts),
    do: {:error, InvalidArgument.exception(field: :to, message: "must differ from the old key")}

  defp check_names(form_id, field_id, from, to, opts) do
    with {:ok, _form} <- lock_form(form_id, opts),
         {:ok, fields} <- locked_fields(form_id, opts) do
      cond do
        not Enum.any?(fields, &(&1.id == field_id and &1.name == to)) ->
          {:error,
           InvalidArgument.exception(field: :to, message: "is not that field's name any more")}

        Enum.any?(fields, &(&1.name == from)) ->
          {:error,
           InvalidArgument.exception(
             field: :from,
             message: "is the machine name of a field of this form again"
           )}

        true ->
          :ok
      end
    end
  end

  # The form's row, as the caller, locked until the transaction ends: a new
  # field's insert takes a key-share lock on it (the foreign key), so a field
  # taking `from` waits for the rewrite. A form this caller cannot see in this
  # site reads as nil, and the field check below then refuses.
  defp lock_form(form_id, opts) do
    Form
    |> Ash.Query.filter(id == ^form_id)
    |> Ash.Query.lock(:for_update)
    |> Ash.read_one(opts)
  end

  # Every field of the form, as the caller, rows locked until the transaction
  # ends: a rename of one waits for the rewrite.
  defp locked_fields(form_id, opts) do
    FormField
    |> Ash.Query.for_read(:for_form, %{form_id: form_id}, opts)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(opts)
  end

  # Entries holding both keys: left alone, and reported as skipped.
  defp count(form_id, from, to, opts) do
    FormSubmission
    |> Ash.Query.filter(
      form_id == ^form_id and fragment("jsonb_exists(?, ?)", data, ^from) and
        fragment("jsonb_exists(?, ?)", data, ^to)
    )
    |> Ash.count(opts)
  end

  # One statement: drop `from`, add `to` with its value, on the form's rows
  # that hold `from` and not `to`. The tenant clause is skipped only where
  # tenancy is not strict and no tenant was given, as Ash's own reads do.
  # The only interpolation is a constant clause; every value is a bound
  # parameter.
  # sobelow_skip ["SQL.Query"]
  defp move(form_id, from, to, tenant) do
    {tenant_sql, tenant_params} =
      case tenant do
        nil -> {"", []}
        org_id -> {" AND org_id = $4", [Ecto.UUID.dump!(org_id)]}
      end

    KilnCMS.Repo.query(
      """
      UPDATE form_submissions
         SET data = (data - $2::text) || jsonb_build_object($3::text, data -> $2::text),
             updated_at = (now() AT TIME ZONE 'utc')
       WHERE form_id = $1
         AND jsonb_exists(data, $2::text)
         AND NOT jsonb_exists(data, $3::text)#{tenant_sql}
      """,
      [Ecto.UUID.dump!(form_id), from, to | tenant_params]
    )
    |> case do
      {:ok, %{num_rows: renamed}} -> {:ok, renamed}
      {:error, error} -> {:error, error}
    end
  end

  # The files of the entries that were moved, so that an entry's value and its
  # file stay under one name (part of #2263). An entry that still holds `from`
  # was skipped, and its file with it; so is one that has a file under `to`,
  # which the unique index would refuse.
  defp move_files(form_id, from, to, tenant) do
    query =
      from(f in "form_files",
        join: s in "form_submissions",
        on: s.id == f.form_submission_id,
        where:
          s.form_id == type(^form_id, Ecto.UUID) and f.field_name == ^from and
            not fragment("jsonb_exists(?, ?)", s.data, ^from) and
            fragment("jsonb_exists(?, ?)", s.data, ^to) and
            fragment(
              "NOT EXISTS (SELECT 1 FROM form_files o WHERE o.form_submission_id = ? AND o.field_name = ?)",
              s.id,
              ^to
            )
      )

    query = if tenant, do: where(query, [f], f.org_id == type(^tenant, Ecto.UUID)), else: query

    {moved, _rows} =
      KilnCMS.Repo.update_all(query, set: [field_name: to, updated_at: DateTime.utc_now()])

    {:ok, moved}
  end

  defp tenant(%{tenant: nil}), do: nil
  defp tenant(%{tenant: tenant}), do: Ash.ToTenant.to_tenant(tenant, FormSubmission)

  defp audit(_arguments, 0, _context), do: :ok

  defp audit(%{form_id: form_id, from: from, to: to}, renamed, context) do
    case context.actor do
      %User{} = user ->
        :org_setting_changed
        |> Recorder.record(
          tenant: tenant(context),
          user: user,
          request: (context.source_context || %{})[Recorder.context_key()],
          target_type: "form",
          target_id: form_id,
          metadata: %{
            "setting" => "form_entries",
            "updated" => renamed,
            "from" => from,
            "to" => to
          }
        )
        |> case do
          {:error, error} -> {:error, error}
          _recorded_or_skipped -> :ok
        end

      _not_a_person ->
        :ok
    end
  end
end
