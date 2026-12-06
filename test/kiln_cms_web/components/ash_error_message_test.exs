defmodule KilnCMSWeb.AshErrorMessageTest do
  @moduledoc """
  `KilnCMSWeb.CoreComponents.ash_error_message/2`, the one formatter the
  console's flashes share (#1080): every error through `Exception.message/1`,
  joined with a space, without Splode's bread crumbs, and (#3275) without the
  doubled period Ash's `InvalidAttribute` adds to a message that already ends
  in one.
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

  test "a message without a period gets exactly the one Ash adds" do
    assert ash_error_message(invalid("is too long")) ==
             "Invalid value provided for name: is too long."
  end

  test "a message ending in a period is not doubled" do
    assert ash_error_message(invalid("is too long.")) ==
             "Invalid value provided for name: is too long."
  end

  test "an ellipsis is kept" do
    message = ash_error_message(%RuntimeError{message: "Still working..."})

    assert message =~ "Still working..."
  end

  test "several errors are joined with a space, each its own sentence" do
    error = Ash.Error.to_error_class([invalid("is wrong."), invalid("is also wrong")])

    assert ash_error_message(error) ==
             "Invalid value provided for name: is wrong. " <>
               "Invalid value provided for name: is also wrong."
  end

  test "Splode bread crumbs are dropped" do
    error = invalid("is wrong", bread_crumbs: ["Error returned from: KilnCMS.CMS.Form.create"])

    message = ash_error_message(error)

    refute message =~ "Error returned from"
    assert message == "Invalid value provided for name: is wrong."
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
