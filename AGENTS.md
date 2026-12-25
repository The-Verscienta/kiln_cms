This is a web application written using the Phoenix web framework.

## Project guidelines

- Use `mix precommit` alias when you are done with all changes and fix any pending issues
- Use the already included and available `:req` (`Req`) library for HTTP requests, **avoid** `:httpoison`, `:tesla`, and `:httpc`. Req is included by default and is the preferred HTTP client for Phoenix apps

### KilnCMS conventions

- **The architecture is already decided — read `KilnCMS_Project_Plan.md` (decisions D1–D8) before adding infrastructure.** Real-time uses native `Phoenix.PubSub` (no Redis/Dragonfly on the hot path); content blocks are **embedded** Ash resources (D3 — one JSON tree per resource, *not* a `blocks` table); the stack is Postgres-centric. Don't pull in Redis/Dragonfly/Meilisearch/Beacon without a measured, documented need.
- **Ash is the modeling layer — never hand-write migrations or Ecto schemas.** Edit the resource, then run `mix ash.codegen <descriptive_name>` to generate the migration + resource snapshot, then `mix ash.migrate` (`mix ash.setup` to bootstrap). Don't hand-edit files under `priv/repo/migrations` or `priv/resource_snapshots`. Schema changes are expand/contract across releases (`docs/releasing.md`, "Migrations: expand, migrate, contract"): a new migration may not drop, rename, retype or tighten to `NOT NULL` anything the previous release reads; `mix kiln.migrations.check` enforces it in CI.
- **The `kiln_reporting_v1` SQL views are a public, additive-only contract** (`docs/reporting.md`, `docs/decisions/0015-*`). A migration that removes, renames or retypes a column they read must drop both views of the pair first and recreate them; `mix kiln.migrations.check` enforces it and `kiln:contract-ok` does not excuse it.
- **Every domain action gets a code interface.** Add `define :name, action: :name` on the domain (`CMS`/`Accounts`) and call `Domain.name!(...)` — never `Ash.create!/read!` in app code, seeds, or tests. Use the generated `can_*?/2` helpers for authorization-driven UI.
- **Authorization is mandatory on every resource.** Domain/content resources use `Ash.Policy.Authorizer` with the `:admin`/`:editor`/`:viewer` role model: published content is world-readable, unpublished is editor-only, hard-deletes are admin-only, admins bypass. A new resource without policies is a bug.
- **No DaisyUI** — build custom Tailwind/HEEx components. DaisyUI itself is gone; what survives is its class *naming* (`btn`, `badge`, …) in a small self-owned kit in `assets/css/app.css` — see `docs/design-language.md`. The sign-in screens use Kiln's own `KilnCMSWeb.AuthOverrides`.
- **When a choice is open, default to the most complete and most secure option.**
  - Complete: every surface the change touches (console, JSON:API, GraphQL, MCP, docs), its edge cases, tests and upgrade path. If that is too big for one PR, split it and file the rest; don't drop it.
  - Secure: fail closed, grant the least access, reveal the least, and keep data rather than delete it. If the two pull apart, security wins.
  - This covers the task at hand. It isn't permission for unrelated features or for infrastructure the project plan rules out, and decisions that belong to the owner still go to the owner. If you choose less, say so and why.

### Environment / toolchain

