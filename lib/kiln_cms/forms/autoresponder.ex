defmodule KilnCMS.Forms.Autoresponder do
  @moduledoc """
  The confirmation email a form can send back to its **submitter** — separate
  from `Form.notify_email` (the admin copy `KilnCMS.Forms.NotificationWorker`
  sends). `docs/form-builder-plan.md`'s Phase 6, built here as part of #468's
  token-system generalization: subject/body are `Kiln.Tokens` patterns using
  the same `[token]` bracket syntax the slug engine uses, not the plan doc's
  original `{{field}}` mustache — one substitution syntax across the app,
  not two.

  Only ever fires when the form actually has an `:email`-typed `FormField`
  *and* the submission gave one a non-blank value — the first such field in
  form order that has one, and only while that value is an address. A field its condition hid (#2262) has no value in
  the submission, so it is passed over, and its `[field:…]` token expands to
  `""`, like any field left blank. `eligible?/3` is the one
  place that decides "is there anyone to confirm with", so `KilnCMS.Forms`'
  submission pipeline and the config-time validation
  (`KilnCMS.CMS.Validations.FormAutoresponderTokens`) can't drift on it.

  ## Which answers may be repeated

  The visitor types the address this mail goes to, so it may be somebody
  else's. The mail therefore never repeats text a visitor typed: only a field
  whose value Kiln itself constrains has a token. `echoable?/2` decides that,
  from an allowlist of field types, so a type added later has no token until
  it is put there:

    * `:select`, `:radio`, `:checkboxes`: only options the form itself lists;
    * `:integer`, `:number`, `:rating`: a number;
    * `:boolean`: `true` or `false`;
    * `:date`, `:time`, `:datetime`: written by Kiln from the parsed value;
    * `:email`: only the form's first email field, only while its value is
      the address the mail goes to, and only when the part before the `@` is
      at most 64 letters, digits, dots, underscores and hyphens. Many
      providers deliver `name+any.words/here@` to `name`, so any other
      character may be text for somebody else. The mail still goes out, with
      the token empty.

  A token for any other field is refused when the template is saved
  (`withheld_tokens/2`) and expands to `""` when it is sent, so a template
  saved before this rule is held to it too. The value is checked as well as
  the field: `render/3` casts what is stored again (`KilnCMS.Forms.recast/2`),
  since a field can be retyped, or an option removed, after a submission was
  stored. A number is left out when it is written with more than
  32 characters or 15 digits before the decimal point.

  A change to the form's fields that would empty a token an enabled template
  uses is refused (`lost_fields/3`, asked by
  `KilnCMS.CMS.Validations.AutoresponderFieldInUse` and
  `KilnCMS.Forms.FieldOrder`).
  """

  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Logic

  @type field :: KilnCMS.CMS.FormField.t()

  # The types whose stored value a visitor can't put words of their own into
  # (`KilnCMS.Forms`' `cast/2` is what holds them to it). `:email` has its own
  # rule in `echoable?/2`.
  @echoable_types [
    :select,
    :radio,
    :checkboxes,
    :integer,
    :number,
    :rating,
    :boolean,
    :date,
    :time,
    :datetime
  ]

  # `:integer` and `:number` have no size limit of their own, so a longer one
  # is left out rather than filling the mail with digits. The text is bounded
  # too: a tiny fraction is written out in full, hundreds of zeros long.
  @max_number 999_999_999_999_999
  @max_number_length 32

  # The addresses `[field:<name>]` shows (see "Which answers may be repeated").
  # `Forms.recast/2` has checked the whole address by then.
  @plain_mailbox ~r/\A[a-zA-Z0-9._-]{1,64}@/

  @doc """
  Whether the automatic reply may repeat `field`'s value, given all of the
  form's `fields` in form order (see "Which answers may be repeated"). `false`
  for any type not listed there, one this release doesn't know included.
  """
  @spec echoable?(field(), [field()]) :: boolean()
  def echoable?(%{field_type: :email, name: name}, fields) do
    case Enum.find(fields, &(&1.field_type == :email)) do
      %{name: ^name} -> true
      _another_or_none -> false
    end
  end

  def echoable?(%{field_type: type}, _fields), do: type in @echoable_types

  @doc """
  The tokens in `template` (or in a form's subject and body) that name one of
  `fields` whose value is never repeated, each once, without brackets. They
  expand to `""`. A token naming no field at all is not one of these:
  `Kiln.Tokens.validate/2` reports it.
  """
  @spec withheld_tokens(String.t() | nil | map(), [field()]) :: [Kiln.Tokens.token()]
  def withheld_tokens(nil, _fields), do: []

  def withheld_tokens(template, fields) when is_binary(template) do
    fields = Forms.input_fields(fields)

    for field <- fields,
        token = "field:#{field.name}",
        not echoable?(field, fields),
        Kiln.Tokens.uses?(template, token),
        do: token
  end

  def withheld_tokens(form, fields) do
    [form.autoresponder_subject, form.autoresponder_body]
    |> Enum.flat_map(&withheld_tokens(&1, fields))
    |> Enum.uniq()
  end

  @doc "Whether `form`'s subject or body repeats an answer, given its `fields`."
  @spec repeats_answers?(map(), [field()]) :: boolean()
  def repeats_answers?(form, fields) do
    fields = Forms.input_fields(fields)
    Enum.any?(fields, &(echoable?(&1, fields) and uses_field?(form, &1)))
  end

  @doc """
  The fields whose token `form`'s enabled autoresponder uses and could fill
  with `before` as the form's fields, but not with `later`, each as it is in
  `before`. Fields are matched by id, since a rename carries its token along,
  and taken in form order whatever order they are given in. `[]` while the
  autoresponder is off.
  """
  @spec lost_fields(map(), [field()], [field()]) :: [field()]
  def lost_fields(%{autoresponder_enabled: true} = form, before, later) do
    kept = later |> echoable_fields() |> MapSet.new(& &1.id)

    for field <- echoable_fields(before),
        not MapSet.member?(kept, field.id),
        uses_field?(form, field),
        do: field
  end

  def lost_fields(_form, _before, _later), do: []

  defp echoable_fields(fields) do
    fields = fields |> Forms.input_fields() |> Logic.sort()
    Enum.filter(fields, &echoable?(&1, fields))
  end

  defp uses_field?(form, field) do
    Enum.any?(
      [form.autoresponder_subject, form.autoresponder_body],
      &Kiln.Tokens.uses?(&1, "field:#{field.name}")
    )
  end

  @doc """
  Token definitions for `fields` — `[field:<name>]` per field whose value may
  be repeated (`echoable?/2`) plus `[form-name]`. `escape?` HTML-escapes every
  resolved value (for the email body); the subject line is a mail header,
  never HTML, so callers building it pass `escape?: false` — but a mail header
  still can't tolerate a raw CR/LF (an option or the form's name may hold one),
  so that path strips line breaks instead.
  """
  @spec definitions([field()], String.t(), boolean()) :: [Kiln.Tokens.definition()]
  def definitions(fields, form_name, escape?) do
    wrap = if escape?, do: &h/1, else: &plain/1

    # A field whose type this release doesn't know has no token here.
    fields = Forms.input_fields(fields)

    field_definitions =
      for field <- fields, echoable?(field, fields) do
        %{
          match: "field:#{field.name}",
          resolve: fn _token, data -> field |> repeatable_value(data, fields) |> wrap.() end
        }
      end

    [%{match: "form-name", resolve: fn _token, _data -> wrap.(form_name) end} | field_definitions]
  end

  # What `data` holds for an echoable `field`, if it still is what that field
  # accepts; `nil`, which renders as `""`, otherwise.
  defp repeatable_value(field, data, fields) do
    case Forms.recast(field, Map.get(data, field.name)) do
      {:ok, value} -> if within_bounds?(field, value, data, fields), do: value
      :error -> nil
    end
  end

  defp within_bounds?(%{field_type: :email}, value, data, fields),
    do: value == recipient(data, fields) and Regex.match?(@plain_mailbox, value)

  defp within_bounds?(_field, value, _data, _fields) when is_number(value),
    do:
      abs(value) <= @max_number and
        String.length(Forms.display_value(value)) <= @max_number_length

  defp within_bounds?(_field, _value, _data, _fields), do: true

  @doc """
  A form's current fields by id, in form order, read as
  `KilnCMS.Forms.system/0` (#1659): this runs from a validation, which a
  template instantiation or a seed reaches without an editor session. A
  refused read raises rather than answer "no fields", which would reject every
  `[field:…]` token as unknown. A `nil` id (a brand-new, not-yet-persisted
  form) has no fields yet.
  """
  @spec fields_for_form(Ecto.UUID.t() | nil, Ash.ToTenant.t()) :: [field()]
  def fields_for_form(nil, _tenant), do: []

  def fields_for_form(form_id, tenant) do
    CMS.form_fields_for!(form_id,
      actor: KilnCMS.Forms.system(),
      authorize_with: :error,
      tenant: tenant
    )
  end

  @doc """
  Whether `form` should autorespond to a submission of `data`, and the
  address to send it to: the value of the first `:email` field, in form
  order, that this submission gave one. `false` covers every reason it
  shouldn't: the toggle is off, the form declares no `:email` field, this
  particular submission left every one blank (an optional email field,
  unfilled, or one its condition hid, #2262), or that value is not an address
  (the field was another type when it was stored). The next email field is not
  tried then: the submission did answer this one.
  """
  @spec eligible?(KilnCMS.CMS.Form.t(), map(), [field()]) :: {true, String.t()} | false
  def eligible?(form, data, fields) do
    with true <- form.autoresponder_enabled,
         value when is_binary(value) <- recipient(data, fields) do
      {true, value}
    else
      _ -> false
    end
  end

  defp recipient(data, fields) do
    with %{} = field <-
           Enum.find(fields, &(&1.field_type == :email and filled?(Map.get(data, &1.name)))),
         {:ok, address} <- Forms.recast(field, Map.get(data, field.name)) do
      address
    else
      _none_or_refused -> nil
    end
  end

  defp filled?(nil), do: false
  defp filled?(value) when is_binary(value), do: String.trim(value) != ""
  defp filled?(_value), do: true

  @doc """
  Whether `address` is the one `submission`'s autoresponder was charged for
  (`KilnCMS.Forms.AutoresponderThrottle`) when it was submitted: the address
  of the first email field it filled then, which the entry keeps as
  `limit_email`. The form's fields can change before the mail goes, and
  another answer must not become a recipient no budget was asked about.

  False for an entry that holds none: which address was charged can't be told.
  A node of a release before 1.16 stores such an entry during a rolling
  upgrade.
  """
  @spec charged_for?(KilnCMS.CMS.FormSubmission.t(), String.t()) :: boolean()
  def charged_for?(%{limit_email: charged}, address) when is_binary(charged),
    do: address |> String.trim() |> String.downcase() == charged

  def charged_for?(_submission, _address), do: false

  @doc """
  `form`'s subject and body with each `[field:<old>]` token of `renames`
  (`%{old => new}`) replaced by `[field:<new>]`, as a map of only the
  attributes that changed (empty when none did). The whole bracketed token is
  replaced, so renaming `email` leaves `[field:email2]` alone.

  Used by a field rename (`KilnCMS.CMS.Changes.RewriteAutoresponderTokens`)
  and by a form duplicate that renames a reserved field name in the copy.
  """
  @spec rename_field_tokens(map(), %{optional(String.t()) => String.t()}) :: map()
  def rename_field_tokens(form, renames) when is_map(renames) do
    for attribute <- [:autoresponder_subject, :autoresponder_body],
        value = Map.get(form, attribute),
        is_binary(value),
        renamed = Enum.reduce(renames, value, &rename_token/2),
        renamed != value,
        into: %{},
        do: {attribute, renamed}
  end

  defp rename_token({from, to}, value),
    do: String.replace(value, "[field:#{from}]", "[field:#{to}]")

  @doc """
  Expand `form`'s configured subject/body against a submission's `data`. A
  token for a field whose value may not be repeated expands to `""`, whatever
  is stored (see "Which answers may be repeated").
  """
  @spec render(KilnCMS.CMS.Form.t(), [field()], map()) :: {String.t(), String.t()}
  def render(form, fields, data) do
    subject =
      Kiln.Tokens.expand(form.autoresponder_subject, definitions(fields, form.name, false), data)

    body = Kiln.Tokens.expand(form.autoresponder_body, definitions(fields, form.name, true), data)
    {subject, body}
  end

  defp h(value) do
    value |> Forms.display_value() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  end

  defp plain(value), do: value |> Forms.display_value() |> String.replace(~r/[\r\n]+/, " ")
end
