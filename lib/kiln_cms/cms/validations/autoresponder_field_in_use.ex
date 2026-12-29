defmodule KilnCMS.CMS.Validations.AutoresponderFieldInUse do
  @moduledoc """
  Refuses to take a `FormField` away from its form while that form's
  autoresponder is on and its subject or body uses the field's
  `[field:<name>]` token (#2343) — deleting the field, or moving it to another
  form by changing `form_id`. Either would leave every confirmation from then
  on rendering that token as `""`.

  Any other write that would empty a token the template uses is refused on the
  same terms (`KilnCMS.Forms.Autoresponder.lost_fields/3` compares the form's
  fields before and after it):

    * retyping the field to one whose value that email never repeats, a
      dropdown turned into a text field, say;
    * putting an email field before the form's first one, whose token is the
      only email one that is filled in: by a create, a retype, a move from
      another form, a new `position`, or a rename that sorts it earlier.

  Only while the token still gives a value: a field whose token was already
  empty is changed freely. Saving a whole new order is
  `KilnCMS.Forms.FieldOrder`'s: it checks the final order once and sets
  `form_field_reorder: true` in the context, so its in-between moves skip this.

  A disabled autoresponder does not hold the field: nothing renders it, and
  `FormAutoresponderTokens` checks the template again when it is switched back
  on. A rename is not refused; `RewriteAutoresponderTokens` carries the
  template along instead.

  The form is read as the acting user with the caller's tenant and
  authorization; a read that fails refuses the write rather than skip the check.

  The refusal is translated here, in the acting admin's locale (#2561), so the
  builder's flash and any inline error show it in their language. The error's
  `field` stays as it was: callers match on it.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.CMS
  alias KilnCMS.Forms.Autoresponder

  @impl true
  def validate(changeset, _opts, context) do
    opts =
      context
      |> Ash.Context.to_opts()
      |> Keyword.put(:tenant, changeset.to_tenant)

    with :ok <- check_leaving(changeset, opts), do: check_lost(changeset, opts)
  end

  @doc "Why `field`'s token would be left empty as one no longer the form's first email field."
  @spec not_first_message(map()) :: String.t()
  def not_first_message(field) do
    gettext(
      "the autoresponder uses %{token}, and only the form's first email field is filled in there: remove it from the Confirmations template first",
      token: token(field)
    )
  end

  defp check_leaving(%{data: field} = changeset, opts) do
    if leaves_form?(changeset) do
      with {:ok, form} <- CMS.get_form(field.form_id, opts),
           do: check(form, field, changeset.action_type)
    else
      :ok
    end
  end

  # What the write leaves on the form the field ends up on. The field itself
  # counts as before only if it was on that form already.
  defp check_lost(changeset, opts) do
    case order_key(changeset) do
      nil ->
        :ok

      key ->
        written = written(changeset)
        opts = Keyword.put(opts, :authorize_with, :error)

        with {:ok, fields} <- CMS.form_fields_for(written.form_id, opts),
             later = [written | Enum.reject(fields, &(&1.id == changeset.data.id))],
             {:ok, form} <- CMS.get_form(written.form_id, opts) do
          form |> Autoresponder.lost_fields(fields, later) |> refuse(written, key)
        end
    end
  end

  defp written(changeset) do
    Enum.reduce([:form_id, :name, :field_type, :position], changeset.data, fn key, field ->
      Map.put(field, key, Ash.Changeset.get_attribute(changeset, key))
    end)
  end

  defp refuse([], _written, _key), do: :ok

  defp refuse([%{id: id} = field | _rest], %{id: id, field_type: type}, _key) when type != :email,
    do: {:error, retype_opts(field)}

  defp refuse([field | _rest], _written, key),
    do: {:error, field: key, message: not_first_message(field)}

  # The attribute an error is reported on, for a write that can change which
  # answers the email may repeat; nil for any other. Only an email field can
  # take another field's place.
  defp order_key(%{action_type: :destroy}), do: nil

  defp order_key(%{action_type: :create} = changeset),
    do: if(Ash.Changeset.get_attribute(changeset, :field_type) == :email, do: :field_type)

  defp order_key(changeset) do
    keys = [:field_type, :form_id | order_attributes(changeset)]
    Enum.find(keys, &Ash.Changeset.changing_attribute?(changeset, &1))
  end

  defp order_attributes(%{context: %{form_field_reorder: true}}), do: []

  defp order_attributes(changeset) do
    if Ash.Changeset.get_attribute(changeset, :field_type) == :email,
      do: [:position, :name],
      else: []
  end

  defp leaves_form?(%{action_type: :destroy}), do: true

  defp leaves_form?(%{action_type: :update} = changeset),
    do: Ash.Changeset.changing_attribute?(changeset, :form_id)

  defp leaves_form?(_changeset), do: false

  defp check(%{autoresponder_enabled: true} = form, field, action_type) do
    token = token(field)

    if Enum.any?([form.autoresponder_subject, form.autoresponder_body], &uses?(&1, token)) do
      {:error, error_opts(action_type, token)}
    else
      :ok
    end
  end

  defp check(_form, _field, _action_type), do: :ok

  defp uses?(value, token) when is_binary(value), do: String.contains?(value, token)
  defp uses?(_value, _token), do: false

  defp error_opts(:update, token) do
    [
      field: :form_id,
      message:
        gettext(
          "the autoresponder uses %{token}: remove it from the Confirmations template first",
          token: token
        )
    ]
  end

  defp error_opts(_destroy, token) do
    [
      message:
        gettext(
          "The autoresponder uses %{token}: remove it from the Confirmations template first.",
          token: token
        )
    ]
  end

  defp retype_opts(field) do
    [
      field: :field_type,
      message:
        gettext(
          "the autoresponder uses %{token}, and never repeats this type of field: remove it from the Confirmations template first",
          token: token(field)
        )
    ]
  end

  defp token(field), do: "[field:#{field.name}]"
end
