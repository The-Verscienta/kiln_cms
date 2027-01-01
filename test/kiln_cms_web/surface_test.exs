defmodule KilnCMSWeb.SurfaceTest do
  @moduledoc """
  The console/delivery/shared classification of every route (#740, step 1),
  pinned so a new route lands in the right column on purpose.

  If this fails after you added a route: decide which surface it belongs to
  (`KilnCMSWeb.Surface`'s moduledoc), make `Surface.of/1` say so if it does not
  already, and add the path to the list below. Do not widen a rule to make the
  test pass — the whole point is that "console" is a decision, not a default.

  `@console` lists the core's own routes. A plugin's `admin_routes/0` and
  `editor_routes/0` are mounted inside the admin- and editor-gated live
  sessions, so they are console by the router's own facts, and the expected
  list takes them from the plugin registry rather than naming them here (#1864).
  A downstream overlay that registers a plugin panel then passes this test
  unchanged, while a plugin route that stopped classifying as console, or a
  core route added without a decision, still fails it.
  """
  use ExUnit.Case, async: true

  alias KilnCMSWeb.Surface

  @console ~w(
    /editor /editor/account/export.json /editor/accounts /editor/accounts/:id
    /editor/admin-allowlist /editor/admin-allowlist/confirm
    /editor/analytics /editor/analytics/export.csv
    /editor/analytics/export.json /editor/api-keys /editor/automation /editor/backups
    /editor/backups/destinations /editor/backups/download /editor/backups/log
    /editor/backups/runs/:id/log.txt /editor/backups/schedules /editor/backups/settings
    /editor/backups/setup
    /editor/billing /editor/bot-budgets /editor/branding /editor/calendar /editor/code-injection /editor/collaboration-refused
    /editor/compliance /editor/configure /editor/connection-refused /editor/content-signing
    /editor/content/:type/:id /editor/content/:type/new
    /editor/content/export.csv /editor/content/export.json
    /editor/experiments
    /editor/experiments/:id
    /editor/federation /editor/feeds /editor/fields /editor/fields/export.json /editor/fields/sync /editor/forms
    /editor/forms/:id /editor/forms/:id/entries/:entry_id/files/:file_id
    /editor/forms/:id/entries/export.csv /editor/forms/settings
    /editor/funnels /editor/funnels/:id /editor/governance /editor/governance/:type/:id
    /editor/governance/:type/:id/export.csv /editor/governance/:type/:id/export.json
    /editor/governance/health.csv /editor/human-verification /editor/inbox /editor/instance-security-log
    /editor/instance-security-log/export.csv /editor/ip-blocks
    /editor/links /editor/locales /editor/mail /editor/menus /editor/menus/:id /editor/newsletter /editor/organize
    /editor/overview /editor/pages/:id /editor/password-policy /editor/posts/:id /editor/presentation/:type/:slug
    /editor/preview/:kind/:id /editor/redirects /editor/redirects/export.csv /editor/registrations /editor/releases /editor/releases/:id /editor/safety-fields
    /editor/search /editor/search-synonyms /editor/security-alerts /editor/security-log /editor/security-log/export.csv /editor/security-posture /editor/security-txt /editor/sessions /editor/settings /editor/site-ai /editor/site-mail /editor/site-push
    /editor/seo /editor/indexnow /editor/robots-txt
    /editor/site-search /editor/site-sso /editor/site/:type/:slug /editor/slugs
    /editor/social /editor/structure/:type
    /editor/site-storage /editor/system /editor/system/image-backend /editor/tasks
    /editor/taxonomy /editor/team
    /editor/translations
    /editor/translations/export.xlf /editor/trash /editor/two-factor /editor/types /editor/webhooks /media
  )

  @shared ~w(
    /account /account/two-factor /api /api/ask /api/auth/recovery /api/auth/sign_in /api/auth/sign_in/verify /api/content/:type
    /api/content/:type/:id/preview-token /api/content/:type/:id/revisions
    /api/content/:type/:id/revisions/:version_id
    /api/content/:type/:id/revisions/:version_id/restore /api/content/:type/:slug
    /api/content/:type/:slug/open-now /api/content/:type/:slug/related /api/content/:type/:slug/unlock /api/forms/:slug
    /api/feed /api/graphql/schema.graphql /api/json /api/json/swaggerui /api/keys/rotate /api/locales /api/media
    /api/media/import-url /api/media/uploads /api/media/uploads/complete /api/menus
    /api/menus/:key /api/provenance/:type/:slug /api/provenance/:type/:slug/verify
    /api/provenance/public-key /api/provenance/verify/:type/:slug /api/resolve /api/schema /api/search
    /api/security/plugin-health /api/security/plugin-health/check /api/security/posture /api/site
    /api/sync /api/updater/reports /api/updater/request /api/updater/request/claim
    /api/visual-editing/:type/:slug /auth /auth/passkey/options /auth/passkey/verify
    /auth/invite/:invite_token /auth/site-sso /auth/site-sso/callback /auth/unlock/:unlock_token
    /confirm_new_user/:token /gql /locale/:locale /magic_link/:token /manifest.webmanifest /mcp
    /media/:id/download /media/:id/stream /offline.html /password-reset/:token /preview/:token
    /preview/:token/live /preview/release/:token /ready /register /reset /sign-in /sign-in/unlock
    /sign-in/verify /sign-in/verify/passkey /sign-in/verify/passkey/options /sign-out /up
  )

  test "the console list is exactly these routes, plus every plugin panel" do
    assert console_paths() == Enum.sort(@console ++ plugin_console_paths())
  end

  # Guards the guard above: the registry is where the fixture plugin's panel
  # now comes from, so a `plugin_console_paths/0` that stopped reading it would
  # drop `/editor/fixture` from both sides and pass.
  test "plugin panels come from the registry" do
    assert "/editor/fixture" in plugin_console_paths()
    assert "/editor/fixture" not in @console
  end

  test "the shared list is exactly these routes" do
    assert shared_paths() == Enum.sort(@shared)
  end

  test "everything else is delivery, and every route classifies to one of the three" do
    all = Surface.all()
    assert Enum.all?(all, fn {surface, _} -> surface in [:console, :shared, :delivery] end)

    delivery = for {:delivery, path} <- all, do: path
    # The tenant's public surface: the catch-alls and the home page are here.
    for path <- ["/", "/:slug", "/*path", "/blog", "/forms/:slug", "/membership", "/actor"] do
      assert path in delivery, "#{path} should be delivery"
    end
  end

  test "the rules that make a route console are the router's own facts" do
    # An editor/admin live_session is console however it is spelled.
    assert Surface.of(%{
             route: "/anything",
             phoenix_live_view: {Mod, :index, [], %{name: :editor_routes}}
           }) ==
             :console

    assert Surface.of(%{
             route: "/anything",
             phoenix_live_view: {Mod, :index, [], %{name: :admin_routes}}
           }) ==
             :console

    # The dev tools pipeline is console.
    assert Surface.of(%{route: "/dev/mailbox", pipe_through: [:browser_dev_tools]}) == :console

    # `/editor` and below is console even as a controller route.
    assert Surface.of(%{route: "/editor/whatever/export.csv"}) == :console
    # …but `/editorial` is not — the prefix is segment-bounded.
    assert Surface.of(%{route: "/editorial"}) == :delivery

    # The two `/media` shapes fall on opposite sides, which is the point of
    # classifying by route rather than by prefix.
    assert Surface.of(%{route: "/media"}) == :console
    assert Surface.of(%{route: "/media/:id/stream"}) == :shared

    # Same for `/api/auth` (shared credential endpoint) vs anything under /editor.
    assert Surface.of(%{route: "/api/auth/sign_in"}) == :shared

    # An unmatched or unknown shape is delivery.
    assert Surface.of(%{route: "/some/tenant/page"}) == :delivery
  end

  # A webhook URL can be the credential (an incoming webhook carries its own
  # token, #2245), so it is shown masked everywhere the console shows it. That
  # only holds while no API hands out the rows: neither resource is on
  # JSON:API, GraphQL or the MCP tools.
  test "webhook endpoints and deliveries are not an API surface" do
    for resource <- [KilnCMS.CMS.WebhookEndpoint, KilnCMS.CMS.WebhookDelivery] do
      refute AshJsonApi.Resource in Spark.extensions(resource), inspect(resource)
      refute AshGraphql.Resource in Spark.extensions(resource), inspect(resource)

      refute Enum.any?(AshAi.Info.tools(KilnCMS.CMS), &(&1.resource == resource)),
             inspect(resource)
    end
  end

  defp plugin_console_paths do
    for {path, _live_view, _action} <- Kiln.Plugins.admin_routes() ++ Kiln.Plugins.editor_routes(),
        do: "/" <> String.trim_leading(path, "/")
  end

  defp console_paths, do: for({:console, p} <- Surface.all(), do: p) |> Enum.sort()
  defp shared_paths, do: for({:shared, p} <- Surface.all(), do: p) |> Enum.sort()
end
