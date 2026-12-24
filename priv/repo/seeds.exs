# Script for populating the database. Run with:
#
#     mix run priv/repo/seeds.exs
#
# Also invoked automatically by the `setup` and `ecto.setup` mix aliases.
#
# The script is **idempotent** — it looks up records by their natural key
# (email / slug) and only creates what is missing, so it is safe to re-run.
#
# Credentials default to dev-only values and can be overridden with the
# ADMIN_EMAIL / ADMIN_PASSWORD / EDITOR_EMAIL / EDITOR_PASSWORD env vars.
#
# Per the Ash usage rules, all data access goes through the domain code
# interfaces (`Accounts.*` / `CMS.*`) rather than raw `Ash.create!/read!`.

# Refuse production unless the operator opts in *and* overrides the published
# demo passwords. `mix ecto.setup` against a production DATABASE_URL must not
# create admin@kiln.test / kilnadmin123. First-admin for a real deploy is
# `/setup` (`KilnCMS.Accounts.Bootstrap`).
if Mix.env() == :prod do
  unless System.get_env("ALLOW_PROD_SEEDS") == "confirm" do
    Mix.raise("""
    Refusing to seed in :prod.

    Use /setup for the first admin on a production database, or set
    ALLOW_PROD_SEEDS=confirm together with non-default ADMIN_PASSWORD and
    EDITOR_PASSWORD if you deliberately want this script against a prod DB.
    """)
  end
end

alias KilnCMS.Accounts
alias KilnCMS.Accounts.Bootstrap
alias KilnCMS.Accounts.SeededAccount
alias KilnCMS.Accounts.User

alias KilnCMS.CMS

# --- Users -----------------------------------------------------------------

# Roles can't be set through `register_with_password` (it always defaults to
# :viewer so self-registration can't escalate), and we want the demo accounts
# pre-confirmed, so seed them directly via Ash.Seed.
#
# A display name as well, for the DEMO accounts only: `@mentions` in editorial
# comments resolve against the member's normalised NAME
# (`KilnCMS.CMS.Mentions`), so a nameless user cannot be mentioned at all —
# which made the mention journey undrivable against a seeded database
# (#1314). An existing nameless demo user (a database seeded before this was
# added) is backfilled rather than left as is, so re-running the seeds
# converges on the same state a fresh one gets. `name` is nil whenever the
# email was overridden: ADMIN_EMAIL is also how an operator bootstraps a REAL
# admin (README), and that account's name is theirs to set — it is the byline
# on everything they publish, and this script must stay safe to re-run.
#
# `audited?`: on an instance that already has an admin, a new account is raised
# to its role on the record (`KilnCMS.Accounts.SeededAccount`, #3320), so the
# security log shows it and the admins are alerted. On a fresh database the role
# is written straight in, as `/setup` does: there is nobody to tell yet.
#
# An account that exists is never promoted or demoted: the line printed is the
# role it has, not the one asked for.
seed_user = fn email, password, role, name, audited? ->
  case Accounts.get_user_by_email(email, not_found_error?: false, authorize?: false) do
    {:ok, nil} ->
      attrs = %{
        email: email,
        name: name,
        hashed_password: Bcrypt.hash_pwd_salt(password),
        confirmed_at: DateTime.utc_now()
      }

      user =
        if audited?,
          do: SeededAccount.create!(attrs, role),
          else: Ash.Seed.seed!(User, Map.put(attrs, :role, role))

      IO.puts("  created #{role} user: #{email}")
      user

    {:ok, user} ->
      IO.puts("  #{user.role} user already exists: #{email}")

      cond do
        user.role == role ->
          :ok

        # Nobody can open Accounts yet, and `/setup` is open until someone can.
        role == :admin and not audited? ->
          IO.puts(
            "    left as it is, not made admin: there is no admin yet, so create one at /setup with another email address"
          )

        true ->
          IO.puts(
            "    left as it is, not made #{role}: an admin can change its role under Accounts (/editor/accounts)"
          )
      end

      if user.name in [nil, ""] and is_binary(name) do
        IO.puts("    adding display name")
        Ash.Seed.update!(user, %{name: name})
      else
        user
      end
  end
