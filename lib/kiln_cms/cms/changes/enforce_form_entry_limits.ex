defmodule KilnCMS.CMS.Changes.EnforceFormEntryLimits do
  @moduledoc """
  Refuses a form submission its form's entry limits leave no room for (#2264),
  inside the submission's own create transaction.

    * `max_entries`: the form already holds that many accepted entries
      (`FormSubmission.counted_statuses/0`: not spam, and not a status only a
      newer release knows). Refuses every submission, spam included, so a
      full form answers the same to a person and to a bot.
    * `max_entries_per_email`: the address the submission gives in the form's
      first email field that it filled (the one the autoresponder writes to,
      `KilnCMS.Forms.Autoresponder.eligible?/3`) has already sent that many
      accepted entries, compared trimmed and case-insensitively. Not
      applied to a submission held as spam, nor when the form has no email
      field or the submission left it blank.

  ## The stored address (#3843)

  Every submission through `KilnCMS.Forms.submit/3`, limited form or not,
  stores that address, trimmed and lowercased, in the submission's internal
  `limit_email` (nil when it filled no email field), and the per-address
  count reads that column through the partial index
  `form_submissions_limit_email_index` rather than each entry's `data`.
  Stored for unlimited forms too, so a limit an admin adds later counts the
  entries sent before it. Another creator, which passes no fields, stores it
  only on a form with a per-address limit, the one case that reads them. An entry keeps the address it was
  counted under: adding an email field above it, or renaming one, does not
  move it. Entries stored before the column existed were backfilled from
  the same rule (`20261215011047_backfill_form_submission_limit_email`).
  An entry still without one (stored by the previous release during a
  rolling deploy, or after a rollback) is counted the old way, on its
  `data` under the field this submission is counted on.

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
    Ash.Changeset.before_action(changeset, &store_and_enforce/1)
  end

  # The address is stored from the fields `KilnCMS.Forms.submit/3` passes in
  # the context, at no cost. Without them (another creator) the fields are
  # read only for a form with a per-address limit, as before the column
  # (#3843): a refused read then fails the create of a limited form alone.
  # An entry stored without an address is counted on its `data`
  # (`unstored_email_query/3`).
  defp store_and_enforce(%{context: %{kiln_form_fields: fields}} = changeset)
       when is_list(fields) do
    email = submitted_email(changeset, fields)

    changeset
    |> store_email(email)
    |> enforce(email)
  end

  defp store_and_enforce(changeset), do: enforce(changeset, :unread)

  defp store_email(changeset, email),
    do: Ash.Changeset.force_change_attribute(changeset, :limit_email, email && elem(email, 1))

  # The address the count needs, read now if the form has a per-address
  # limit and the fields were not in the context.
  defp resolve_email(changeset, %{max_entries_per_email: limit}, :unread)
       when is_integer(limit) do
    email = submitted_email(changeset, form_fields(changeset))
    {store_email(changeset, email), email}
  end

  defp resolve_email(changeset, _form, :unread), do: {changeset, nil}
  defp resolve_email(changeset, _form, email), do: {changeset, email}

  defp enforce_leaving_spam(changeset) do
    counted = FormSubmission.counted_statuses()

    starts_to_count? =
      changeset.data.status not in counted and
        Ash.Changeset.get_attribute(changeset, :status) in counted

    with true <- starts_to_count?,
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

  defp enforce(changeset, email) do
    if limited?(changeset) do
      form = read_form(changeset)

      if no_limits?(form) do
        changeset
      else
        {changeset, email} = resolve_email(changeset, form, email)
        lock(form.id)
        check(changeset, form, email)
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
  re-read and the lock, and its fields when they are loaded, so the stored
  address needs no field read either.
  """
  @spec limits_context(map()) :: map()
  def limits_context(form) do
    limits = %{
      kiln_form_limits: %{
        max_entries: Map.get(form, :max_entries),
        max_entries_per_email: Map.get(form, :max_entries_per_email)
      }
    }

    case Map.get(form, :fields) do
      fields when is_list(fields) -> Map.put(limits, :kiln_form_fields, fields)
      _not_loaded -> limits
    end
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

  defp check(changeset, form, email) do
    tenant = changeset.tenant
    spam? = Ash.Changeset.get_attribute(changeset, :status) == :spam

    cond do
      full?(form, tenant) ->
        Ash.Changeset.add_error(changeset, FormEntryLimit.exception(limit: :total))

      spam? ->
        changeset

      field = email_over_limit(email, form, tenant) ->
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

  @doc """
  Whether `form` already holds its `max_entries`, read now and without the
  lock: for a caller that wants to spare itself work a full form would
  refuse anyway (`KilnCMS.Forms.submit/3`, before it reads a file). Never the
  decision: that is this change's, in the entry's transaction.
  """
  @spec full_now?(map()) :: boolean()
  def full_now?(form), do: full?(form, form.org_id)

  defp full?(%{max_entries: nil}, _tenant), do: false

  defp full?(form, tenant) do
    form_id = form.id

    stored =
      FormSubmission
      |> Ash.Query.filter(form_id == ^form_id and status in ^FormSubmission.counted_statuses())
      |> count(tenant)

    stored >= form.max_entries
  end

  # The name of the email field whose address is over the limit, or nil.
  defp email_over_limit(_email, %{max_entries_per_email: nil}, _tenant), do: nil
  defp email_over_limit(nil, _form, _tenant), do: nil

  defp email_over_limit({name, address}, form, tenant) do
    used =
      count(per_email_query(form.id, address), tenant) +
        count(unstored_email_query(form.id, name, address), tenant)

    if used >= form.max_entries_per_email, do: name
  end

  @doc false
  # The per-address count's query: one form's accepted entries stored under
  # `address`. The statuses are literals, not bound values: the partial index
  # `form_submissions_limit_email_index` holds only rows where
  # `status <> 'spam'`, and Postgres uses it only when it can see the query
  # asks for no others. Behind a parameter it can't, once it plans a cached
  # statement generically. They are `FormSubmission.counted_statuses/0`
  # spelled out; `test/kiln_cms/unknown_triggered_values_test.exs` ties the
  # two.
  @spec per_email_query(Ecto.UUID.t(), String.t()) :: Ash.Query.t()
  def per_email_query(form_id, address) do
    Ash.Query.filter(
      FormSubmission,
      form_id == ^form_id and fragment("? IN ('new', 'reviewed')", status) and
        limit_email == ^address
    )
  end

  @doc false
  # The entries with no stored address, matched the way every entry was
  # before the column (#3843): its `data` under `name`, the field this
  # submission is counted on. The backfill fills the column once, but a node
  # still on the previous release during a rolling deploy, or after a
  # rollback, stores entries without it, and they must still count. A second
  # count, not an `OR` in the first: each reads its own range of the same
  # index (`limit_email IS NULL` is one), where an `OR` leaves Postgres a
  # filter over every entry of the form.
  @spec unstored_email_query(Ecto.UUID.t(), String.t(), String.t()) :: Ash.Query.t()
  def unstored_email_query(form_id, name, address) do
    Ash.Query.filter(
      FormSubmission,
      form_id == ^form_id and fragment("? IN ('new', 'reviewed')", status) and is_nil(limit_email) and
        fragment(
          "lower(regexp_replace(? ->> ?, '^[[:space:]]+|[[:space:]]+$', '', 'g'))",
          data,
          ^name
        ) == ^address
    )
  end

  # The first email field, in form order, this submission filled, and its
  # value normalised the way the count compares it: `{name, address}`, or nil.
  defp submitted_email(changeset, fields) do
    data = Ash.Changeset.get_attribute(changeset, :data) || %{}

    fields
    |> KilnCMS.Forms.input_fields()
    |> Enum.find_value(fn
      %{field_type: :email, name: name} -> normalized_email(name, Map.get(data, name))
      _other -> nil
    end)
  end

  # A read as the form pipeline with `authorize_with: :error`: a refused read
  # must not read as "no email field", and so let the address through.
  defp form_fields(changeset) do
    changeset
    |> Ash.Changeset.get_attribute(:form_id)
    |> CMS.form_fields_for!(
      actor: KilnCMS.Forms.system(),
      authorize_with: :error,
      tenant: changeset.tenant
    )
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
