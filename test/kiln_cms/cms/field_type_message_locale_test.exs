defmodule KilnCMS.CMS.FieldTypeMessageLocaleTest do
  @moduledoc """
  What a built-in `Kiln.FieldType` answers for a value it refuses is translated
  when it is refused, in the caller's locale (#3882). English is unchanged, and
  is what the APIs answer by default.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias KilnCMS.{Accounts, CMS}
  alias KilnCMS.CMS.FieldTypes

  @accept "application/vnd.api+json"

  # `{module, refused value, English, French}`: every message of every built-in
  # type that takes no more than a value to reach.
  @refusals [
    {FieldTypes.Address, "x", "must be an address with a country",
     "doit être une adresse avec un pays"},
    {FieldTypes.Address, %{"planet" => "Earth"},
     "may only have country, address_line1, address_line2, locality, administrative_area and postal_code",
     "ne peut contenir que country, address_line1, address_line2, locality, administrative_area et postal_code"},
    {FieldTypes.Address, %{}, "needs a country", "doit avoir un pays"},
    {FieldTypes.Address, %{"country" => "ZZ"},
     "country must be an ISO 3166-1 alpha-2 code (like GB or US)",
     "le pays doit être un code ISO 3166-1 alpha-2 (comme GB ou US)"},
    {FieldTypes.Address, %{"country" => "FR", "postal_code" => "750"},
     "postal code is not a valid France postal code",
     "le code postal n'est pas valide pour ce pays (France)"},
    {FieldTypes.Address, %{"country" => "FR", "address_line1" => String.duplicate("a", 201)},
     "address line1 is too long (at most 200)",
     "la ligne d'adresse 1 est trop longue (au plus 200)"},
    {FieldTypes.Address, %{"country" => "FR", "address_line2" => "a\nb"},
     "address line2 must be a single line",
     "la ligne d'adresse 2 doit tenir sur une seule ligne"},
    {FieldTypes.Address, %{"country" => "FR", "locality" => 1}, "locality must be text",
     "la ville doit être du texte"},
    {FieldTypes.BusinessHours, "9-5", "must be opening hours by day, such as mon_opens",
     "doit être des horaires par jour, comme mon_opens"},
    {FieldTypes.BusinessHours, %{"note" => ""}, "needs the hours of a day",
     "doit avoir les horaires d'un jour"},
    {FieldTypes.BusinessHours, %{"mon_opens" => "09:00"},
     "Monday: needs both an opening and a closing time",
     "lundi : il faut une heure d'ouverture et une heure de fermeture"},
    {FieldTypes.BusinessHours, %{"note" => 1}, "note must be text", "la note doit être du texte"},
    {FieldTypes.Color, "red", "must be a hex colour such as #ff8800",
     "doit être une couleur hexadécimale comme #ff8800"},
    {FieldTypes.Computed, %{}, "is computed and can't be set directly",
     "est calculé et ne peut pas être défini directement"},
    {FieldTypes.DatetimeRange, 1, "must be a date and time, or a start/end pair",
     "doit être une date et une heure, ou une paire début/fin"},
    {FieldTypes.DatetimeRange, %{}, "start is required — give a date and time",
     "le début est obligatoire — indiquez une date et une heure"},
    {FieldTypes.DatetimeRange, %{"start" => "soon"},
     "start must be a date and time like 2026-03-15T19:00",
     "le début doit être une date et une heure comme 2026-03-15T19:00"},
    {FieldTypes.DatetimeRange, %{"start" => "2026-03-15T19:00", "end" => "late"},
     "end must be a date and time like 2026-03-15T19:00",
     "la fin doit être une date et une heure comme 2026-03-15T19:00"},
    {FieldTypes.DatetimeRange, %{"start" => "2026-03-15T19:00", "time_zone" => "Mars/Base"},
     "Mars/Base isn't a known timezone name (e.g. Europe/London)",
     "Mars/Base n'est pas un nom de fuseau horaire connu (par ex. Europe/London)"},
    {FieldTypes.DatetimeRange, %{"start" => "2026-03-15T19:00", "end" => "2026-03-14T19:00"},
     "the end must not be before the start", "la fin ne doit pas précéder le début"},
    {FieldTypes.Email, "nobody", "must be an email address (e.g. name@example.com)",
     "doit être une adresse e-mail (par ex. name@example.com)"},
    {FieldTypes.Geolocation, "here", "must be a latitude and longitude (e.g. 51.5074, -0.1278)",
     "doit être une latitude et une longitude (par ex. 51.5074, -0.1278)"},
    {FieldTypes.Geolocation, "91, 0", "latitude must be between -90 and 90",
     "la latitude doit être comprise entre -90 et 90"},
    {FieldTypes.Geolocation, "0, 1000000", "longitude must be between -180 and 180",
     "la longitude doit être comprise entre -180 et 180"},
    {FieldTypes.Geolocation, %{"lat" => 1, "lng" => 1, "zoom" => 99},
     "map zoom must be a whole number from 0 to 24",
     "le zoom de la carte doit être un nombre entier de 0 à 24"},
    {FieldTypes.Json, 1, "must be a JSON object or array",
     "doit être un objet ou un tableau JSON"},
    {FieldTypes.Json, "{", "must be valid JSON", "doit être du JSON valide"},
    {FieldTypes.KeyValue, 1, "must be a list of key=value pairs",
     "doit être une liste de paires clé=valeur"},
    {FieldTypes.KeyValue, "a=1\na=2", "has a repeated key (a)", "contient une clé répétée (a)"},
    {FieldTypes.KeyValue, "only", "each line must be key=value",
     "chaque ligne doit être de la forme clé=valeur"},
    {FieldTypes.KeyValue, [%{"key" => "a=b", "value" => "c"}], ~s(a key may not contain "="),
     ~s(une clé ne peut pas contenir "=")},
    {FieldTypes.Link, %{}, "needs an address", "doit avoir une adresse"},
    {FieldTypes.Link, %{"url" => "javascript:alert(1)"},
     "address must be an http(s) URL, a mailto: address, a /path or a #fragment",
     "l'adresse doit être une URL http(s), une adresse mailto:, un /chemin ou un #fragment"},
    {FieldTypes.Link, %{"url" => "/a", "rel" => "friend"},
     "rel must be one or more of: noopener, noreferrer, nofollow, sponsored, ugc, external",
     "rel doit contenir une ou plusieurs de ces valeurs : noopener, noreferrer, nofollow, sponsored, ugc, external"},
    {FieldTypes.Range, 1, ~s(must be a range with a "min" and/or a "max"),
     ~s(doit être un intervalle avec un "min" et/ou un "max")},
    {FieldTypes.Range, %{"min" => 10 ** 30}, "the from bound is too large",
     "la borne de début est trop grande"},
    {FieldTypes.Range, %{"max" => 10 ** 30}, "the to bound is too large",
     "la borne de fin est trop grande"},
    {FieldTypes.Range, %{"min" => 2, "max" => 1},
     "the minimum must not be greater than the maximum",
     "le minimum ne doit pas être supérieur au maximum"},
    {FieldTypes.Recurrence, 1, "must be a recurrence rule like FREQ=WEEKLY;BYDAY=TU",
     "doit être une règle de récurrence comme FREQ=WEEKLY;BYDAY=TU"},
    # The rule parser's own answers reach the editor through the type.
    {FieldTypes.Recurrence, "FREQ=HOURLY",
     "FREQ HOURLY isn't supported — use DAILY, WEEKLY, MONTHLY or YEARLY",
     "FREQ HOURLY n'est pas pris en charge — utilisez DAILY, WEEKLY, MONTHLY ou YEARLY"},
    {FieldTypes.Recurrence, "FREQ=MONTHLY;BYDAY=6TU",
     "BYDAY 6TU: the number before the weekday must be 1..5 or -1..-5 in a monthly rule",
     "BYDAY 6TU : le nombre avant le jour doit être 1..5 ou -1..-5 dans une règle mensuelle"},
    {FieldTypes.Slug, "!!!",
     "must contain letters or digits, and be at most 128 characters once made URL-safe",
     "doit contenir des lettres ou des chiffres, et au plus 128 caractères une fois adapté à une URL"},
    {FieldTypes.Telephone, "12",
     "must be an international phone number including the country code (e.g. +44 20 7946 0958)",
     "doit être un numéro de téléphone international avec l'indicatif pays (par ex. +44 20 7946 0958)"},
    {FieldTypes.TimeField, "noon", "must be a time of day such as 09:30",
     "doit être une heure comme 09:30"}
  ]

  defp refusal(module, value, locale) do
    Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
      assert {:error, message} =
               module.cast(value, %{name: "f", field_type: module.name(), validation: %{}})

      message
    end)
  end

  test "every built-in type's refusal reads in the caller's locale, English unchanged" do
    for {module, value, en, fr} <- @refusals do
      assert refusal(module, value, "en") == en
      assert refusal(module, value, "fr") == fr
      refute refusal(module, value, "es") in [en, fr]
    end
  end

  test "every built-in type is covered above" do
    covered = @refusals |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    assert FieldTypes.builtin() -- covered == []
  end

  # The editor's own word for the same bound.
  test "a full list's note reads in the singular and the plural" do
    note = fn definition, value, locale ->
      Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
        render_component(
          &KilnCMSWeb.ContentEditor.InspectorComponents.custom_field_input/1,
          definition: struct!(CMS.FieldDefinition, Map.merge(definition, %{multiple: true})),
          name: "f",
          value: value,
          errors: [],
          options: []
        )
      end)
    end

    list = %{name: "f", label: "F", field_type: :string, max_items: 1}
    terms = %{name: "f", label: "F", field_type: :select, options: ["a", "b"], max_items: 1}

    assert note.(list, ["a"], "en") =~ "At the limit of 1 item."
    assert note.(list, ["a"], "fr") =~ "Limite de 1 élément atteinte."
    assert note.(%{list | max_items: 2}, ["a", "b"], "en") =~ "At the limit of 2 items."
    assert note.(terms, ["a"], "en") =~ "At the limit of 1 term."
    assert note.(terms, ["a"], "fr") =~ "Limite de 1 terme atteinte."
    assert note.(%{terms | max_items: 2}, ["a", "b"], "en") =~ "At the limit of 2 terms."
  end

  describe "in a write" do
    setup do
      admin =
        Ash.Seed.seed!(Accounts.User, %{
          email: "ftml-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      %{admin: admin}
    end

    defp field!(admin, attrs) do
      %{content_type: :page, name: "f#{System.unique_integer([:positive])}", label: "Field"}
      |> Map.merge(attrs)
      |> CMS.create_field_definition!(actor: admin)
    end

    defp page(admin, fields) do
      CMS.create_page(
        %{
          title: "P",
          slug: "ftml-#{System.unique_integer([:positive])}",
          custom_fields: fields
        },
        actor: admin
      )
    end

    defp write_error(admin, fields, locale) do
      Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
        assert {:error, %{errors: [%{message: message}]}} = page(admin, fields)
        message
      end)
    end

    # The noun agrees with the limit, the number beside it, not with how many
    # items there are: "at most 1 item (has 3)".
    test "a list's bounds read in the singular and the plural", %{admin: admin} do
      items = fn n -> Enum.map(1..n, &"item #{&1}") end

      for {bounds, given, en, fr} <- [
            {%{max_items: 1}, 3, "can have at most 1 item (has 3)",
             "peut avoir au plus 1 élément (en a 3)"},
            {%{max_items: 2}, 3, "can have at most 2 items (has 3)",
             "peut avoir au plus 2 éléments (en a 3)"},
            {%{min_items: 2}, 1, "needs at least 2 items (has 1)",
             "nécessite au moins 2 éléments (en a 1)"}
          ] do
        field = field!(admin, Map.merge(%{field_type: :string, multiple: true}, bounds))
        fields = %{field.name => items.(given)}

        assert write_error(admin, fields, "en") == "Field (#{field.name}) #{en}"
        assert write_error(admin, fields, "fr") == "Field (#{field.name}) #{fr}"
      end
    end

    test "an item type's bounds read in the singular and the plural", %{admin: admin} do
      flexible = field!(admin, %{field_type: :flexible})

      type =
        CMS.create_field_definition!(
          %{name: "quote", label: "Quote", field_type: :group, flex_of_id: flexible.id},
          actor: admin
        )

      CMS.create_field_definition!(
        %{name: "text", label: "Text", field_type: :string, group_of_id: type.id},
        actor: admin
      )

      items = fn n -> for i <- 1..n, do: %{"_type" => "quote", "text" => "q#{i}"} end

      for {bounds, given, en, fr} <- [
            {%{max_items: 1}, 3, "can have at most 1 quote item (has 3)",
             "peut avoir au plus 1 élément quote (en a 3)"},
            {%{max_items: 2}, 3, "can have at most 2 quote items (has 3)",
             "peut avoir au plus 2 éléments quote (en a 3)"},
            {%{max_items: nil, min_items: 2}, 1, "needs at least 2 quote items (has 1)",
             "nécessite au moins 2 éléments quote (en a 1)"}
          ] do
        CMS.update_field_definition!(type, bounds, actor: admin)
        fields = %{flexible.name => items.(given)}

        assert write_error(admin, fields, "en") =~ en
        assert write_error(admin, fields, "fr") =~ fr
      end
    end

    test "the JSON:API answers English by default", %{admin: admin} do
      color = field!(admin, %{field_type: :color})
      assert {:ok, page} = page(admin, %{})

      key =
        admin.id
        |> Accounts.mint_api_key!(
          "ftml",
          DateTime.add(DateTime.utc_now(), 1, :day),
          %{access: :read_write},
          actor: admin
        )
        |> Ash.Resource.get_metadata(:plaintext_api_key)

      attributes = %{custom_fields: %{color.name => "red"}}

      conn =
        build_conn()
        |> put_req_header("accept", @accept)
        |> put_req_header("content-type", @accept)
        |> put_req_header("accept-language", "fr")
        |> put_req_header("authorization", "Bearer #{key}")
        |> patch(
          "/api/json/pages/#{page.id}",
          Jason.encode!(%{data: %{type: "page", id: page.id, attributes: attributes}})
        )

      assert conn.status == 400
      assert %{"errors" => [error]} = Jason.decode!(conn.resp_body)
      assert error["detail"] =~ "must be a hex colour such as #ff8800"
    end
  end
end
