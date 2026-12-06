defmodule KilnCMSWeb.PageController do
  use KilnCMSWeb, :controller

  # `current_org` is forwarded so the header renders THIS site's logo and name.
  # Without it `Layouts.app`'s `default: nil` attr falls through to
  # `Branding.for_org(nil)`, so a tenant host showed the DEFAULT org's identity.
  # The `SetTenant` plug already resolved it; these two actions just dropped it.
  #
  # Not routed directly: `/` goes to `ContentController.home/2`, which calls
  # this for a site that has no published Home page of its own.
  # `locale` keeps the delivery chrome's nav links prefixed for the request's
  # locale. No `locale_links`: the switcher needs a URL per locale, and the site
  # root has none — `Plugs.SetLocale` strips a locale prefix only when a segment
  # follows it, so `/fr` is a page slug and `/fr/` 404s. Every OTHER delivery
  # page has a real per-locale URL, which is why they pass the links and this
  # one draws no switcher rather than a row of dead links.
  def home(conn, _params) do
    render(conn, :home,
      current_user: conn.assigns[:current_user],
      current_org: KilnCMSWeb.Tenant.current_org(conn),
      locale: conn.assigns[:locale] || KilnCMS.I18n.default_locale()
    )
  end

  # Served summary of the headless API surfaces (#319): endpoints, auth in
  # brief, and onward links to the Swagger UI / OpenAPI spec / repo docs.
  #
  # The curl examples carry this site's own base URL (#1872), so each one can be
  # pasted as it stands: `https://kilncms.dev/...` there, `http://localhost:4000`
  # on a dev checkout, an org's own host on a multi-org deployment.
  def developers(conn, _params) do
    current_org = KilnCMSWeb.Tenant.current_org(conn)

    render(conn, :developers,
      current_scope: nil,
      current_user: conn.assigns[:current_user],
      current_org: current_org,
      site_url: KilnCMSWeb.Tenant.base_url(current_org),
      page_title: gettext("Developer APIs")
    )
  end

  def api(conn, _params) do
    redirect(conn, to: "/developers")
  end

  # Where every console guard sends someone who lacks the role a page needs
  # (#2143; `KilnCMSWeb.AccessDenied.path/1`). A real 403 page rather than a
  # redirect-and-toast: it stays on screen, names the role, and says who to ask.
  #
  # `needs` is whitelisted to the three values the guards send and anything else
  # renders generic copy; it is never echoed back. The viewer's own role is read
  # from the session here, not taken from the URL, so the page cannot be made to
  # say something false about someone by a crafted link. No `from`/return path is
  # accepted at all, which leaves nothing to reflect or to redirect to.
  #
  # `needs=type&type=…` (#2371) is an editor refused a content type by its
  # per-type grant. The type is resolved against this site's content types and
  # only the resolved type's label is rendered; an unknown or missing type is
  # generic copy, like an unknown `needs`.
  def access_denied(conn, params) do
    current_org = KilnCMSWeb.Tenant.current_org(conn)
    user = conn.assigns[:current_user]
    viewer_role = viewer_role(user, current_org)

    {needs, content_type} =
      denied_needs(
        KilnCMSWeb.AccessDenied.parse(params["needs"]),
        params["type"],
        viewer_role,
        user,
        current_org
      )

    conn
    |> put_status(:forbidden)
    |> put_resp_header("x-robots-tag", "noindex")
    |> assign(:robots, "noindex")
    |> render(:access_denied,
      current_scope: nil,
      current_user: user,
      current_org: current_org,
      needs: needs,
      content_type: content_type,
      viewer_role: viewer_role,
      site_name: KilnCMS.Branding.for_org(current_org).site_name,
      page_title: gettext("Access denied")
    )
  end

  # The type variant is about an editor's grant, so it is only told to an
  # editor who really lacks it: a crafted link must not tell an editor who
  # holds the grant (or is unrestricted) that they don't. Anyone below editor
  # lacks the role before any grant, which is what the editor variant says; an
  # admin may author every type, so a link naming one is stale and gets
  # generic copy.
  defp denied_needs(:type, type, :editor, user, org) when is_binary(type) do
    with %{} = content_type <- KilnCMS.CMS.ContentTypes.get(type, org),
         false <- KilnCMSWeb.ContentEditor.NewDraft.may_author?(user, org.id, content_type) do
      {:type, content_type}
    else
      _known_and_allowed_or_unknown -> {nil, nil}
    end
  end

  defp denied_needs(:type, _type, role, _user, _org) when role in [nil, :none, :viewer],
    do: {:editor, nil}

  defp denied_needs(:type, _type, _role, _user, _org), do: {nil, nil}
  defp denied_needs(needs, _type, _role, _user, _org), do: {needs, nil}

  # `nil` for a signed-out visitor; otherwise the strongest role the viewer holds
  # on THIS site (`:platform` for a platform admin, who can open everything).
  # `:none` is kept apart from `:viewer` (#2372): an account from another site, or
  # one whose registration here awaits approval, holds no role here at all, and
  # calling it a viewer would tell it something false.
  defp viewer_role(nil, _org), do: nil

  defp viewer_role(user, org) do
    if KilnCMSWeb.LiveUserAuth.platform_admin_user?(user) do
      :platform
    else
      KilnCMS.Accounts.Scoping.effective_tier(user, org.id)
    end
  end

  # GET /gql. Absinthe supports GET-based queries (`?query=…`), so those are
  # re-dispatched to it with the same options as the router's forward; a bare
  # browser GET lands on the developer docs instead of Absinthe's 400 (#319).
  def gql_get(conn, %{"query" => _}) do
    Absinthe.Plug.call(conn, Absinthe.Plug.init(KilnCMSWeb.Router.graphql_opts()))
  end

  def gql_get(conn, _params) do
    redirect(conn, to: "/developers#graphql")
  end
end
