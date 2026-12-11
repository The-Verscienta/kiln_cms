defmodule KilnCMSWeb.ErrorPageCspTest do
  @moduledoc """
  An error page renders the root layout (`config :kiln_cms, KilnCMSWeb.Endpoint,
  render_errors: [root_layout: ...]`), and the root layout's inline theme
  script is what gives a page the visitor's light/dark theme. It only runs
  when the response's policy names its nonce (#3267).

  A raise inside a controller action reaches `Phoenix.Endpoint.RenderErrors`
  with the conn as the router pipeline left it (`Phoenix.Controller.Pipeline`
  reraises with `conn_before`): whatever header the action set is gone, and
  the error page is sent under the *pipeline's* policy. So the pipeline is
  what has to carry the nonce.

  Each test runs the real request through the endpoint and the pipelines of
  the route it matches (`bypass_through/2`), then hands that conn to the real error
  renderer, which is what a raise in the action does. A route that raises on
  demand would be a bigger fixture than the thing under test.
  """
  use KilnCMSWeb.ConnCase, async: true

  # The error renderer logs each raise it renders; these are on purpose.
  @moduletag :capture_log

  alias Phoenix.Endpoint.RenderErrors

  defp render_errors, do: KilnCMSWeb.Endpoint.config(:render_errors)

  # The status page a raise inside the action at `path` sends, as a sent conn.
  defp error_page(conn, method, path) do
    conn =
      conn
      |> put_req_header("accept", "text/html")
      |> bypass_through(KilnCMSWeb.Router)
      |> dispatch(KilnCMSWeb.Endpoint, method, path)

    {status, headers, body} =
      assert_error_sent(500, fn ->
        RenderErrors.__catch__(
          conn,
          :error,
          %RuntimeError{message: "boom"},
          [],
          render_errors()
        )
      end)

    %{conn | status: status, resp_headers: headers, resp_body: body, state: :sent}
  end

  describe "an error page runs the root layout's theme script (#3267)" do
    test "under :preview (GET /preview/:token)", %{conn: conn} do
      html =
        conn |> error_page(:get, "/preview/some-token") |> assert_inline_scripts_run(500)

      assert html =~ "Something went wrong"
    end

    test "under :form_embed (GET /forms/:slug/embed)", %{conn: conn} do
      html =
        conn
        |> error_page(:get, "/forms/some-form/embed")
        |> assert_inline_scripts_run(500)

      assert html =~ "Something went wrong"
    end

    # The API explorer's policy names its own nonce for swagger-ui's boot
    # script; the root layout's script reads `:csp_nonce`, so that must be the
    # same nonce.
    test "under :swagger_ui (GET /api/json/swaggerui)", %{conn: conn} do
      html = conn |> error_page(:get, "/api/json/swaggerui") |> assert_inline_scripts_run(500)

      assert html =~ "Something went wrong"
    end

    # The pipeline the issue's fix copied (#2715), pinned beside them.
    test "under :public_form (POST /forms/:slug)", %{conn: conn} do
      html =
        conn |> error_page(:post, "/forms/some-form") |> assert_inline_scripts_run(500)

      assert html =~ "Something went wrong"
    end

    # Through the real controller (its plugs and its action), not just the
    # pipelines: `FormController.embed/2` raises for a conn with no tenant
    # (`Tenant.current_org_id/1`, #563), and the page must still be sent under
    # a policy naming its nonce. A controller plug that swapped in a nonce-less
    # policy (the embed one, say) would reach the error page and fail here.
    test "a raise inside FormController.embed/2 is sent under the pipeline's policy",
         %{conn: conn} do
      conn =
        conn
        |> put_req_header("accept", "text/html")
        |> bypass_through(KilnCMSWeb.Router)
        |> get("/forms/some-form/embed")

      conn = %{
        conn
        | assigns: Map.delete(conn.assigns, :current_org),
          path_params: %{"slug" => "some-form"},
          params: %{"slug" => "some-form"}
      }

      {status, headers, body} =
        assert_error_sent(500, fn ->
          try do
            KilnCMSWeb.FormController.call(conn, :embed)
          rescue
            error in Plug.Conn.WrapperError ->
              RenderErrors.__catch__(
                error.conn,
                error.kind,
                error.reason,
                error.stack,
                render_errors()
              )
          end
        end)

      sent = %{conn | status: status, resp_headers: headers, resp_body: body, state: :sent}
      html = assert_inline_scripts_run(sent, 500)

      assert html =~ "Something went wrong"
      [policy] = get_resp_header(sent, "content-security-policy")
      assert policy =~ "frame-ancestors 'self'"
    end
  end
end
