defmodule KilnCMSWeb.AuthPasswordInput do
  @moduledoc """
  The password boxes on the sign-in, register and reset-password forms, each
  with an eye button that shows what has been typed (#1806).

  These are `AshAuthentication.Phoenix.Components.Password.Input.password_field/1`
  and `password_confirmation_field/1`, copied, with one addition: when `reveal`
  is on (the default) the input sits in a `relative` wrapper beside
  `KilnCMSWeb.CoreComponents.password_reveal/1`, and takes `pr-10` so the text
  never runs under the button. The toggle itself is described there.

  The other addition is `autocomplete` (#2162), which the caller must name:
  `current-password` on sign-in, `new-password` on register and both reset
  forms. Upstream sets none, and a password manager that guesses wrong offers
  to fill a saved password into a "choose a password" box. The email box has
  the same treatment in `KilnCMSWeb.AuthIdentityInput`.

  ## Why a copy

  Upstream's field renders its `<input>` through `password_input/3` with no slot
  and no override that could put anything next to it, and every form names
  `Input.password_field` directly. So the three forms that show a password box —
  `KilnCMSWeb.AuthSignInForm`, `KilnCMSWeb.AuthRegisterForm` and
  `KilnCMSWeb.AuthResetForm` — render these instead.

  Every setting is still read under upstream's name, through
  `KilnCMSWeb.AuthOverrides.override_for/4`, so the `override Components.Password.Input`
  block in `KilnCMSWeb.AuthOverrides` keeps styling these boxes. With
  `reveal={false}` the markup is upstream's (up to whitespace between tags), and
  `KilnCMSWeb.AuthOverridesTest` holds each form to that: an upstream change to
  a field fails the test rather than going stale here.

  ## The breached-password hint (#2410)

  `breach_hint/1` is the one sentence under a box where a new password is
  chosen (register, the reset link's form, an invitation, the change-password
  form in account settings, `/setup`), saying that a password found in a
  public breach may be flagged, or flagged or refused.
  It is shown whenever the deployment's check runs
  (`KilnCMS.Accounts.BreachedPassword.enabled?/0`) and hidden when the
  operator has switched it off.

  Which of its two sentences a form shows depends only on the form, never on
  the account, a lookup or this site's policy:

    * `/register` says "flagged": a registration is judged as a viewer, and
      Block refuses only administrators, so it can never be refused;
    * the reset form says "flagged or refused" for every account: an
      administrator's reset may be refused, and saying so only to them would
      tell whoever holds the link the account's tier;
    * an invitation says "flagged or refused" for an admin invitation or the
      take-over of an unconfirmed account (an existing account, held to the
      policy of any site it administers), and "flagged" for a new account
      invited to edit or view; the page already shows both;
    * the change-password form in account settings says "flagged or refused"
      for every account, as the reset form does, so it never follows the
      account's tier or a site's policy (#3803);
    * `/setup` says "flagged or refused": it creates an administrator (#3803).

  `password_field/1` takes its id as `describedby`, so a screen reader
  announces it with the box.
  """
  use Phoenix.Component
  use Gettext, backend: KilnCMSWeb.Gettext

  import KilnCMSWeb.CoreComponents, only: [password_reveal: 1]
  import Phoenix.HTML.Form, only: [input_id: 2, input_value: 2]
  import PhoenixHTMLHelpers.Form, only: [label: 4, password_input: 3]

  alias AshAuthentication.Phoenix.Components.Password.Input
  alias AshAuthentication.Phoenix.Web
  alias AshPhoenix.Form
  alias KilnCMSWeb.AuthOverrides

  @doc "The password box: upstream's `password_field/1` plus the eye toggle."
  attr :strategy, :any, required: true
  attr :form, :any, required: true
  attr :overrides, :list, default: [AshAuthentication.Phoenix.Overrides.Default]
  attr :gettext_fn, :any, default: nil
  attr :reveal, :boolean, default: true

  attr :autocomplete, :string,
    required: true,
    doc: ~s("current-password" to sign in, "new-password" wherever one is being chosen)

  attr :describedby, :string,
    default: nil,
    doc: "the id of a hint under the box (`breach_hint/1`), for `aria-describedby`"

  def password_field(assigns) do
    assigns
    |> assign(:field, assigns.strategy.password_field)
    |> assign(:label_key, :password_input_label)
    |> field()
  end

  @doc "The confirmation box: upstream's `password_confirmation_field/1` plus the eye toggle."
  attr :strategy, :any, required: true
  attr :form, :any, required: true
  attr :overrides, :list, default: [AshAuthentication.Phoenix.Overrides.Default]
  attr :gettext_fn, :any, default: nil
  attr :reveal, :boolean, default: true

  attr :autocomplete, :string,
    required: true,
    doc: ~s(always "new-password": a confirmation only exists where one is being chosen)

  def password_confirmation_field(assigns) do
    assigns
    |> assign(:describedby, nil)
    |> assign(:field, assigns.strategy.password_confirmation_field)
    |> assign(:label_key, :password_confirmation_input_label)
    |> field()
  end

  defp field(assigns) do
    assigns =
      assign(assigns,
        input_class: input_class(assigns),
        debounce: setting(assigns, :input_debounce)
      )

    ~H"""
    <div class={setting(assigns, :field_class)}>
      {label(
        @form,
        @field,
        Web.gettext_switch(@gettext_fn, setting(assigns, @label_key), []),
        class: setting(assigns, :label_class)
      )}
      <%= if @reveal do %>
        <div class="relative">
          {password_input(@form, @field,
            class: padded(@input_class),
            value: input_value(@form, @field),
            phx_debounce: @debounce,
            autocomplete: @autocomplete,
            aria_describedby: @describedby
          )}
          <.password_reveal for={input_id(@form, @field)} />
        </div>
      <% else %>
        {password_input(@form, @field,
          class: @input_class,
          value: input_value(@form, @field),
          phx_debounce: @debounce,
          autocomplete: @autocomplete,
          aria_describedby: @describedby
        )}
      <% end %>
      <Input.error form={@form} field={@field} overrides={@overrides} />
    </div>
    """
  end

  @doc """
  The breached-password hint under a new-password box (#2410). Renders nothing
  when `show` is false. `refusable` picks the sentence; the moduledoc says
  which form passes what, and why none of it depends on the account.
  """
  attr :id, :string, required: true
  attr :show, :boolean, default: true
  attr :refusable, :boolean, required: true

  def breach_hint(assigns) do
    ~H"""
    <p :if={@show} id={@id} data-breach-hint class="mt-1 text-xs text-base-content/70">
      {breach_hint_text(@refusable)}
    </p>
    """
  end

  @doc "The hint's sentence, in the current locale: with `true`, the one that says it may be refused."
  @spec breach_hint_text(boolean()) :: String.t()
  def breach_hint_text(true) do
    gettext(
      "Passwords found in known public data breaches may be flagged or refused, so choose one you don't use anywhere else."
    )
  end

  def breach_hint_text(false) do
    gettext(
      "Passwords found in known public data breaches may be flagged, so choose one you don't use anywhere else."
    )
  end

  defp input_class(assigns) do
    if has_error?(assigns.form, assigns.field) do
      setting(assigns, :input_class_with_error)
    else
      setting(assigns, :input_class)
    end
  end

  # Room on the right for the eye button, so a long password never runs under it.
  defp padded(nil), do: "pr-10"
  defp padded(class), do: class <> " pr-10"

  defp has_error?(form, field), do: form |> Form.errors() |> Keyword.has_key?(field)

  defp setting(assigns, key), do: AuthOverrides.override_for(assigns.overrides, Input, key)
end