end

admin_email = System.get_env("ADMIN_EMAIL", "admin@kiln.test")
admin_password = System.get_env("ADMIN_PASSWORD", "kilnadmin123")
editor_email = System.get_env("EDITOR_EMAIL", "editor@kiln.test")
editor_password = System.get_env("EDITOR_PASSWORD", "kilneditor123")

if Mix.env() == :prod do
  defaults = [{"kilnadmin123", admin_password}, {"kilneditor123", editor_password}]

  if Enum.any?(defaults, fn {default, actual} -> actual == default end) do
    Mix.raise("""
    Refusing to seed production with the published demo passwords.

    Set ADMIN_PASSWORD and EDITOR_PASSWORD to non-default values when
    ALLOW_PROD_SEEDS=confirm is set.
    """)
  end
end

# Only the stock demo addresses get a demo name — see `seed_user` above.
demo_name = fn email, default_email, name -> if email == default_email, do: name end

IO.puts("Seeding users…")

# Asked once, before the first account: this run's own admin must not make its
# editor look like one added to an instance already in use. Below both `:prod`
# guards, which must refuse before any database call.
audited? = Bootstrap.bootstrapped?()

admin =
  seed_user.(
    admin_email,
    admin_password,
    :admin,
    demo_name.(admin_email, "admin@kiln.test", "Demo Admin"),
    audited?
  )

_editor =
  seed_user.(
    editor_email,
    editor_password,
    :editor,
    demo_name.(editor_email, "editor@kiln.test", "Demo Editor"),
    audited?
  )

# --- Demo content ----------------------------------------------------------

# Content goes through the real domain actions as the admin actor so it
# exercises the same policies, validations, paper-trail versioning, and publish
# workflow the app uses at runtime. `list`/`create`/`publish` are the resource's
# code interfaces, captured per content item so each call uses the correct one.
#
# When ADMIN_EMAIL names an account that is not an admin, what is missing is
# skipped: written as that account it would be refused, and stop the script
# halfway (#3320).
ensure_content = fn label, list, create, publish ->
  case list.() do
    [] when admin.role != :admin ->
      IO.puts("  skipped #{label}: #{admin.email} is not an admin")

    [] ->
      record = create.()
      record = if publish, do: publish.(record), else: record
      IO.puts("  created #{label}: #{record.slug} (#{record.state})")

    [_existing | _] ->
      IO.puts("  #{label} already exists")
  end
end

IO.puts("Seeding demo content…")

