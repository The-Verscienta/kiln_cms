defmodule KilnCMSWeb.AuthSignIn do
  @moduledoc """
  `AshAuthentication.Phoenix.Components.SignIn` — the component tree under
  `/sign-in`, `/register` and `/reset` — drawing the magic-link form from
  `KilnCMSWeb.AuthMagicLinkForm` instead of `Components.MagicLink` (#2388).

  ## Why a copy

  Upstream picks each strategy's component by *deriving its module name* from
  the strategy's (`AshAuthentication.Strategy.MagicLink` →
  `AshAuthentication.Phoenix.Components.MagicLink`), with no override to point
  it elsewhere. The password forms have one (`Components.Password`'s
  `*_form_module` settings, which `KilnCMSWeb.AuthOverrides` uses); the
  magic-link form does not. So the one way to put `autocomplete="email"` on
  its email box is to render this tree from a copy whose
  `component_for_strategy/1` names Kiln's form for that one strategy.

  `update/2` is upstream's (it reads only assigns, including the
  `filter_strategy` setting), so which strategies are drawn, and in what
  order, stay the library's. `render/1` and its private helpers are upstream's
  with every setting read under upstream's name through
  `KilnCMSWeb.AuthOverrides.override_for/4`. `KilnCMSWeb.AuthOverridesTest`
  renders this against `Components.SignIn` and asserts the whole tree differs
  by nothing but `autocomplete` and the text below, so an upstream change fails
  that test rather than going stale here.

  ## The operator's single sign-on button

  Upstream's OAuth button has no setting for its text and builds it from the
  strategy's name, "Sign in with Sso". It does pass that text through the
  `gettext_fn` it is given, so the `:sso` strategy's component is given
  `sso_button_text/2`, which answers with Kiln's own words. The markup stays
  the library's.

  Rendered by `KilnCMSWeb.SignInLive`.
  """
  use KilnCMSWeb, :live_component

  import Slug, only: [slugify: 1]

  alias AshAuthentication.{Info, Strategy}
  alias AshAuthentication.Phoenix.{Components, Web}
  alias KilnCMSWeb.AuthOverrides

  # Aliased, not spelled out: the template below names it, and inside `~H` a
  # `@`-prefixed name is an assign rather than a module attribute.
  alias AshAuthentication.Phoenix.Components.SignIn, as: Upstream

  @impl true
  def update(assigns, socket), do: Upstream.update(assigns, socket)

  @impl true
  def render(assigns) do
    ~H"""
    <div class={AuthOverrides.override_for(@overrides, Upstream, :root_class)}>
      <%= if AuthOverrides.override_for(@overrides, Upstream, :show_banner, true) do %>
        <.live_component
          module={Components.Banner}
          id="sign-in-banner"
          overrides={@overrides}
          gettext_fn={@gettext_fn}
        />
      <% end %>

      <%= for {strategies, i} <- Enum.with_index(@strategies_by_resource) do %>
        <% [top_strategies, bottom_strategies] = ordered_strategies(@overrides, strategies) %>

        <.strategies
          live_action={@live_action}
          strategies={top_strategies}
          path={@path}
          auth_routes_prefix={@auth_routes_prefix}
          reset_path={@reset_path}
          register_path={@register_path}
          overrides={@overrides}
          current_tenant={@current_tenant}
          context={@context}
          gettext_fn={@gettext_fn}
        />

        <%= if has_visible_strategies?(strategies.form) && has_visible_strategies?(strategies.link) do %>
          <.live_component
            module={Components.HorizontalRule}
            id={"sign-in-hr-#{i}"}
            overrides={@overrides}
          />
        <% end %>

        <.strategies
          live_action={@live_action}
          strategies={bottom_strategies}
          auth_routes_prefix={@auth_routes_prefix}
          path={@path}
          reset_path={@reset_path}
          register_path={@register_path}
          overrides={@overrides}
          current_tenant={@current_tenant}
          context={@context}
          gettext_fn={@gettext_fn}
        />
      <% end %>

      <div
        :if={@dev_mailbox_path}
        class={AuthOverrides.override_for(@overrides, Upstream, :dev_mailbox_container_class)}
      >
        <a
          class={AuthOverrides.override_for(@overrides, Upstream, :dev_mailbox_link_class)}
          href={@dev_mailbox_path}
        >
          {Web.gettext_switch(
            @gettext_fn,
            AuthOverrides.override_for(@overrides, Upstream, :dev_mailbox_text),
            []
          )}
        </a>
      </div>
    </div>
    """
  end

  # `context` must reach every strategy's component: `KilnCMSWeb.SignInLive`
  # puts the client's address in it, and a request without one is taken as
  # already charged by a plug (`KilnCMS.Accounts.ClientIpBudget`).
  defp strategies(assigns) do
    ~H"""
    <%= if Enum.any?(@strategies) do %>
      <div
        :for={{strategy, module} <- components(@strategies)}
        class={AuthOverrides.override_for(@overrides, Upstream, :strategy_class)}
      >
        <.live_component
          module={module}
          id={strategy_id(strategy)}
          strategy={strategy}
          auth_routes_prefix={@auth_routes_prefix}
          path={@path}
          reset_path={@reset_path}
          register_path={@register_path}
          live_action={@live_action}
          overrides={@overrides}
          current_tenant={@current_tenant}
          context={@context}
          gettext_fn={gettext_fn(strategy, @gettext_fn)}
        />
      </div>
    <% end %>
    """
  end

  defp gettext_fn(%{name: :sso}, _page_wide), do: {__MODULE__, :sso_button_text}
  defp gettext_fn(_strategy, page_wide), do: page_wide

  @doc """
  The text of the operator's single sign-on button, in the shape of a
  `gettext_fn`: "Sign in with <label>" for the `:label` of `config :kiln_cms,
  :sso_oidc` (`OIDC_LABEL`), and "Sign in with single sign-on" without one —
  the words a site's own provider uses (`KilnCMSWeb.SignInLive`). Upstream's
  text is discarded: it names the strategy, which means nothing to a visitor.
  """
  @spec sso_button_text(String.t(), keyword() | map()) :: String.t()
  def sso_button_text(_upstream_text, _bindings) do
    label = :kiln_cms |> Application.get_env(:sso_oidc, []) |> Keyword.get(:label)

    case is_binary(label) and String.trim(label) do
      provider when provider not in [false, ""] ->
        gettext("Sign in with %{provider}", provider: provider)

      _unset ->
        gettext("Sign in with single sign-on")
    end
  end

  defp components(strategies) do
    Enum.flat_map(strategies, fn strategy ->
      component = component_for_strategy(strategy)

      if Code.ensure_loaded?(component) do
        [{strategy, component}]
      else
        []
      end
    end)
  end

  defp has_visible_strategies?(strategies) do
    Enum.any?(strategies, fn strategy ->
      strategy
      |> component_for_strategy()
      |> Code.ensure_loaded?()
    end)
  end

  defp ordered_strategies(overrides, strategy_group) do
    case AuthOverrides.override_for(overrides, Upstream, :strategy_display_order, :forms_first) do
      :links_first -> [strategy_group.link, strategy_group.form]
      _ -> [strategy_group.form, strategy_group.link]
    end
  end

  defp strategy_id(strategy) do
    subject_name = Info.authentication_subject_name!(strategy.resource)

    slugify("sign-in-#{subject_name}-with-#{strategy.name}")
  end

  # The one difference from upstream: the magic-link strategy draws Kiln's form.
  defp component_for_strategy(%Strategy.MagicLink{}), do: KilnCMSWeb.AuthMagicLinkForm
  defp component_for_strategy(%{strategy_module: Strategy.Apple}), do: Components.Apple

  # The module is built from the strategy's own struct, which comes from the
  # resource's compiled DSL, never from a request: upstream does the same.
  # sobelow_skip ["DOS.ModuleConcat"]
  defp component_for_strategy(strategy) do
    strategy.__struct__
    |> Module.split()
    |> List.replace_at(1, "Components")
    |> List.insert_at(1, "Phoenix")
    |> Module.concat()
  end
end
