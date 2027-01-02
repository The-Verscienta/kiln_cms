defmodule KilnCMSWeb.OpenNowControllerTest do
  @moduledoc "`GET /api/content/:type/:slug/open-now`."
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  @all_day for day <- ~w(mon tue wed thu fri sat sun),
               part <- ~w(opens closes),
               into: %{"time_zone" => "Europe/London"},
               do: {"#{day}_#{part}", "00:00"}

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "open-now-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{admin: admin}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, name, type, attrs \\ %{}) do
    %{content_type: :page, name: name, label: name, field_type: type}
    |> Map.merge(attrs)
    |> CMS.create_field_definition!(actor: admin)
  end

  defp sub!(admin, group, name, type, attrs \\ %{}),
    do: field!(admin, name, type, Map.merge(%{content_type: nil, group_of_id: group.id}, attrs))

  defp draft!(admin, custom_fields, attrs \\ %{}) do
    %{title: "The Crown", slug: "open-now-#{uniq()}", custom_fields: custom_fields}
    |> Map.merge(attrs)
    |> CMS.create_page!(actor: admin)
  end

  defp page!(admin, custom_fields, attrs \\ %{}),
    do: admin |> draft!(custom_fields, attrs) |> CMS.publish_page!(actor: admin)

  defp ask(conn, page, query \\ ""),
    do: get(conn, "/api/content/page/#{page.slug}/open-now#{query}")

  # Around the clock, so the hours are the same whatever the time is.
  defp today(zone) do
    date = zone |> DateTime.now!() |> DateTime.to_date()
    midnight = &(&1 |> DateTime.new!(~T[00:00:00], zone) |> DateTime.to_iso8601())

    %{
      "date" => Date.to_iso8601(date),
      "source" => "regular",
      "hours" => [%{"opens" => midnight.(date), "closes" => midnight.(Date.add(date, 1))}]
    }
  end

  test "says of each place whether it is open, and where its hours are", %{
    conn: conn,
    admin: admin
  } do
    field!(admin, "hours", :business_hours)
    group = field!(admin, "locations", :group, %{multiple: true})
    sub!(admin, group, "name", :string)
    sub!(admin, group, "hours", :business_hours)

    page =
      page!(admin, %{
        "hours" => @all_day,
        "locations" => [
          %{"name" => "York"},
          %{"name" => "Leeds", "hours" => Map.delete(@all_day, "time_zone")},
          %{"hours" => %{"note" => "Ring the bell"}},
          %{"name" => "Hull", "hours" => Map.put(@all_day, "by_appointment", true)}
        ]
      })

    conn = ask(conn, page)
    body = json_response(conn, 200)

    assert %{"type" => "page", "locale" => "en", "as_of" => as_of} = body
    assert body["slug"] == page.slug
    assert {:ok, as_of, 0} = DateTime.from_iso8601(as_of)
    assert abs(DateTime.diff(DateTime.utc_now(), as_of)) < 60
    assert ["public, max-age=" <> seconds] = get_resp_header(conn, "cache-control")
    # Less than a minute in the last one before midnight there.
    assert String.to_integer(seconds) in 0..60
    assert conn |> get_resp_header("vary") |> Enum.join(",") |> String.downcase() =~ "origin"

    assert body["places"] == [
             %{
               "path" => ["hours"],
               "name" => "The Crown",
               "status" => "open",
               "changes_at" => nil,
               "closing_soon" => false,
               "reason" => nil,
               "today" => today("Europe/London"),
               "time_zone" => "Europe/London",
               "by_appointment" => false
             },
             %{
               "path" => ["locations", 1, "hours"],
               "name" => "Leeds",
               "status" => "unknown",
               "changes_at" => nil,
               "closing_soon" => false,
               "reason" => "no_time_zone",
               "today" => nil,
               "time_zone" => nil,
               "by_appointment" => false
             },
             %{
               "path" => ["locations", 2, "hours"],
               "name" => nil,
               "status" => "unknown",
               "changes_at" => nil,
               "closing_soon" => false,
               "reason" => "no_hours",
               "today" => nil,
               "time_zone" => nil,
               "by_appointment" => false
             },
             %{
               "path" => ["locations", 3, "hours"],
               "name" => "Hull",
               "status" => "by_appointment",
               "changes_at" => nil,
               "closing_soon" => false,
               "reason" => nil,
               "today" => today("Europe/London"),
               "time_zone" => "Europe/London",
               "by_appointment" => true
             }
           ]
  end

  test "says when it next opens, in the place's own time", %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours)
    # Well into tomorrow there, whatever the hour is now.
    date =
      "Asia/Tokyo" |> DateTime.now!() |> DateTime.to_date() |> Date.add(2) |> Date.to_iso8601()

    page =
      page!(admin, %{
        "hours" => %{
          "special" => [%{"date" => date, "opens" => "09:00", "closes" => "17:00"}],
          "time_zone" => "Asia/Tokyo"
        }
      })

    assert [%{"status" => "closed", "reason" => "outside_hours", "changes_at" => opens}] =
             json_response(ask(conn, page), 200)["places"]

    assert opens == "#{date}T09:00:00+09:00"
  end

  test "a page with no hours has no places", %{conn: conn, admin: admin} do
    assert json_response(ask(conn, page!(admin, %{})), 200)["places"] == []
  end

  test "leaves out what the page does not show", %{conn: conn, admin: admin} do
    rule = %{"field" => "staffed", "op" => "eq", "value" => "yes"}
    field!(admin, "staffed", :string)
    hidden = field!(admin, "hours", :business_hours, %{visible_when: rule})

    page = page!(admin, %{"staffed" => "no", "hours" => @all_day})
    assert json_response(ask(conn, page), 200)["places"] == []

    page = page!(admin, %{"staffed" => "yes", "hours" => @all_day})
    assert [_place] = json_response(ask(conn, page), 200)["places"]

    KilnCMS.Repo.query!("UPDATE field_definitions SET private = true WHERE id = $1", [
      Ecto.UUID.dump!(hidden.id)
    ])

    assert json_response(ask(conn, page), 200)["places"] == []
  end

  test "answers 404 for what a visitor cannot read, the same for each",
       %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours)
    hours = %{"hours" => @all_day}

    draft = draft!(admin, hours)
    members = page!(admin, hours, %{audience: :member})
    locked = page!(admin, hours, %{access_password: "open sesame 123"})

    bodies =
      for page <- [draft, members, locked, %{slug: "no-such-page-#{uniq()}"}],
          do: conn |> ask(page) |> json_response(404)

    assert [%{"errors" => [%{"code" => "not_found"}]}] = Enum.uniq(bodies)
    assert conn |> get("/api/content/no-such-type/x/open-now") |> json_response(404)
  end

  test "a translation has the hours it inherits", %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours, %{localization: :fallback})
    page = page!(admin, %{"hours" => @all_day})
    page!(admin, %{}, %{title: "La Corona", slug: page.slug, locale: "es"})

    assert %{"locale" => "es", "places" => [%{"name" => "La Corona", "status" => "open"}]} =
             json_response(ask(conn, page, "?locale=es"), 200)
  end

  test "follows the locale as the content does", %{conn: conn, admin: admin} do
    field!(admin, "hours", :business_hours)
    page = page!(admin, %{"hours" => @all_day})

    assert json_response(ask(conn, page, "?locale=es"), 200)["locale"] == "en"
    assert json_response(ask(conn, page, "?locale=es&fallback=false"), 404)
    assert json_response(ask(conn, page, "?locale=xx"), 400)
  end
end
