defmodule KilnCMSWeb.AuthOverridesTest do
  @moduledoc """
  `KilnCMSWeb.AuthOverrides` is a Spark DSL with no schema: `set :whatever, "x"`
  compiles whether or not the component it names has ever heard of `:whatever`,
  and a key that does not land is simply never read. That is how the reset
  page's submit button came to say "Reset password with token" for as long as it
  did — `set :button_text, "Change password"` was written, compiled, reviewed,
  and ignored.

  The first block below closes that off for the whole file, against the list
  each component records at compile time in `__overrides__/0`. It is the real
  guard: an upstream rename drops a key out of that list, and a `set` that used
  to work starts failing here instead of quietly doing nothing.

  The second pins the one thing the file could not say on its own — see
  `KilnCMSWeb.AuthResetForm`. The third holds the other forms Kiln renders
  from a copy — sign-in and register, copied to put an eye button beside their
  password boxes (#1806), and the `/reset` request form, copied to put
  `autocomplete` on its email box (#2162) — to the same standard. The fourth
  does the same for the sign-in tree and magic-link form copied to put
  `autocomplete` on the magic-link email box (#2388).
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias AshAuthentication.Phoenix.Components

  alias KilnCMSWeb.{
    AuthMagicLinkForm,
    AuthOverrides,
    AuthRegisterForm,
    AuthResetForm,
    AuthResetRequestForm,
    AuthSignIn,
    AuthSignInForm
  }

  # What `Components.Reset.Form` labelled its submit button before it declared
  # `button_text` (ash_authentication_phoenix 3.0): `Phoenix.Naming.humanize/1`
  # of the reset action's name. Kiln's setting keeps it off the page.
  @upstream_label "Reset password with token"
  @kiln_label "Change password"

  describe "every setting in the file" do
    test "names a key the component it is written under declares" do
      case undeclared(AuthOverrides.overrides()) do
        [] ->
          :ok

        dead ->
          flunk("""
          These settings in `KilnCMSWeb.AuthOverrides` name keys their component
          does not declare, so they are read by nothing:

          #{Enum.map_join(dead, "\n", fn {component, key} -> "  override #{inspect(component)} do set #{inspect(key)}, ..." end)}

          Either the key was a typo, or upstream renamed or dropped it. Check the
          component's `use AshAuthentication.Phoenix.Overrides.Overridable` call
          for what it does declare, then fix or delete the setting — leaving it
          costs nothing at compile time and silently does nothing at runtime.
          """)
      end
    end

    # The check above is only worth having if it can fail. Both ways it is meant
    # to fire, fired deliberately:
    test "is checked against something that can actually say no" do
      # A key the component does declare.
      assert undeclared(%{{Components.Reset.Form, :root_class} => "x"}) == []

      # A key it does not. (The original bug was `:button_text` here, which
      # the component has declared since ash_authentication_phoenix 3.0.)
      assert undeclared(%{{Components.Reset.Form, :no_such_setting} => "x"}) ==
               [{Components.Reset.Form, :no_such_setting}]

      # A module that is not an overridable component at all — a plausible way
      # to mistype a component name into something that still resolves.
      assert undeclared(%{{AuthOverrides, :root_class} => "x"}) == [{AuthOverrides, :root_class}]
    end
  end

  describe "the reset form's submit button" do
    test "says what it does", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/password-reset/not-a-real-token")

      assert html =~ ">#{@kiln_label}</button>"
      refute html =~ @upstream_label
    end

    test "is what Kiln's copy of the library's form renders, eye buttons aside" do
      # `KilnCMSWeb.AuthResetForm.render/1` is upstream's with the password
      # boxes swapped for `KilnCMSWeb.AuthPasswordInput`'s, so it can go stale in
      # a way delegation cannot. Rendering both against the same assigns turns
      # that into a failing test: anything upstream changes in this form — a
      # field, a class, the hidden token — shows up here as a difference. With
      # the eye buttons (#1806) off; `KilnCMSWeb.PasswordRevealTest` covers them.
      # The breached-password hint (#2410) is Kiln's too, and off here.
      assigns = Map.merge(form_assigns(), %{password_reveal: false, breach_hint: false})

      kiln = render_component(AuthResetForm, assigns)
      upstream = render_component(Components.Reset.Form, assigns)

      assert kiln =~ ">#{@kiln_label}</button>"
      assert squash(kiln) == squash(upstream)
    end
  end

  describe "Kiln's copies of the sign-in, register and reset request forms" do
    # Both renders are upstream's with the password boxes swapped for
    # `KilnCMSWeb.AuthPasswordInput`'s, which with the eye button off render
    # upstream's markup byte for byte. So with it off, the whole form must too:
    # anything upstream changes in either form shows up here as a difference.
    test "render exactly what upstream's do, eye buttons aside" do
      for {kiln, upstream, id} <- [
            {AuthSignInForm, Components.Password.SignInForm, "user-password-sign-in-form"},
            {AuthRegisterForm, Components.Password.RegisterForm, "user-password-register-form"}
          ] do
        assigns =
          Map.merge(password_form_assigns(id), %{password_reveal: false, breach_hint: false})

        assert squash(render_component(kiln, assigns)) ==
                 squash(render_component(upstream, assigns)),
               "#{inspect(kiln)} drifted from #{inspect(upstream)}"
      end
    end

    # The `/reset` request form ("email me a reset link") has no password box
    # and so no eye button to switch off: its one change is the email box's
    # `autocomplete` (#2162), which `squash/1` drops. So it must match too (#2389).
    test "include the reset request form, which renders exactly what upstream's does" do
      assigns = password_form_assigns("user-password-reset-request-form")

      assert squash(render_component(AuthResetRequestForm, assigns)) ==
               squash(render_component(Components.Password.ResetForm, assigns))
    end

    test "are what the pages render, with the eye buttons on", %{conn: conn} do
      assert AuthOverrides.override_for(
               [AuthOverrides],
               Components.Password,
               :sign_in_form_module
             ) == AuthSignInForm

      assert AuthOverrides.override_for(
               [AuthOverrides],
               Components.Password,
               :register_form_module
             ) == AuthRegisterForm

      assert AuthOverrides.override_for(
               [AuthOverrides],
               Components.Password,
               :reset_form_module
             ) == AuthResetRequestForm

      {:ok, _view, html} = live(conn, ~p"/sign-in")
      assert html =~ "data-password-reveal"
    end
  end

  describe "Kiln's copies of the sign-in tree, for the magic-link form (#2388)" do
    # `KilnCMSWeb.AuthMagicLinkForm` is upstream's form with the email box
    # swapped for `KilnCMSWeb.AuthIdentityInput`'s, whose one change is
    # `autocomplete`, which `squash/1` drops.
    test "the magic-link form renders exactly what upstream's does" do
      assigns = %{
        id: "sign-in-user-with-magic-link",
        strategy: AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :magic_link),
        auth_routes_prefix: "/auth",
        current_tenant: nil,
        context: %{},
        gettext_fn: nil,
        overrides: [AuthOverrides]
      }

      kiln = render_component(AuthMagicLinkForm, assigns)

      assert kiln =~ ~s(autocomplete="email")
      assert squash(kiln) == squash(render_component(Components.MagicLink, assigns))
    end

    # `KilnCMSWeb.AuthSignIn` is upstream's `Components.SignIn` drawing the
    # magic-link strategy with Kiln's form. The whole tree is rendered, every
    # strategy's form inside it, so anything upstream changes in it shows up.
    test "the sign-in tree renders exactly what upstream's does" do
      for live_action <- [:sign_in, :register, :reset] do
        assigns = %{
          id: "sign-in",
          otp_app: :kiln_cms,
          resources: [KilnCMS.Accounts.User],
          live_action: live_action,
          path: "/sign-in",
          reset_path: "/reset",
          register_path: "/register",
          auth_routes_prefix: "/auth",
          current_tenant: nil,
          context: %{},
          gettext_fn: nil,
          overrides: [AuthOverrides]
        }

        kiln = render_component(AuthSignIn, assigns)

        assert kiln =~ ~s(id="user-magic-link-request-magic-link_email")

        upstream =
          Components.SignIn
          |> render_component(assigns)
          # The one text Kiln words itself (`AuthSignIn.sso_button_text/2`).
          |> String.replace("Sign in with Sso", "Sign in with single sign-on")

        assert squash(kiln) == squash(upstream),
               "KilnCMSWeb.AuthSignIn drifted from Components.SignIn on #{live_action}"
      end
    end

    # `KilnCMSWeb.SignInLive.page/1` is upstream's page template naming
    # `AuthSignIn`. Its component cannot be rendered outside a LiveView, so
    # what it is handed is compared instead: the same assigns, the same id,
    # inside the same root.
    test "the page hands Kiln's tree exactly what upstream's hands its own" do
      assigns = %{
        otp_app: :kiln_cms,
        resources: [KilnCMS.Accounts.User],
        live_action: :sign_in,
        path: "/sign-in",
        reset_path: "/reset",
        register_path: "/register",
        auth_routes_prefix: "/auth",
        current_tenant: nil,
        context: %{marker: :context},
        gettext_fn: nil,
        overrides: [AuthOverrides]
      }

      kiln = assigns |> KilnCMSWeb.SignInLive.page() |> page_component()
      upstream = assigns |> AshAuthentication.Phoenix.SignInLive.render() |> page_component()

      assert {kiln.component, upstream.component} == {AuthSignIn, Components.SignIn}
      assert kiln.id == upstream.id
      assert kiln.assigns == upstream.assigns
      assert kiln.static == upstream.static
      assert kiln.others == upstream.others
    end
  end

  # The one live component a page template renders, with what it is handed and
  # the markup around it.
  defp page_component(%Phoenix.LiveView.Rendered{static: static} = rendered) do
    {[component], others} =
      rendered.dynamic.(false)
      |> Enum.split_with(&match?(%Phoenix.LiveView.Component{}, &1))

    %{
      component: component.component,
      id: component.id,
      assigns: component.assigns,
      static: static,
      others: others
    }
  end

  defp password_form_assigns(id) do
    %{
      id: id,
      strategy: AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password),
      label: false,
      auth_routes_prefix: "/auth",
      current_tenant: nil,
      gettext_fn: nil,
      overrides: [AuthOverrides]
    }
  end

  # Whitespace between tags is template layout, not markup: the copied field
  # branches on the eye button, so its indentation cannot match upstream's.
  #
  # `autocomplete` is the one attribute Kiln adds on purpose (#2162), so it is
  # dropped here and pinned by `KilnCMSWeb.AuthLandmarksTest` instead.
  defp squash(html) do
    html
    |> String.replace(~r/>\s+</, "><")
    |> String.replace(~r/ autocomplete="[^"]*"/, "")
  end

  defp undeclared(overrides) do
    overrides
    |> Map.keys()
    |> Enum.filter(fn {component, key} ->
      Code.ensure_loaded!(component)

      not (function_exported?(component, :__overrides__, 0) and
             Map.has_key?(component.__overrides__(), key))
    end)
    |> Enum.sort()
  end

  defp form_assigns do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    %{
      id: "user-password-reset-form",
      strategy: strategy,
      token: "not-a-real-token",
      # What `KilnCMSWeb.AuthReset` passes, which is what upstream's
      # `Components.Reset` passes: the heading is the page's, not the form's.
      label: false,
      auth_routes_prefix: "/auth",
      current_tenant: nil,
      gettext_fn: nil,
      # What every auth route in `KilnCMSWeb.Router` passes, and deliberately
      # without the library's `Overrides.Default` behind it: Kiln's module is
      # the only one with an opinion on these pages.
      overrides: [AuthOverrides]
    }
  end
end