ensure_content.(
  "page welcome",
  fn ->
    CMS.list_pages!(
      query: [filter: [slug: "welcome"]],
      authorize?: false,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end,
  fn ->
    CMS.create_page!(
      %{
        title: "Welcome to KilnCMS",
        slug: "welcome",
        seo_title: "Welcome to KilnCMS",
        seo_description: "A world-class, Elixir-native headless CMS.",
        blocks: [
          # No heading block repeating the title: the public templates already
          # print the title as the page's h1 (#1767).
          %{
            "_type" => "rich_text",
            "body" =>
              KilnCMS.Blocks.PortableText.from_html(
                "<p>This page was created by the seed script and published via the workflow.</p>"
              )
          }
        ]
      },
      actor: admin,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end,
  fn page ->
    CMS.publish_page!(page, %{}, actor: admin, tenant: KilnCMS.Accounts.default_org_id())
  end
)

ensure_content.(
  "page about",
  fn ->
    CMS.list_pages!(
      query: [filter: [slug: "about"]],
      authorize?: false,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end,
  fn ->
    CMS.create_page!(
      %{
        title: "About",
        slug: "about",
        blocks: [
          %{
            "_type" => "rich_text",
            "body" =>
              KilnCMS.Blocks.PortableText.from_html("<p>This is an unpublished draft page.</p>")
          }
        ]
      },
      actor: admin,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end,
  nil
)

ensure_content.(
  "post hello-world",
  fn ->
    CMS.list_posts!(
      query: [filter: [slug: "hello-world"]],
      authorize?: false,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end,
  fn ->
    CMS.create_post!(
      %{
        title: "Hello, World",
        slug: "hello-world",
        excerpt: "The first post on a KilnCMS-powered site.",
        blocks: [
          # No heading block repeating the title: the public templates already
          # print the title as the page's h1 (#1767).
          %{
            "_type" => "rich_text",
            "body" =>
              KilnCMS.Blocks.PortableText.from_html(
                "<p>KilnCMS pairs Ash's declarative modeling with LiveView's real-time UX.</p>"
              )
          }
        ]
      },
      actor: admin,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end,
  fn post ->
    CMS.publish_post!(post, %{}, actor: admin, tenant: KilnCMS.Accounts.default_org_id())
  end
)

# --- Browser E2E only: an account with a passkey (#2829) --------------------

# `e2e/tests/sign_in_passkey_step_up.spec.js` signs in as this account and
# completes the second-factor prompt with its passkey, from a virtual
# authenticator holding the private half of the key below. Its own account,
# never the demo admin's: the e2e database is shared by every spec and kept
# between runs, and a second factor on the admin would put every other journey
# behind a code prompt.
#
# The key pair is a TEST-ONLY P-256 key made for this spec. Its private half is
# in the spec, in the repository, so it guards nothing; it exists only in the
# `:e2e` database and is never seeded anywhere else. The authenticator app is
# enrolled too (a random secret the spec never needs), so the prompt is the
# code prompt with the passkey offered beside it.
if Mix.env() == :e2e do
  alias KilnCMS.Accounts.Passkey

  passkey_email = "passkey@kiln.test"
  # base64url of "kiln-e2e-passkey"; the spec hands the same id to the
  # authenticator.
  passkey_credential_id = "a2lsbi1lMmUtcGFzc2tleQ"

  passkey_user =
    case Accounts.get_user_by_email(passkey_email, not_found_error?: false, authorize?: false) do
      {:ok, nil} ->
        IO.puts("  created editor user with a passkey: #{passkey_email}")

        Ash.Seed.seed!(User, %{
          email: passkey_email,
          name: "Passkey Editor",
          hashed_password: Bcrypt.hash_pwd_salt("kilnpasskey123"),
          confirmed_at: DateTime.utc_now(),
          role: :editor,
          totp_secret: KilnCMS.Accounts.Totp.generate_secret(),
          totp_confirmed_at: DateTime.utc_now()
        })

      {:ok, user} ->
        IO.puts("  editor user with a passkey already exists: #{passkey_email}")
        user
    end

  case Accounts.get_passkey_by_credential_id(passkey_credential_id,
         authorize?: false,
         not_found_error?: false
       ) do
    {:ok, nil} ->
      # The ES256 COSE key, as `KilnCMS.Accounts.WebAuthn.register_passkey/4`
      # stores the map Wax decodes from an attestation.
      cose_key = %{
        1 => 2,
        3 => -7,
        -1 => 1,
        -2 => Base.decode16!("45162E5C9D2519F0FADA1FFA81A77252459EA3209371C006068B96223F6D25BC"),
        -3 => Base.decode16!("0398C2FDEDCBDE223CE220772202689560FA398A01EFB5FA1B718B543A190CC6")
      }

      Ash.Seed.seed!(Passkey, %{
        user_id: passkey_user.id,
        name: "E2E virtual authenticator",
        credential_id: passkey_credential_id,
        public_key: :erlang.term_to_binary(cose_key),
        sign_count: 0
      })

      IO.puts("  registered the e2e passkey for #{passkey_email}")

    {:ok, _passkey} ->
      IO.puts("  e2e passkey already registered")
  end
end

IO.puts("Seeding complete.")
