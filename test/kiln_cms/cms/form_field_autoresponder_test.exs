defmodule KilnCMS.CMS.FormFieldAutoresponderTest do
  @moduledoc """
  A form field and the autoresponder template that names it (#2343): a rename
  rewrites `[field:<old>]` to `[field:<new>]` in the form's subject and body,
  and a delete (or a move to another form) is refused while an enabled
  template still names the field — rather than leaving every confirmation from
  then on rendering the token as `""`.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ffar-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # A form with `names` as fields (the first is the :email one, the rest dates,
  # which a template may name), then the
  # autoresponder attrs — after the fields, since the template may only name
  # fields that exist at that save.
  defp form!(actor, names, autoresponder) do
    form =
      CMS.create_form!(%{name: "Contact", slug: "ffar-#{System.unique_integer([:positive])}"},
        actor: actor
      )

    fields =
      for {name, position} <- Enum.with_index(names) do
        type = if position == 0, do: :email, else: :date

        CMS.create_form_field!(
          %{form_id: form.id, name: name, label: name, field_type: type, position: position},
          actor: actor
        )
      end

    {CMS.update_form!(form, autoresponder, actor: actor), fields}
  end

  defp enabled(subject, body),
    do: %{autoresponder_enabled: true, autoresponder_subject: subject, autoresponder_body: body}

  defp disabled(subject, body), do: %{enabled(subject, body) | autoresponder_enabled: false}

  defp reload(form, actor), do: CMS.get_form!(form.id, actor: actor)

  defp field_names(form, actor),
    do: form.id |> CMS.form_fields_for!(actor: actor) |> Enum.map(& &1.name)

  defp error_message(%Ash.Error.Invalid{errors: errors}),
    do: Enum.map_join(errors, "; ", &Exception.message/1)

  describe "a rename" do
    test "rewrites the enabled template's subject and body, and nothing else" do
      admin = user(:admin)

      {form, [email, _email2]} =
        form!(
          admin,
          ["email", "email2"],
          enabled(
            "Thanks, [field:email]!",
            "<p>[field:email] and [field:email] (not [field:email2]), from [form-name].</p>"
          )
        )

      assert {:ok, renamed} = CMS.update_form_field(email, %{name: "address"}, actor: admin)
      assert renamed.name == "address"

      form = reload(form, admin)
      assert form.autoresponder_subject == "Thanks, [field:address]!"

      assert form.autoresponder_body ==
               "<p>[field:address] and [field:address] (not [field:email2]), from [form-name].</p>"
    end

    test "keeps a disabled template in step too" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], disabled("Hi [field:email]", "[field:email]"))

      CMS.update_form_field!(email, %{name: "address"}, actor: admin)

      form = reload(form, admin)
      assert form.autoresponder_enabled == false
      assert form.autoresponder_subject == "Hi [field:address]"
      assert form.autoresponder_body == "[field:address]"
    end

    test "writes nothing to a form whose template does not name the field" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], enabled("Thanks!", "From [form-name]."))

      CMS.update_form_field!(email, %{name: "address"}, actor: admin)

      after_rename = reload(form, admin)
      assert after_rename.updated_at == form.updated_at
      assert after_rename.autoresponder_subject == "Thanks!"
    end

    test "succeeds over a stale token an earlier delete left in an enabled template" do
      admin = user(:admin)
      {form, [_email, a]} = form!(admin, ["email", "a"], enabled("[field:a]", "[field:a]"))

      # Before #2343 a delete never checked the template, so a production form
      # may hold a token for a field that no longer exists. Seeded, since that
      # delete is refused now.
      Ash.Seed.update!(form, %{autoresponder_body: "[field:a] and [field:gone]"})

      assert {:ok, _} = CMS.update_form_field(a, %{name: "b"}, actor: admin)

      form = reload(form, admin)
      assert form.autoresponder_subject == "[field:b]"
      assert form.autoresponder_body == "[field:b] and [field:gone]"
    end

    test "by an editor is refused, and the template is left alone" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], enabled("Hi [field:email]", "b"))

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.update_form_field(email, %{name: "address"}, actor: user(:editor))

      assert field_names(form, admin) == ["email"]
      assert reload(form, admin).autoresponder_subject == "Hi [field:email]"
    end
  end

  describe "a delete" do
    test "is refused while the enabled template names the field" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], enabled("Hi", "Thanks, [field:email]."))

      assert {:error, error} = CMS.destroy_form_field(email, actor: admin)

      assert error_message(error) =~
               "The autoresponder uses [field:email]: remove it from the Confirmations template first."

      assert field_names(form, admin) == ["email"]
    end

    test "goes through when the autoresponder is off" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], disabled("Hi [field:email]", "[field:email]"))

      assert :ok = CMS.destroy_form_field(email, actor: admin)
      assert field_names(form, admin) == []
    end

    test "goes through when the enabled template does not name the field" do
      admin = user(:admin)

      {form, [_email, message]} =
        form!(admin, ["email", "message"], enabled("Hi [field:email]", "Thanks."))

      assert :ok = CMS.destroy_form_field(message, actor: admin)
      assert field_names(form, admin) == ["email"]
    end

    test "by an editor is refused" do
      admin = user(:admin)
      {form, [_email, message]} = form!(admin, ["email", "message"], disabled("s", "b"))

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.destroy_form_field(message, actor: user(:editor))

      assert field_names(form, admin) == ["email", "message"]
    end
  end

  describe "a move to another form" do
    test "is refused while the old form's enabled template names the field" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], enabled("Hi [field:email]", "b"))
      {other, []} = form!(admin, [], disabled(nil, nil))

      assert {:error, error} = CMS.update_form_field(email, %{form_id: other.id}, actor: admin)
      assert error_message(error) =~ "the autoresponder uses [field:email]"

      assert field_names(form, admin) == ["email"]
      assert field_names(other, admin) == []
    end

    test "goes through when the old form's autoresponder is off" do
      admin = user(:admin)
      {form, [email]} = form!(admin, ["email"], disabled("Hi [field:email]", "b"))
      {other, []} = form!(admin, [], disabled(nil, nil))

      assert {:ok, _} = CMS.update_form_field(email, %{form_id: other.id}, actor: admin)
      assert field_names(form, admin) == []
      assert field_names(other, admin) == ["email"]
      assert reload(form, admin).autoresponder_subject == "Hi [field:email]"
    end
  end

  describe "a retype" do
    test "to text is refused while the enabled template names the field" do
      admin = user(:admin)
      {form, [_email, day]} = form!(admin, ["email", "day"], enabled("On [field:day]", "b"))

      for type <- [:string, :text, :phone, :url, :hidden, :email] do
        assert {:error, %Ash.Error.Invalid{errors: [%{field: :field_type}]} = error} =
                 CMS.update_form_field(day, %{field_type: type}, actor: admin)

        assert error_message(error) =~ "the autoresponder uses [field:day], and "
      end

      assert %{field_type: :date} =
               form.id |> CMS.form_fields_for!(actor: admin) |> Enum.find(&(&1.name == "day"))
    end

    test "to another type the template may name goes through" do
      admin = user(:admin)
      {_form, [_email, day]} = form!(admin, ["email", "day"], enabled("On [field:day]", "b"))

      assert {:ok, %{field_type: :time}} =
               CMS.update_form_field(day, %{field_type: :time}, actor: admin)
    end

    test "to text goes through when the autoresponder is off, or does not name the field" do
      admin = user(:admin)
      {_form, [_email, off]} = form!(admin, ["email", "day"], disabled("[field:day]", "b"))
      {_form, [_email, unnamed]} = form!(admin, ["email", "day"], enabled("Hi", "b"))

      assert {:ok, _} = CMS.update_form_field(off, %{field_type: :text}, actor: admin)
      assert {:ok, _} = CMS.update_form_field(unnamed, %{field_type: :text}, actor: admin)
    end

    test "of a field whose token is already sent empty goes through" do
      admin = user(:admin)
      {form, [_email, day]} = form!(admin, ["email", "day"], enabled("Hi", "b"))
      day = CMS.update_form_field!(day, %{field_type: :string}, actor: admin)
      Ash.Seed.update!(form, %{autoresponder_body: "[field:day]"})

      assert {:ok, _} = CMS.update_form_field(day, %{field_type: :text}, actor: admin)
    end

    test "by an editor is refused" do
      admin = user(:admin)
      {_form, [_email, day]} = form!(admin, ["email", "day"], enabled("On [field:day]", "b"))

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.update_form_field(day, %{field_type: :time}, actor: user(:editor))
    end
  end

  # Only the form's first email field has a token, so another email field put
  # before it would empty that token.
  describe "an email field before the one the template names" do
    @reason "only the form's first email field is filled in there"

    # Positions from 1, so a field can be put first.
    defp mail_form!(admin, extra, subject) do
      {form, [email]} = form!(admin, ["email"], disabled(nil, nil))
      email = CMS.update_form_field!(email, %{position: 2}, actor: admin)

      field =
        CMS.create_form_field!(Map.merge(%{form_id: form.id, label: "Other"}, extra),
          actor: admin
        )

      {CMS.update_form!(form, enabled(subject, "b"), actor: admin), email, field}
    end

    defp refused(result, attribute) do
      assert {:error, %Ash.Error.Invalid{errors: [%{field: ^attribute}]} = error} = result
      assert error_message(error) =~ "the autoresponder uses [field:email], and #{@reason}"
    end

    test "is refused by a retype, a create, a new position, a rename and a move" do
      admin = user(:admin)

      {form, _email, text} =
        mail_form!(admin, %{name: "other", field_type: :string, position: 1}, "[field:email]")

      refused(CMS.update_form_field(text, %{field_type: :email}, actor: admin), :field_type)

      attrs = %{form_id: form.id, name: "new", label: "New", field_type: :email, position: 0}
      refused(CMS.create_form_field(attrs, actor: admin), :field_type)
      assert {:ok, _last} = CMS.create_form_field(%{attrs | position: 9}, actor: admin)

      {_form, _email, later} =
        mail_form!(admin, %{name: "other", field_type: :email, position: 3}, "[field:email]")

      refused(CMS.update_form_field(later, %{position: 1}, actor: admin), :position)
      assert {:ok, _further} = CMS.update_form_field(later, %{position: 5}, actor: admin)

      {_form, _email, tied} =
        mail_form!(admin, %{name: "other", field_type: :email, position: 2}, "[field:email]")

      refused(CMS.update_form_field(tied, %{name: "address"}, actor: admin), :name)

      {_other, [moved]} = form!(admin, ["address"], disabled(nil, nil))
      refused(CMS.update_form_field(moved, %{form_id: form.id}, actor: admin), :form_id)
    end

    test "is refused when the named field itself moves behind another" do
      admin = user(:admin)

      {_form, email, _other} =
        mail_form!(admin, %{name: "other", field_type: :email, position: 3}, "[field:email]")

      refused(CMS.update_form_field(email, %{position: 4}, actor: admin), :position)
      assert {:ok, _renamed} = CMS.update_form_field(email, %{name: "address"}, actor: admin)
    end

    test "goes through when the template does not name the first one, or is off" do
      admin = user(:admin)
      extra = %{name: "other", field_type: :email, position: 3}

      {_form, _email, other} = mail_form!(admin, extra, "Thanks")
      assert {:ok, _} = CMS.update_form_field(other, %{position: 0}, actor: admin)

      {form, _email, other} = mail_form!(admin, extra, "[field:email]")
      CMS.update_form!(form, %{autoresponder_enabled: false}, actor: admin)
      assert {:ok, _} = CMS.update_form_field(other, %{position: 0}, actor: admin)
    end

    test "is refused to an editor as before" do
      admin = user(:admin)
      {form, _} = form!(admin, ["email"], enabled("[field:email]", "b"))

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.create_form_field(
                 %{form_id: form.id, name: "z", label: "Z", field_type: :email, position: 9},
                 actor: user(:editor)
               )
    end
  end

  # The refusals are translated in the validators, in the acting admin's
  # locale (#2561); the token lists are interpolated, never translated, and
  # the errors keep the `field` callers match on.
  describe "in the admin's language (#2561)" do
    test "a refused delete says why in French" do
      admin = user(:admin)
      {_form, [email]} = form!(admin, ["email"], enabled("Hi", "Thanks, [field:email]."))

      Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
        assert {:error, error} = CMS.destroy_form_field(email, actor: admin)

        assert error_message(error) =~
                 "La réponse automatique utilise [field:email] : retirez-le d’abord du modèle de l’onglet Confirmations."
      end)
    end

    test "a refused move says why in Spanish, on form_id" do
      admin = user(:admin)
      {_form, [email]} = form!(admin, ["email"], enabled("Hi [field:email]", "b"))
      {other, []} = form!(admin, [], disabled(nil, nil))

      Gettext.with_locale(KilnCMSWeb.Gettext, "es", fn ->
        assert {:error, %Ash.Error.Invalid{errors: [%{field: :form_id}]} = error} =
                 CMS.update_form_field(email, %{form_id: other.id}, actor: admin)

        assert error_message(error) =~
                 "la respuesta automática usa [field:email]: quítelo primero de la plantilla de Confirmaciones"
      end)
    end

    test "the template refusals are translated, the tokens are not" do
      admin = user(:admin)
      {form, [_email]} = form!(admin, ["email"], disabled(nil, nil))

      Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
        assert {:error, %Ash.Error.Invalid{errors: [%{field: :autoresponder_subject}]} = blank} =
                 CMS.update_form(form, enabled("", "b"), actor: admin)

        assert error_message(blank) =~
                 "ne peut pas être vide tant que la réponse automatique est activée"

        assert {:error, %Ash.Error.Invalid{errors: [%{field: :autoresponder_body}]} = unknown} =
                 CMS.update_form(form, enabled("Hi", "[field:nope]"), actor: admin)

        assert error_message(unknown) =~
                 "jeton(s) inconnu(s) [field:nope] — pris en charge : [form-name], [field:email]"
      end)
    end
  end
end
