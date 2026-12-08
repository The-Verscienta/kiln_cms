# 0103. A delivered page gets `public.js` only when its controller opts in, never from a pipeline or a layout

- **Status** — accepted (2026-12-08), recording the choice that shipped with
  #2402 in 1.12.0.
- **References** — [#2402](https://github.com/The-Verscienta/kiln_cms/issues/2402)
  and [#3142](https://github.com/The-Verscienta/kiln_cms/pull/3142), the
  `public.js` bundle; [#3144](https://github.com/The-Verscienta/kiln_cms/issues/3144),
  which asked for this record; `KilnCMSWeb.Plugs.PublicJsBundle`,
  `KilnCMSWeb.Layouts.js_bundle_path/1`, `mix kiln.assets.budget`. The guide
  is [Which script a page loads](../frontend-assets.md#which-script-a-page-loads).
- **Changelog** — [1.12.0, Changed](../changelog/v1.12.0.md#public-js-bundle)
  and [Upgrade notes](../changelog/v1.12.0.md#public-js-bundle-upgrade).

## The problem

`app.js` carries LiveView, the Phoenix socket, the console's hooks, Sortable
and topbar: about 258 KB minified and 81 KB gzipped, in three requests, when
#3142 measured it. A signed-out visitor reading a delivered page uses none of
it. `public.js` carries what those pages do use (the human-verification mount
for public forms, `phoenix_html`'s `data-method`/`data-confirm` helpers, and
the ⌘K shortcut): about 6.4 KB minified and 2.5 KB gzipped, in one request.

The root layout (`root.html.heex`) loads exactly one of the two. Choosing the
wrong one fails quietly in both directions. A page that needs `app.js` and
gets `public.js` loses its LiveView, hooks and JS commands with no error on
the server. A page that could have had `public.js` and gets `app.js` looks
the same and costs the visitor the difference. So the rule for choosing has
to be one that cannot reach a LiveView by accident, and one a check can hold.

## Decision

- **Only a controller opts in, with `plug KilnCMSWeb.Plugs.PublicJsBundle`.**
  The plug sets `conn.assigns.js_bundle` to `:public` and does nothing else.
  Three controllers plug it: `ContentController`, `FormController` and
  `NewsletterController`.
- **`KilnCMSWeb.Layouts.js_bundle_path/1` makes the choice, and still falls
  back to `app.js`** unless all of these hold:
  - the assign is `:public`;
  - no LiveView is rendering (`:live_module` is unset), a second guard on the
    leak below;
  - the flash is empty, because `Layouts.flash_group/1` closes through a
    LiveView JS command and a hook, which only `app.js` provides;
  - `public.js` was built (`public_bundle_built?/0`), so a custom asset build
    that skipped the `kiln_public` profile keeps `app.js`, which mounts the
    same widgets, instead of a script that 404s. Outside dev the answer is
    looked up once per VM and kept in `:persistent_term`.
- **Never in a router pipeline, and never in `Layouts.public`.**
  `Phoenix.LiveView.Controller.live_render/3` merges the conn's assigns into
  the root layout's, and the `:delivery` scope also serves `MembershipLive`
  and the plugin LiveViews, so an assign set in the `:delivery` pipeline
  would reach them.

### Before a controller opts in

Every template the controller renders must need nothing from `app.js`: no
`phx-*` binding, no hook, no JS command, no `Layouts.flash_group/1`, and no
page script that `app.js` wires up. A page that sets a flash is covered by the
fallback, but the other four are not: nothing at runtime notices them
missing. A code-injection snippet that reaches for `window.liveSocket` or
another `app.js` global finds nothing on such a page; that was never a
supported use.

### The budget gate

`mix kiln.assets.budget` builds the bundles minified into
`_build/asset_budget/` and measures each one's static import closure
(chunks reached only through `import()` are left out). It fails when
`public.js` is over 12,000 B minified or 5,000 B gzipped, when it carries
LiveView, the Phoenix socket, the colocated console hooks, Sortable, topbar,
the rich-text editor, TipTap or Yjs, or when it no longer carries
`js/challenge.js`. For `app.js` it fails only when TipTap, Yjs or the
rich-text editor is reachable outside `import()`; its sizes are reported, not
gated. CI's required `build` job runs `mix kiln.assets.budget --only public`,
which needs no npm. One `import` in the wrong file would put LiveView back on
every delivered page and no page would look different, so this check is the
only thing that notices.

## Rejected

#3142 argued only the first of these in writing; #3144 lists the others. The
reasons below are the ones the code and its comments carry.

- **A plug in the `:delivery` pipeline.** The leak above: the assign would
  reach `MembershipLive` and the plugin LiveViews through `live_render/3`,
  and the only thing keeping them on `app.js` would be the `:live_module`
  guard. A per-controller plug keeps the decision next to the templates that
  have to justify it.
- **Choosing in a layout component.** The script tag is in the root layout,
  which `Layouts.public` renders inside of, so a component cannot change it.
  And `Layouts.public` is the delivery chrome for several LiveViews too
  (`MembershipLive`, `AccountLive`, `PreviewLive`, `TokenPreviewLive`,
  `ReleasePreviewLive`, `InContextEditLive`), all of which need `app.js`.
- **A second entry in the `kiln_cms` esbuild profile.** That profile builds
  with `--splitting`, so `public.js` and `app.js` would share a chunk: one
  more request on every delivered page. `kiln_public` is a profile of its
  own, with no splitting (see the comment on it in `config/config.exs`).
- **Reusing `challenge_static.js`.** That is the embed iframe's bundle
  (`kiln_challenge_embed`, #2249), loaded by the iframe, which does not use
  the root layout, and by a `<script>` inside a conditional form's markup;
  never by the root layout. It carries no `phoenix_html`
  and no ⌘K shortcut, and since #2262 it also carries the conditional-form
  script, which a page loads only when it has such a form. Making it the
  page script would tie every delivered page's weight to the embed's needs.

## Consequences

- A new delivered controller loads `app.js` until someone checks its
  templates and adds the plug. The default is the safe, heavier one.
- A page with a flash, such as the stock home page just after signing out,
  loads `app.js`.
- A release that gains `public.js` later picks it up only after a restart.
- Raising `public.js`'s budget means editing
  `lib/mix/tasks/kiln.assets.budget.ex` in the same change and saying why.
