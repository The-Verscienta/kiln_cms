defmodule KilnCMS.CMS.Changes.EnforceFormEntryLimits do
  @moduledoc """
  Refuses a form submission its form's entry limits leave no room for (#2264),
  inside the submission's own create transaction.

    * `max_entries`: the form already holds that many entries that are not
      spam. Refuses every submission, spam included, so a full form answers
      the same to a person and to a bot. A spam entry never counts.
    * `max_entries_per_email`: the address the submission gives in the form's
      first email field that it filled (the one the autoresponder writes to,
      `KilnCMS.Forms.Autoresponder.eligible?/3`) has already sent that many
      entries that are not spam, compared trimmed and case-insensitively. Not
      applied to a submission held as spam, nor when the form has no email
      field or the submission left it blank.

  A count before the insert races: two submissions both see one place left
  and both take it. So the check runs in a `before_action`, after taking a
  transaction-scoped advisory lock keyed on the form: submissions to the same
  form wait for each other, those to any other form never do, and nothing an
  admin saves to the form waits on it (a `FOR UPDATE` on the form row would
  block its saves through a burst). The form's limits are read inside the
  same transaction, so a limit lowered a moment ago applies.

  Refusals are a `KilnCMS.CMS.Errors.FormEntryLimit`, which
  `KilnCMS.Forms.submit/3` turns into "closed" or an error on the email field.

  ## Out of spam (#3813)

  On `:mark_reviewed` it guards `max_entries` alone: an entry leaving
  `:spam` starts to count, so a form that already holds `max_entries`
  entries refuses it with the `:total` error, under the same lock, and the
  entry stays in spam. An entry that was not spam already counted and passes
  untouched. The per-address limit is not applied there: it decides whether
  a visitor may send again, and re-marking is an admin's call about one
  entry already stored.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Errors.FormEntryLimit
  alias KilnCMS.CMS.FormSubmission

  @impl true
  def change(%{action_type: :update} = changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &enforce_leaving_spam/1)
  end

  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &enforce/1)
  end

  defp enforce_leaving_spam(changeset) do
    leaving_spam? =
      changeset.data.status == :spam and
        Ash.Changeset.get_attribute(changeset, :status) != :spam

    with true <- leaving_spam?,
         %{max_entries: max} = form when is_integer(max) <- read_form(changeset),
         _locked <- lock(form.id),
         # Re-read under the lock: another admin may have taken this very
         # entry out of spam a moment ago, and it then already counts.
         "spam" <- stored_status(changeset.data.id) do
      if full?(form, changeset.tenant),
        do: Ash.Changeset.add_error(changeset, FormEntryLimit.exception(limit: :total)),
        else: changeset
    else
      _not_counted_or_unlimited -> changeset
    end
  end

  defp enforce(changeset) do
    if limited?(changeset) do
      form = read_form(changeset)

      if no_limits?(form) do
        changeset
      else
        lock(form.id)
        check(changeset, form, changeset.tenant)
      end
    else
      changeset
    end
  end

  # `KilnCMS.Forms.submit/3` hands over the limits of the form it just read
  # (`limits_context/1`), so a form without any is not read again here: one
  # read fewer per submission. A form that has a limit is always re-read
  # inside the transaction, so a limit lowered a moment ago applies. A create
  # with no such context (none but the pipeline and admins may create) reads.
  defp limited?(changeset) do
    case changeset.context do
      %{kiln_form_limits: %{max_entries: nil, max_entries_per_email: nil}} -> false
      _unknown_or_limited -> true
    end
  end

  @doc """
  The changeset context `KilnCMS.Forms.submit/3` passes with a submission's
  create: the limits of the form it read, so a form with none skips the
  re-read and the lock.
  """
  @spec limits_context(map()) :: map()
  def limits_context(form) do
    %{
      kiln_form_limits: %{
        max_entries: Map.get(form, :max_entries),
        max_entries_per_email: Map.get(form, :max_entries_per_email)
      }
    }
  end

  defp no_limits?(form), do: is_nil(form.max_entries) and is_nil(form.max_entries_per_email)

  # As the form pipeline (`Forms.system/0`), whoever runs the create, with
  # `authorize_with: :error`: a refused read must not read as "no limits".
  defp read_form(changeset) do
    changeset
    |> Ash.Changeset.get_attribute(:form_id)
    |> CMS.get_form!(
      actor: KilnCMS.Forms.system(),
      authorize_with: :error,
      tenant: changeset.tenant
    )
  end

  defp check(changeset, form, tenant) do
    spam? = Ash.Changeset.get_attribute(changeset, :status) == :spam

    cond do
      full?(form, tenant) ->
        Ash.Changeset.add_error(changeset, FormEntryLimit.exception(limit: :total))

      spam? ->
        changeset

      field = email_over_limit(changeset, form, tenant) ->
        Ash.Changeset.add_error(
          changeset,
          FormEntryLimit.exception(limit: :per_email, field: field)
        )

      true ->
        changeset
    end
  end

  defp stored_status(id) do
    case KilnCMS.Repo.query!("SELECT status FROM form_submissions WHERE id = $1", [
           Ecto.UUID.dump!(id)
         ]) do
      %{rows: [[status]]} -> status
      _gone -> nil
    end
  end

  # Released at COMMIT or ROLLBACK; no unlock to forget.
  defp lock(form_id) do
    KilnCMS.Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [
      "kiln:form_entries:#{form_id}"
    ])
  end

  defp full?(%{max_entries: nil}, _tenant), do: false

  defp full?(form, tenant) do
    form_id = form.id

    stored =
      FormSubmission
      |> Ash.Query.filter(form_id == ^form_id and status != :spam)
      |> count(tenant)

    stored >= form.max_entries
  end

  # The name of the email field whose address is over the limit, or nil.
  defp email_over_limit(_changeset, %{max_entries_per_email: nil}, _tenant), do: nil

  defp email_over_limit(changeset, form, tenant) do
    data = Ash.Changeset.get_attribute(changeset, :data) || %{}

    with {name, address} <- submitted_email(form, data, tenant) do
      form_id = form.id

      used =
        FormSubmission
        |> Ash.Query.filter(
          form_id == ^form_id and status != :spam and
            fragment("lower(btrim(? ->> ?))", data, ^name) == ^address
        )
        |> count(tenant)

      if used >= form.max_entries_per_email, do: name
    end
  end

  # The first email field, in form order, this submission filled, and its
  # value normalised the way the count compares it.
  defp submitted_email(form, data, tenant) do
    form.id
    |> CMS.form_fields_for!(
      actor: KilnCMS.Forms.system(),
      authorize_with: :error,
      tenant: tenant
    )
    |> KilnCMS.Forms.known_fields()
    |> Enum.find_value(fn
      %{field_type: :email, name: name} -> normalized_email(name, Map.get(data, name))
      _other -> nil
    end)
  end

  defp normalized_email(name, value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      address -> {name, address}
    end
  end

  defp normalized_email(_name, _blank), do: nil

  # authorize?: false — a count of one form's stored entries, inside the
  # create that is recording a submission to it, scoped to the form's own
  # tenant. Nothing leaves this module but the number, and no person or system
  # actor is granted a count of visitor data for it (`docs/policy-matrix.md`,
  # `CMS.FormSubmission`).
  defp count(query, tenant), do: Ash.count!(query, authorize?: false, tenant: tenant)
end
