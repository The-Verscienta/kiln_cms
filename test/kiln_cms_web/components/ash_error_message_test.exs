defmodule KilnCMSWeb.AshErrorMessageTest do
  @moduledoc """
  `KilnCMSWeb.CoreComponents.ash_error_message/2`, the one formatter the
  console's flashes share (#1080): every error through `Exception.message/1`,
  joined with a space, without Splode's bread crumbs, and (#3275) without the
  doubled period Ash's `InvalidAttribute` adds to a message that already ends
  in one. An `InvalidAttribute` reads "<Label>: <its message>.", translated,
  with no "Invalid value provided for" or "Value: …" around it (#3859): the
  caller's label, else the attribute humanised. An `InvalidArgument` and a
  `Required` read the same way (#3865).
  """
  use KilnCMS.DataCase, async: true

  import KilnCMSWeb.CoreComponents, only: [ash_error_message: 1, ash_error_message: 2]

  alias Ash.Error.Changes.InvalidAttribute
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  defp invalid(message, opts \\ []),
    do: InvalidAttribute.exception(Keyword.merge([field: :name, message: message], opts))

  test "a refused embed origin names the value and ends in one period" do
    admin =
      Ash.Seed.seed!(User, %{
        email: "aem-#{System.unique_integer([:positive])}@example.com",
        hashed_password: "unused",
        role: :admin
      })

    assert {:error, error} =
             CMS.create_form(
               %{
                 name: "Contact",
                 slug: "aem-#{System.unique_integer([:positive])}",
                 embed_origins: ["http://insecure.test"]
               },
               actor: admin
             )

    message = ash_error_message(error)

    assert message =~ ~s("http://insecure.test" is not an allowed CSP source.)
    assert String.ends_with?(message, "the policy this list extends.")
    refute message =~ ".."
    refute message =~ "%{value}"
  end

  test "a message without a period gets one" do
    assert ash_error_message(invalid("is too long")) == "Name: is too long."
  end

  test "a message ending in a period is not doubled" do
    assert ash_error_message(invalid("is too long.")) == "Name: is too long."
  end

  test "an attribute's refusal names it, without Ash's prefix or its value (#3859)" do
    message = ash_error_message(invalid("is wrong", field: :script_src, value: "secret-ish"))

    assert message == "Script src: is wrong."
    refute message =~ "Invalid value provided"
    refute message =~ "Value:"
    refute message =~ "secret-ish"
  end

  test "the caller's label names the field, as the page shows it" do
    error = invalid("is wrong", field: :script_src)

    assert ash_error_message(error, labels: %{script_src: "Scripts"}) == "Scripts: is wrong."
  end

  test "two refused fields each keep their label" do
    error =
      Ash.Error.to_error_class([
        invalid("is invalid", field: :email),
        invalid("is required", field: :password)
      ])

    assert ash_error_message(error, labels: %{password: "Mot de passe"}) ==
             "Email: is invalid. Mot de passe: is required."
  end

  test "a label of false leaves the message alone, capitalised" do
    error = invalid("cannot publish: consents are missing", field: :state)

    assert ash_error_message(error, labels: %{state: false}) ==
             "Cannot publish: consents are missing."
  end

  test "an attribute error without a field is its message alone, capitalised" do
    assert ash_error_message(invalid("is wrong", field: nil)) == "Is wrong."
  end

  test "every var of the message is filled in" do
    error = invalid("must be between %{min} and %{max}", vars: [min: 2, max: 9])

    assert ash_error_message(error) == "Name: must be between 2 and 9."
  end

  test "a placeholder no var binds is left as it is, the rest filled" do
    error = invalid("%{value} is not allowed beside %{other}", vars: [value: "x"])

    assert ash_error_message(error) == ~s(Name: "x" is not allowed beside %{other}.)
  end

  test "an attribute's message is translated into the admin's language" do
    Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
      error = invalid("must be less than or equal to %{number}", vars: [number: 5])

      assert ash_error_message(error, labels: %{name: "Nom"}) ==
               "Nom : doit être inférieur ou égal à 5."
    end)
  end

  test "a message a validation already translated passes through" do
    assert ash_error_message(invalid("une liste déroulante doit lister au moins une option")) ==
             "Name: une liste déroulante doit lister au moins une option."
  end

  test "an error without a message says the field is invalid, never the value" do
    for message <- [nil, ""] do
      error = invalid(message, value: "secret-ish")
      assert ash_error_message(error, labels: %{name: "Label"}) == "Label: is invalid."
    end

    error = Ash.Error.Changes.InvalidArgument.exception(field: :name, value: "secret-ish")
    assert ash_error_message(error) == "Name: is invalid."
  end

  test "a refused argument reads like an attribute, without its value (#3865)" do
    for module <- [
          Ash.Error.Changes.InvalidArgument,
          Ash.Error.Action.InvalidArgument,
          Ash.Error.Query.InvalidArgument
        ] do
      error =
        module.exception(
          field: :password,
          message: "must have at least %{min} characters",
          vars: [min: 8],
          value: "hunter2"
        )

      assert ash_error_message(error, labels: %{password: "Secret"}) ==
               "Secret: must have at least 8 characters."
    end
  end

  test "an argument whose label is false is its message alone (#3865)" do
    error =
      Ash.Error.Changes.InvalidArgument.exception(field: :user_id, message: "no such account")

    assert ash_error_message(error, labels: %{user_id: false}) == "No such account."
  end

  test "a missing attribute or argument is named by its label, translated (#3865)" do
    for module <- [Ash.Error.Changes.Required, Ash.Error.Query.Required],
        type <- [:attribute, :argument] do
      error = module.exception(field: :grace_days, type: type)

      assert ash_error_message(error) == "Grace days: is required."
      assert ash_error_message(error, labels: %{grace_days: "Grace"}) == "Grace: is required."

      Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
        assert ash_error_message(error, labels: %{grace_days: "Délai"}) ==
                 "Délai : est obligatoire."
      end)
    end
  end

  test "fields required together are each said to be required (#3865)" do
    all = [fields: [:host, :port], message: "exactly %{exactly} of %{keys} must be present"]

    error =
      Ash.Error.Changes.InvalidChanges.exception(all ++ [vars: [exactly: 2, keys: "host,port"]])

    assert ash_error_message(error, labels: %{host: "SMTP host"}) ==
             "SMTP host: is required. Port: is required."

    # One of the two would do: not "each is required".
    error =
      Ash.Error.Changes.InvalidChanges.exception(all ++ [vars: [exactly: 1, keys: "host,port"]])

    assert ash_error_message(error) =~ "exactly 1 of"
  end

  test "an ellipsis is kept" do
    message = ash_error_message(%RuntimeError{message: "Still working..."})

    assert message =~ "Still working..."
  end

  test "several errors are joined with a space, each its own sentence" do
    error = Ash.Error.to_error_class([invalid("is wrong."), invalid("is also wrong")])

    assert ash_error_message(error) == "Name: is wrong. Name: is also wrong."
  end

  test "Splode bread crumbs are dropped" do
    error = invalid("is wrong", bread_crumbs: ["Error returned from: KilnCMS.CMS.Form.create"])

    message = ash_error_message(error)

    refute message =~ "Error returned from"
    assert message == "Name: is wrong."
  end

  test "a Forbidden uses the :forbidden sentence, or a generic one" do
    forbidden = Ash.Error.Forbidden.exception([])

    assert ash_error_message(forbidden, forbidden: "Not yours.") == "Not yours."
    assert ash_error_message(forbidden) == "You don't have permission to change this."
  end

  test "an error class with no errors uses the :fallback" do
    assert ash_error_message(Ash.Error.Invalid.exception(errors: []), fallback: "Nope.") ==
             "Nope."
  end
end