- `mix` lives at `/opt/homebrew/bin` — make sure it's on `PATH` (`export PATH="/opt/homebrew/bin:$PATH"`).
- The checkout's path must not contain a space. `picosat_elixir` (Ash's policy SAT solver) is the one dep that cannot compile there: its Makefile uses absolute paths as make targets, and make splits them at the space. The error blames a missing gcc/make, which is wrong. `mix setup` refuses such a path up front. The fix is [bitwalker/picosat_elixir#14](https://github.com/bitwalker/picosat_elixir/pull/14), not yet released. Every other native dep (bcrypt_elixir, vix/libvips, y_ex) builds under a spaced path.
- Keep the `igniter` dep: `mix kiln.gen.content` and `mix kiln.gen.plugin` are Igniter tasks, and their tests use `Igniter.Test`. Removing it does not crash the compiler.
- **The ML stack is opt-in (`KILN_ML=1`).** Bumblebee/Nx/EXLA are left out of the dependency tree unless `KILN_ML` is on — `deps/exla` is 666 MB of a 773 MB tree (102 MB without it), for a semantic search that ships disabled. A default build is therefore a *lean* build: `KilnCMS.Search.ML.available?/0` is false, the Bumblebee adapters return `{:error, %KilnCMS.Search.ML.NotCompiledError{}}`, and search falls back to its keyword legs. Touching anything on the semantic path (`lib/kiln_cms/search/serving.ex`, `reranker_serving.ex`, either `.../bumblebee.ex` adapter, `KilnCMS.Application`'s serving children) means editing **two compiled shapes** — branch in the module body, never at runtime; `available?/0` is a compile-time constant and Elixir's type checker rejects a runtime `if` on it. To work on that path for real: `KILN_ML=1 mix deps.get && KILN_ML=1 mix compile`, and keep the variable exported.
- **Node.js is required for assets** — the editor bundles JS deps (TipTap) from `assets/node_modules`. Run `npm install` in `assets/` (or `mix setup`) after pulling JS dep changes; `assets/package-lock.json` is committed, `node_modules` is gitignored.

### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- The `MyAppWeb.Layouts` module is aliased in the `my_app_web.ex` file, so you can use it without needing to alias it again
- Anytime you run into errors with no `current_scope` assign:
  - You failed to follow the Authenticated Routes guidelines, or you failed to pass `current_scope` to `<Layouts.app>`
  - **Always** fix the `current_scope` error by moving your routes to the proper `live_session` and ensure you pass `current_scope` as needed
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` imports an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

### JS and CSS guidelines

- **Use Tailwind CSS classes and custom CSS rules** to create polished, responsive, and visually stunning interfaces.
- Tailwindcss v4 **no longer needs a tailwind.config.js** and uses a new import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../css";
      @source "../js";
      @source "../../lib/my_app_web";

- **Always use and maintain this import syntax** in the app.css file for projects generated with `phx.new`
- **Never** use `@apply` when writing raw css
- **Always** manually write your own tailwind-based components instead of using daisyUI for a unique, world-class design
- Out of the box **only the app.js, public.js (signed-out content pages) and app.css bundles are supported**
  - `public.js` stays free of LiveView, the Phoenix socket and console code: it is what delivered pages load instead of app.js, and `mix kiln.assets.budget` fails a build that pulls any of them in. See `docs/frontend-assets.md`, "Which script a page loads"
  - You cannot reference an external vendor'd script `src` or link `href` in the layouts
  - You must import the vendor deps into app.js and app.css to use them
  - **Never write inline <script>custom js</script> tags within templates**
- For questions about HTML, CSS, or browser APIs (`<dialog>`, the Popover API, anchor positioning, container queries, Core Web Vitals, Baseline support), [Modern Web Guidance](https://developer.chrome.com/docs/modern-web-guidance) is a useful reference. Where it disagrees with this repo, the repo wins:
  - LiveView owns the DOM, and a patch removes attributes and classes set on the client. Open and close native `dialog`/popover state through `JS` commands or `liveSocket.js()`, not by setting `open` directly.
  - Sign-in and passkeys go through ash_authentication and `KilnCMSWeb.AuthOverrides`. Never hand-roll a WebAuthn flow.
  - Components follow `docs/design-language.md`.
- **If you install the Modern Web Guidance CLI or skills, set `DISABLE_TELEMETRY=1` first.** By default its `search` command sends each query it gets to Google, along with the guide IDs it retrieves and which agent made the call. The install command also reports itself. Put `export DISABLE_TELEMETRY=1` in `~/.zshenv` (zsh reads it in non-interactive shells too) or in your shell's equivalent, then restart any shells and agent sessions that are already running.

### UI/UX & design guidelines

- **Produce world-class UI designs** with a focus on usability, aesthetics, and modern design principles
- Implement **subtle micro-interactions** (e.g., button hover effects, and smooth transitions)
- Ensure **clean typography, spacing, and layout balance** for a refined, premium look
- Focus on **delightful details** like hover effects, loading states, and smooth page transitions


<!-- usage-rules-start -->
<!-- usage-rules-header -->
# Usage Rules

**IMPORTANT**: Consult these usage rules early and often when working with the packages listed below.
Before attempting to use any of these packages or to discover if you should use them, review their
usage rules to understand the correct patterns, conventions, and best practices.
<!-- usage-rules-header-end -->

<!-- ash_authentication-start -->
## ash_authentication usage
_Authentication extension for the Ash Framework._

[ash_authentication usage rules](deps/ash_authentication/usage-rules.md)
<!-- ash_authentication-end -->
<!-- ash_json_api-start -->
## ash_json_api usage
_The JSON:API extension for the Ash Framework._

[ash_json_api usage rules](deps/ash_json_api/usage-rules.md)
<!-- ash_json_api-end -->
<!-- ash_postgres-start -->
## ash_postgres usage
_The PostgreSQL data layer for Ash Framework_

[ash_postgres usage rules](deps/ash_postgres/usage-rules.md)
<!-- ash_postgres-end -->
<!-- ash_postgres:advanced_features-start -->
## ash_postgres:advanced_features usage
[ash_postgres:advanced_features usage rules](deps/ash_postgres/usage-rules/advanced_features.md)
<!-- ash_postgres:advanced_features-end -->
<!-- ash_postgres:best_practices-start -->
## ash_postgres:best_practices usage
[ash_postgres:best_practices usage rules](deps/ash_postgres/usage-rules/best_practices.md)
<!-- ash_postgres:best_practices-end -->
<!-- ash_postgres:check_constraints-start -->
## ash_postgres:check_constraints usage
[ash_postgres:check_constraints usage rules](deps/ash_postgres/usage-rules/check_constraints.md)
<!-- ash_postgres:check_constraints-end -->
<!-- ash_postgres:configuration-start -->
## ash_postgres:configuration usage
[ash_postgres:configuration usage rules](deps/ash_postgres/usage-rules/configuration.md)
<!-- ash_postgres:configuration-end -->
<!-- ash_postgres:custom_indexes-start -->
## ash_postgres:custom_indexes usage
[ash_postgres:custom_indexes usage rules](deps/ash_postgres/usage-rules/custom_indexes.md)
<!-- ash_postgres:custom_indexes-end -->
<!-- ash_postgres:custom_sql_statements-start -->
## ash_postgres:custom_sql_statements usage
[ash_postgres:custom_sql_statements usage rules](deps/ash_postgres/usage-rules/custom_sql_statements.md)
<!-- ash_postgres:custom_sql_statements-end -->
<!-- ash_postgres:foreign_keys-start -->
## ash_postgres:foreign_keys usage
[ash_postgres:foreign_keys usage rules](deps/ash_postgres/usage-rules/foreign_keys.md)
<!-- ash_postgres:foreign_keys-end -->
<!-- ash_postgres:migrations-start -->
## ash_postgres:migrations usage
[ash_postgres:migrations usage rules](deps/ash_postgres/usage-rules/migrations.md)
<!-- ash_postgres:migrations-end -->
<!-- ash_postgres:multitenancy-start -->
## ash_postgres:multitenancy usage
[ash_postgres:multitenancy usage rules](deps/ash_postgres/usage-rules/multitenancy.md)
<!-- ash_postgres:multitenancy-end -->
<!-- igniter-start -->
## igniter usage
_A code generation and project patching framework_

[igniter usage rules](deps/igniter/usage-rules.md)
<!-- igniter-end -->
<!-- ash_oban-start -->
## ash_oban usage
_The extension for integrating Ash resources with Oban._

[ash_oban usage rules](deps/ash_oban/usage-rules.md)
<!-- ash_oban-end -->
<!-- ash_oban:best_practices-start -->
## ash_oban:best_practices usage
[ash_oban:best_practices usage rules](deps/ash_oban/usage-rules/best_practices.md)
<!-- ash_oban:best_practices-end -->
<!-- ash_oban:debugging_and_error_handling-start -->
## ash_oban:debugging_and_error_handling usage
[ash_oban:debugging_and_error_handling usage rules](deps/ash_oban/usage-rules/debugging_and_error_handling.md)
<!-- ash_oban:debugging_and_error_handling-end -->
<!-- ash_oban:defining_triggers-start -->
## ash_oban:defining_triggers usage
[ash_oban:defining_triggers usage rules](deps/ash_oban/usage-rules/defining_triggers.md)
<!-- ash_oban:defining_triggers-end -->
<!-- ash_oban:multi_tenancy_support-start -->
## ash_oban:multi_tenancy_support usage
[ash_oban:multi_tenancy_support usage rules](deps/ash_oban/usage-rules/multi_tenancy_support.md)
<!-- ash_oban:multi_tenancy_support-end -->
<!-- ash_oban:scheduled_actions-start -->
## ash_oban:scheduled_actions usage
[ash_oban:scheduled_actions usage rules](deps/ash_oban/usage-rules/scheduled_actions.md)
<!-- ash_oban:scheduled_actions-end -->
<!-- ash_oban:setting_up_ash_oban-start -->
## ash_oban:setting_up_ash_oban usage
[ash_oban:setting_up_ash_oban usage rules](deps/ash_oban/usage-rules/setting_up_ash_oban.md)
<!-- ash_oban:setting_up_ash_oban-end -->
<!-- ash_oban:triggering_jobs_programmatically-start -->
## ash_oban:triggering_jobs_programmatically usage
[ash_oban:triggering_jobs_programmatically usage rules](deps/ash_oban/usage-rules/triggering_jobs_programmatically.md)
<!-- ash_oban:triggering_jobs_programmatically-end -->
<!-- ash_oban:working_with_actors-start -->
## ash_oban:working_with_actors usage
[ash_oban:working_with_actors usage rules](deps/ash_oban/usage-rules/working_with_actors.md)
<!-- ash_oban:working_with_actors-end -->
<!-- phoenix:ecto-start -->
## phoenix:ecto usage
[phoenix:ecto usage rules](deps/phoenix/usage-rules/ecto.md)
<!-- phoenix:ecto-end -->
<!-- phoenix:elixir-start -->
## phoenix:elixir usage
[phoenix:elixir usage rules](deps/phoenix/usage-rules/elixir.md)
<!-- phoenix:elixir-end -->
<!-- phoenix:html-start -->
## phoenix:html usage
[phoenix:html usage rules](deps/phoenix/usage-rules/html.md)
<!-- phoenix:html-end -->
<!-- phoenix:liveview-start -->
## phoenix:liveview usage
[phoenix:liveview usage rules](deps/phoenix/usage-rules/liveview.md)
<!-- phoenix:liveview-end -->
<!-- phoenix:phoenix-start -->
## phoenix:phoenix usage
[phoenix:phoenix usage rules](deps/phoenix/usage-rules/phoenix.md)
<!-- phoenix:phoenix-end -->
<!-- usage_rules-start -->
## usage_rules usage
_A dev tool for Elixir projects to gather LLM usage rules from dependencies_

[usage_rules usage rules](deps/usage_rules/usage-rules.md)
<!-- usage_rules-end -->
<!-- usage_rules:elixir-start -->
## usage_rules:elixir usage
[usage_rules:elixir usage rules](deps/usage_rules/usage-rules/elixir.md)
<!-- usage_rules:elixir-end -->
<!-- usage_rules:otp-start -->
## usage_rules:otp usage
[usage_rules:otp usage rules](deps/usage_rules/usage-rules/otp.md)
<!-- usage_rules:otp-end -->
<!-- ash_graphql-start -->
## ash_graphql usage
_The extension for building GraphQL APIs with Ash_

[ash_graphql usage rules](deps/ash_graphql/usage-rules.md)
<!-- ash_graphql-end -->
<!-- ash_graphql:custom_types-start -->
## ash_graphql:custom_types usage
[ash_graphql:custom_types usage rules](deps/ash_graphql/usage-rules/custom_types.md)
<!-- ash_graphql:custom_types-end -->
<!-- ash_graphql:domain_configuration-start -->
## ash_graphql:domain_configuration usage
[ash_graphql:domain_configuration usage rules](deps/ash_graphql/usage-rules/domain_configuration.md)
<!-- ash_graphql:domain_configuration-end -->
<!-- ash_graphql:resource_configuration-start -->
## ash_graphql:resource_configuration usage
[ash_graphql:resource_configuration usage rules](deps/ash_graphql/usage-rules/resource_configuration.md)
<!-- ash_graphql:resource_configuration-end -->
<!-- ash_phoenix-start -->
## ash_phoenix usage
_Utilities for integrating Ash and Phoenix_

[ash_phoenix usage rules](deps/ash_phoenix/usage-rules.md)
<!-- ash_phoenix-end -->
<!-- ash_phoenix:best_practices-start -->
## ash_phoenix:best_practices usage
[ash_phoenix:best_practices usage rules](deps/ash_phoenix/usage-rules/best_practices.md)
<!-- ash_phoenix:best_practices-end -->
<!-- ash_phoenix:debugging_form_submissions-start -->
## ash_phoenix:debugging_form_submissions usage
[ash_phoenix:debugging_form_submissions usage rules](deps/ash_phoenix/usage-rules/debugging_form_submissions.md)
<!-- ash_phoenix:debugging_form_submissions-end -->
<!-- ash_phoenix:error_handling-start -->
## ash_phoenix:error_handling usage
[ash_phoenix:error_handling usage rules](deps/ash_phoenix/usage-rules/error_handling.md)
<!-- ash_phoenix:error_handling-end -->
<!-- ash_phoenix:form_integration-start -->
## ash_phoenix:form_integration usage
[ash_phoenix:form_integration usage rules](deps/ash_phoenix/usage-rules/form_integration.md)
<!-- ash_phoenix:form_integration-end -->
<!-- ash_phoenix:nested_forms-start -->
## ash_phoenix:nested_forms usage
[ash_phoenix:nested_forms usage rules](deps/ash_phoenix/usage-rules/nested_forms.md)
<!-- ash_phoenix:nested_forms-end -->
<!-- ash_phoenix:union_forms-start -->
## ash_phoenix:union_forms usage
[ash_phoenix:union_forms usage rules](deps/ash_phoenix/usage-rules/union_forms.md)
<!-- ash_phoenix:union_forms-end -->
<!-- ash-start -->
## ash usage
_A declarative, extensible framework for building Elixir applications._

[ash usage rules](deps/ash/usage-rules.md)
<!-- ash-end -->
<!-- ash:actions-start -->
## ash:actions usage
[ash:actions usage rules](deps/ash/usage-rules/actions.md)
<!-- ash:actions-end -->
<!-- ash:aggregates-start -->
## ash:aggregates usage
[ash:aggregates usage rules](deps/ash/usage-rules/aggregates.md)
<!-- ash:aggregates-end -->
<!-- ash:authorization-start -->
## ash:authorization usage
[ash:authorization usage rules](deps/ash/usage-rules/authorization.md)
<!-- ash:authorization-end -->
<!-- ash:calculations-start -->
## ash:calculations usage
[ash:calculations usage rules](deps/ash/usage-rules/calculations.md)
<!-- ash:calculations-end -->
<!-- ash:code_interfaces-start -->
## ash:code_interfaces usage
[ash:code_interfaces usage rules](deps/ash/usage-rules/code_interfaces.md)
<!-- ash:code_interfaces-end -->
<!-- ash:code_structure-start -->
## ash:code_structure usage
[ash:code_structure usage rules](deps/ash/usage-rules/code_structure.md)
<!-- ash:code_structure-end -->
<!-- ash:data_layers-start -->
## ash:data_layers usage
[ash:data_layers usage rules](deps/ash/usage-rules/data_layers.md)
<!-- ash:data_layers-end -->
<!-- ash:exist_expressions-start -->
## ash:exist_expressions usage
[ash:exist_expressions usage rules](deps/ash/usage-rules/exist_expressions.md)
<!-- ash:exist_expressions-end -->
<!-- ash:generating_code-start -->
## ash:generating_code usage
[ash:generating_code usage rules](deps/ash/usage-rules/generating_code.md)
<!-- ash:generating_code-end -->
<!-- ash:migrations-start -->
## ash:migrations usage
[ash:migrations usage rules](deps/ash/usage-rules/migrations.md)
<!-- ash:migrations-end -->
<!-- ash:query_filter-start -->
## ash:query_filter usage
[ash:query_filter usage rules](deps/ash/usage-rules/query_filter.md)
<!-- ash:query_filter-end -->
<!-- ash:querying_data-start -->
## ash:querying_data usage
[ash:querying_data usage rules](deps/ash/usage-rules/querying_data.md)
<!-- ash:querying_data-end -->
<!-- ash:relationships-start -->
## ash:relationships usage
[ash:relationships usage rules](deps/ash/usage-rules/relationships.md)
<!-- ash:relationships-end -->
<!-- ash:testing-start -->
## ash:testing usage
[ash:testing usage rules](deps/ash/usage-rules/testing.md)
<!-- ash:testing-end -->
<!-- usage-rules-end -->
