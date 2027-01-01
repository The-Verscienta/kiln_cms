# The optional ML stack (#1321) is decided before anything else in this file:
# `deps/0` below reads it to leave Bumblebee/Nx/EXLA out of the tree entirely
# unless `KILN_ML` is on, and `config/dev.exs` + `config/test.exs` require the
# same snippet for the same answer. See `config/ml_flag.exs` for why the flag
# lives in a standalone `.exs` and not in `lib/`.
Code.require_file(Path.expand("config/ml_flag.exs", __DIR__))
# An overlay's own dependencies (#1967): `config/project_deps.exs`, appended to
# `deps/0`, locked in `config/project.lock`. See the file for the contract.
Code.require_file(Path.expand("config/project_deps_hook.exs", __DIR__))

defmodule KilnCMS.MixProject do
  use Mix.Project

  @version "1.20.0"
  @source_url "https://github.com/The-Verscienta/kiln_cms"

  def project do
    [
      # Gettext catalogs are generated files that nearly every PR touches, so
      # their *format* decides how often two PRs collide. Two settings do the
      # work, and both were measured rather than guessed — a five-line shift in
      # `content_editor_live.ex` churned 3,296 catalog lines before this, and 0
      # after; two PRs adding unrelated strings conflicted before, and merge
      # cleanly after.
      #
      #   * `write_reference_line_numbers: false` — a `#: lib/foo.ex:8777`
      #     comment changes whenever any line above it moves, so an edit
      #     rewrites entries it has nothing to do with. That is what made every
      #     open PR conflict on every merge, and what made even a conflict-free
      #     merge fail the drift gate. The file name is kept: it is the part
      #     anyone reads, and it changes only when a string really moves file.
      #
      #   * `sort_by_msgid: :case_sensitive` — without it new messages are
      #     appended in source-walk order, so where a string lands depends on
      #     which file it came from. Sorted, two PRs adding unrelated strings
      #     touch different regions of the file.
      #
      # Read from `Mix.Project.config()[:gettext]` — a `config :gettext, …` in
      # `config/config.exs` is silently ignored, which costs an hour to notice.
      #
      # This must be a SINGLE `gettext:` key in this list — `Mix.Project.config()`
      # is a keyword list, and a second `gettext:` key added later is silently
      # shadowed (the first match wins), so its options never take effect. All
      # gettext options belong here.
      gettext: [
        write_reference_line_numbers: false,
        sort_by_msgid: :case_sensitive,
        fuzzy_threshold: 1.0
      ],
      app: :kiln_cms,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      # Advisories `mix hex.audit` reports that have no fixed release yet, each
      # with what keeps it from mattering here. Remove an entry as soon as the
      # fix ships; an entry that no longer matches the lock warns.
      hex: [ignore_advisories: []],
      # `mix.lock` unless the overlay ships `config/project_deps.exs` (#1967):
      # then `config/project.lock`, so the core's committed lock never changes.
      lockfile: KilnCMS.Config.ProjectDeps.lockfile(__DIR__),
      # Not a Mix key: read by `mix kiln.plugins.doctor` to say which plugins
      # came from the overlay's dependency list.
      kiln_project_deps: KilnCMS.Config.ProjectDeps.apps(__DIR__),
      releases: releases(),
      compilers: [:phoenix_live_view] ++ Mix.compilers(),
      listeners: [Phoenix.CodeReloader],
      # `mix coveralls.*` (#1314) — floor and skip list in coveralls.json.
      test_coverage: [tool: ExCoveralls],
      # `fuzzy_threshold: 1.0` above (in the `gettext:` key near the top of this
      # list) exists to never let `gettext.merge` copy a translation between
      # non-identical msgids. Its fuzzy matcher is Jaro distance on the msgid,
      # and at the 0.8 default our short UI strings collide constantly —
      # "Site name" was matched to "Set name" and inherited its Spanish
      # ("Establecer nombre"), "Powered by %{name}." inherited "Se restauró
      # %{name}." ("It was restored"). Those land as *confident, wrong*
      # translations that read as already-done work, which is worse than no
      # translation at all.
      #
      # 1.0 means "only match identical msgids", and identical msgids are
      # already handled as exact matches before fuzzy is tried — so this
      # effectively turns fuzzy off. A new msgid now gets an empty msgstr and
      # falls back to English, which the untranslated-msgid CI check catches.
      # (`--no-fuzzy` does the same but is CLI-only; this applies to every
      # invocation, including someone running the bare command locally.)
      consolidate_protocols: Mix.env() != :dev,
      name: "KilnCMS",
      source_url: @source_url,
      docs: docs(),
      dialyzer: [
        # :excoveralls is `runtime: false`, so it is not in the PLT by default —
        # and `mix kiln.coverage.merge` (test/support) calls it directly.
        # :esbuild is `runtime: Mix.env() == :dev`, so it is not in the test PLT
        # either — and `mix kiln.assets.budget` (#2402) calls it directly.
        plt_add_apps: [:mix, :ex_unit, :excoveralls, :esbuild],
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts",
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters: false
      ]
    ]
  end

  # `mix docs` — the ExDoc API reference plus every human guide under `docs/`.
  # Build with `mix docs` and open `doc/index.html`; the landing page is the
  # onboarding guide, `docs/getting-started.md`.
  defp docs do
    [
      main: "getting-started",
      # HTML only. Nothing consumes the EPUB, and building it doubles both the
      # run time and every warning the docs gate reports.
      formatters: ["html"],
      # "View Source" links are only useful if they point at an immutable ref.
      # A branch is not one: links built from `main` keep resolving as the
      # branch moves, so a published build eventually points at a shifted line
      # or a function that no longer exists. Point at this version's release
      # tag — `@version` is bumped to match the tag in the release commit
      # (see `docs/releasing.md`), so a docs build of a release resolves to
      # exactly the code it documents.
      #
      # A build from an untagged mid-cycle `main` is the case the tag cannot
      # cover: `@version` there still names the *previous* release, whose tag
      # predates the code being documented. Pin such a build to its own commit
      # with `DOCS_SOURCE_REF=$(git rev-parse HEAD) mix docs`.
      source_ref: System.get_env("DOCS_SOURCE_REF", "v#{@version}"),
      nest_modules_by_prefix: [KilnCMS, KilnCMSWeb, Kiln],
      # Two exclusions:
      #
      #   * `elixirc_paths` compiles `projects/` alongside `lib/`, so a
      #     downstream overlay's modules land in the same build. They are not
      #     part of the reusable core and must not appear in its reference.
      #   * Macro-generated subscription config modules arrive as bare atoms
      #     (`:"PageChanged.Config"`) with no `Elixir.` prefix. Requiring that
      #     prefix keeps generated internals out of the sidebar.
      filter_modules: fn module, _metadata ->
        name = Atom.to_string(module)

        String.starts_with?(name, "Elixir.") and
          not String.starts_with?(name, "Elixir.Example.")
      end,
      # Real code that is deliberately not part of the documented surface —
      # `@moduledoc false` internals, generated modules, Phoenix/Oban callbacks.
      # Naming them in prose is correct and useful; ExDoc just has nothing to
      # link them to. Listing them here keeps `--warnings-as-errors` meaningful
      # instead of blanket-suppressing warnings for whole files.
      skip_code_autolink_to: [
        # Hidden (LiveView renders carry @doc false) — the inspector components'
        # moduledocs cite it as the code's provenance (#1311).
        "KilnCMSWeb.ContentEditorLive.render/1",
        "KilnCMS.Application",
        "KilnCMS.Application.start/2",
        "KilnCMS.Governance.Chain.any_history_anchors?/0",
        # Private — VectorCache's moduledoc names the caller that decides
        # whether a raw-cache hit is free (#1076).
        "KilnCMS.Search.Related.unindexed_centroid/2",
        "KilnCMS.PostgrexTypes",
        "KilnCMS.Repo.installed_extensions/0",
        "KilnCMSWeb.Telemetry.init/1",
        "KilnCMSWeb.AuthController.success/4",
        "Oban.Worker.timeout/1",
        "Oban.Cron.Expression",
        # Named by `projects/README.md` as the worked overlay example, and
        # excluded from the reference by `filter_modules` above.
        "Example.Catalog",
        "Example.Plugin",
        # Behaviour callbacks (`@impl true`, so ExDoc hides them). Both are
        # named by `docs/semantic-search-plan.md` and `KilnCMS.Search.ML`,
        # which have to say which functions return
        # `%KilnCMS.Search.ML.NotCompiledError{}` in a lean build (#1321) —
        # naming them is the point, and there is nothing to link them to.
        "KilnCMS.Search.Embedder.Bumblebee.embed/1",
        "KilnCMS.Search.Reranker.Bumblebee.scores/2",
        # A dependency's module, marked `@moduledoc false` upstream. Naming it
        # is correct and useful — `KilnCMS.CMS.Calculations.RelatedLinks`
        # explains a real behaviour of it — but ExDoc has nothing to link a
        # hidden module to, and the docs gate runs `--warnings-as-errors`.
        "AshAi.Serializer",
        # A dependency function named for the #1172 hold contract's own
        # explanation of why it works — ExDoc does not index AshAuthentication's
        # docs from this project.
        "AshAuthentication.Plug.Helpers.validate_token/3",
        # Private — named by FormSettingsLive's moduledoc for the contradiction
        # rule it mirrors, not something callers outside FormBuilderLive reach.
        "KilnCMSWeb.FormBuilderLive.form_params/1",
        # CHANGELOG history for the 0.6.0 release, naming the function under
        # the name it had at the time (#1171 later renamed it to
        # `mint_and_hold/4`). Historical entries describe the past, not the
        # current surface, and must not be rewritten to keep this passing.
        "KilnCMS.Accounts.PendingSignIn.mint/4",
        # CHANGELOG history for 1.11.0 and 1.14.0, naming the mention roster
        # functions by the arities they had then; they now take the comment's
        # content type as well (`fetch_mention_roster/2`,
        # `mention_roster_member?/3`).
        "KilnCMS.Notifications.fetch_mention_roster/1",
        "KilnCMS.Notifications.mention_roster_member?/2",
        # CHANGELOG history for 1.11.0, naming the function by the arity it had
        # then; it now takes the account's id only (#3045).
        "KilnCMS.Mail.withhold_pending/2",
        # Private — LiveJoinBudget's moduledoc names the reason
        # SignInLive.charge_here?/1 gives for the same connected-root-only
        # shape, not something callers outside SignInLive reach.
        "KilnCMSWeb.SignInLive.charge_here?/1",
        # A Phoenix dependency module with no public docs of its own — named
        # for what it does with a 4xx raised during mount, not something
        # ExDoc can link to.
        "Phoenix.LiveView.Channel",
        # CHANGELOG entry for the #599 family xmerl dialyzer fix, naming the
        # opaque Erlang/Elixir types the fix works around. ExDoc autolinks
        # code-formatted references inside extras (CHANGELOG.md included), and
        # neither is a KilnCMS module ExDoc can resolve.
        ":sets.set/1",
        "MapSet.t/1",
        # CHANGELOG history (0.12.0 and earlier) naming the legacy block bridge
        # 1.0 removed (#1543). Historical entries describe the past and must not
        # be rewritten to keep this passing.
        "KilnCMS.CMS.TypedBlocks.to_legacy/1",
        "KilnCMS.CMS.TypedBlocks.from_legacy/1",
        "KilnCMS.CMS.Block",
        # Mix's recompile hook (`@doc false`, it is Mix's API rather than the
        # module's), named by docs/plugin-system-plan.md for how a dependency
        # plugin's edit reaches the compile-time registries (#1909).
        "Kiln.Plugins.__mix_recompile__?/0",
        # CHANGELOG history (1.0.0) naming the body walk before it moved to
        # `Kiln.Advisory.Walk`, when `Kiln.Advisory.Body` went into the
        # `kiln_plugin` SDK (#1909).
        "Kiln.Advisory.Body.from_indexed/1"
      ],
      extras: extras(),
      # The committed API specs (`mix kiln.api.specs`) ship with the docs build,
      # at `api/openapi.json` and `api/schema.graphql` beside the HTML, so a
      # published docs site serves the spec of the version it documents.
      # docs/images holds the guides' screenshots (#2158). A guide links them
      # as `images/...`, relative to docs/, which is where GitHub resolves
      # them and where ExDoc's flat output puts this copy.
      assets: %{"docs/api" => "api", "docs/images" => "images"},
      groups_for_extras: groups_for_extras(),
      groups_for_modules: groups_for_modules()
    ]
  end

  # Every guide is listed, including the point-in-time ones. What keeps the
  # sidebar honest is *where* they land — see `groups_for_extras/0`, which
  # files audits and one-shot deploy checklists under an archive heading rather
  # than alongside standing operator guidance.
  #
  # `title:` is only overridden where a document's H1 carries internal phase
  # numbering that would otherwise read as part of the feature's name.
  # `filename:` is required wherever two extras share a basename (README).
  #
  # **A shared basename makes relative links to those files unwritable.** ExDoc
  # resolves a relative link from one extra to another by basename and nothing
  # else — `ExDoc.Formatter.extra_paths/1` is a `Map.put(acc,
  # Path.basename(source_path), id)` folded over this list in order, and
  # `ExDoc.Autolink.build_extra_link/2` looks a link up as
  # `config.extras[Path.basename(path)]`. The directories in the link are never
  # consulted, and `filename:` renames the *output* page without affecting this
  # lookup. So every relative link to any of the four README extras below
  # resolved to whichever is registered last — ten links written as
  # `../README.md`, `../projects/README.md` or `../examples/README.md` rendered
  # as links to the Elixir client's page.
  #
  # `--warnings-as-errors` does not catch it: ExDoc warns when a basename is
  # absent from that map, not when it is present and wrong. The docs job stayed
  # green for as long as the links were wrong.
  #
  # Link a README by its full
  # `https://github.com/The-Verscienta/kiln_cms/blob/main/…` URL instead —
  # correct both on github.com and in the generated docs.
  # `test/kiln_cms/docs/extras_links_test.exs` fails the build if a relative link
  # between extras renders as a link to a different file than it names, for
  # README and for any basename that collides later. Reordering this list is not
  # a fix: it only changes which of the colliding links is wrong.
  #
  # **A source file that is not an extra is linked relatively** (#2397):
  # `../lib/kiln_cms/search.ex#L56`, `../config/runtime.exs`. That is the
  # convention, and the absolute-URL rule above is for an extra whose basename
  # collides (today, README). ExDoc passes such a link through untouched, so it
  # is dead in a local `doc/` build, but this app's `doc/` is never published
  # (CI only checks that it builds). github.com resolves the link at the ref being viewed, so a tagged
  # guide points at that tag's lines. The kilncms.dev publisher rewrites it to
  # `blob/main/…` (`link/3` in `scripts/publish/docs.exs`). An absolute
  # `blob/main/…#L56` written into the guide would drift from the line it means
  # as `main` moves, for the reason `source_ref:` above pins a tag. The same
  # test fails when such a link names a file that does not exist.
  defp extras do
    [
      # Getting started
      "docs/getting-started.md": [],
      "README.md": [title: "Overview"],
      # The wedge's entry point (#1930): orders the six delivery and
      # governance guides below and the 1.3–1.7 features between them.
      "docs/right-everywhere-provably.md": [],
      # The role tracks the /docs index inlines (#2157): the one list of which
      # guides an editor, a developer and an operator read first.
      "docs/reading-paths.md": [],
      # Compare & migrate — public "Kiln vs X" pages (#1876). Their facts are
      # dated and sourced; see docs/compare/how-kiln-compares.md for the rules.
      "docs/compare/how-kiln-compares.md": [],
      "docs/compare/kiln-vs-wordpress.md": [],
      "docs/compare/kiln-vs-ghost.md": [],
      "docs/compare/kiln-vs-strapi.md": [],
      "docs/compare/kiln-vs-payload.md": [],
      "docs/compare/kiln-vs-directus.md": [],
      "docs/compare/migrating-from-wordpress.md": [],
      "docs/compare/migrating-from-ghost.md": [],
      # Authoring & editorial
      # Create → review → publish and who may do each, with screenshots (#2158):
      # the first guide an editor reads.
      "docs/editorial-workflow.md": [title: "The editorial workflow"],
      "docs/editor-shortcuts.md": [],
      "docs/markdown.md": [],
      "docs/advisories.md": [],
      "docs/compliance.md": [],
      "docs/link-checking.md": [],
      "docs/comments.md": [],
      "docs/content-releases.md": [],
      "docs/content-lifecycles.md": [],
      "docs/working-copy.md": [],
      # Every route for unpublishing and archiving, and the refusals (#2475).
      "docs/take-content-down.md": [title: "Take content down"],
      "docs/trash.md": [],
      "docs/forms.md": [],
      "docs/seo.md": [],
      "docs/ai-assist.md": [],
      "docs/geo.md": [],
      "docs/multiplayer-preview.md": [],
      "docs/editorial-consent.md": [title: "Editorial consent linking"],
      "docs/governance-dashboard.md": [title: "Governance dashboard"],
      "docs/localization-workflows.md": [],
      "docs/navigation-menus.md": [],
      "docs/public-theming.md": [],
      "docs/automation.md": [],
      "docs/newsletter.md": [title: "Newsletter"],
      "docs/memberships.md": [title: "Paid memberships"],
      "docs/provenance.md": [],
      "docs/federation.md": [],
      "docs/social-posting.md": [],
      "docs/point-in-time.md": [title: "Point-in-time content API"],
      # Modeling & extending
      "docs/overlay-contract.md": [title: "The overlay contract"],
      "docs/extending-content.md": [],
      "docs/field-conversion.md": [title: "Moving JSON-in-text fields to a group"],
      "docs/field-sync.md": [title: "Syncing field definitions between environments"],
      "docs/events.md": [title: "Events"],
      "docs/author-profiles.md": [],
      "docs/plugin-extensibility.md": [],
      # APIs & headless
      "docs/api.md": [],
      "docs/headless-consumer-guide.md": [],
      "docs/native-apps.md": [title: "Kiln in a native app"],
      "docs/json-api.md": [],
      "docs/headless-graphql-api.md": [],
      "docs/mcp.md": [],
      "docs/rag.md": [],
      "docs/visual-editing-bridge.md": [],
      "docs/static-export.md": [],
      "docs/resilient-delivery.md": [],
      "docs/webhooks.md": [],
      # Operations & deployment
      "docs/deploy.md": [],
      "docs/deploy-platforms.md": [title: "One-click deploy platforms"],
      "docs/system-requirements.md": [title: "Minimum system requirements"],
      "docs/environment-variables.md": [],
      "docs/backups.md": [],
      "docs/backup-cli.md": [title: "Backups from the command line"],
      "docs/reporting.md": [title: "SQL reporting views"],
      "docs/observability.md": [],
      "docs/performance.md": [],
      "docs/benchmarks.md": [title: "Benchmarks"],
      "docs/staging-environments.md": [],
      "docs/demo-mode.md": [],
      "docs/media-pipeline.md": [],
      "docs/content-portability.md": [],
      "docs/direct-email-delivery.md": [],
      "docs/data-flows.md": [],
      "docs/meilisearch.md": [title: "Meilisearch backend"],
      # Security & access
      "docs/policy-matrix.md": [],
      "docs/code-injection.md": [title: "Code injection"],
      "docs/granular-rbac.md": [],
      "docs/account-administration.md": [],
      "docs/multi-tenancy.md": [],
      "docs/passkeys.md": [],
      "docs/two-factor-auth.md": [],
      "docs/sso.md": [],
      "docs/threat-model.md": [],
      "docs/ip-blocking.md": [title: "Blocking addresses"],
      "docs/admin-allowlist.md": [title: "Restricting sign-in to your networks"],
      "docs/human-verification.md": [title: "Human verification (CAPTCHA)"],
      "docs/bot-budgets.md": [title: "Bot budgets"],
      "docs/security-events.md": [title: "The security log"],
      "docs/security-alerts.md": [title: "Security alerts"],
      "docs/security-posture.md": [title: "Security posture"],
      "docs/post-quantum.md": [title: "Post-quantum key exchange"],
      "docs/secrets-rotation.md": [],
      # Contributing to Kiln — for people working on Kiln itself. Published
      # under their own heading, last on the /docs index (#2157).
      "CONTRIBUTING.md": [],
      "docs/releasing.md": [],
      "docs/beta-testing.md": [],
      "docs/design-language.md": [title: "Design language"],
      "docs/design-system.md": [title: "Design system"],
      "docs/frontend-assets.md": [],
      # Design notes & decision records
      "ROADMAP.md": [],
      "docs/planning-index.md": [],
      "docs/architecture.md": [],
      "docs/adoption-strategy.md": [],
      "docs/sustainability.md": [],
      "docs/release-lifecycle.md": [],
      "docs/advanced-analytics-plan.md": [],
      "docs/collaborative-editing-spike.md": [],
      "docs/content-editor-modernization.md": [],
      "docs/content-organization-plan.md": [],
      "docs/dynamic-content-types-plan.md": [],
      "docs/field-level-localization.md": [],
      "docs/form-builder-plan.md": [],
      "docs/content-experiments-plan.md": [],
      "docs/mobile-admin-spike.md": [],
      "docs/plugin-system-plan.md": [],
      "docs/plugin-registry-plan.md": [],
      "docs/relationships-plan.md": [],
      "docs/search-roadmap.md": [],
      "docs/search-tsvector-migration.md": [],
      "docs/semantic-search-plan.md": [],
      "docs/direct-email-delivery-plan.md": [],
      "docs/test-coverage-plan.md": [],
      "docs/kiln-v2-implementation-guide.md": [],
      "docs/competitive-gaps-todo.md": [],
      "docs/differentiator-opportunities.md": [],
      "docs/cms-comparison.md": [],
      "docs/p3-plan.md": [],
      "docs/roadmap-1.0.md": [title: "Roadmap to 1.0"],
      "docs/path-forward.md": [title: "Path forward"],
      "docs/chain-fold-order.md": [],
      # Audits & release checklists
      "docs/audit-2026-07-full-surface.md": [],
      "docs/audit-2026-07-performance-usability.md": [],
      "docs/audit-2026-09-27-security.md": [],
      "docs/audit-2026-09-27-usability.md": [],
      "docs/deploy-p2.md": [],
      "docs/deploy-p3.md": [],
      "docs/deploy-staging.md": [],
      "docs/deploy-write-visual-editing.md": [],
      # Project history
      "CHANGELOG.md": [],
      "KilnCMS_Project_Plan.md": [title: "Project plan"],
      "kiln-cms-plan-v2.md": [title: "Kiln v2 plan"],
      # AGENTS.md is deliberately NOT an extra. It is coding-agent instructions
      # rather than guide material, and the `usage_rules` blocks it carries link
      # into `deps/**/usage-rules.md` — ~110 references that resolve in a checkout
      # but not in generated docs, which would drown every real warning.
      "examples/README.md": [title: "Examples", filename: "examples-readme"],
      "projects/README.md": [title: "Downstream projects", filename: "projects-readme"],
      "clients/elixir/kiln_client/README.md": [
        title: "Elixir client",
        filename: "elixir-client-readme"
      ]
    ] ++ whats_new() ++ release_history() ++ decisions()
  end

  # One guide per minor or major release: what it adds and changes, with
  # examples, how to migrate across its breaking changes, and its known issues
  # (`docs/releasing.md` → "Documenting a release"). Globbed like the release
  # history, newest first, so a release cut adds its guide by adding the file.
  # `v*.md` leaves out `TEMPLATE.md`. Unlike the long-form archive these are
  # public: the publisher puts them on kilncms.dev/docs.
  #
  # Sorted by version, not by name: `v1.10.md` belongs above `v1.9.md`. The
  # sort is inline because scripts/publish/docs.exs evaluates this body and
  # resolves only zero-arity helpers.
  defp whats_new do
    "docs/whats-new/v*.md"
    |> Path.wildcard()
    |> Enum.sort_by(
      fn path ->
        path
        |> Path.basename(".md")
        |> String.trim_leading("v")
        |> String.split(".")
        |> Enum.map(&String.to_integer/1)
      end,
      :desc
    )
    |> Enum.map(fn path ->
      # A page slug on the site is lowercase letters, digits and single
      # hyphens, so `v1.9` publishes as `whats-new-v1-9`.
      {String.to_atom(path),
       [filename: "whats-new-" <> String.replace(Path.basename(path, ".md"), ".", "-")]}
    end)
  end

  # The long-form release entries and the decision records behind CHANGELOG.md
  # (#1325). Globbed rather than listed because `mix kiln.changelog --condense`
  # creates and renames them: a release cut and forgotten here would turn every
  # "long form" link in CHANGELOG.md into a docs warning. Their order in the
  # sidebar comes from `groups_for_extras/0`, so appending is enough.
  defp release_history do
    "docs/changelog/*.md"
    |> Path.wildcard()
    |> Enum.sort(:desc)
    |> Enum.map(&{String.to_atom(&1), [filename: "changelog-" <> Path.basename(&1, ".md")]})
  end

  defp decisions do
    "docs/decisions/*.md"
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(&{String.to_atom(&1), [filename: "decision-" <> Path.basename(&1, ".md")]})
  end

  defp groups_for_extras do
    [
      "Getting started": [
        "docs/getting-started.md",
        "README.md",
        "docs/right-everywhere-provably.md",
        "docs/reading-paths.md"
      ],
      "What's new": Enum.map(whats_new(), fn {path, _} -> to_string(path) end),
      "Compare & migrate": [
        "docs/compare/how-kiln-compares.md",
        "docs/compare/kiln-vs-wordpress.md",
        "docs/compare/kiln-vs-ghost.md",
        "docs/compare/kiln-vs-strapi.md",
        "docs/compare/kiln-vs-payload.md",
        "docs/compare/kiln-vs-directus.md",
        "docs/compare/migrating-from-wordpress.md",
        "docs/compare/migrating-from-ghost.md"
      ],
      "Authoring & editorial": [
        "docs/editorial-workflow.md",
        "docs/editor-shortcuts.md",
        "docs/markdown.md",
        "docs/advisories.md",
        "docs/compliance.md",
        "docs/link-checking.md",
        "docs/comments.md",
        "docs/content-releases.md",
        "docs/content-lifecycles.md",
        "docs/working-copy.md",
        "docs/take-content-down.md",
        "docs/trash.md",
        "docs/forms.md",
        "docs/seo.md",
        "docs/ai-assist.md",
        "docs/geo.md",
        "docs/multiplayer-preview.md",
        "docs/editorial-consent.md",
        "docs/governance-dashboard.md",
        "docs/code-injection.md",
        "docs/localization-workflows.md",
        "docs/navigation-menus.md",
        "docs/public-theming.md",
        "docs/automation.md",
        "docs/newsletter.md",
        "docs/memberships.md",
        "docs/provenance.md",
        "docs/federation.md",
        "docs/social-posting.md",
        "docs/point-in-time.md"
      ],
      "Modeling & extending": [
        "docs/overlay-contract.md",
        "docs/extending-content.md",
        "docs/field-conversion.md",
        "docs/field-sync.md",
        "docs/events.md",
        "docs/author-profiles.md",
        "docs/plugin-extensibility.md"
      ],
      "APIs & headless": [
        "docs/api.md",
        "docs/headless-consumer-guide.md",
        "docs/native-apps.md",
        "docs/json-api.md",
        "docs/headless-graphql-api.md",
        "docs/mcp.md",
        "docs/rag.md",
        "docs/visual-editing-bridge.md",
        "docs/static-export.md",
        "docs/resilient-delivery.md",
        "docs/webhooks.md"
      ],
      "Operations & deployment": [
        "docs/deploy.md",
        "docs/deploy-platforms.md",
        "docs/system-requirements.md",
        "docs/environment-variables.md",
        "docs/backups.md",
        "docs/backup-cli.md",
        "docs/reporting.md",
        "docs/observability.md",
        "docs/performance.md",
        "docs/benchmarks.md",
        "docs/staging-environments.md",
        "docs/demo-mode.md",
        "docs/media-pipeline.md",
        "docs/content-portability.md",
        "docs/direct-email-delivery.md",
        "docs/data-flows.md",
        "docs/meilisearch.md"
      ],
      "Security & access": [
        "docs/policy-matrix.md",
        "docs/granular-rbac.md",
        "docs/account-administration.md",
        "docs/multi-tenancy.md",
        "docs/passkeys.md",
        "docs/two-factor-auth.md",
        "docs/sso.md",
        "docs/threat-model.md",
        "docs/ip-blocking.md",
        "docs/admin-allowlist.md",
        "docs/human-verification.md",
        "docs/bot-budgets.md",
        "docs/security-events.md",
        "docs/security-alerts.md",
        "docs/security-posture.md",
        "docs/post-quantum.md",
        "docs/secrets-rotation.md"
      ],
      "Contributing to Kiln": [
        "CONTRIBUTING.md",
        "docs/releasing.md",
        "docs/beta-testing.md",
        "docs/design-language.md",
        "docs/design-system.md",
        "docs/frontend-assets.md"
      ],
      "Design notes & decision records": [
        "ROADMAP.md",
        "docs/planning-index.md",
        "docs/architecture.md",
        "docs/adoption-strategy.md",
        "docs/sustainability.md",
        "docs/release-lifecycle.md",
        "docs/advanced-analytics-plan.md",
        "docs/collaborative-editing-spike.md",
        "docs/content-editor-modernization.md",
        "docs/content-organization-plan.md",
        "docs/dynamic-content-types-plan.md",
        "docs/field-level-localization.md",
        "docs/form-builder-plan.md",
        "docs/content-experiments-plan.md",
        "docs/mobile-admin-spike.md",
        "docs/plugin-system-plan.md",
        "docs/plugin-registry-plan.md",
        "docs/relationships-plan.md",
        "docs/search-roadmap.md",
        "docs/search-tsvector-migration.md",
        "docs/semantic-search-plan.md",
        "docs/direct-email-delivery-plan.md",
        "docs/test-coverage-plan.md",
        "docs/kiln-v2-implementation-guide.md",
        "docs/competitive-gaps-todo.md",
        "docs/differentiator-opportunities.md",
        "docs/cms-comparison.md",
        "docs/p3-plan.md",
        "docs/roadmap-1.0.md",
        "docs/path-forward.md",
        "docs/chain-fold-order.md"
      ],
      "Audits & release checklists": [
        "docs/audit-2026-07-full-surface.md",
        "docs/audit-2026-07-performance-usability.md",
        "docs/audit-2026-09-27-security.md",
        "docs/audit-2026-09-27-usability.md",
        "docs/deploy-p2.md",
        "docs/deploy-p3.md",
        "docs/deploy-staging.md",
        "docs/deploy-write-visual-editing.md"
      ],
      "Architecture decisions": Enum.map(decisions(), fn {path, _} -> to_string(path) end),
      "Release history": Enum.map(release_history(), fn {path, _} -> to_string(path) end),
      "Project history": [
        "CHANGELOG.md",
        "KilnCMS_Project_Plan.md",
        "kiln-cms-plan-v2.md",
        "examples/README.md",
        "projects/README.md",
        "clients/elixir/kiln_client/README.md"
      ]
    ]
  end

  # Ordered: a module joins the first group it matches, so the catch-all
  # `KilnCMSWeb` entry has to come last. The `^(Elixir\.)?` prefix makes each
  # pattern independent of how ExDoc spells the module name.
  defp groups_for_modules do
    [
      "Extension points": ~r/^(Elixir\.)?Kiln\./,
      "Content model": ~r/^(Elixir\.)?KilnCMS\.(CMS|Blocks|Forms|Slug)(\.|$)/,
      "Accounts & authorization": ~r/^(Elixir\.)?KilnCMS\.(Accounts|Keys)(\.|$)/,
      "Search & retrieval": ~r/^(Elixir\.)?KilnCMS\.(Search|SearchIndex|Ask)(\.|$)/,
      "Media & storage": ~r/^(Elixir\.)?KilnCMS\.(Media|Storage|ImageProcessor|Unsplash)(\.|$)/,
      "Email & notifications":
        ~r/^(Elixir\.)?KilnCMS\.(Mail|Mailer|Newsletter|Notifications)(\.|$)/,
      "Editorial operations":
        ~r/^(Elixir\.)?KilnCMS\.(Governance|History|Provenance|Automation|Webhooks|Staging|Collab|Beta)(\.|$)/,
      "Rendering & delivery":
        ~r/^(Elixir\.)?KilnCMS\.(Firing|HTMLSanitizer|Highlight|VisualEditing|Seo|Assist|LLM|Branding|I18n)(\.|$)/,
      Analytics: ~r/^(Elixir\.)?KilnCMS\.Analytics(\.|$)/,
      "Runtime & infrastructure":
        ~r/^(Elixir\.)?KilnCMS\.(Application|Cache|Config|Migrations|Release|Repo|Secrets|SentryFilter)(\.|$)/,
      "Web — LiveViews": ~r/^(Elixir\.)?KilnCMSWeb\..*Live$/,
      "Web — components & templates":
        ~r/^(Elixir\.)?KilnCMSWeb\.(.*Components|.*HTML|.*JSON|Layouts)$/,
      "Web — controllers, plugs & channels":
        ~r/^(Elixir\.)?KilnCMSWeb\.(.*Controller|.*Channel|.*Socket|.*Router|Plugs\..*|Endpoint)$/,
      "Web — support": ~r/^(Elixir\.)?KilnCMSWeb(\.|$)/
      # No entry for `Mix.Tasks.Kiln.*` — ExDoc lifts mix tasks into their own
      # top-level "Mix Tasks" section, so a group here would never match.
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {KilnCMS.Application, []},
      # `:image` (and its libvips NIF backend) is listed explicitly so it starts
      # and is included in the Dialyzer PLT. `:ssh` and `:public_key` are
      # OTP's own, for the SFTP backup destination (#2222).
      extra_applications: [:logger, :runtime_tools, :image, :public_key, :ssh]
    ]
  end

  def cli do
    [
      preferred_envs: [
        precommit: :test,
        "kiln.test.fast": :test,
        # Every reporter excoveralls ships, not just the two CI uses: the dep is
        # `only: :test`, so any one of them started in :dev fails on a missing
        # module rather than on anything a reader could act on.
        coveralls: :test,
        "coveralls.cobertura": :test,
        "coveralls.detail": :test,
        "coveralls.github": :test,
        "coveralls.html": :test,
        "coveralls.json": :test,
        "coveralls.lcov": :test,
        "coveralls.multiple": :test,
        "coveralls.post": :test,
        "coveralls.xml": :test,
        "kiln.coverage.summary": :test,
        # Lives in test/support (it calls excoveralls, an `only: :test` dep),
        # so it exists only in this env — see its moduledoc.
        "kiln.coverage.merge": :test,
        # The committed API specs describe the :dev build; the test build adds
        # a fixture plugin's block types — see the task's moduledoc.
        "kiln.api.specs": :dev,
        "e2e.setup": :e2e,
        "e2e.reset": :e2e
      ]
    ]
  end

  # Specifies which paths to compile per environment. `projects/` holds
  # project-specific subprojects (content catalogs, importers) layered on the
  # reusable core in `lib/`.
  defp elixirc_paths(:test), do: ["lib", "projects", "test/support"]
  defp elixirc_paths(_), do: ["lib", "projects"]

  # `mix release` copies `config/runtime.exs` into `releases/<vsn>/` and nothing
  # else from `config/`. Since #1322 that file is a list of `import_config`
  # calls against per-concern fragments in `config/runtime/`, and
  # `import_config` resolves relative to the importing file's own directory —
  # `releases/<vsn>/` in a release — so without this step every release boots to
  #
  #     ** (File.Error) could not read file .../releases/<vsn>/runtime/console.exs
  #
  # before the endpoint starts. It fails loudly and immediately, but only in a
  # release: `mix test` and `mix phx.server` read the fragments straight out of
  # `config/`, so nothing in CI exercises this path. The Dockerfile has the
  # matching half (`COPY config/runtime config/runtime`) — the build context
  # must contain the directory for this step to find it.
  defp releases do
    [
      kiln_cms: [
        # The image is Linux-only; without this `mix release` prints a
        # "skipping elixir.bat/iex.bat for windows" line for each.
        include_executables_for: [:unix],
        steps: [:assemble, &copy_runtime_config_fragments/1]
      ]
    ]
  end

  defp copy_runtime_config_fragments(%Mix.Release{} = release) do
    source = "config/runtime"
    target = Path.join(release.version_path, "runtime")

    unless File.dir?(source) do
      Mix.raise("""
      #{source}/ is missing, so the release would ship a config/runtime.exs whose \
      import_config calls cannot resolve, and every boot would fail. If this is a \
      Docker build, the Dockerfile needs `COPY config/runtime config/runtime`.\
      """)
    end

    File.mkdir_p!(target)
    File.cp_r!(source, target)

    release
  end

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:oban, "~> 2.0"},
      {:ash_oban, "~> 0.10"},
      {:bcrypt_elixir, "~> 3.0"},
      {:picosat_elixir, "~> 0.2"},
      # rc.22 is the floor: GHSA-7pf8-qvv7-crw7 (audit log batch drop).
      {:ash_authentication, "~> 5.0.0-rc.22"},
      {:ash_authentication_phoenix, "~> 3.0.0-rc.11"},
      # 2.0.6 is the first that delivers subscription pushes on Phoenix >= 1.8.16
      # (absinthe_phoenix#113): older ones subscribe with fastlane metadata, which
      # 1.8.16 no longer reads, so every push is dropped by the channel.
      {:absinthe_phoenix, "~> 2.0 and >= 2.0.6"},
      {:open_api_spex, "~> 3.0"},
      {:ash_state_machine, "~> 0.3"},
      {:ash_archival, "~> 2.0"},
      {:ash_paper_trail, "~> 0.6"},
      # 1.13.2 is the floor: GHSA-j7wg-rpxf-4prp (load_fields skips the actor).
      {:ash_graphql, "~> 1.13 and >= 1.13.2"},
      # 1.9.0 is the floor: GHSA-6f3x-5xr2-7x23 (filters on related routes).
      {:ash_json_api, "~> 1.9"},
      # MCP server for LLM authoring (write-scoped API keys) — see docs/mcp.md.
      {:ash_ai, "~> 1.5"},
      # Provider-agnostic LLM client behind the optional SEO drafting generator
      # (docs/seo.md). Declared directly rather than leaned on as an `ash_ai`
      # transitive: a minor bump there could make it optional and break us.
      {:req_llm, "~> 1.17"},
      # JSON Schema (draft 2020-12) validation of a `:json` custom field's
      # value (#2434). Already in the tree through `req_llm`; declared directly
      # so a bump there cannot drop it. See `KilnCMS.CMS.FieldSchema`.
      {:jsv, "~> 0.26"},
      # 1.5.2 is the floor: GHSA-w5m5-j8c3-86gh (table parameter).
      {:ash_admin, "~> 1.5 and >= 1.5.2"},
      {:sourceror, "~> 1.8", only: [:dev, :test]},
      # `mix kiln.gen.content` and `mix kiln.gen.plugin` are Igniter tasks, and
      # their tests use `Igniter.Test`. Without this dep both generators vanish.
      {:igniter, "~> 0.9", only: [:dev, :test]},
      {:usage_rules, "~> 1.2", only: [:dev], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      # Line coverage (#1314). `mix coveralls.*` wraps `mix test --cover`; the
      # floor and skip list live in coveralls.json, the CI wiring in
      # .github/workflows/ci.yml, the per-directory rollup in
      # `mix kiln.coverage.summary`.
      {:excoveralls, "~> 0.18", only: :test, runtime: false},
      # Dev only, and `mix docs` must be run under MIX_ENV=dev. Under `:test`,
      # `elixirc_paths` also compiles `test/support`, which puts `DataCase`,
      # the `Stub*` doubles and the fixture plugin into the published reference.
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:ash_phoenix, "~> 2.0"},
      {:ash_postgres, "~> 2.0"},
      # 3.43.0 is the floor: GHSA-387c-69m2-f84c and the other 2026-12-26
      # authorization advisories.
      {:ash, "~> 3.43"},
      # The compile-time plugin contract (`Kiln.Plugin`, `Kiln.Block`,
      # `Kiln.FieldType`, …) lives in its own package so a plugin can depend on
      # it without depending on the core, and so ship as a Hex, git or path
      # dependency (#1909; sdk/kiln_plugin/README.md). The core always builds
      # against the copy in this repository. `override: true` is what lets a
      # plugin's own `{:kiln_plugin, "~> 1.0"}` (Hex) converge on this path
      # dependency instead of failing as "diverged" — and it also stops Mix
      # checking that requirement, so `mix kiln.plugins.doctor` checks it.
      {:kiln_plugin, path: "sdk/kiln_plugin", override: true},
      # A plugin compiled as a dependency (#1909), registered in
      # config/test.exs: the suite runs with one, so that path stays tested.
      {:kiln_dep_fixture, path: "sdk/fixtures/dep_plugin", only: :test},
      # Yjs CRDTs on the BEAM (collab-editing prototype — see the spike doc).
      {:y_ex, "~> 0.14"},
      {:phoenix, "~> 1.8.18"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      # 0.23.1 is the floor: 0.23.0 is retired for a SCRAM authentication security issue.
      {:postgrex, ">= 0.23.1"},
      {:phoenix_html, "~> 4.1"},
      {:corsica, "~> 2.1"},
      {:html_sanitize_ex, "~> 1.4"},
      # Reads legacy HTML back into structured prose for the importers (#487):
      # a WordPress body is a blob of HTML, and Portable Text is the only shape
      # this CMS stores. Backed by mochiweb (already here through
      # html_sanitize_ex) rather than a NIF, so it adds no build weight.
      {:floki, "~> 0.38"},
      # Markdown → structured content (`KilnCMS.Markdown`): editor paste, `.md`
      # import, and the `body_markdown` API argument. The PARSER only, and pure
      # Elixir — the one ex_doc already uses, now needed at runtime. Not
      # `earmark`: that package is retired on Hex, carries a stored-XSS advisory
      # in its HTML renderer, and would fail `mix deps.audit`. Its AST is
      # rendered to HTML by `KilnCMS.Markdown` itself, from a closed tag list
      # with every text run and attribute escaped, and the result is sanitized
      # on the way into storage even then — see that module.
      {:earmark_parser, "~> 1.4"},
      # Fire-time syntax highlighting for rich-text code blocks (#503). Each
      # lexer is its own OTP app that registers language names with
      # Makeup.Registry on boot — see KilnCMS.Highlight.
      {:makeup, "~> 1.2"},
      {:makeup_elixir, "~> 1.0"},
      {:makeup_erlang, "~> 1.0"},
      {:makeup_eex, "~> 2.0"},
      # makeup_ts registers both the "js"/"javascript" and "ts"/"typescript"
      # names, so a separate makeup_js would only fight it for the registry.
      {:makeup_ts, "~> 0.2"},
      {:makeup_html, "~> 1.0"},
      {:makeup_json, "~> 1.0"},
      {:makeup_css, "~> 0.2"},
      {:cachex, "~> 4.0"},
      {:image, "~> 1.0"},
      {:ex_aws, "~> 2.8"},
      {:ex_aws_s3, "~> 2.6"},
      {:sweet_xml, "~> 0.7"},
      # Semantic search's STORAGE half: the pgvector column type and its
      # Postgrex extension. Cheap, pure Elixir, and unconditional —
      # `KilnCMS.Repo.installed_extensions/0` requires the `vector` extension
      # whether or not anything embeds, so this is not part of the optional ML
      # stack below (see `ml_deps/0`).
      {:pgvector, "~> 0.3"},
      {:hammer, "~> 7.0"},
      {:remote_ip, "~> 1.2"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      # 1.2.17 is the floor: GHSA-2q9v-377w-w77r (token swap skips on_mount),
      # GHSA-f9gv-6744-g3xg, GHSA-f5hf-p5g8-367m; 1.2.16 was EEF-CVE-2026-144442.
      {:phoenix_live_view, "~> 1.2.17"},
      # Held below 0.1.14: that release needs `fine ~> 0.2.0`, and EXLA 1.0.0's
      # NIF does not compile against fine 0.2 (`try_decode` is not a member of
      # `fine::Decoder<xla::Shape>`) although its own requirement, `~> 0.1`,
      # lets the lock take it. The lock is shared with the KILN_ML build and
      # overlays inherit it, so a test-only bump broke every ML image. Lift the
      # cap with the EXLA bump described above `ml_deps/0`.
      {:lazy_html, ">= 0.1.0 and < 0.1.14", only: :test},
      {:phoenix_live_dashboard, "~> 0.9"},
      {:esbuild, "~> 0.10", runtime: Mix.env() == :dev},
      {:tailwind, "~> 0.5.2", runtime: Mix.env() == :dev},
      {:heroicons,
       github: "tailwindlabs/heroicons",
       tag: "v2.2.0",
       sparse: "optimized",
       app: false,
       compile: false,
       depth: 1},
      {:swoosh, "~> 1.16"},
      # Required by Swoosh.Adapters.SMTP, the production mailer adapter (config/runtime.exs).
      {:gen_smtp, "~> 1.0"},
      {:req, "~> 0.5"},
      # WebAuthn/passkey ceremony verification (#331) — attestation and
      # assertion checks for the first-party passkey strategy.
      {:wax_, "~> 0.7"},
      # QR code SVG for TOTP enrolment (#331) — pure Elixir, no NIF.
      {:eqrcode, "~> 0.2"},
      # Timezone database for event recurrence and ICS (#480). Elixir ships no
      # zone data, so `DateTime.shift_zone/2` errors with `:utc_only_time_zone_database`
      # until one is configured — and recurrence is *wall-clock* by definition:
      # "every Tuesday at 19:00" must stay 19:00 across a DST boundary, which is
      # arithmetic no amount of UTC storage can do.
      #
      # `tz` rather than `tzdata`: tzdata ships a runtime updater that fetches
      # IANA releases over HTTP from a supervised process. In a codebase where
      # every other outbound call is behind an explicit flag and an SSRF-safe
      # path, a dependency that dials out on its own by default is the wrong
      # shape. `tz` compiles the data in; updating it is a dependency bump,
      # which is a decision an operator makes rather than one a background
      # process makes for them.
      {:tz, "~> 0.28"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      # The production consumer for `KilnCMSWeb.Telemetry.metrics/0` (#1362).
      # Started only when KILN_METRICS_ENABLED is on, and served on its own
      # listener rather than the public endpoint — see KilnCMSWeb.Metrics.
      # Peep rather than telemetry_metrics_prometheus_core: it aggregates into
      # fixed-size histograms as events arrive, where the core reporter keeps
      # every distribution sample in ETS until a scrape drains it, so an
      # enabled-but-unscraped node would grow without bound.
      {:peep, "~> 6.0"},
      # Error tracking. No-op unless SENTRY_DSN is set (config/runtime.exs), so
      # dev/test/precommit stay offline. Uses Req (not hackney) for transport to
      # keep the project on a single HTTP client — see KilnCMS.SentryReqClient.
      {:sentry, "~> 14.1"},
      # Distributed tracing (OpenTelemetry). Spans are only exported when
      # OTEL_EXPORTER_OTLP_ENDPOINT is set (config/runtime.exs); otherwise the
      # instrumentation is never attached. See KilnCMS.Application.setup_otel/0
      # and docs/observability.md.
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry, "~> 1.7"},
      {:opentelemetry_exporter, "~> 1.10"},
      {:opentelemetry_phoenix, "~> 2.0"},
      {:opentelemetry_ecto, "~> 1.2"},
      {:opentelemetry_bandit, "~> 0.3"},
      {:opentelemetry_oban, "~> 1.2"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:dns_cluster, "~> 0.3"},
      {:bandit, "~> 1.5"}
    ] ++ ml_deps() ++ KilnCMS.Config.ProjectDeps.deps(__DIR__)
  end

  # The optional ML stack, in the tree only when `KILN_ML` is on (#1321).
  #
  # Semantic search is disabled by default (`config :kiln_cms, KilnCMS.Search,
  # semantic: false`), and these three are 87% of the dependency tree on disk:
  # 773 MB with them, 102 MB without, `deps/exla` alone accounting for 666 MB.
  # A machine that has never built them also downloads a 110 MB prebuilt XLA
  # archive. `only: [:dev, :test]` did NOT avoid any of that: `mix deps.get`
  # fetches every dependency regardless of `:only`, which filters compilation,
  # not the download. The only way to skip the cost is to leave them out of the
  # list.
  #
  # The saving is disk and bandwidth, not wall clock: adding the stack to an
  # otherwise-complete build measured ~46 s on an Apple Silicon laptop. The
  # "~13 min compile, multi-GB RAM" this comment used to carry was stale — see
  # config/ml_flag.exs.
  #
  # Leaving them out is safe for the rest of the build because every module on
  # the semantic path degrades rather than failing to compile — see
  # `KilnCMS.Search.ML`, which is the single compile-time answer to "is this
  # build's ML stack present?" and is what `KilnCMS.Search.Serving`,
  # `KilnCMS.Search.RerankerServing`, both Bumblebee adapters and
  # `KilnCMS.Application`'s serving children branch on.
  #
  # Two things stay true whichever way the flag is set:
  #
  #   * `mix.lock` keeps its entries for all three and their transitives.
  #     `mix deps.get` does not prune the lock of deps that are not in the
  #     current tree (measured), so a lean `deps.get` cannot strip them — and
  #     `mix deps.audit`, which reads the lock alone, still audits EXLA.
  #   * `mix deps.unlock --unused` WOULD strip them, so it runs only on the ML
  #     build. See `aliases/0` and CI's `ml` job.
  #
  # EXLA keeps `only: [:dev, :test]` inside the opt-in: even with `KILN_ML=1`
  # it has no business in a prod release image, whose build host cannot afford
  # the NIF compile. Prod/e2e fall back to Nx.BinaryBackend (see
  # config/config.exs); restore EXLA there via an off-box image build before
  # enabling semantic search in production.
  #
  # `fine` is held at 0.1.x, and with it EXLA at 1.0 and lazy_html below 0.1.14.
  # EXLA 1.0.0 declares `fine ~> 0.1`, which admits fine 0.2.0, but its NIF does
  # not compile against it (`'try_decode' is not a member of
  # 'fine::Decoder<xla::Shape>'`, #2213). EXLA 1.1.0 needs fine 0.2 and builds
  # with clang (macOS), but its `xla` 0.11 headers do not compile with GCC
  # (`no declaration matches 'tsl::Future<T>::Flatten() const &'` in
  # `xla/tsl/concurrency/future.h`), which CI, the release image and every
  # overlay deploy use. Move all three together once an EXLA/xla release
  # builds with GCC. `image` 1.0 accepts Nx 1.x and no longer depends on EXLA,
  # so Nx and EXLA need no `override:`.
  defp ml_deps do
    if ml?() do
      [
        {:bumblebee, "~> 0.8"},
        {:nx, "~> 1.0"},
        {:exla, "~> 1.0", only: [:dev, :test]},
        {:fine, "~> 0.1.0"}
      ]
    else
      []
    end
  end

  defp ml?, do: KilnCMS.Config.MLFlag.enabled?()

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      # `kiln.ml.note` last: one line saying whether this build has the optional
      # ML stack and how to change that (#1321). It reads what actually
      # compiled (`KilnCMS.Search.ML.available?/0`) rather than the env var, so
      # it cannot disagree with the build it is describing.
      #
      # A trailing task after `run priv/repo/seeds.exs` does run — measured, and
      # not in tension with the `e2e.setup` note below: what that one records is
      # that the VM is torn down when the *chain* ends, which a `phx.server`
      # needs to outlive. A task that prints a line and returns does not.
      setup: [
        &refuse_a_spaced_checkout/1,
        &lift_httpc_header_limit/1,
        "deps.get",
        "ash.setup",
        "assets.setup",
        "assets.build",
        "run priv/repo/seeds.exs",
        "kiln.ml.note"
      ],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ash.setup --quiet", "test"],
      # Browser E2E (MIX_ENV=e2e). `e2e.setup` builds assets and prepares the DB
      # + demo seeds; the server itself is then started in a *separate* VM with
      # `PHX_SERVER=true mix phx.server` (see e2e/playwright.config.js). It can't
      # be one alias: `mix run seeds.exs` halts the VM, so a trailing
      # `phx.server` in the same chain would never run.
      "e2e.setup": [
        "assets.setup",
        "assets.build",
        "ash.setup --quiet",
        "run priv/repo/seeds.exs"
      ],
      "e2e.reset": ["ecto.drop --quiet", "e2e.setup"],
      # `deps.compile` is where y_ex, lazy_html and vix fetch their precompiled
      # NIFs, so a bare `mix deps.compile` gets the httpc patch too (see
      # `lift_httpc_header_limit/1`). An alias may run the task it shadows.
      "deps.compile": [&lift_httpc_header_limit/1, "deps.compile"],
      "assets.setup": [
        &lift_httpc_header_limit/1,
        "tailwind.install --if-missing",
        &resign_tailwind_on_macos/1,
        "esbuild.install --if-missing",
        "cmd --cd assets npm install"
      ],
      "assets.build": [
        "compile",
        "tailwind kiln_cms",
        "esbuild kiln_cms",
        "esbuild kiln_challenge_embed",
        "esbuild kiln_public"
      ],
      "assets.deploy": [
        "tailwind kiln_cms --minify",
        "esbuild kiln_cms --minify",
        "esbuild kiln_challenge_embed --minify",
        "esbuild kiln_public --minify",
        "phx.digest"
      ],
      precommit:
        ["compile --warnings-as-errors"] ++
          unlock_unused_step() ++
          [
            "format --check-formatted",
            "credo --strict",
            "sobelow --config",
            "deps.audit",
            # Both audits, because they read different databases. mix_audit
            # reads mirego's mirror, hex.audit reads the advisories Hex itself
            # serves; on 2026-09-18 the mirror knew none of the 89 advisories
            # (six CRITICAL, in ash_authentication) that hex.audit listed
            # against v0.9.0's lock. Advisories with no fixed release are
            # acknowledged in this file's `:hex` project config, not skipped.
            #
            # Shelled out to a fresh Mix process: `hex.audit` lives in the Hex
            # archive, and the `compile`/`format` steps above prune the code path
            # so the task can no longer be found in this process ("The task
            # hex.audit could not be found"), though it runs fine alone.
            "cmd mix hex.audit",
            "kiln.plugins.doctor",
            # Cheap, and says in a second what CI's `image` job takes a full
            # dependency compile to discover: a Dockerfile pin that can't satisfy
            # this file's `elixir:` requirement (#600).
            "kiln.toolchain.check",
            # An `authorize?: false` anywhere in `lib/` with no comment saying why
            # it is safe, and no allowance in the task's shrinking backlog (#1309,
            # #1402). Cheap, and the reason belongs next to the bypass.
            "kiln.authz.check",
            # An Unreleased entry over three lines, or one with nowhere to link
            # (#1325). Read-only; `--condense` is the half that rewrites the file
            # and it is a release step, not a precommit one.
            "kiln.changelog --check",
            # Catches untranslated/fuzzy msgstrs locally. Read-only, so `precommit`
            # keeps its non-destructive contract — the *drift* half of the gate
            # still lives in CI only, because `gettext.extract --merge` rewrites
            # priv/gettext. Run that yourself before pushing.
            "kiln.gettext.check",
            "test"
          ]
    ]
  end

  # `deps.unlock --unused` DELETES every lock entry for a dep that is not in the
  # current tree — and without `KILN_ML` on, Bumblebee/Nx/EXLA and their eleven
  # transitives are not in the tree (#1321). Running it on a lean build would
  # silently strip them from `mix.lock`, which is both a large unrelated diff
  # and a loss of the versions `mix deps.audit` reads. So the lean build skips
  # it, and the ML build runs it — CI's `ml` job is the gate that runs the
  # read-only `--check-unused` half on the full tree.
  #
  # Thirteen lock entries hang on this: bumblebee, nx and exla, plus axon,
  # complex, nx_image, nx_signal, polaris, safetensors,
  # tokenizers, unpickler, unzip and xla.
  defp unlock_unused_step do
    if ml?(), do: ["deps.unlock --unused"], else: []
  end

  # `assets.setup`'s step after `tailwind.install`. The macOS tailwind binary is
  # a Bun executable whose ad-hoc linker signature does not cover the payload
  # Bun appends after linking, so `codesign --verify` fails for every release
  # (4.3.0 to 4.3.3 checked). macOS 27.2 SIGKILLs some of them at launch: 4.3.0
  # exits 137 with no output, even for `--help`, and `mix assets.build` fails
  # with "`mix tailwind kiln_cms` exited with 137". Which versions it kills
  # depends on the kernel's page checks, not on anything a version pin settles.
  # An ad-hoc re-sign makes the signature valid. It runs on macOS only, and only
  # while verification fails, so a re-signed binary is left alone; a missing
  # binary or `codesign` skips it, and a failed re-sign is a warning.
  defp resign_tailwind_on_macos(_args) do
    bin = Tailwind.bin_path()

    with {:unix, :darwin} <- :os.type(),
         true <- File.exists?(bin),
         codesign when is_binary(codesign) <- System.find_executable("codesign"),
         {_, status} when status != 0 <-
           System.cmd(codesign, ["--verify", bin], stderr_to_stdout: true) do
      case System.cmd(codesign, ["--force", "--sign", "-", bin], stderr_to_stdout: true) do
        {_, 0} ->
          Mix.shell().info("Re-signed #{Path.relative_to_cwd(bin)} ad hoc (invalid signature)")

        {out, _} ->
          Mix.shell().info([:yellow, "Could not re-sign #{bin}: ", out])
      end
    end

    :ok
  end

  # `mix setup`'s first step (#1321). One dependency cannot build under a path
  # that contains a space: picosat_elixir, Ash's policy SAT solver. Its Makefile
  # (0.2.3, the latest release) uses absolute paths as make targets, and make
  # splits a target at the space. The failure then comes hundreds of lines into
  # the dependency compile, as elixir_make's "You need to have gcc and make
  # installed", which is wrong. Every other native dep builds there:
  # bcrypt_elixir keeps absolute paths out of its targets and quotes them in its
  # recipes, and vix and y_ex download precompiled NIFs.
  #
  # The fix is bitwalker/picosat_elixir#14, which is not released yet. Once a
  # release carries it, bump the dep and delete this step.
  defp refuse_a_spaced_checkout(_args) do
    spaced =
      Enum.filter([Mix.Project.deps_path(), Mix.Project.build_path()], &String.contains?(&1, " "))

    if spaced != [] do
      Mix.raise("""
      This checkout is under a path that contains a space:

          #{Enum.join(spaced, "\n    ")}

      picosat_elixir (Ash's policy SAT solver) cannot compile there. Its Makefile \
      uses absolute paths as make targets, and make splits them at the space. The \
      compile would fail later with a message about gcc and make, which is not the \
      cause. Clone the repo to a path without a space, then run `mix setup` again.

      Upstream fix, not yet released: https://github.com/bitwalker/picosat_elixir/pull/14
      """)
    end
  end

  # `mix setup`'s second step, and the first of `assets.setup` and
  # `deps.compile`. OTP 29.1.1 (inets 9.8) defaults `:httpc`'s
  # `max_header_size` to 10240 bytes, settable per request only, and GitHub's
  # release-download redirects have sent ~10.7 KB of headers (on 2026-10-24;
  # they vary, and were 5.4 KB later that day). tailwind,
  # rustler_precompiled (y_ex) and elixir_make (lazy_html, vix) fetch through
  # `:httpc` without the option and fail with `{:header_too_long, {:max, 10240}}`.
  #
  # The Docker builder and CI patch their throwaway OTP with
  # rel/docker/httpc_header_limit.escript (#2062, #2063). Here the same escript
  # writes its beam to `_build/httpc_patch/<stock beam md5>/` instead, and this
  # step loads it into the running Mix VM only: the developer's OTP install is
  # never written to, and nothing outside this Mix command sees the patch. A
  # release copies inets from the OTP install, so it ships stock `httpc`.
  #
  # An OTP without the 10240 default (29.0 and older, or a release that fixes
  # it) makes the escript find nothing to patch, and this step does nothing.
  # Any other failure is a warning, not a stop: the downloads may not be needed.
  # Delete this step, the aliases above and the escript once tailwind,
  # rustler_precompiled and elixir_make pass `max_header_size` themselves.
  defp lift_httpc_header_limit(_args) do
    with stock when is_list(stock) <- :code.where_is_file(~c"httpc.beam"),
         dir = httpc_patch_dir(stock),
         :ok <- build_httpc_patch(dir) do
      :code.purge(:httpc)
      {:module, :httpc} = :code.load_abs(String.to_charlist(Path.join(dir, "httpc")))
    end

    :ok
  end

  defp httpc_patch_dir(stock) do
    digest = stock |> File.read!() |> :erlang.md5() |> Base.encode16(case: :lower)
    Path.join([Path.dirname(Mix.Project.build_path()), "httpc_patch", digest])
  end

  defp build_httpc_patch(dir) do
    if File.exists?(Path.join(dir, "httpc.beam")) do
      :ok
    else
      File.mkdir_p!(dir)
      escript = Path.join([:code.root_dir(), "bin", "escript"])
      script = Path.join(__DIR__, "rel/docker/httpc_header_limit.escript")

      case System.cmd(escript, [script], env: [{"OUT", dir}], stderr_to_stdout: true) do
        {_, 0} ->
          :ok

        {out, _} ->
          File.rm_rf!(dir)

          if not String.contains?(out, "found 0") do
            Mix.shell().info([:yellow, "Left :httpc's header limit as it is: ", out])
          end

          :skip
      end
    end
  end
end
