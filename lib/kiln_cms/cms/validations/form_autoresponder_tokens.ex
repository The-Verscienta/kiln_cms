defmodule KilnCMS.CMS.Validations.FormAutoresponderTokens do
  @moduledoc """
  Config-time enforcement for `Form.autoresponder_subject`/`.autoresponder_body`
  (#468): both must use only `Kiln.Tokens` known to this form (a
  `[field:<name>]` for each of its fields whose value may be repeated, plus
  `[form-name]`), and — the same "keep the existing
  validation approach" the slug pattern engine already follows — both must be
  non-blank while `autoresponder_enabled` is true. Disabled, they may be
  blank or even reference a token that no longer exists; nothing renders them.

  A token for a field the form does have, but whose value is never repeated in
  this mail (`KilnCMS.Forms.Autoresponder.echoable?/2`: text a visitor types),
  is refused with a reason of its own, apart from an unknown token's.

  Only runs when this changeset actually touches one of the three
  autoresponder attributes. Without that guard, saving an unrelated tab
  (General, Fields) would re-validate a template against whatever the form's
  fields look like *right now* — and a template written against a field an
  admin has since deleted would then block that unrelated save with an error
  about a field the admin isn't even looking at.

  A write carrying `autoresponder_token_rename: true` in its changeset context
  skips the token check (the blank check still runs). That is
  `KilnCMS.CMS.Changes.RewriteAutoresponderTokens` following a `FormField`
  rename (#2343): it only maps a token the template already held to the
  field's new name, so it cannot add an unknown one — and checking the whole
  template there would let a stale token left by an earlier delete refuse
  the rename of a different field.

  The refusals are translated here, in the acting admin's locale (#2561); the
  token lists are interpolated, not translated. The errors' `field`s stay
  `:autoresponder_subject`/`:autoresponder_body`:
  `KilnCMS.Forms.Duplicate` matches on them.
  """
  use Ash.Resource.Validation
  use Gettext, backend: KilnCMSWeb.Gettext

  alias Kiln.Tokens
  alias KilnCMS.Forms.Autoresponder

  @impl true
  def validate(changeset, _opts, _context) do
    if touches_autoresponder?(changeset) do
      enabled? = Ash.Changeset.get_attribute(changeset, :autoresponder_enabled)
      subject = Ash.Changeset.get_attribute(changeset, :autoresponder_subject)
      body = Ash.Changeset.get_attribute(changeset, :autoresponder_body)

      with :ok <- check_blank(:autoresponder_subject, subject, enabled?),
           :ok <- check_blank(:autoresponder_body, body, enabled?) do
        check_templates(changeset, subject, body, enabled? == true and !token_rename?(changeset))
      end
    else
      :ok
    end
  end

  defp touches_autoresponder?(changeset) do
    Enum.any?(
      [:autoresponder_enabled, :autoresponder_subject, :autoresponder_body],
      &Ash.Changeset.changing_attribute?(changeset, &1)
    )
  end

  defp check_blank(field, value, true) when value in [nil, ""] do
    {:error, field: field, message: gettext("can't be blank while the autoresponder is on")}
  end

  defp check_blank(_field, _value, _enabled?), do: :ok

  defp token_rename?(changeset),
    do: Map.get(changeset.context, :autoresponder_token_rename) == true

  defp check_templates(_changeset, _subject, _body, false), do: :ok

  defp check_templates(changeset, subject, body, true) do
    fields = Autoresponder.fields_for_form(changeset.data.id, changeset.tenant)
    name = Ash.Changeset.get_attribute(changeset, :name) || ""
    definitions = Autoresponder.definitions(fields, name, false)

    with :ok <- check_tokens(:autoresponder_subject, subject, fields, definitions) do
      check_tokens(:autoresponder_body, body, fields, definitions)
    end
  end

  defp check_tokens(field, value, fields, definitions) do
    case Tokens.validate(value, definitions) do
      :ok ->
        :ok

      {:error, refused} ->
        withheld = Autoresponder.withheld_tokens(value, fields)
        unknown = Enum.reject(refused, &(&1 in withheld))
        supported = token_list(Tokens.names(definitions))

        # Both, when the template holds both: one error each.
        {:error,
         for message <- [withheld(withheld, supported), unknown(unknown, supported)], message do
           [field: field, message: message]
         end}
    end
  end

  defp withheld([], _supported), do: nil

  defp withheld(tokens, supported) do
    gettext(
      "%{withheld} can't be used: this email never repeats text a visitor typed — supported: %{supported}",
      withheld: token_list(tokens),
      supported: supported
    )
  end

  defp unknown([], _supported), do: nil

  defp unknown(tokens, supported) do
    gettext("unknown token(s) %{unknown} — supported: %{supported}",
      unknown: token_list(tokens),
      supported: supported
    )
  end

  defp token_list(names), do: Enum.map_join(names, ", ", &"[#{&1}]")
end
