defmodule KilnCMS.Firing.PlacesTest do
  @moduledoc """
  The schema.org `Place` nodes of a document whose fields hold opening hours,
  on the fired `:json_ld` artifact and in the JSON-LD of Kiln's own pages.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.Firing.{Engine, Places}

  @hours %{"mon_opens" => "09:00", "mon_closes" => "17:00"}
  @specification %{
    "@type" => "OpeningHoursSpecification",
    "dayOfWeek" => ["https://schema.org/Monday"],
    "opens" => "09:00",
    "closes" => "17:00"
  }

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "places-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, name, type, attrs \\ %{}) do
    CMS.create_field_definition!(
      Map.merge(
        %{
          content_type: :page,
          name: name,
          label: String.capitalize(name),
          field_type: type,
          # In the order the test defines them.
          position: System.unique_integer([:positive, :monotonic])
        },
        attrs
      ),
      actor: admin
    )
  end

  defp sub!(admin, parent, name, type, attrs \\ %{}),
    do: field!(admin, name, type, Map.merge(%{content_type: nil, group_of_id: parent.id}, attrs))

  defp page!(admin, custom_fields, attrs \\ %{}) do
    %{title: "The Crown", slug: "places-#{uniq()}", custom_fields: custom_fields}
    |> Map.merge(attrs)
    |> CMS.create_page!(actor: admin)
    |> CMS.publish_page!(actor: admin)
  end

  defp served(conn, page) do
    html = conn |> get("/#{page.slug}") |> html_response(200)

    json =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query(~s(script[type="application/ld+json"]))
      |> LazyHTML.text()

    {json, json |> Jason.decode!() |> places()}
  end

  defp fired(page, opts \\ []) do
    {:ok, %{json_ld: %{"@graph" => graph}}} = Engine.fire(page, [mode: :preview] ++ opts)
    places(graph)
  end

  defp places(nodes), do: Enum.filter(nodes, &(&1["@type"] == "Place"))

  test "a page's own hours are a place named by its title, served and fired alike",
       %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours)
    field!(admin, "address", :address)

    page =
      page!(admin, %{
        "hours" => Map.put(@hours, "note", "Ring twice"),
        "address" => %{
          "country" => "GB",
          "locality" => "Leeds",
          "postal_code" => "LS1 1AA",
          "address_line1" => "1 High Street",
          "address_line2" => "Floor 2"
        }
      })

    place = %{
      "@type" => "Place",
      "name" => "The Crown",
      "openingHoursSpecification" => [@specification],
      "address" => %{
        "@type" => "PostalAddress",
        "streetAddress" => "1 High Street, Floor 2",
        "addressLocality" => "Leeds",
        "postalCode" => "LS1 1AA",
        "addressCountry" => "GB"
      }
    }

    {_json, served} = served(conn, page)
    assert served == [Map.put(place, "@context", "https://schema.org")]
    assert fired(page) == [place]
  end

  test "breaks and a holiday, saved as the editor saves them, reach the page",
       %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours)

    hours =
      Map.merge(@hours, %{
        "mon_break_from" => "15:00",
        "mon_break_to" => "15:30",
        "mon_break_2_from" => "12:00",
        "mon_break_2_to" => "13:00",
        "special" => [%{"date" => "2999-12-25", "closed" => "true"}]
      })

    {_json, [place]} = served(conn, page!(admin, %{"hours" => hours}))

    periods =
      for %{"opens" => opens, "closes" => closes} = period <- place["openingHoursSpecification"],
          do: {period["validFrom"], opens, closes}

    assert periods == [
             {nil, "09:00", "12:00"},
             {nil, "13:00", "15:00"},
             {nil, "15:30", "17:00"},
             {"2999-12-25", "00:00", "00:00"}
           ]
  end

  test "each named row of a group and item of a flexible field is a place",
       %{conn: conn, admin: admin} do
    group = field!(admin, "locations", :group, %{multiple: true})
    sub!(admin, group, "name", :string)
    sub!(admin, group, "hours", :business_hours)
    sub!(admin, group, "address", :address)

    sections = field!(admin, "sections", :flexible)

    venue =
      field!(admin, "venue", :group, %{content_type: nil, flex_of_id: sections.id})

    sub!(admin, venue, "title", :string)
    sub!(admin, venue, "hours", :business_hours)

    page =
      page!(admin, %{
        "locations" => [
          %{
            "name" => "Leeds",
            "hours" => @hours,
            "address" => %{"country" => "GB", "locality" => "Leeds"}
          },
          # No name, no hours, and no opening time: nothing to say of them.
          %{"hours" => @hours},
          %{"name" => "York"},
          %{"name" => "Hull", "hours" => %{"by_appointment" => true}}
        ],
        "sections" => [%{"_type" => "venue", "title" => "Bath", "hours" => @hours}]
      })

    {_json, served} = served(conn, page)

    assert [%{"name" => "Leeds", "address" => address}, %{"name" => "Bath"} = bath] = served

    assert address == %{
             "@type" => "PostalAddress",
             "addressLocality" => "Leeds",
             "addressCountry" => "GB"
           }

    assert bath["openingHoursSpecification"] == [@specification]
    refute Map.has_key?(bath, "address")
    assert Enum.map(served, &Map.delete(&1, "@context")) == fired(page)
  end

  test "a private field never reaches the JSON-LD", %{conn: conn, admin: admin} do
    hours = field!(admin, "hours", :business_hours)
    field!(admin, "vault", :string, %{private: true})
    page = page!(admin, %{"hours" => @hours, "vault" => "Under the mat"})

    {json, served} = served(conn, page)
    assert [%{"name" => "The Crown"}] = served
    refute json =~ "Under the mat"
    refute json =~ "vault"

    # No action makes an hours field private (`PrivateFields.types/0`). Were one
    # ever private all the same, it must not go out.
    KilnCMS.Repo.query!("UPDATE field_definitions SET private = true WHERE id = $1", [
      Ecto.UUID.dump!(hours.id)
    ])

    assert Places.for_document(page) == []
    assert fired(page) == []
  end

  test "a field its rule hides is left out, whatever it still holds",
       %{conn: conn, admin: admin} do
    rule = &%{"field" => &1, "op" => "eq", "value" => "yes"}

    field!(admin, "staffed", :string)
    field!(admin, "hours", :business_hours, %{visible_when: rule.("staffed")})

    group = field!(admin, "locations", :group, %{multiple: true})
    sub!(admin, group, "name", :string)
    sub!(admin, group, "open", :string)
    sub!(admin, group, "hours", :business_hours, %{visible_when: rule.("open")})

    rows = [
      %{"name" => "Leeds", "open" => "yes", "hours" => @hours},
      %{"name" => "York", "open" => "no", "hours" => @hours}
    ]

    shown = page!(admin, %{"staffed" => "yes", "hours" => @hours, "locations" => rows})
    {_json, served} = served(conn, shown)
    assert Enum.map(served, & &1["name"]) == ["The Crown", "Leeds"]

    hidden = page!(admin, %{"staffed" => "no", "hours" => @hours, "locations" => rows})
    {_json, served} = served(conn, hidden)
    assert Enum.map(served, & &1["name"]) == ["Leeds"]
    assert Enum.map(fired(hidden), & &1["name"]) == ["Leeds"]
  end

  test "a translation with no hours of its own names the place with those it inherits",
       %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours, %{localization: :fallback})
    page = page!(admin, %{"hours" => @hours})
    page!(admin, %{}, %{title: "La Corona", slug: page.slug, locale: "es"})

    [place] =
      conn
      |> get("/es/#{page.slug}")
      |> html_response(200)
      |> LazyHTML.from_document()
      |> LazyHTML.query(~s(script[type="application/ld+json"]))
      |> LazyHTML.text()
      |> Jason.decode!()
      |> places()

    assert %{"name" => "La Corona", "openingHoursSpecification" => [@specification]} = place
  end

  test "two hours fields at one level name no place", %{admin: admin} do
    field!(admin, "shop_hours", :business_hours)
    field!(admin, "kitchen_hours", :business_hours)
    page = page!(admin, %{"kitchen_hours" => @hours})

    assert Places.for_document(page) == []
  end

  test "a document that is not public names no place", %{admin: admin} do
    field!(admin, "hours", :business_hours)
    page = page!(admin, %{"hours" => @hours})

    assert [_place] = Places.for_document(page)
    assert Places.for_document(%{page | audience: :member}) == []
  end

  test "a stored value that cannot be read leaves the page standing",
       %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours)
    page = page!(admin, %{"hours" => @hours})

    KilnCMS.Repo.query!("UPDATE pages SET custom_fields = $1 WHERE id = $2", [
      %{"hours" => %{"mon_opens" => 9, "special" => "never"}},
      Ecto.UUID.dump!(page.id)
    ])

    {_json, served} = served(conn, page)
    assert served == []
  end

  test "a special date stays until the day after it, in a point-in-time read as of then",
       %{admin: admin} do
    field!(admin, "hours", :business_hours)
    page = page!(admin, %{"hours" => @hours})

    # Set on the struct, as a saved value will hold it.
    page = %{
      page
      | custom_fields: %{
          "hours" => %{"special" => [%{"date" => "2030-12-25", "closed" => true}]}
        }
    }

    assert [%{"openingHoursSpecification" => [%{"validFrom" => "2030-12-25"}]}] =
             fired(page, today: ~D[2030-12-26])

    assert fired(page, today: ~D[2030-12-27]) == []

    past = [custom_fields: :as_stored, stored_at: DateTime.utc_now()]
    assert [_place] = fired(page, past ++ [fragments: ~U[2030-12-20 12:00:00Z]])
    assert fired(page, past ++ [fragments: ~U[2031-01-20 12:00:00Z]]) == []
  end
end
