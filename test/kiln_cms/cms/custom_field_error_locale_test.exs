defmodule KilnCMS.CMS.CustomFieldErrorLocaleTest do
  @moduledoc """
  The custom-field coercion errors `ApplyCustomFields` builds are translated
  through the `errors` domain (#3324). A list item's type error names the item
  with the same "%{field} item %{position}" a value rule uses
  (`FieldConstraints.item_label/2`), so one list never reports "item 2" and
  "élément 2" side by side.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.ApplyCustomFields

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "cfel-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    field =
      CMS.create_field_definition!(
        %{
          content_type: :page,
          name: "cfel_scores_#{System.unique_integer([:positive])}",
          label: "Scores",
          field_type: :integer,
          multiple: true,
          validation: %{"max" => 10}
        },
        actor: admin
      )

    %{admin: admin, field: field}
  end

  defp message(admin, field, scores, locale) do
    Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
      assert {:error, error} =
               CMS.create_page(
                 %{
                   title: "Scores",
                   slug: "cfel-#{System.unique_integer([:positive])}",
                   custom_fields: %{field.name => scores}
                 },
                 actor: admin
               )

      assert [%{message: message}] = error.errors
      message
    end)
  end

  test "a list coercion error reads in French, naming the item as a rule error does", ctx do
    assert message(ctx.admin, ctx.field, [3, "trois"], "fr") ==
             "Scores (#{ctx.field.name}) élément 2 doit être un nombre entier"

    assert message(ctx.admin, ctx.field, [3, 11], "fr") ==
             "Scores (#{ctx.field.name}) élément 2 doit être au plus 10"
  end

  test "the English wording is unchanged", ctx do
    assert message(ctx.admin, ctx.field, [3, "three"], "en") ==
             "Scores (#{ctx.field.name}) item 2 must be a whole number"
  end

  test "the working-copy mark comes off in the locale it was written in" do
    for locale <- ["en", "fr", "es"] do
      Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
        marked = ApplyCustomFields.working_copy_message("Scores (s) is required")
        assert ApplyCustomFields.strip_working_copy(marked) == "Scores (s) is required"
      end)
    end

    Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
      assert ApplyCustomFields.working_copy_message("x") == "(copie de travail) x"
      assert ApplyCustomFields.strip_working_copy("(working copy) x") == "x"
    end)
  end
end
