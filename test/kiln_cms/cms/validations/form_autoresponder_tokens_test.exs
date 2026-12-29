defmodule KilnCMS.CMS.Validations.FormAutoresponderTokensTest do
  @moduledoc """
  Config-time enforcement for `Form.autoresponder_subject`/`.autoresponder_body`
  (#468): must reference only tokens the form actually has, must be non-blank
  while the toggle is on, and must not re-validate against a stale field list
  when an unrelated tab (General, Fields) is what's actually being saved.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ar-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp form_with_email_field!(actor) do
    form =
      CMS.create_form!(%{name: "Contact", slug: "ar-#{System.unique_integer([:positive])}"},
        actor: actor
      )

    CMS.create_form_field!(
      %{form_id: form.id, name: "email", label: "Email", field_type: :email, position: 0},
      actor: actor
    )

    form
  end

  test "accepts a template that only uses the form's own tokens" do
    actor = admin()
    form = form_with_email_field!(actor)

    assert {:ok, updated} =
             CMS.update_form(
               form,
               %{
                 autoresponder_enabled: true,
                 autoresponder_subject: "Thanks, [field:email]!",
                 autoresponder_body: "<p>From [form-name].</p>"
               },
               actor: actor
             )

    assert updated.autoresponder_enabled == true
  end

  test "rejects a token for a field the form doesn't have" do
    actor = admin()
    form = form_with_email_field!(actor)

    assert {:error, error} =
             CMS.update_form(
               form,
               %{
                 autoresponder_enabled: true,
                 autoresponder_subject: "Hi [field:phone]",
                 autoresponder_body: "body"
               },
               actor: actor
             )

    assert error_message(error) =~ "field:phone"
  end

  test "requires a non-blank subject and body while enabled" do
    actor = admin()
    form = form_with_email_field!(actor)

    assert {:error, error} =
             CMS.update_form(form, %{autoresponder_enabled: true}, actor: actor)

    message = error_message(error)
    assert message =~ "autoresponder_subject"
    assert message =~ "can't be blank"
  end

  test "a disabled autoresponder may stay blank or reference a token that no longer exists" do
    actor = admin()
    form = form_with_email_field!(actor)

    assert {:ok, _} =
             CMS.update_form(form, %{autoresponder_enabled: false}, actor: actor)

    assert {:ok, with_stale_token} =
             CMS.update_form(
               form,
               %{
                 autoresponder_enabled: false,
                 autoresponder_subject: "[field:vanished]",
                 autoresponder_body: "b"
               },
               actor: actor
             )

    assert with_stale_token.autoresponder_subject == "[field:vanished]"
  end

  test "saving an unrelated attribute does not re-validate the autoresponder templates" do
    actor = admin()
    form = form_with_email_field!(actor)

    {:ok, configured} =
      CMS.update_form(
        form,
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks, [field:email]!",
          autoresponder_body: "b"
        },
        actor: actor
      )

    # A template naming a field the form no longer has is *currently*
    # invalid — but an unrelated General-tab save must not re-run this
    # validation against it. Deleting a field an enabled template names is
    # refused since #2343, so the stale token is seeded as a row from before
    # that change would hold it.
    stale = Ash.Seed.update!(configured, %{autoresponder_subject: "Thanks, [field:gone]!"})

    assert {:ok, renamed} =
             CMS.update_form(stale, %{name: "Contact Us"}, actor: actor)

    assert renamed.name == "Contact Us"
    assert renamed.autoresponder_subject == "Thanks, [field:gone]!"
  end

  test "the token-rename context skips the token check, not the blank check (#2343)" do
    actor = admin()
    form = form_with_email_field!(actor)
    context = %{autoresponder_token_rename: true}

    assert {:ok, _} =
             CMS.update_form(
               form,
               %{
                 autoresponder_enabled: true,
                 autoresponder_subject: "Hi [field:phone]",
                 autoresponder_body: "body"
               },
               actor: actor,
               context: context
             )

    assert {:error, error} =
             CMS.update_form(form, %{autoresponder_enabled: true, autoresponder_subject: ""},
               actor: actor,
               context: context
             )

    assert error_message(error) =~ "can't be blank"
  end

  describe "which fields a template may name" do
    defp save(fields, template) do
      actor = admin()
      form = form_with_email_field!(actor)

      for {attrs, position} <- Enum.with_index(fields, 1) do
        CMS.create_form_field!(
          Map.merge(%{form_id: form.id, label: attrs.name, position: position}, attrs),
          actor: actor
        )
      end

      CMS.update_form(
        form,
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks",
          autoresponder_body: template
        },
        actor: actor
      )
    end

    test "every type is either accepted or refused, and only the listed ones are accepted" do
      accepted = ~w(select radio checkboxes integer number rating boolean date time datetime)a
      choices = [:select, :radio, :checkboxes]

      # A page break is not an answer, so its token is unknown, not withheld.
      for type <- KilnCMS.CMS.FormField.field_types() -- [:page_break] do
        attrs = %{name: "answer", field_type: type}
        attrs = if type in choices, do: Map.put(attrs, :options, ["a"]), else: attrs
        result = save([attrs], "[field:answer]")

        if type in accepted do
          assert {:ok, _form} = result, "#{type} was refused"
        else
          assert {:error, error} = result, "#{type} was accepted"
          message = error_message(error)
          assert message =~ "[field:answer] can't be used"
          assert message =~ "never repeats text a visitor typed"
          assert message =~ "supported: [form-name], [field:email]"
          refute message =~ "unknown token"
        end
      end
    end

    test "an unknown token and a withheld one are each reported" do
      assert {:error, %Ash.Error.Invalid{errors: errors} = error} =
               save(
                 [%{name: "message", field_type: :text}],
                 "[field:message] [field:message] [field:nope]"
               )

      assert Enum.map(errors, & &1.field) == [:autoresponder_body, :autoresponder_body]
      message = error_message(error)
      assert message =~ "[field:message] can't be used"
      assert message =~ "unknown token(s) [field:nope] — supported"
    end

    test "a saved template with a withheld token blocks no other tab, only its own" do
      actor = admin()
      form = form_with_email_field!(actor)

      CMS.create_form_field!(
        %{form_id: form.id, name: "message", label: "Message", field_type: :text, position: 1},
        actor: actor
      )

      form =
        Ash.Seed.update!(form, %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks",
          autoresponder_body: "[field:message]"
        })

      assert {:ok, form} = CMS.update_form(form, %{name: "Contact Us"}, actor: actor)

      assert {:error, _error} =
               CMS.update_form(form, %{autoresponder_subject: "Hello"}, actor: actor)
    end
  end

  defp error_message(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, "; ", &Exception.message/1)
  end
end
