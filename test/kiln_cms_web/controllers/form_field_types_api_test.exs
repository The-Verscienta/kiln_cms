defmodule KilnCMSWeb.FormFieldTypesApiTest do
  @moduledoc """
  The field types added in #2261, through the router: the headless schema
  (`GET /api/forms/:slug`), JSON submission (`POST /api/forms/:slug`) and the
  form-encoded `POST /forms/:slug` (checkboxes post `name[]`).
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "fta-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  @fields [
    %{name: "plan", label: "Plan", field_type: :radio, options: ["free", "pro"]},
    %{name: "tags", label: "Tags", field_type: :checkboxes, options: ["a", "b", "c"]},
    %{name: "phone", label: "Phone", field_type: :phone},
    %{name: "site", label: "Site", field_type: :url},
    %{name: "at", label: "At", field_type: :time},
    %{name: "slot", label: "Slot", field_type: :datetime},
    %{name: "ref", label: "Ref", field_type: :hidden},
    %{name: "qty", label: "Qty", field_type: :number, min_value: 0.0, max_value: 10.0, step: 0.5},
    %{name: "stars", label: "Stars", field_type: :rating, max_value: 7.0},
    %{name: "stars5", label: "Stars default", field_type: :rating},
    %{name: "free", label: "Free number", field_type: :number},
    %{name: "name", label: "Name", field_type: :string}
  ]

  defp form!(required \\ []) do
    actor = admin()

    form =
      CMS.create_form!(%{name: "Types", slug: "fta-#{System.unique_integer([:positive])}"},
        actor: actor
      )

    for attrs <- @fields do
      attrs = Map.merge(attrs, %{form_id: form.id, required: to_string(attrs.name) in required})
      CMS.create_form_field!(attrs, actor: actor)
    end

    form
  end

  defp json_post(conn, form, body) do
    conn
    |> unique_ip()
    |> put_req_header("content-type", "application/json")
    |> post("/api/forms/#{form.slug}", Jason.encode!(body))
  end

  defp stored(form), do: CMS.recent_form_submissions!(form.id, authorize?: false)

  describe "GET /api/forms/:slug" do
    test "min, max and step per type", %{conn: conn} do
      form = form!()
      body = conn |> get("/api/forms/#{form.slug}") |> json_response(200)
      by_name = Map.new(body["fields"], &{&1["name"], &1})

      assert %{
               "type" => "radio",
               "options" => ["free", "pro"],
               "min" => nil,
               "max" => nil,
               "step" => nil
             } =
               by_name["plan"]

      assert %{"type" => "checkboxes", "options" => ["a", "b", "c"], "min" => nil} =
               by_name["tags"]

      assert %{"type" => "phone", "max" => nil} = by_name["phone"]
      assert %{"type" => "url", "max" => nil} = by_name["site"]
      assert %{"type" => "time", "min" => nil, "step" => nil} = by_name["at"]
      assert %{"type" => "datetime", "min" => nil, "step" => nil} = by_name["slot"]
      assert %{"type" => "hidden", "max" => nil} = by_name["ref"]
      assert %{"type" => "number", "min" => 0, "max" => 10, "step" => 0.5} = by_name["qty"]
      assert %{"type" => "number", "min" => nil, "max" => nil, "step" => nil} = by_name["free"]
      assert %{"type" => "rating", "min" => 1, "max" => 7, "step" => nil} = by_name["stars"]
      assert %{"type" => "rating", "max" => 5} = by_name["stars5"]
      assert %{"type" => "string", "min" => nil, "max" => nil, "step" => nil} = by_name["name"]
    end
  end

  describe "date and time limits" do
    setup do
      actor = admin()

      form =
        CMS.create_form!(
          %{
            name: "Booking",
            slug: "fta-#{System.unique_integer([:positive])}",
            time_zone: "Europe/London"
          },
          actor: actor
        )

      for {attrs, position} <-
            Enum.with_index([
              %{
                name: "slot",
                field_type: :datetime,
                no_past: true,
                latest_date: ~D[2099-12-31],
                earliest_time: ~T[09:00:00],
                latest_time: ~T[17:00:00],
                slot_minutes: 30
              },
              %{name: "day", field_type: :date}
            ]) do
        attrs
        |> Map.merge(%{form_id: form.id, label: "L", position: position})
        |> CMS.create_form_field!(actor: actor)
      end

      %{form: form}
    end

    test "the schema gives them in limits, and min, max and step stay null", %{
      conn: conn,
      form: form
    } do
      body = conn |> get("/api/forms/#{form.slug}") |> json_response(200)

      assert [
               %{"min" => nil, "max" => nil, "step" => nil, "limits" => limits},
               %{"min" => nil, "max" => nil, "step" => nil, "limits" => nil}
             ] = body["fields"]

      assert limits == %{
               "no_past" => true,
               "earliest_date" => nil,
               "latest_date" => "2099-12-31",
               "earliest_time" => "09:00",
               "latest_time" => "17:00",
               "slot_minutes" => 30,
               "time_zone" => "Europe/London"
             }
    end

    test "a value outside them is a 422 in English, and nothing is stored", %{
      conn: conn,
      form: form
    } do
      for {slot, message} <- [
            {"2001-01-01T10:00", "must not be in the past"},
            {"2100-01-01T10:00", "must be on or before 2099-12-31"},
            {"2099-01-01T08:30", "must be no earlier than 09:00"},
            {"2099-01-01T17:30", "must be no later than 17:00"},
            {"2099-01-01T10:10", "must be a time every 30 minutes from 09:00"}
          ] do
        assert %{"ok" => false, "errors" => %{"slot" => ^message}} =
                 conn |> json_post(form, %{slot: slot}) |> json_response(422)
      end

      assert stored(form) == []

      assert %{"ok" => true} =
               conn |> json_post(form, %{slot: "2099-01-01T10:30"}) |> json_response(200)
    end

    test "the HTML form refuses it too, with the limits on its input", %{conn: conn, form: form} do
      html =
        conn
        |> unique_ip()
        |> post("/forms/#{form.slug}", %{"slot" => "2099-01-01T10:10"})
        |> html_response(422)

      assert html =~ "Choose a time in steps of 30 min, counting from 09:00."

      input =
        html
        |> LazyHTML.from_document()
        |> LazyHTML.query(~s(input[name="slot"]))

      assert LazyHTML.attribute(input, "value") == ["2099-01-01T10:10"]
      assert LazyHTML.attribute(input, "max") == ["2099-12-31T17:00"]
      assert LazyHTML.attribute(input, "step") == ["1800"]
      assert [min] = LazyHTML.attribute(input, "min")
      assert min =~ ~r/\A\d{4}-\d\d-\d\dT09:00\z/
      assert stored(form) == []
    end
  end

  describe "POST /api/forms/:slug" do
    test "valid values for every new type are stored with their shapes", %{conn: conn} do
      form = form!()

      assert %{"ok" => true} =
               conn
               |> json_post(form, %{
                 plan: "pro",
                 tags: ["c", "a", "a"],
                 phone: "+1 (555) 123-4567",
                 site: "https://example.com/x",
                 at: "14:30",
                 slot: "2026-12-01T14:30",
                 ref: "utm-1",
                 qty: "2.5",
                 stars: 6,
                 free: 4
               })
               |> json_response(200)

      assert [%{data: data}] = stored(form)

      assert %{
               "plan" => "pro",
               "tags" => ["a", "c"],
               "phone" => "+1 (555) 123-4567",
               "site" => "https://example.com/x",
               "at" => "14:30",
               "slot" => "2026-12-01T14:30",
               "ref" => "utm-1",
               "qty" => 2.5,
               "stars" => 6,
               "free" => 4
             } = data
    end

    test "invalid values are refused per field with a 422", %{conn: conn} do
      form = form!()

      body =
        conn
        |> json_post(form, %{
          plan: "enterprise",
          tags: ["a", "zzz"],
          phone: "abc",
          site: "javascript:alert(1)",
          at: "14:30Z",
          slot: "2026-12-01",
          qty: 99,
          stars: 8
        })
        |> json_response(422)

      assert body["ok"] == false

      for name <- ~w(plan tags phone site at slot qty stars),
          do: assert(body["errors"][name], name)

      assert stored(form) == []
    end

    # #2269: the HTML form translates these; the JSON contract keeps them
    # verbatim, byte for byte.
    test "bounded refusals keep their English text verbatim", %{conn: conn} do
      form = form!()
      too_long = String.duplicate("x", KilnCMS.Limits.line() + 1)

      errors =
        conn
        |> json_post(form, %{qty: 99, stars: 8, stars5: 6, ref: too_long})
        |> json_response(422)
        |> Map.fetch!("errors")

      assert errors["qty"] == "must be at most 10"
      assert errors["stars"] == "must be a rating from 1 to 7"
      assert errors["stars5"] == "must be a rating from 1 to 5"
      assert errors["ref"] == "is too long"

      errors =
        build_conn()
        |> json_post(form, %{qty: -1})
        |> json_response(422)
        |> Map.fetch!("errors")

      assert errors["qty"] == "must be at least 0"

      errors =
        build_conn()
        |> json_post(form, %{qty: 0.25})
        |> json_response(422)
        |> Map.fetch!("errors")

      assert errors["qty"] == "must be a multiple of 0.5"
    end

    test "wrong shapes never 500", %{conn: conn} do
      form = form!()

      body =
        conn
        |> json_post(form, %{
          plan: ["pro"],
          tags: [1, ["a"]],
          phone: %{a: 1},
          qty: [1],
          stars: %{}
        })
        |> json_response(422)

      for name <- ~w(plan tags phone qty stars), do: assert(body["errors"][name], name)
    end

    test "required types refuse blanks, including an empty checkboxes list", %{conn: conn} do
      form = form!(~w(plan tags phone site qty stars))

      body = conn |> json_post(form, %{tags: [], plan: "", qty: nil}) |> json_response(422)

      for name <- ~w(plan tags phone site qty stars), do: assert(body["errors"][name], name)
    end

    test "optional new types may be omitted", %{conn: conn} do
      form = form!()

      assert %{"ok" => true} =
               conn |> json_post(form, %{name: "x", tags: []}) |> json_response(200)

      assert [%{data: data}] = stored(form)
      refute Map.has_key?(data, "tags")
    end
  end

  describe "POST /forms/:slug" do
    test "checkboxes post as name[]", %{conn: conn} do
      form = form!()

      html =
        conn
        |> unique_ip()
        |> put_req_header("content-type", "application/x-www-form-urlencoded")
        |> post("/forms/#{form.slug}", "tags[]=b&tags[]=a&plan=free")
        |> html_response(200)

      assert html
      assert [%{data: %{"tags" => ["a", "b"], "plan" => "free"}}] = stored(form)
    end

    test "an invalid checkbox value re-renders with 422 and stores nothing", %{conn: conn} do
      form = form!()

      conn
      |> unique_ip()
      |> put_req_header("content-type", "application/x-www-form-urlencoded")
      |> post("/forms/#{form.slug}", "tags[]=a&tags[]=nope")
      |> html_response(422)

      assert stored(form) == []
    end
  end

  describe "a number in the automatic reply" do
    defp reply_form! do
      actor = admin()

      form =
        CMS.create_form!(%{name: "Reply", slug: "fta-#{System.unique_integer([:positive])}"},
          actor: actor
        )

      for {name, type} <- [email: :email, amount: :number] do
        CMS.create_form_field!(
          %{form_id: form.id, name: to_string(name), label: "L", field_type: type},
          actor: actor
        )
      end

      CMS.update_form!(
        form,
        %{
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks",
          autoresponder_body: "[field:amount]"
        },
        actor: actor
      )
    end

    defp reply_to(form) do
      [entry] = stored(form)
      args = %{"form_id" => form.id, "org_id" => form.org_id, "submission_id" => entry.id}
      :ok = Oban.Testing.perform_job(KilnCMS.Forms.AutoresponderWorker, args, repo: KilnCMS.Repo)
      assert_received {:email, email}
      {entry.data["amount"], email.html_body}
    end

    test "is left out when it is written out too long, sent as JSON or as a form", %{conn: conn} do
      form = reply_form!()
      json_post(conn, form, %{email: "ada@example.com", amount: 1.0e-300})
      assert {1.0e-300, ""} = reply_to(form)

      form = reply_form!()
      tiny = "0." <> String.duplicate("0", 60) <> "1"

      conn
      |> unique_ip()
      |> post("/forms/#{form.slug}", %{"email" => "bob@example.com", "amount" => tiny})

      assert {1.0e-61, ""} = reply_to(form)
    end

    test "is repeated when it is short", %{conn: conn} do
      form = reply_form!()
      json_post(conn, form, %{email: "ada@example.com", amount: 2.5})
      assert {2.5, "2.5"} = reply_to(form)
    end
  end
end
