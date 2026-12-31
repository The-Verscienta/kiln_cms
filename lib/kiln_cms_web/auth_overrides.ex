defmodule KilnCMSWeb.AuthOverrides do
  @moduledoc """
  Tailwind UI overrides for AshAuthentication Phoenix components.
  """
  use AshAuthentication.Phoenix.Overrides

  alias AshAuthentication.Phoenix.{
    Components,
    ConfirmLive,
    MagicSignInLive,
    ResetLive,
    SignInLive,
    SignOutLive
  }

  @doc """
  The runtime form of AshAuthentication's compile-time `override_for/2` macro.

  That macro keys its lookup on the *calling* module, which is right for a
  component reading its own settings and useless for one reading another's — a
  call to it from a Kiln module looks for `{KilnCMSWeb.Whatever, :root_class}`,
  which nobody has set. `KilnCMSWeb.AuthReset` and `KilnCMSWeb.ResetLive` copy a
  library render each (see `KilnCMSWeb.AuthResetForm` for why) and have to draw
  the classes set for the components they stand in for, so they name the
  component explicitly and call this. Same reduce the macro expands to: the
  first module in the list that has an opinion wins, and `default` is what no
  opinion means.

  The library renders Kiln copies stand in for, which
  `KilnCMSWeb.AuthOverridesTest` re-renders against upstream's so a library
  bump shows up there: `KilnCMSWeb.AuthSignInForm`,
  `KilnCMSWeb.AuthRegisterForm`, `KilnCMSWeb.AuthResetForm`,
  `KilnCMSWeb.AuthResetRequestForm`, `KilnCMSWeb.AuthSignIn` and
  `KilnCMSWeb.AuthMagicLinkForm` (#2388), and the input copies
  `KilnCMSWeb.AuthPasswordInput` and `KilnCMSWeb.AuthIdentityInput` (#2162).
  """
  @spec override_for([module], module, atom, any) :: any
  def override_for(overrides, component, selector, default \\ nil) do
    Enum.reduce_while(overrides, default, fn module, value ->
      case Map.fetch(module.overrides(), {component, selector}) do
        {:ok, override} -> {:halt, override}
        :error -> {:cont, value}
      end
    end)
  end

  # Kit classes, not bespoke utility stacks (#1681). Each control's *look* is a
  # named rule in `assets/css/app.css` (`.btn`, `.field-*`, `.link`, `.auth-*`,
  # see docs/design-language.md), so the library's pages, Kiln's own
  # `/sign-in/verify` template and the console draw one button and one input.
  # What stays a utility here is layout — margins, flex — as the design
  # language says it should.
  @page_root "auth-page"
  @card_root "auth-card"
  @title "auth-title"
  @form_btn "btn btn-primary btn-block mt-4 mb-4"
  @field_label "field-label"
  @input "field-input"
  @input_error "field-input field-input-error"
  @muted "auth-muted"
  @checkbox "field-checkbox"
  @link "link text-sm font-medium text-base-content"

  override SignInLive do
    set :root_class, @page_root
  end

  override SignOutLive do
    set :root_class, @page_root
  end

  override ConfirmLive do
    set :root_class, @page_root
  end

  override ResetLive do
    set :root_class, @page_root
  end

  override MagicSignInLive do
    set :root_class, @page_root
  end

  override Components.SignIn do
    set :root_class, "w-full py-12"
    set :strategy_class, @card_root
    set :authentication_error_container_class, "text-center text-base-content"
    set :authentication_error_text_class, "text-sm text-error"
    set :strategy_display_order, :forms_first
  end

  override Components.SignOut do
    set :root_class, @card_root
    set :h2_class, @title <> " mt-2 mb-4"
    set :h2_text, "Sign out"
    set :info_text, "Are you sure you want to sign out?"
    set :info_text_class, @muted <> " mb-4"
    set :form_class, nil
    set :button_text, "Sign out"
    set :button_class, @form_btn
  end

  override Components.Confirm do
    set :root_class, "w-full py-12"
    set :strategy_class, @card_root
  end

  override Components.Confirm.Input do
    set :submit_class, @form_btn
  end

  override Components.Reset do
    set :root_class, "w-full py-12"
    set :strategy_class, @card_root
  end

  override Components.Reset.Form do
    set :root_class, nil
    set :label_class, @title <> " mt-2 mb-4"
    set :form_class, nil
    set :spacer_class, "py-1"
    # Declared by the component since ash_authentication_phoenix 3.0. Before
    # it, the button was labelled by humanizing the reset action's name, which
    # is how it came to read "Reset password with token", and this setting had
    # to live under `KilnCMSWeb.AuthResetForm` instead.
    set :button_text, "Change password"
    set :disable_button_text, "Changing password ..."
  end

  # Blanked deliberately (#48). These overrides are a compile-time Spark DSL, so
  # they cannot carry a per-org logo or site name — the auth pages are rendered
  # per tenant host, and a white-labelled site showing the KilnCMS mark on its
  # own sign-in page is the most visible branding leak in the product. The banner
  # is rendered per-request by `KilnCMSWeb.Layouts.auth/1` instead, wired in via
  # the `layout:` option on the auth routes in the router.
  #
  # (The previous `dark:hidden` / `dark:block` image classes were also already
  # broken: Tailwind's `dark:` variant keys off `prefers-color-scheme`, but this
  # app themes via a `data-theme` attribute.)
  override Components.Banner do
    set :root_class, "hidden"
    set :href_url, nil
    set :image_url, nil
    set :dark_image_url, nil
    set :text, nil
  end

  override Components.HorizontalRule do
    set :root_class,
        "my-4 flex items-center gap-3 text-xs uppercase tracking-wide text-base-content/70"

    set :hr_outer_class, "flex-1 border-t border-base-content/15"
    set :hr_inner_class, nil
    set :text_outer_class, nil
    set :text_inner_class, nil
    set :text, "or"
  end

  # No `Components.Flash` override: every auth route now renders through
  # `Layouts.auth/1`, which draws Kiln's own `flash_group` (#884). The library's
  # `Components.Flash` — the only thing this override styled — is no longer
  # rendered on any path, so the override was dead. Auth toasts inherit
  # `CoreComponents.flash`'s theme-token styling (#173) with the rest of the app.

  override Components.MagicLink do
    set :root_class, "mt-4 mb-4"
    set :label_class, @title <> " mt-2 mb-4"
    set :form_class, nil

    set :request_flash_text,
        "If this user exists in our database, you will be contacted with a sign-in link shortly."

    set :disable_button_text, "Requesting ..."
  end

  override Components.MagicLink.Input do
    set :submit_class, @form_btn
    set :submit_label, "Send magic link"
    set :input_debounce, 350
    set :remember_me_class, "mt-2 mb-2 flex items-center gap-2"
    set :remember_me_input_label, "Remember me"
    set :checkbox_class, @checkbox
    set :checkbox_label_class, @muted
  end

  override Components.Password do
    set :root_class, "mt-4 mb-4"
    set :interstitial_class, "flex flex-row justify-between text-sm font-medium"
    set :toggler_class, @link <> " px-0 pointer-coarse:py-3"
    set :sign_in_toggle_text, "Already have an account?"
    set :register_toggle_text, "Need an account?"
    set :reset_toggle_text, "Forgot your password?"
    set :show_first, :sign_in
    set :hide_class, "hidden"
    # Kiln's own register form: upstream's, with the password confirmation
    # checked on change instead of only on submit. See
    # `KilnCMSWeb.AuthRegisterForm`.
    set :register_form_module, KilnCMSWeb.AuthRegisterForm
    # Kiln's own sign-in form: upstream's, with an eye button beside the
    # password box (#1806). See `KilnCMSWeb.AuthSignInForm`.
    set :sign_in_form_module, KilnCMSWeb.AuthSignInForm
    # Kiln's own reset-request form: upstream's, with `autocomplete="email"` on
    # the email box (#2162). See `KilnCMSWeb.AuthResetRequestForm`.
    set :reset_form_module, KilnCMSWeb.AuthResetRequestForm
  end

  override Components.Password.SignInForm do
    set :root_class, nil
    set :label_class, @title <> " mt-2 mb-4"
    set :form_class, nil
    set :slot_class, "my-4"
    set :button_text, "Sign in"
    set :disable_button_text, "Signing in ..."
  end

  override Components.Password.RegisterForm do
    set :root_class, nil
    set :label_class, @title <> " mt-2 mb-4"
    set :form_class, nil
    set :slot_class, "my-4"
    set :button_text, "Register"
    set :disable_button_text, "Registering ..."
  end

  override Components.Password.ResetForm do
    set :root_class, nil
    set :label_class, @title <> " mt-2 mb-4"
    set :form_class, nil
    set :slot_class, "my-4"
    set :button_text, "Request reset password link"
    set :disable_button_text, "Requesting ..."

    set :reset_flash_text,
        "If this user exists in our system, you will be contacted with password reset instructions shortly."
  end

  override Components.Password.Input do
    set :field_class, "mt-2 mb-2"
    set :label_class, @field_label
    set :input_class, @input
    set :input_class_with_error, @input_error
    set :submit_class, @form_btn
    set :password_input_label, "Password"
    set :password_confirmation_input_label, "Password confirmation"
    set :identity_input_label, "Email"
    set :identity_input_placeholder, nil
    set :error_ul, "my-3 list-inside list-disc text-sm text-error"
    set :error_li, nil
    set :input_debounce, 350
    set :remember_me_class, "mt-2 mb-2 flex items-center gap-2"
    set :remember_me_input_label, "Remember me"
    set :checkbox_class, @checkbox
    set :checkbox_label_class, @muted
  end

  override Components.OAuth2 do
    set :root_class, "mt-2 mb-4 w-full"

    set :link_class, "btn btn-default btn-block mt-4 mb-4"
    set :icon_class, "h-4 w-4"
    set :icon_src, nil
  end

  # Apple's guidelines ask for a black (or white) button, so this one inverts
  # the surface tokens rather than taking the ember fill — still token-driven,
  # so it flips with the theme.
  override Components.Apple do
    set :root_class, "mt-2 mb-4 w-full"
    set :link_class, "btn btn-block mt-4 mb-4 bg-base-content text-base-100 hover:opacity-90"
    set :icon_class, ""
  end
end
