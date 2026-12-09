defmodule KilnCMSWeb.UnstorableTextRequestsTest do
  @moduledoc """
  Postgres can't store U+0000 or invalid UTF-8, and refuses either as a query
  parameter too. A visitor can put both in a URL (`%00`, `%FF`) or a body, so
  every anonymous lookup by a visitor's string has to answer a client error,
  never a 500:

    * a lookup that reaches the database fails with an invalid-filter error,
      which renders as a 400;
    * a route that checks its parameter's shape first answers its own 404;
    * `Plug.Parsers` and `fetch_query_params` refuse invalid UTF-8 in a query
      string or an urlencoded, multipart or JSON body with a 400 before any
      route runs. U+0000 is valid UTF-8 and gets through to the fields, which
      refuse it themselves (`KilnCMS.StorableText`).

  A guard: every case here already answered this way before the field checks
  were added. It pins the layers above so that a change to one of them (a
  route that stops checking its parameter, a parser option) can't turn a
  visitor's string into a 500.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS

  # The status the endpoint answers, whether a route sent it or an exception
  # was rendered as it (the test adapter re-raises what production renders).
  defp status(fun) do
    fun.().status
  rescue
    error in Plug.Conn.WrapperError -> Plug.Exception.status(error.reason)
    error -> Plug.Exception.status(error)
  end

  defp form! do
    actor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "utr-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    form =
      CMS.create_form!(
        %{name: "Contact", slug: "utr-#{System.unique_integer([:positive])}"},
        actor: actor
      )

    CMS.create_form_field!(
      %{form_id: form.id, position: 0, name: "message", label: "Message", field_type: :text},
      actor: actor
    )

    form
  end

  for bad <- ["%00", "%FF"] do
    describe "#{bad} in a URL" do
      for {path, expected} <- [
            {"/x#{bad}", 400},
            {"/blog/x#{bad}", 400},
            {"/a/b/x#{bad}", 400},
            {"/api/content/page/x#{bad}", 404},
            {"/api/menus/x#{bad}", 400},
            {"/preview/x#{bad}", 404},
            {"/newsletter/unsubscribe/x#{bad}", 400},
            {"/newsletter/confirm/x#{bad}", 400},
            {"/forms/x#{bad}/embed", 404},
            {"/api/resolve?path=/x#{bad}", 400},
            {"/search?q=x#{bad}", 400}
          ] do
        test "GET #{path} is a #{expected}", %{conn: conn} do
          assert status(fn -> conn |> unique_ip() |> get(unquote(path)) end) == unquote(expected)
        end
      end

      test "POST to a token route is a 400", %{conn: conn} do
        assert status(fn ->
                 conn |> unique_ip() |> post("/newsletter/unsubscribe/x#{unquote(bad)}")
               end) == 400
      end
    end
  end

  describe "invalid UTF-8 in a form body" do
    test "urlencoded is a 400", %{conn: conn} do
      form = form!()

      assert status(fn ->
               conn
               |> unique_ip()
               |> put_req_header("content-type", "application/x-www-form-urlencoded")
               |> post("/forms/#{form.slug}", "message=hi%FF")
             end) == 400

      assert CMS.recent_form_submissions!(form.id, authorize?: false) == []
    end

    test "multipart is a 400", %{conn: conn} do
      form = form!()

      body =
        "--b\r\ncontent-disposition: form-data; name=\"message\"\r\n\r\nhi" <>
          <<0xFF>> <> "\r\n--b--\r\n"

      assert status(fn ->
               conn
               |> unique_ip()
               |> put_req_header("content-type", "multipart/form-data; boundary=b")
               |> post("/forms/#{form.slug}", body)
             end) == 400

      assert CMS.recent_form_submissions!(form.id, authorize?: false) == []
    end

    test "JSON is a 400", %{conn: conn} do
      form = form!()

      assert status(fn ->
               conn
               |> unique_ip()
               |> put_req_header("content-type", "application/json")
               |> post("/api/forms/#{form.slug}", ~s({"message": "hi) <> <<0xFF>> <> ~s("}))
             end) == 400

      assert CMS.recent_form_submissions!(form.id, authorize?: false) == []
    end
  end
end
