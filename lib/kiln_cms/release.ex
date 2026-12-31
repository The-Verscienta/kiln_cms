defmodule KilnCMS.Release do
  @moduledoc """
  Used for executing DB release tasks when run in production without Mix
  installed.
  """
  alias KilnCMS.Keys
  alias KilnCMS.Mail.KeySource, as: MailKeySource
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.StoredRsaKey

  @app :kiln_cms

  @needs_running_node """
  This needs the running application (its job queue, media fetching and
  caches), and this node has not started it. Run it against the live node
  with `bin/kiln_cms rpc '...'`, not `bin/kiln_cms eval`.
  """

  @doc """
  Run every pending migration (`bin/migrate`, at each boot), after a database
  backup pinned by a `.keep` (#2228, `KilnCMS.Backups.Before.Migrate`). A
  backup that fails stops the boot with `exit({:shutdown, 1})` before any
  migration runs, unless `BACKUP_BEFORE_ALLOW_FAILURE` names `migrate`.

  `opts` are test seams only (`:with_repo`, `:migrations`, `:runner`, `:now`,
  `backup: false`); `bin/migrate` passes none. A release older than this one
  has only `migrate/0`, so a script that must work with both turns the
  backup off with `BACKUP_BEFORE_MIGRATE=false` rather than an option.
  """
  def migrate(opts \\ []) do
    load_app()
    with_repo = Keyword.get(opts, :with_repo, &Ecto.Migrator.with_repo/2)

    for repo <- repos() do
      {:ok, result, _} = with_repo.(repo, &migrate_repo(&1, opts))
      result
    end
  end

  # Only the application's own database is backed up; any other repo migrates
  # as before.
  defp migrate_repo(KilnCMS.Repo = repo, opts), do: KilnCMS.Backups.Before.Migrate.run(repo, opts)

  defp migrate_repo(repo, opts),
    do: Keyword.get(opts, :runner, &Ecto.Migrator.run(&1, :up, all: true)).(repo)

  def rollback(repo, version) do
    load_app()
    {:ok, _, _} = Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  @doc """
  Scrub a staging clone of production into a safe-to-share environment, from a
  release **before serving** (`bin/kiln_cms eval`, which doesn't auto-start the
  repo — so we start it here the same way `migrate/0` does).

  Confirmation and the optional staging admin come from the environment
  (`KILN_STAGING_SCRUB=confirm`, `STAGING_ADMIN_EMAIL` / `STAGING_ADMIN_PASSWORD`).
  See `KilnCMS.Staging` and `docs/staging-environments.md`.
  """
  def scrub_staging do
    load_app()

    {:ok, _, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.Staging.scrub!(shell: &IO.puts/1)
      end)
  end

  @doc """
  Reset a demo deployment to its golden snapshot from a release **that is not
  serving** (`bin/kiln_cms eval`) — first boot, or with the application stopped.

  Against a running node use `bin/kiln_cms rpc 'KilnCMS.Demo.reset!()'` instead:
  only a reset inside the serving node can close its open documents, evict its
  sockets and flush its caches. Same guards either way. See `KilnCMS.Demo` and
  `docs/demo-mode.md`.
  """
  def reset_demo do
    load_app()

    {:ok, _, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.Demo.reset!(live?: false, shell: &IO.puts/1)
      end)
  end

  @doc """
  Re-encrypt every vault column from an old `SECRET_KEY_BASE` to the current
  one (#1487) — `mix kiln.vault.reencrypt` for a release, which has no Mix:

      bin/kiln_cms eval 'KilnCMS.Release.reencrypt_vault(dry_run: true)'
      bin/kiln_cms eval 'KilnCMS.Release.reencrypt_vault()'

  Options are the task's: `dry_run: true`, and `old_secret_key_base_env: "VAR"`
  to name the variable holding the old secret (default: the
  `PREVIOUS_SECRET_KEY_BASE` the config read). Works against a running node
  through `bin/kiln_cms rpc` too. Returns `:ok`, or `{:error, message}` when a
  value opened under no secret given; see `KilnCMS.Keys.Reencrypt` and
  `docs/secrets-rotation.md`.
  """
  @spec reencrypt_vault(keyword()) :: :ok | {:error, String.t()}
  def reencrypt_vault(opts \\ []) do
    load_app()
    # `eval` starts no applications, and the vault's derived-key cache is an
    # ETS table `:plug_crypto` owns.
    {:ok, _} = Application.ensure_all_started(:plug_crypto)

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.Keys.Reencrypt.run_and_report(opts, &IO.puts/1)
      end)

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  `mix kiln.mail.scrub` for a release (#1843): strip the sign-in links that
  releases before 1.0 left in stored mail job errors and finished mail jobs.

      bin/kiln_cms eval 'KilnCMS.Release.scrub_mail_jobs()'

  The upgrade runs it once already; this is for a backup restored from before
  it. Returns the counts `KilnCMS.Mail.Scrub.run/1` reports.
  """
  @spec scrub_mail_jobs() :: KilnCMS.Mail.Scrub.result()
  def scrub_mail_jobs do
    load_app()

    {:ok, result, _} = Ecto.Migrator.with_repo(hd(repos()), &KilnCMS.Mail.Scrub.run/1)

    IO.puts(
      "Mail jobs scrubbed: #{result.errors_redacted} with errors redacted, " <>
        "#{result.bodies_dropped} finished jobs' messages dropped."
    )

    result
  end

  @doc """
  Drop private job arguments from finished jobs (#2992): the form submission
  data and autoresponder address of form mail jobs, and the document snapshot
  of automation jobs, from completed, cancelled and discarded rows that still
  hold them. Jobs still waiting to run are left alone.

      bin/kiln_cms eval 'KilnCMS.Release.scrub_job_args()'

  A running node does this ten minutes after boot and daily
  (`KilnCMS.Jobs.PrivateArgsScrub`); this is for a backup restored from
  before the upgrade, or a node that is not serving. Returns the count per
  worker.
  """
  @spec scrub_job_args() :: KilnCMS.Jobs.PrivateArgsScrub.result()
  def scrub_job_args do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), &KilnCMS.Jobs.PrivateArgsScrub.run/1)

    IO.puts(
      "Job args scrubbed: #{result |> Map.values() |> Enum.sum()} finished jobs " <>
        "had private arguments dropped (#{inspect(result)})."
    )

    result
  end

  @doc """
  `mix kiln.links.backfill` for a release (#1594, #2742): write the reference
  edges for top-level `:reference` custom field values that have none, single
  or list, realign the position and link values of the ones that drifted, and
  delete the ones no stored value holds.

      bin/kiln_cms eval 'KilnCMS.Release.backfill_reference_links()'

  The upgrade to 1.1 runs it once already; this is for a backup restored from
  before it, or a raw import. Run it in a quiet period: a save landing mid-run
  can be realigned to what its value held when the run read it, or, if it
  removes a target, crossed by the run's insert, which leaves a stale edge
  holding an `on_target_delete: :restrict` target; either lasts until that
  record's next changing save. Returns the counts
  `KilnCMS.CMS.ContentLinks.Backfill.run/1` reports.
  """
  @spec backfill_reference_links() :: KilnCMS.CMS.ContentLinks.Backfill.result()
  def backfill_reference_links do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), &KilnCMS.CMS.ContentLinks.Backfill.run/1)

    IO.puts(
      "Reference links: #{result.inserted} written, #{result.updated} realigned, " <>
        "#{result.deleted} removed."
    )

    result
  end

  @doc """
  `mix kiln.links.backfill --reconcile` for a release (#3357): the backfill
  of `backfill_reference_links/0`, then the missing edges of references
  inside group rows and flexible items, as saving each record would write
  them, in every org, trashed records included. Insert-only for those: it
  removes no edge and writes no record (no version, no `updated_at`, no
  webhook, no re-fire). A second run writes nothing.

      bin/kiln_cms rpc 'KilnCMS.Release.reconcile_nested_reference_links()'

  Through `rpc`, not `eval`: the nested pass reads field definitions through
  the running application. A save racing it is safe either way (see
  `KilnCMS.CMS.ContentLinks.Backfill.insert_nested/1`). Prints both passes'
  counts and returns them, or `{:error, message}` on a node that is not
  serving.
  """
  @spec reconcile_nested_reference_links() ::
          %{
            links: KilnCMS.CMS.ContentLinks.Backfill.result(),
            nested: KilnCMS.CMS.ContentLinks.Backfill.nested_result()
          }
          | {:error, String.t()}
  def reconcile_nested_reference_links, do: run_nested_reference_links(serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_nested_reference_links(serving?) do
    if serving? do
      links = KilnCMS.CMS.ContentLinks.Backfill.run()
      nested = KilnCMS.CMS.ContentLinks.Backfill.insert_nested()

      IO.puts(
        "Reference links: #{links.inserted} written, #{links.updated} realigned, " <>
          "#{links.deleted} removed."
      )

      IO.puts(KilnCMS.CMS.ContentLinks.Backfill.nested_summary(nested))
      %{links: links, nested: nested}
    else
      IO.puts(@needs_running_node)
      {:error, @needs_running_node}
    end
  end

  @doc """
  `mix kiln.join.retire` for a release (R10): once a graduated `:reference`
  field's connections are in its join resource, delete the field definition
  and its stored values in every organization that defines it.

      bin/kiln_cms rpc 'KilnCMS.Release.retire_join_field("recipe.ingredients", dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.retire_join_field("recipe.ingredients")'

  Against the running node (`rpc`, not `eval`): it writes through the field
  definition's actions, which bust the running node's caches. Takes the
  options `KilnCMS.CMS.JoinGraduation.resolve/2` and `retire/2` take
  (`:module`, `:org_id`, `:dry_run`, `:lock_timeout`), and refuses while any
  connection is not in the join table. See `Mix.Tasks.Kiln.Join.Retire`.
  """
  @spec retire_join_field(String.t(), keyword()) :: term()
  def retire_join_field(field, opts \\ []) do
    with {:ok, spec} <- KilnCMS.CMS.JoinGraduation.resolve(field, opts) do
      KilnCMS.CMS.JoinGraduation.retire(spec, opts)
    end
  end

  @doc """
  Delete the section layouts no field carries any more, on every site
  (#3060): the rows 1.9.x and 1.10.x left behind, which a field later filed
  under the same name would inherit. The boot job
  `KilnCMS.CMS.SectionLayoutSweep` does this ten minutes after each start;
  this runs it now, for example after restoring an older backup.

      bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts()'

  A layout whose `display` or `initially` a newer release wrote (#3293, after
  a rollback) renders as the default here, and is kept: it is listed as
  kept, with its stored values. `delete_unloadable: true` deletes those that
  no field carries too, through the same checked destroy; note the printed
  values to set the layout again after rolling forward. A carried one is
  never deleted: lay it out again in the fields admin.

      bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true, dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.prune_section_layouts(delete_unloadable: true)'

  Options: `dry_run: true` lists what it would delete and deletes nothing;
  `org_id: "<uuid>"` limits it to one site; `delete_unloadable: true` (see
  above). Prints each layout and a summary, and returns the sweep's result,
  or `{:error, message}`.

  Through `rpc`, not `eval`: each delete busts the type registry and the
  delivery schema, which must reach the serving node's caches.
  """
  @spec prune_section_layouts(keyword()) ::
          KilnCMS.CMS.SectionLayoutSweep.result() | {:error, String.t()}
  def prune_section_layouts(opts \\ []), do: run_section_layout_prune(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_section_layout_prune(opts, serving?) do
    if serving? do
      result = KilnCMS.CMS.SectionLayoutSweep.run(opts)
      verb = if opts[:dry_run] == true, do: "Would delete", else: "Deleted"

      for layout <- result.layouts do
        IO.puts("#{verb} #{describe_layout(layout)}")
      end

      for layout <- result.kept do
        IO.puts(
          "Kept #{describe_layout(layout)}: this release does not know that layout; " <>
            "delete_unloadable: true deletes it"
        )
      end

      IO.puts("Section layouts: " <> KilnCMS.CMS.SectionLayoutSweep.summary(result))
      result
    else
      IO.puts(@needs_running_node)
      {:error, @needs_running_node}
    end
  end

  # The stored `display` and `initially`, as text: for a layout this release
  # does not know, what the operator needs to set it again after rolling
  # forward.
  defp describe_layout(layout) do
    "#{inspect(layout.name)} of #{inspect(layout.owner)} in org #{layout.org_id} " <>
      "(display: #{layout.display}, initially: #{layout.initially})"
  end

  @doc """
  Cancel the release items left `:pending` on releases that already went
  live, were rolled back or archived, on every site (#3072): items that
  will never ship with their release, and that keep their record out of
  every other release. The boot job `KilnCMS.CMS.StrandedReleaseItemSweep`
  does this ten minutes after each start; this runs it now, for example
  after a rolling deploy from 1.10.x or earlier that took longer than that,
  or after restoring a backup from before 1.11.0.

      bin/kiln_cms rpc 'KilnCMS.Release.cancel_stranded_release_items(dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.cancel_stranded_release_items()'

  Options: `dry_run: true` lists what it would cancel and cancels nothing;
  `org_id: "<uuid>"` limits it to one site. Prints each item and a
  summary, and returns the sweep's result, or `{:error, message}` (an
  `org_id:` that is not a UUID is one).

  Through `rpc`, not `eval`, like `prune_section_layouts/1`: the boot job
  covers a node that is not serving yet.
  """
  @spec cancel_stranded_release_items(keyword()) ::
          KilnCMS.CMS.StrandedReleaseItemSweep.result() | {:error, String.t()}
  def cancel_stranded_release_items(opts \\ []),
    do: run_stranded_release_item_cancel(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_stranded_release_item_cancel(opts, serving?) do
    with :ok <- stranded_org_id(opts[:org_id]) do
      cancel_stranded(opts, serving?)
    end
  end

  @doc """
  Store the values of every formatted text field as a save would store them, on
  every site (#3944): earlier releases left some as typed. The boot job
  `KilnCMS.CMS.FormattedValuesRepair` does this ten minutes after each start; run
  this right after an upgrade, once every node runs the new release, and after
  restoring an older backup. Artifacts fired before are served as they were until
  it has finished. It commits in pages, so it can be stopped and run again.

      bin/kiln_cms rpc 'KilnCMS.Release.repair_formatted_values(dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.repair_formatted_values()'

  Options: `dry_run: true` counts what it would rewrite and writes nothing;
  `org_id: "<uuid>"` limits it to one site. Prints each field with the records
  concerned and a summary, and returns the result, or `{:error, message}` (an
  `org_id:` that is not a UUID is one).

  Through `rpc`, not `eval`, like `prune_section_layouts/1`: the boot job
  covers a node that is not serving yet.
  """
  @spec repair_formatted_values(keyword()) ::
          KilnCMS.CMS.FormattedValuesRepair.result() | {:error, String.t()}
  def repair_formatted_values(opts \\ []), do: run_formatted_values_repair(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_formatted_values_repair(opts, serving?) do
    with :ok <- stranded_org_id(opts[:org_id]) do
      repair_formatted(opts, serving?)
    end
  end

  defp repair_formatted(opts, true) do
    alias KilnCMS.CMS.FormattedValuesRepair

    result = FormattedValuesRepair.run(opts)
    verb = if result.dry_run?, do: "Would rewrite", else: "Rewrote"

    for field <- result.fields do
      IO.puts(
        "#{verb} #{field.field} on #{length(field.ids)} #{field.type} record(s) " <>
          "in org #{field.org_id}: #{FormattedValuesRepair.listed(field.ids)}"
      )
    end

    IO.puts("Formatted values: " <> FormattedValuesRepair.summary(result))
    result
  end

  defp repair_formatted(_opts, false) do
    IO.puts(@needs_running_node)
    {:error, @needs_running_node}
  end

  # The sweep raises on an `org_id:` that is not a UUID; an operator typing
  # one at `rpc` gets the message instead.
  defp stranded_org_id(nil), do: :ok

  defp stranded_org_id(org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, _uuid} ->
        :ok

      :error ->
        message = "org_id is not a UUID: #{inspect(org_id)}"
        IO.puts(message)
        {:error, message}
    end
  end

  defp cancel_stranded(opts, serving?) do
    if serving? do
      result = KilnCMS.CMS.StrandedReleaseItemSweep.run(opts)
      verb = if opts[:dry_run] == true, do: "Would cancel", else: "Cancelled"

      for item <- result.items do
        IO.puts(
          "#{verb} item #{item.item_id} (#{item.action} #{item.content_type} " <>
            "#{item.content_id}) of #{item.release_state} release #{item.release_id} " <>
            "in org #{item.org_id}"
        )
      end

      IO.puts("Stranded release items: " <> KilnCMS.CMS.StrandedReleaseItemSweep.summary(result))
      result
    else
      IO.puts(@needs_running_node)
      {:error, @needs_running_node}
    end
  end

  @doc """
  Deliver the platform notices still pending (#3509), before rolling back to
  v1.13.0, which cannot load them: run it on a node still on this release,
  and again as the last step before the last such node stops.

      bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices(dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.drain_platform_notices()'

  `dry_run: true` lists what it would deliver and sends nothing. Prints one
  line per notice (its id and when it was raised), a summary, and whether
  rolling back now loses one, and returns the drain's result; see
  `KilnCMS.Security.PlatformNoticeDrain`.

  When a notice could not be delivered it prints the report first and then
  exits with `exit({:shutdown, 1})`, so `rpc` exits 1 and a scripted
  rollback (`bin/kiln_cms rpc '...drain_platform_notices()' && deploy`)
  stops there. The exit stays in the call's own process: the serving node is
  untouched. Otherwise (everything delivered, or a dry run, which delivers
  nothing) `rpc` exits 0.

  Through `rpc`, not `eval`: delivery queues mail and announces bell rows,
  which needs the running application. Under `eval` it prints why and exits
  the same way, so a rollback run through `eval` by mistake stops too.
  """
  @spec drain_platform_notices(keyword()) :: KilnCMS.Security.PlatformNoticeDrain.result()
  def drain_platform_notices(opts \\ []), do: run_platform_notice_drain(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_platform_notice_drain(opts, serving?) do
    if serving? do
      result = KilnCMS.Security.PlatformNoticeDrain.run(opts)
      Enum.each(KilnCMS.Security.PlatformNoticeDrain.report(result), &IO.puts/1)
      # `rpc` exits 0 whatever the call returns; this is what fails a script.
      if result.failed != [], do: exit({:shutdown, 1}), else: result
    else
      # Under `eval` nothing was delivered: fail the script too, so a rollback
      # run through `eval` by mistake stops here rather than going on.
      IO.puts(@needs_running_node)
      exit({:shutdown, 1})
    end
  end

  @doc """
  `mix kiln.deprecations` for a release (#1538, #1543): report the accounts and
  queued jobs still holding data only a removed surface read, and optionally
  move the accounts onto a membership first.

      bin/kiln_cms eval 'KilnCMS.Release.deprecations()'
      bin/kiln_cms eval 'KilnCMS.Release.deprecations(migrate_audiences: true)'

  Works against a running node through `bin/kiln_cms rpc` too. Returns `:ok`
  when nothing is left, `{:error, message}` otherwise; see
  `KilnCMS.Deprecations`.
  """
  @spec deprecations(keyword()) :: :ok | {:error, String.t()}
  def deprecations(opts \\ []) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.Deprecations.run_and_report(opts, &IO.puts/1)
      end)

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  `mix kiln.crypto.check` for a release (#3820): test the site's edge,
  Postgres, the SMTP relay and each enabled SFTP backup destination for a
  hybrid post-quantum key exchange, and print a table with a fix per
  failure. See `KilnCMS.Crypto.Check`.

      bin/kiln_cms eval 'KilnCMS.Release.crypto_check()'
      bin/kiln_cms eval 'KilnCMS.Release.crypto_check(site: "cms.example.com")'

  Options: `:site` (`"host"` or `"host:port"`, when the configured URL isn't
  the one visitors reach) and `:timeout` (milliseconds per probe, 10 000 by
  default). Returns `:ok` when every link tested passes. Otherwise it prints
  why and exits with `exit({:shutdown, 1})`, so `eval` exits 1 and a
  go-live script (`bin/kiln_cms eval '...crypto_check()' && deploy`) stops
  there.
  """
  @spec crypto_check(keyword()) :: :ok | no_return()
  def crypto_check(opts \\ []) do
    load_app()
    {:ok, _} = Application.ensure_all_started(:ssh)

    case run_crypto_check(opts, &IO.puts/1) do
      :ok ->
        :ok

      {:error, message} ->
        IO.puts(message)
        exit({:shutdown, 1})
    end
  end

  @doc false
  # Shared with `mix kiln.crypto.check`, which prints through Mix's shell.
  @spec run_crypto_check(keyword(), (String.t() -> term())) :: :ok | {:error, String.t()}
  def run_crypto_check(opts, puts) do
    {:ok, rows, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo -> KilnCMS.Crypto.Check.run(opts) end)

    Enum.each(KilnCMS.Crypto.Check.format(rows), puts)

    if KilnCMS.Crypto.Check.passed?(rows),
      do: :ok,
      else:
        {:error,
         "Some links do not accept hybrid post-quantum key exchange; see the fixes above."}
  end

  @doc """
  `mix kiln.org_slugs` for a release (#1710): list the organizations whose
  slug can't be a hostname, and optionally downcase the ones where that is
  enough first.

      bin/kiln_cms eval 'KilnCMS.Release.org_slugs()'
      bin/kiln_cms eval 'KilnCMS.Release.org_slugs(fix: true)'

  Returns `:ok` when every slug is a valid host label, `{:error, message}`
  otherwise; see `KilnCMS.Accounts.OrgSlugAudit`.
  """
  @spec org_slugs(keyword()) :: :ok | {:error, String.t()}
  def org_slugs(opts \\ []) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.Accounts.OrgSlugAudit.run_and_report(opts, &IO.puts/1)
      end)

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  `mix kiln.org_domains` for a release (#3281): list the organizations whose
  custom domain is stored with capitals or a trailing dot, and optionally
  normalize the ones that clash with no other org first.

      bin/kiln_cms eval 'KilnCMS.Release.org_domains()'
      bin/kiln_cms eval 'KilnCMS.Release.org_domains(fix: true)'

  Returns `:ok` when every stored domain is normalized, `{:error, message}`
  otherwise; see `KilnCMS.Accounts.CustomDomainAudit`.
  """
  @spec org_domains(keyword()) :: :ok | {:error, String.t()}
  def org_domains(opts \\ []) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.Accounts.CustomDomainAudit.run_and_report(opts, &IO.puts/1)
      end)

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  `mix kiln.reserved_paths` for a release (#2374): list the stored records
  whose slug or path alias a router-owned URL shadows.

      bin/kiln_cms eval 'KilnCMS.Release.reserved_paths()'

  Returns `:ok` when there are none, `{:error, message}` otherwise; see
  `KilnCMS.CMS.ReservedPathAudit`.
  """
  @spec reserved_paths() :: :ok | {:error, String.t()}
  def reserved_paths do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.CMS.ReservedPathAudit.run_and_report(&IO.puts/1)
      end)

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  Rewrite every block tree still stored in a legacy shape to the typed shape
  (#1537) — `mix kiln.blocks.backfill` for a release, which has no Mix:

      bin/kiln_cms eval 'KilnCMS.Release.backfill_blocks(dry_run: true)'
      bin/kiln_cms eval 'KilnCMS.Release.backfill_blocks()'

  Options are the task's: `dry_run: true`, `batch: n`, `tables: ["pages"]`.
  Safe against a live site and resumable; returns `:ok`, or `{:error,
  message}` when a row could not be converted (it is listed, and not
  written). See `KilnCMS.CMS.BlockBackfill`.
  """
  @spec backfill_blocks(keyword()) :: :ok | {:error, String.t()}
  def backfill_blocks(opts \\ []) do
    load_app()

    {:ok, result, _} =
      Ecto.Migrator.with_repo(hd(repos()), fn _repo ->
        KilnCMS.CMS.BlockBackfill.run_and_report(opts, &IO.puts/1)
      end)

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  `mix kiln.import.wordpress` for a release (#487): import a WordPress WXR
  export into the **running** node.

      bin/kiln_cms rpc 'KilnCMS.Release.import_wordpress("/data/wordpress.xml", dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.import_wordpress("/data/wordpress.xml", author_map: %{"jo" => "jo@example.com"})'

  Run it through `rpc`, not `eval`. The import enqueues media jobs, fetches
  images through SafeFetch and busts the content caches, so it needs the
  fully started application; an `eval` node has none of that, and this
  returns an error there instead of half-importing. The path is read on the
  node, so copy the export into the container first.

  Options are the task's flags as a keyword list (`dry_run: true`,
  `actor: "email"`, `org: "slug"`, `limit: 20`, `skip_media: true`,
  `redirects: false`, `on_conflict: :error`, `author_map:`, `drain_media:
  true`, `locale:`); an unknown one is refused, so a misspelt `dry_run:`
  cannot run for real. The report prints in the `rpc` terminal. Returns
  `{:ok, report}` or `{:error, message}`; see
  `KilnCMS.Portability.Commands`.

  `rpc` exits 0 whatever the call returns. A script that must fail on a failed
  import matches the result, which makes `rpc` exit 1 and leaves the node up:

      bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.import_wordpress("/data/wordpress.xml")'
  """
  @spec import_wordpress(Path.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def import_wordpress(path, opts \\ []) do
    run_import(&KilnCMS.Portability.Commands.import_wordpress/3, path, opts)
  end

  @doc """
  `mix kiln.import.ghost` for a release (#1876): import a Ghost JSON export
  into the **running** node.

      bin/kiln_cms rpc 'KilnCMS.Release.import_ghost("/data/ghost.json", site_url: "https://blog.example.com", dry_run: true)'

  `site_url:` is the task's `--site-url`; the other options, and the reason it
  must run through `rpc`, are `import_wordpress/2`'s.
  """
  @spec import_ghost(Path.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def import_ghost(path, opts \\ []) do
    run_import(&KilnCMS.Portability.Commands.import_ghost/3, path, opts)
  end

  @doc """
  `mix kiln.import.content` for a release (#487): load a portable JSON
  envelope written by `mix kiln.export.content`, or a CSV file with `type:`,
  into the **running** node.

      bin/kiln_cms rpc 'KilnCMS.Release.import_content("/data/content.json", dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.import_content("/data/listings.csv", type: "listing")'

  Options, and the reason it must run through `rpc`, are
  `import_wordpress/2`'s, less `author_map:` and plus `type:`.
  """
  @spec import_content(Path.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def import_content(path, opts \\ []) do
    run_import(&KilnCMS.Portability.Commands.import_content/3, path, opts)
  end

  @doc """
  `mix kiln.fields.import` for a release (#2288): plan, or with `apply: true`
  write, a custom-field definitions document in the **running** node.

      bin/kiln_cms rpc 'KilnCMS.Release.import_field_definitions("/data/fields.json")'
      bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.import_field_definitions("/data/fields.json", apply: true)'

  A dry run is the default. Options are the task's flags as a keyword list
  (`apply:`, `prune:`, `prune_types:`, `allow_data_loss:`, `actor: "email"`,
  `org: "slug"`). A role field grants document (`--grants`, #2439) is read
  too, told apart by its `"format"`; its only flags are `apply:` and
  `allow_widening:`.
  Runs through `rpc` for the reason `import_wordpress/2` does.
  """
  @spec import_field_definitions(Path.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def import_field_definitions(path, opts \\ []) do
    run_import(&KilnCMS.CMS.FieldSync.import_file/3, path, opts)
  end

  @doc """
  `mix kiln.fields.export` for a release (#2288): write the running node's
  custom-field definitions to `path`.

      bin/kiln_cms rpc 'KilnCMS.Release.export_field_definitions("/data/fields.json")'
      bin/kiln_cms rpc 'KilnCMS.Release.export_field_definitions("/data/grants.json", grants: true)'

  `grants: true` writes the custom roles' field grants instead (#2439;
  platform admin only).
  """
  @spec export_field_definitions(Path.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def export_field_definitions(path, opts \\ []) do
    run_import(&KilnCMS.CMS.FieldSync.export_file/3, path, opts)
  end

  @doc """
  `mix kiln.media.adopt_image_backend` for a release (#1955): hand the active
  image backend the imported rows whose images it already holds, in the
  **running** node.

      bin/kiln_cms rpc 'KilnCMS.Release.adopt_image_backend(dry_run: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.adopt_image_backend()'

  Options are the task's flags: `dry_run: true`, and `org: "<uuid>"` for a
  site other than the default one. Prints the task's report and returns
  `KilnCMS.Media.Adoption.run/2`'s result, or `{:error, message}`.

  Like the importers it must run through `rpc`, not `eval`: each adopted row
  enqueues a variant job, which needs the running application's queue.
  """
  @spec adopt_image_backend(keyword()) :: {:ok, map()} | {:error, String.t()}
  def adopt_image_backend(opts \\ []), do: run_adoption(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_adoption(opts, serving?) do
    result = if serving?, do: adopt(opts), else: {:error, @needs_running_node}
    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp adopt(opts) do
    org_id = opts[:org] || KilnCMS.Accounts.default_org_id()
    dry_run? = opts[:dry_run] == true

    case KilnCMS.Media.Adoption.run(org_id, dry_run?: dry_run?) do
      {:ok, report} = ok ->
        IO.puts(KilnCMS.Media.Adoption.describe(report, org_id, dry_run?))
        ok

      {:error, :no_active_backend} ->
        {:error, KilnCMS.Media.Adoption.no_active_backend_message()}
    end
  end

  @doc """
  `mix kiln.media.reprocess_av` for a release (#3295): ask again for the
  duration and poster of every audio or video item that lacks one, in the
  **running** node.

      bin/kiln_cms rpc 'KilnCMS.Release.reprocess_av()'
      bin/kiln_cms rpc 'KilnCMS.Release.reprocess_av(org: "<uuid>")'

  `org:` names a site other than the default one. Prints the task's report and
  returns `KilnCMS.Media.Regeneration.run_av/1`'s, or `{:error, message}`.

  Through `rpc`, not `eval`: it enqueues jobs, which need the running
  application's queue.
  """
  @spec reprocess_av(keyword()) :: {:ok, map()} | {:error, String.t()}
  def reprocess_av(opts \\ []), do: run_reprocess_av(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_reprocess_av(opts, serving?) do
    result = if serving?, do: reprocess(opts), else: {:error, @needs_running_node}
    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp reprocess(opts) do
    org_id = opts[:org] || KilnCMS.Accounts.default_org_id()
    if warning = KilnCMS.Media.Regeneration.av_tools_warning(), do: IO.puts(warning)

    report = KilnCMS.Media.Regeneration.run_av(org_id)
    IO.puts(KilnCMS.Media.Regeneration.describe_av(report, org_id))
    {:ok, report}
  end

  @doc """
  `mix kiln.fields.convert` for a release: move a JSON-in-text custom field's
  values into a `:group` field, in the **running** node
  (docs/field-conversion.md).

      bin/kiln_cms rpc 'KilnCMS.Release.convert_field("herb", "dosages_json", "dosages")'
      bin/kiln_cms rpc 'KilnCMS.Release.convert_field("herb", "dosages_json", "dosages", apply: true)'

  Options are the task's flags: `apply: true` writes (a dry run otherwise),
  `skip_invalid: true`, `overwrite: true`, `lines: true`, `map: %{"old" => "new"}`, and
  `org: "<slug>"` for a site other than the default one. Prints the task's
  report and returns `KilnCMS.CMS.FieldConversion.run/5`'s result.

  Through `rpc`, not `eval`: a published record's write enqueues its re-fire,
  which needs the running application's queue.
  """
  @spec convert_field(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  def convert_field(type, source, target, opts \\ []),
    do: run_conversion(type, source, target, opts, serving?())

  @doc """
  Takes the operator's media storage as it is now for the one Kiln should keep
  using (#4021, #4024): after its files were lost for good, or after a
  deliberate move without them.

      bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:public)'
      bin/kiln_cms rpc 'KilnCMS.Release.trust_media_storage(:private)'

  Kiln refuses uploads while a Local media directory isn't the volume it
  marked, and keeps held uploads whose bucket isn't the one it marked. Mounting
  the right volume, or setting the right bucket, ends that by itself. Run this
  **only** when there is nothing left to mount: files stored from then on
  disappear if the old volume is mounted over them.

  No file is moved or deleted, and items whose file is gone keep their rows. A
  bucket is marked again by the next held upload that is read from it, so
  `:public` does nothing for one. Prints what it did and returns `:ok` or
  `{:error, message}`.

  Through `rpc`, not `eval`: the directory must be the running node's.
  """
  @spec trust_media_storage(:public | :private) :: :ok | {:error, String.t()}
  def trust_media_storage(copy), do: run_trust_media_storage(copy, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_trust_media_storage(copy, serving?) do
    case trust_storage(copy, serving?) do
      :ok ->
        IO.puts("The #{copy} media storage is now taken as it is.")

      {:error, message} = error ->
        IO.puts(message)
        error
    end
  end

  defp trust_storage(_copy, false), do: {:error, @needs_running_node}

  defp trust_storage(copy, _serving) when copy not in [:public, :private],
    do: {:error, "Say which storage: :public or :private."}

  defp trust_storage(copy, _serving) do
    result =
      cond do
        KilnCMS.Storage.adapter() == KilnCMS.Storage.Local ->
          KilnCMS.Storage.LocalVolume.trust(copy)

        copy == :private ->
          KilnCMS.Storage.Marker.forget()

        true ->
          :ok
      end

    with {:error, reason} <- result,
         do: {:error, "Could not change the #{copy} media storage's marker: #{inspect(reason)}"}
  end

  @doc """
  List, or remove, a site's IP block rules (#2242) — the way back in when an
  operator has blocked the address they work from.

      bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks()'
      bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks(cidr: "203.0.113.0/24", remove: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.ip_blocks(org: "acme", remove: true)'

  Without `remove: true` it only lists. Options: `org: "<slug>"` for a site
  other than the default one, `cidr: "<address or range>"` to act on one rule
  (any spelling the console accepts; it is normalised the same way), and
  `remove: true` to delete — every rule of the site, or just the `cidr:` one.
  Prints what it found or removed and returns `{:ok, rules}` (the rules listed
  or removed) or `{:error, message}`.

  It goes through the resource's code interface as the `:operator` system actor
  (granted `list` and `destroy` only), so validations and the tenant filter
  still run, and busts the site's cache on every node.

  Through `rpc`, not `eval`: the cluster-wide cache bust needs the running
  application. `rpc` exits 0 whatever this returns; a script that must fail on
  an error matches the result:

      bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.ip_blocks(remove: true)'
  """
  @spec ip_blocks(keyword()) :: {:ok, [map()]} | {:error, String.t()}
  def ip_blocks(opts \\ []), do: run_ip_blocks(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_ip_blocks(opts, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           {:ok, org_id} <- KilnCMS.CMS.FieldConversion.org_id(opts[:org]),
           {:ok, cidr} <- ip_block_cidr(opts[:cidr]),
           {:ok, rules} <- ip_block_rules(org_id, cidr) do
        if opts[:remove] == true,
          do: remove_ip_blocks(org_id, rules),
          else: list_ip_blocks(rules)
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp ip_block_cidr(nil), do: {:ok, nil}

  defp ip_block_cidr(text) do
    case KilnCMS.Security.Cidr.normalise(text) do
      {:ok, cidr} -> {:ok, cidr}
      {:error, _} -> {:error, "#{inspect(text)} is not an IP address or range."}
    end
  end

  defp ip_block_rules(org_id, cidr) do
    case KilnCMS.CMS.list_ip_block_rules(
           actor: KilnCMS.SystemActor.new(:operator),
           tenant: org_id,
           authorize_with: :error
         ) do
      {:ok, rules} ->
        case Enum.filter(rules, &(is_nil(cidr) or &1.cidr == cidr)) do
          [] when not is_nil(cidr) -> {:error, "No block rule for #{cidr} on this site."}
          rules -> {:ok, rules}
        end

      {:error, error} ->
        {:error, "Could not read the block rules: #{Exception.message(error)}"}
    end
  end

  defp list_ip_blocks([]) do
    IO.puts("No block rules on this site.")
    {:ok, []}
  end

  defp list_ip_blocks(rules) do
    IO.puts("#{length(rules)} block rule(s):")
    Enum.each(rules, &IO.puts("  " <> describe_ip_block(&1)))
    IO.puts("Nothing removed. Add remove: true (and cidr: \"...\" for one rule) to delete.")
    {:ok, rules}
  end

  defp remove_ip_blocks(_org_id, []) do
    IO.puts("No block rules on this site; nothing to remove.")
    {:ok, []}
  end

  defp remove_ip_blocks(org_id, rules) do
    actor = KilnCMS.SystemActor.new(:operator)

    failed =
      for rule <- rules,
          {:error, error} <- [
            KilnCMS.CMS.destroy_ip_block_rule(rule, actor: actor, tenant: org_id)
          ],
          do: "#{rule.cidr}: #{Exception.message(error)}"

    # The resource busts after each commit; once more for the whole set.
    KilnCMS.Security.IpBlocklist.bust(org_id)

    if failed == [] do
      Enum.each(rules, &IO.puts("  removed " <> describe_ip_block(&1)))
      IO.puts("Removed #{length(rules)} block rule(s); the change reaches every node now.")
      {:ok, rules}
    else
      {:error, "Could not remove #{length(failed)} rule(s):\n  " <> Enum.join(failed, "\n  ")}
    end
  end

  defp describe_ip_block(rule) do
    expiry =
      case rule.expires_at do
        nil -> ""
        at -> " expires #{DateTime.to_iso8601(at)}"
      end

    note = if rule.note, do: " — #{rule.note}", else: ""
    rule.cidr <> expiry <> note
  end

  @doc """
  Show, widen or turn off a site's admin allowlist (#2248) — the way back in
  when the list has locked a site's admins out.

      bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist()'
      bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(add: "198.51.100.7")'
      bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(clear: true)'
      bin/kiln_cms rpc 'KilnCMS.Release.admin_allowlist(org: "acme", clear: true)'

  With neither `add:` nor `clear:` it only lists. `add: "<address or range>"`
  adds one entry to a list that is on (any spelling the console accepts); it
  refuses a list that is off, because adding would turn it on and lock out
  every admin not on that network. `clear: true` empties the list, turning it
  off. `org: "<slug>"` acts on a site other than the default one. Prints what
  it found or did and returns `{:ok, entries}` (the list after) or
  `{:error, message}`.

  It can only widen or empty a list, so it cannot lock anyone out. It runs the
  resource's `operator_override` action as the `:operator` system actor, which
  records "Admin allowlist changed from the server" in the site's security log
  in the same transaction, and the change reaches every node at once.

  Through `rpc`, not `eval`: the cluster-wide cache bust and the message to
  open pages need the running application. `rpc` exits 0 whatever this
  returns; a script that must fail on an error matches the result:

      bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.admin_allowlist(clear: true)'
  """
  @spec admin_allowlist(keyword()) :: {:ok, [String.t()]} | {:error, String.t()}
  def admin_allowlist(opts \\ []), do: run_admin_allowlist(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_admin_allowlist(opts, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           {:ok, org_id} <- KilnCMS.CMS.FieldConversion.org_id(opts[:org]),
           {:ok, row} <- admin_allowlist_row(org_id) do
        cond do
          opts[:clear] == true and is_binary(opts[:add]) ->
            {:error, "Give add: or clear: true, not both."}

          opts[:clear] == true ->
            clear_admin_allowlist(org_id, row)

          is_binary(opts[:add]) ->
            add_admin_allowlist(org_id, row, opts[:add])

          true ->
            list_admin_allowlist(row)
        end
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp admin_allowlist_row(org_id) do
    case KilnCMS.CMS.list_site_admin_allowlist(
           actor: KilnCMS.SystemActor.new(:operator),
           tenant: org_id,
           authorize_with: :error
         ) do
      {:ok, rows} ->
        {:ok, List.first(rows)}

      {:error, error} ->
        {:error, "Could not read the admin allowlist: #{Exception.message(error)}"}
    end
  end

  defp list_admin_allowlist(row) do
    with %{} = pending <- KilnCMS.CMS.SiteAdminAllowlist.pending(row) do
      IO.puts(
        "A new list of #{length(pending.cidrs)} entr(y/ies) is waiting for an admin to " <>
          "confirm it, until #{DateTime.to_iso8601(pending.expires_at)}. It does not apply " <>
          "until then; clear: true drops it."
      )
    end

    case admin_allowlist_entries(row) do
      [] ->
        IO.puts("The admin allowlist is off on this site: sign-in is open to every network.")
        {:ok, []}

      entries ->
        IO.puts("The admin allowlist is on, with #{length(entries)} entr(y/ies):")
        Enum.each(entries, &IO.puts("  " <> &1))

        IO.puts(
          "Nothing changed. Add add: \"<address>\" to widen it, or clear: true to turn it off."
        )

        {:ok, entries}
    end
  end

  # A list that is off can still hold a pending one (#2494): an admin turned it
  # on and has not confirmed yet. Clearing drops that too, so the operator's
  # "off" is not one confirmation away from on.
  defp clear_admin_allowlist(_org_id, row)
       when is_nil(row) or (row.cidrs == [] and is_nil(row.pending_at)) do
    IO.puts("The admin allowlist is already off on this site; nothing to clear.")
    {:ok, []}
  end

  defp clear_admin_allowlist(org_id, row) do
    with {:ok, row} <- override_admin_allowlist(org_id, row, %{clear: true}) do
      IO.puts("Cleared the admin allowlist: sign-in is open to every network again.")
      IO.puts("The change reaches every node now, and is in the site's security log.")
      {:ok, row.cidrs}
    end
  end

  defp add_admin_allowlist(_org_id, row, _add) when is_nil(row) or row.cidrs == [] do
    {:error,
     "The admin allowlist is off on this site; adding would turn it on and lock out every " <>
       "admin on another network. Use the console to turn it on."}
  end

  defp add_admin_allowlist(org_id, row, add) do
    with {:ok, row} <- override_admin_allowlist(org_id, row, %{add: add}) do
      IO.puts("Added #{List.last(row.cidrs)}. The admin allowlist now has:")
      Enum.each(row.cidrs, &IO.puts("  " <> &1))
      IO.puts("The change reaches every node now, and is in the site's security log.")
      {:ok, row.cidrs}
    end
  end

  defp override_admin_allowlist(org_id, row, args) do
    case KilnCMS.CMS.override_site_admin_allowlist(row, args,
           actor: KilnCMS.SystemActor.new(:operator),
           tenant: org_id
         ) do
      {:ok, row} ->
        {:ok, row}

      {:error, error} ->
        {:error, "Could not change the admin allowlist: #{Exception.message(error)}"}
    end
  end

  defp admin_allowlist_entries(nil), do: []
  defp admin_allowlist_entries(row), do: row.cidrs

  @doc """
  Turn off a site's two-step sign-in requirement (#2247) — the way back in
  when no administrator of the site can pass it, such as a last administrator
  whose only passkey is lost.

      bin/kiln_cms rpc 'KilnCMS.Release.second_factor_requirement_off()'
      bin/kiln_cms rpc 'KilnCMS.Release.second_factor_requirement_off(org: "acme")'

  `org: "<slug>"` acts on a site other than the default one. Prints what it
  found or did and returns `{:ok, :off}` or `{:error, message}`.

  It runs the resource's `operator_override` action as the `:operator` system
  actor: it sets the requirement to off and nothing else, records "Two-step
  sign-in requirement changed" (`via: console`) in the site's security log in
  the same transaction, and the change reaches every node at once. An
  administrator who has set up a second factor turns it back on from the
  site's policy page (part 3 of #2247 adds that page).

  Through `rpc`, not `eval`: the cluster-wide cache bust needs the running
  application. `rpc` exits 0 whatever this
  returns; a script that must fail on an error matches the result:

      bin/kiln_cms rpc '{:ok, :off} = KilnCMS.Release.second_factor_requirement_off()'
  """
  @spec second_factor_requirement_off(keyword()) :: {:ok, :off} | {:error, String.t()}
  def second_factor_requirement_off(opts \\ []),
    do: run_second_factor_requirement_off(opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_second_factor_requirement_off(opts, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           {:ok, org_id} <- KilnCMS.CMS.FieldConversion.org_id(opts[:org]),
           {:ok, row} <- second_factor_policy_row(org_id) do
        turn_second_factor_requirement_off(org_id, row)
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp second_factor_policy_row(org_id) do
    case KilnCMS.CMS.list_site_second_factor_policy(
           actor: KilnCMS.SystemActor.new(:operator),
           tenant: org_id,
           authorize_with: :error
         ) do
      {:ok, rows} ->
        {:ok, List.first(rows)}

      {:error, error} ->
        {:error, "Could not read the two-step sign-in requirement: #{Exception.message(error)}"}
    end
  end

  defp turn_second_factor_requirement_off(_org_id, row)
       when is_nil(row) or row.required_for == :off do
    IO.puts("This site does not require two-step sign-in; nothing to turn off.")
    {:ok, :off}
  end

  defp turn_second_factor_requirement_off(org_id, row) do
    case KilnCMS.CMS.override_site_second_factor_policy(row,
           actor: KilnCMS.SystemActor.new(:operator),
           tenant: org_id
         ) do
      {:ok, _row} ->
        IO.puts("Turned off the two-step sign-in requirement (it was: #{row.required_for}).")
        IO.puts("The change reaches every node now, and is in the site's security log.")
        {:ok, :off}

      {:error, error} ->
        {:error,
         "Could not turn off the two-step sign-in requirement: #{Exception.message(error)}"}
    end
  end

  @doc """
  Reset an account's two-step sign-in from the server (#3844): the only way
  to reset a platform admin's, and the way back in for an installation whose
  only platform admin lost their authenticator app, every recovery code and
  every passkey. The accounts console refuses a platform admin's account
  (`KilnCMS.Accounts.Errors.PlatformAdminTarget`); shell access to the host
  is the gate here.

      bin/kiln_cms rpc 'KilnCMS.Release.reset_second_factor("ops@example.com")'
      bin/kiln_cms rpc 'KilnCMS.Release.reset_second_factor("6f1c…-uuid")'

  The argument is the account's email address or id. `opts` is reserved and
  takes nothing yet.

  It does what the console's reset does, in one transaction: removes the
  authenticator app, its recovery codes and every passkey, and ends every
  session and remember-me cookie. It records `second_factor_reset` with
  `via: release` and no actor in the security log of every site the account
  belongs to (a legacy account with no membership: the default site) and in
  the instance log, mails
  the account's owner, and tells **every platform admin** by email and in the
  bell (a platform notice, `second_factor_reset_from_server`). A notice that
  cannot be written rolls the reset back. It refuses an erased account and
  one with nothing to reset. The account sets up a new factor on its next
  sign-in, under the site's two-step sign-in rules.

  It runs `User.:reset_second_factor_from_server` as the
  `:release_second_factor_reset` system actor, which may run that action and
  nothing else, and which no person can run.

  Through `rpc`, not `eval`: ending the open sessions and sending the mail
  need the running application. Prints what it did and returns `{:ok,
  counts}` (`%{"totp" => 0 | 1, "recovery_codes" => n, "passkeys" => n}`) or
  `{:error, message}`. `rpc` exits 0 whatever this returns; a script that
  must fail on an error matches the result:

      bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.reset_second_factor("ops@example.com")'
  """
  @spec reset_second_factor(String.t(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def reset_second_factor(email_or_id, opts \\ []),
    do: run_reset_second_factor(email_or_id, opts, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_reset_second_factor(email_or_id, opts, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           :ok <- no_reset_opts(opts),
           {:ok, user} <- reset_account(email_or_id) do
        do_reset_second_factor(user)
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp no_reset_opts([]), do: :ok

  defp no_reset_opts(opts),
    do: {:error, "Unknown option(s): #{inspect(Keyword.keys(opts))}. It takes none."}

  defp reset_account(email_or_id) when is_binary(email_or_id) do
    lookup =
      case Ecto.UUID.cast(email_or_id) do
        {:ok, id} ->
          # authorize?: false — the operator's lookup at a shell on the host,
          # before any actor exists, only to name the account; the action
          # re-reads it under a row lock.
          KilnCMS.Accounts.get_user(id, authorize?: false, not_found_error?: false)

        :error ->
          # authorize?: false — the same operator lookup, by address.
          KilnCMS.Accounts.get_user_by_email(email_or_id,
            authorize?: false,
            not_found_error?: false
          )
      end

    case lookup do
      {:ok, %KilnCMS.Accounts.User{} = user} -> {:ok, user}
      {:ok, nil} -> {:error, "No account with the email address or id #{email_or_id}."}
      {:error, error} -> {:error, "Could not look the account up: #{Exception.message(error)}"}
    end
  end

  defp reset_account(_other),
    do: {:error, "Give the account's email address or id as a string."}

  defp do_reset_second_factor(user) do
    case KilnCMS.Accounts.reset_second_factor_from_server(user,
           actor: KilnCMS.SystemActor.new(:release_second_factor_reset)
         ) do
      {:ok, reset} ->
        IO.puts("Reset the two-step sign-in of #{user.email}.")

        IO.puts(
          "Its authenticator app, recovery codes and passkeys are gone and every session " <>
            "was signed out. The owner was emailed, every platform admin was told, and it " <>
            "is in the security log of each of its sites and in the instance security log."
        )

        {:ok, Ash.Resource.get_metadata(reset, :second_factor_reset_counts) || %{}}

      {:error, error} ->
        {:error, "Could not reset the two-step sign-in: #{Exception.message(error)}"}
    end
  end

  @doc """
  Replace the ML-DSA-65 provenance signing key Kiln generated (#3829), named by
  its key id or its row's id, with a new one. With no argument it prints the key's
  id, its state and this call, and changes nothing. The call it prints names the
  row when the key id was altered.

      bin/kiln_cms rpc 'KilnCMS.Release.rotate_provenance_signing_key()'
      bin/kiln_cms rpc 'KilnCMS.Release.rotate_provenance_signing_key("sha256:4f1c…")'

  The old key's private half is erased, so this can't be undone. What it signed
  can be verified if it could before, and this says whether it could. Otherwise
  that content has to be fired again. It doesn't revoke the old key. If the key leaked, list
  its id in `KILN_PROVENANCE_REVOKED_KEY_IDS` too. Refused while an ML-DSA-65 key
  is mounted, with provenance off, and on a runtime without ML-DSA-65.

  It runs `KilnCMS.Provenance.SigningKey`'s `:rotate` as the
  `:release_provenance_keys` system actor, which may rotate and forget these keys
  and nothing else, and records `provenance_key_rotated` with `via: release` and
  no actor in the instance security log, in the same transaction.

  Through `rpc`, not `eval`: another process may have another `SECRET_KEY_BASE`,
  or not see a mounted key, and would put a key in place that the servers can't
  use. Prints what it did and returns `{:ok, key_id}`, the active key's id after
  the call (`nil` when there is none), or `{:error, message}`. `rpc` exits 0
  whatever this returns; a script that must fail on an error matches the result:

      bin/kiln_cms rpc '{:ok, _} = KilnCMS.Release.rotate_provenance_signing_key("sha256:4f1c…")'
  """
  @spec rotate_provenance_signing_key(String.t() | nil) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  def rotate_provenance_signing_key(key_id \\ nil),
    do: run_rotate_provenance_signing_key(key_id, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_rotate_provenance_signing_key(key_id, serving?) do
    result =
      cond do
        not serving? -> {:error, @needs_running_node}
        is_nil(key_id) -> show_provenance_signing_key(MlDsaKey.state())
        is_binary(key_id) -> do_rotate_provenance_signing_key(String.trim(key_id))
        true -> {:error, "Give the id of the key to replace as a string."}
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  # Not "there is none": one may be signing.
  defp show_provenance_signing_key(%{source: :stored, key_id: nil}),
    do: {:error, MlDsaKey.describe(:unavailable)}

  defp show_provenance_signing_key(state) do
    rsa_status = Provenance.key_status()

    IO.puts(
      case state do
        %{source: :mounted, key_id: nil} -> "An ML-DSA-65 provenance signing key is mounted."
        %{source: :mounted} -> "The ML-DSA-65 provenance signing key is mounted: #{state.key_id}"
        %{source: :none} -> "No stored ML-DSA-65 provenance signing key was found."
        _stored -> "The stored ML-DSA-65 provenance signing key is #{shown_key_id(state.key_id)}"
      end
    )

    Enum.each(provenance_signing(state.problem, rsa_status), &IO.puts/1)
    with "" <> said <- what_it_signed(verifies(state, rsa_status), "it"), do: IO.puts(said)
    show_provenance_rotation(state)
    {:ok, state.key_id}
  end

  # Whether the key signs: that takes provenance on and a usable RSA key as well.
  defp provenance_signing(problem, rsa_status) do
    said =
      [
        if(not Provenance.enabled?(), do: "Provenance is off, so no manifest is signed."),
        if(problem, do: MlDsaKey.describe(problem)),
        rsa_problem(rsa_status)
      ]
      |> Enum.reject(&is_nil/1)

    if said == [], do: ["It signs manifests."], else: said
  end

  defp rsa_problem(:available), do: nil

  defp rsa_problem(status) do
    why =
      case status do
        {:revoked, key_id} -> "the RSA key #{key_id} is revoked"
        :undecryptable -> "the RSA key can't be decrypted with SECRET_KEY_BASE"
        :unverified -> "the stored RSA key is refused (see trust_provenance_rsa_key/0)"
        :unconfirmed_mail_key -> "the mail key it is set to is refused (see trust_dkim_key/0)"
        :missing -> "there is no usable RSA key"
      end

    "No manifest is signed without the RSA key, and #{why}."
  end

  defp verifies(state, rsa_status) do
    MlDsaKey.verifies(
      state.key_id,
      state.public_half,
      Provenance.KeyRegistry.additional(),
      rsa_status
    )
  end

  # `whose` is "it" or "the old one".
  defp what_it_signed(verifies, whose) do
    cant = "What #{whose} signed can't be verified"

    case verifies do
      :yes ->
        "What #{whose} signed can be verified."

      :signatures_only ->
        "The signatures #{whose} made can still be checked. Whether the content verifies also " <>
          "depends on the RSA key, and there is no usable one."

      :revoked ->
        "#{cant}, because the key is revoked. Fire that content again to sign it with a new key."

      :mismatch ->
        "#{cant}, because the key's row was changed outside Kiln. Fire that content again to " <>
          "sign it with a new key."

      :undecryptable ->
        "#{cant}, because no configured SECRET_KEY_BASE opens the key. Set the old secret and " <>
          "re-encrypt, or fire that content again to sign it with a new key."

      :unavailable ->
        "Whether what #{whose} signed can be verified could not be checked."

      # `nil` is no key to speak of. `:unsupported` has been said.
      _nothing_to_say ->
        nil
    end
  end

  defp show_provenance_rotation(%{rotation_refusal: nil} = state) do
    id = if well_formed_key_id?(state.key_id), do: state.key_id, else: state.row_id

    IO.puts("""
    Nothing changed. To replace it, which erases its private half and can't be undone:
      bin/kiln_cms rpc 'KilnCMS.Release.rotate_provenance_signing_key("#{id}")'\
    """)
  end

  defp show_provenance_rotation(%{rotation_refusal: reason}),
    do: IO.puts("Nothing changed. It can't be rotated: #{refusal(reason)}.")

  # A stored key's id is a column in the clear, so on an altered row it can be
  # anything, and what is printed here gets pasted into a shell.
  defp shown_key_id(key_id),
    do: if(well_formed_key_id?(key_id), do: key_id, else: inspect(key_id))

  defp well_formed_key_id?(key_id),
    do: Provenance.KeyRegistry.normalize_key_id(key_id) == {:ok, key_id}

  defp do_rotate_provenance_signing_key(id) do
    # Asked first: afterwards the active key is another one.
    before = MlDsaKey.state()

    with nil <- before.rotation_refusal,
         {:ok, row} <- provenance_signing_key_row(id),
         {:ok, %{key_id: new}} <- MlDsaKey.rotate(row.id, actor: MlDsaKey.shell()) do
      verifies = verifies(before, Provenance.key_status())
      IO.puts("Rotated the ML-DSA-65 provenance signing key. The new one is #{new}")
      IO.puts(what_it_signed(verifies, "the old one"))

      if verifies != :revoked do
        IO.puts(
          "This doesn't revoke the old one. If it leaked, list its id in " <>
            "KILN_PROVENANCE_REVOKED_KEY_IDS, restart every node, and fire that content again."
        )
      end

      IO.puts(
        "Keep a copy of the new public half outside the database. An outside verifier may " <>
          "need five minutes to see it. This is in the instance security log."
      )

      {:ok, new}
    else
      {:error, "" <> message} -> {:error, message}
      {:error, error} -> {:error, not_rotated(describe_key_error(error))}
      reason -> {:error, not_rotated(refusal(reason) <> ".")}
    end
  end

  defp not_rotated(why), do: "The signing key was not rotated: " <> why

  @doc """
  Delete a retired ML-DSA-65 provenance signing key that no configured secret
  opens (#3829), named by its key id, or by the row id
  `KilnCMS.Release.reencrypt_vault/1` reports it by.

      bin/kiln_cms rpc 'KilnCMS.Release.forget_provenance_signing_key("sha256:4f1c…")'

  Only for a key whose old `SECRET_KEY_BASE` is lost for good: with that secret,
  re-encrypting brings the key back, and once deleted nothing does. Such a key
  verifies nothing, unless its public half is registered as retired in the
  configuration, and re-encrypting reports it as unreadable every time. An
  active key is refused (rotate it first), and so is one that opens.

  Runs and records as `rotate_provenance_signing_key/1` does
  (`provenance_key_forgotten`), and through `rpc` for the same reason. Returns
  `{:ok, key_id}` or `{:error, message}`.
  """
  @spec forget_provenance_signing_key(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def forget_provenance_signing_key(key_id),
    do: run_forget_provenance_signing_key(key_id, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_forget_provenance_signing_key(key_id, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           {:ok, row} <- provenance_signing_key_row(key_id) do
        case MlDsaKey.forget(row, actor: MlDsaKey.shell()) do
          :ok ->
            IO.puts("Deleted the retired signing key #{shown_key_id(row.key_id)}.")
            IO.puts("This is in the instance security log.")
            {:ok, row.key_id}

          {:error, error} ->
            {:error, "The signing key was not deleted: #{describe_key_error(error)}"}
        end
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  Accept the RSA provenance signing key stored in the database, named by its id,
  when Kiln refuses it. With no argument it prints the key's id and whether Kiln
  uses it, and changes nothing.

      bin/kiln_cms rpc 'KilnCMS.Release.trust_provenance_rsa_key()'
      bin/kiln_cms rpc 'KilnCMS.Release.trust_provenance_rsa_key("sha256:4f1c…")'

  Kiln refuses a key it isn't known to have put there. That includes every key from
  release 1.18.1 or earlier until it is accepted once. **Compare the id with a copy kept
  outside the database first.** The id this prints is the stored key's, whoever
  made it, so it proves nothing by itself. With no such copy, mount a new key
  instead (`KILN_PROVENANCE_KEY_FILE`) and fire the content again.

  Accepting a key from an earlier release also seals it, and 1.18.1 can't read it
  there. So **run this once every node runs the new release**: a node still on 1.18.1
  signs nothing once it restarts, and neither does one after a rollback.

  Then fire everything again (`KilnCMS.Firing.Sweep.run()`). What was fired while the
  key was refused is unsigned, and that is more than what was published: the repair of
  formatted values (`repair_formatted_values/1`) fires what it rewrites too.

  Runs as the `:release_provenance_keys` system actor and records
  `provenance_key_trusted` in the instance security log, in the same transaction.
  Through `rpc`, as `rotate_provenance_signing_key/1`. Returns `{:ok, key_id}` or
  `{:error, message}`.
  """
  @spec trust_provenance_rsa_key(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def trust_provenance_rsa_key(key_id \\ nil),
    do: run_trust_provenance_rsa_key(key_id, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_trust_provenance_rsa_key(key_id, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           {:ok, row} <- provenance_rsa_key_row() do
        cond do
          is_nil(key_id) -> show_provenance_rsa_key(row)
          is_binary(key_id) -> do_trust_provenance_rsa_key(row, key_id)
          true -> {:error, "Give the key's id as a string."}
        end
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp provenance_rsa_key_row do
    # authorize?: false — the operator's lookup at a shell on the host. `:trust`
    # authorizes, and reads the row again under a lock.
    case KilnCMS.Firing.get_provenance_settings(authorize?: false, not_found_error?: false) do
      {:ok, nil} -> {:error, "No RSA provenance signing key is stored in the database."}
      {:ok, row} -> {:ok, row}
      {:error, _reason} -> {:error, "The stored signing key could not be read."}
    end
  end

  defp show_provenance_rsa_key(row) do
    case StoredRsaKey.identify(row) do
      {:ok, %{key_id: key_id}} ->
        IO.puts("The RSA provenance signing key in the database is #{key_id}")
        IO.puts(provenance_rsa_key_advice(StoredRsaKey.open(row), key_id))
        {:ok, key_id}

      {:error, :decrypt_failed} ->
        {:error, "The stored RSA provenance signing key can't be decrypted with SECRET_KEY_BASE."}

      {:error, :unusable} ->
        {:error, "What is stored as the RSA provenance signing key is not an RSA key."}
    end
  end

  defp provenance_rsa_key_advice({:ok, _pem}, _key_id), do: "Kiln accepts it. Nothing changed."

  defp provenance_rsa_key_advice({:error, _refused}, key_id) do
    """
    Kiln refuses it, because it isn't known to have put it there. A key from release
    1.18.1 or earlier has to be accepted once. Nothing changed.
    This id proves nothing by itself: compare it with a copy kept outside the database.
    Only if they are the same, accept the key:
      bin/kiln_cms rpc 'KilnCMS.Release.trust_provenance_rsa_key("#{key_id}")'\
    """
  end

  defp do_trust_provenance_rsa_key(row, key_id) do
    # The id is compared first, for an accepted key too: naming another one says
    # that the operator's copy and the stored key differ. An accepted key is then
    # left as it is: there is nothing to do or to record.
    with :ok <- named_rsa_key(row, key_id),
         {:error, _refused} <- StoredRsaKey.open(row),
         {:ok, row} <-
           KilnCMS.Firing.trust_provenance_rsa_key(row, key_id, actor: MlDsaKey.shell()) do
      Provenance.forget_stored_key()
      # Its boot job gives up while no RSA key can be used.
      Provenance.GenerateMlDsaKeyWorker.enqueue()
      IO.puts("Kiln now accepts the RSA provenance signing key #{row.key_id}.")

      IO.puts(
        "Whatever was fired while it was refused is unsigned. Fire everything again to sign it:\n" <>
          "  bin/kiln_cms rpc 'KilnCMS.Firing.Sweep.run()'\n" <>
          "This is in the instance security log."
      )

      {:ok, row.key_id}
    else
      {:ok, _pem} ->
        show_provenance_rsa_key(row)

      {:error, message} when is_binary(message) ->
        {:error, message}

      {:error, error} ->
        {:error, "The signing key was not accepted: #{Exception.message(error)}"}
    end
  end

  # Only for a key Kiln already accepts: `:trust` makes the comparison itself, on
  # the row it has locked, and says why it refuses.
  defp named_rsa_key(row, key_id) do
    with {:ok, _pem} <- StoredRsaKey.open(row),
         {:ok, %{key_id: stored}} <- StoredRsaKey.identify(row),
         false <- Provenance.KeyRegistry.normalize_key_id(key_id) == {:ok, stored} do
      {:error,
       "The id given is not the stored key's, which is #{stored} and which Kiln already " <>
         "accepts. If the id is from your own copy, find out who changed the stored key."}
    else
      _same_or_not_accepted -> :ok
    end
  end

  @doc """
  Accept the mail (DKIM) signing key, named by its id, when Kiln can't confirm that it
  saved the key or where it comes from (`KilnCMS.Mail.KeySource`). With no argument it
  prints the key's id, its source and whether it is confirmed, and changes nothing.

      bin/kiln_cms rpc 'KilnCMS.Release.trust_dkim_key()'
      bin/kiln_cms rpc 'KilnCMS.Release.trust_dkim_key("sha256:4f1c…")'

  That includes every key from release 1.19.0 or earlier, and every file or variable set
  in the console. Outgoing mail is signed with it
  meanwhile, and content is not (`signing_key: :dkim`). **Compare the id with a copy kept
  outside the database first**: the id this prints is the key's, whoever put it there.
  Check the source it prints too: a file or a variable must be the one you set. With no
  such copy, or if someone else may have read the database or a backup of it, rotate the
  key at `/editor/mail` instead: accepting it doesn't take it away from them.

  Accepting a key stored in Kiln moves it to where an earlier release can't read it. So
  **run this once every node runs the new release**: a node that doesn't sends mail
  unsigned. The selector and the DNS record stay the same.

  Runs as the `:release_provenance_keys` system actor and records
  `provenance_key_trusted` in the instance security log, in the same transaction. Returns
  `{:ok, key_id}` or `{:error, message}`.
  """
  @spec trust_dkim_key(String.t() | nil) :: {:ok, String.t()} | {:error, String.t()}
  def trust_dkim_key(key_id \\ nil), do: run_trust_dkim_key(key_id, serving?())

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_trust_dkim_key(key_id, serving?) do
    result =
      with true <- serving? || {:error, @needs_running_node},
           %{} = settings <- KilnCMS.Mail.get_settings() || {:error, "No mail key is set up."},
           {:ok, %{key_id: stored}} <- identify_dkim_key(settings) do
        cond do
          is_nil(key_id) -> show_dkim_key(settings, stored)
          is_binary(key_id) -> do_trust_dkim_key(settings, stored, key_id)
          true -> {:error, "Give the key's id as a string."}
        end
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp identify_dkim_key(settings) do
    with {:error, reason} <- MailKeySource.identify(settings),
         do: {:error, "The mail signing key can't be used: #{Keys.describe_error(reason)}."}
  end

  defp show_dkim_key(settings, stored) do
    IO.puts("The mail signing key is #{stored}, #{dkim_key_place(settings)}.")

    if MailKeySource.status(settings) == :confirmed do
      IO.puts("Kiln accepts it. Nothing changed.")
    else
      IO.puts("""
      Kiln can't confirm this key, so it doesn't sign content. A key from release 1.19.0 or
      earlier has to be accepted or rotated once, and a file or a variable accepted once.
      Nothing changed.
      This id proves nothing by itself: compare it with a copy kept outside the database,
      and check that the key's source above is the one you set. Only then accept it:
        bin/kiln_cms rpc 'KilnCMS.Release.trust_dkim_key("#{stored}")'
      Without a copy, or if someone else may have read the database or a backup of it,
      rotate the key at /editor/mail: accepting it doesn't take it away from them.\
      """)
    end

    {:ok, stored}
  end

  defp dkim_key_place(%{dkim_key_provider: :database}), do: "stored in the database"

  # `inspect/1`: the value is the row's, and goes to a terminal.
  defp dkim_key_place(%{dkim_key_provider: :env, dkim_key_provider_config: config}),
    do: "read from the environment variable #{inspect(config["var"] || "DKIM_PRIVATE_KEY")}"

  defp dkim_key_place(%{dkim_key_provider: :file, dkim_key_provider_config: config}),
    do: "read from the file #{inspect(config["path"])}"

  defp do_trust_dkim_key(settings, stored, key_id) do
    # The id is compared first, for an accepted key too, as `do_trust_provenance_rsa_key/2`.
    same? = Provenance.KeyRegistry.normalize_key_id(key_id) == {:ok, stored}

    case {same?, MailKeySource.status(settings)} do
      {false, _status} ->
        {:error,
         "The id given is not the mail signing key's, which is #{stored}. If the id is from " <>
           "your own copy, find out who changed the key."}

      {true, :confirmed} ->
        show_dkim_key(settings, stored)

      {true, _unconfirmed} ->
        case KilnCMS.Mail.trust_dkim_key(settings, key_id, actor: MlDsaKey.shell()) do
          {:ok, settings} ->
            # Its boot job gives up while the key that signs content is refused.
            if Keys.content_signed_with_mail_key?(),
              do: Provenance.GenerateMlDsaKeyWorker.enqueue()

            IO.puts(
              "Kiln now accepts the mail signing key #{stored}, #{dkim_key_place(settings)}."
            )

            IO.puts(
              "If it signs content too, fire everything again: what was fired meanwhile is unsigned.\n" <>
                "  bin/kiln_cms rpc 'KilnCMS.Firing.Sweep.run()'\n" <>
                "This is in the instance security log."
            )

            {:ok, stored}

          {:error, error} ->
            {:error, "The mail signing key was not accepted: #{Exception.message(error)}"}
        end
    end
  end

  defp provenance_signing_key_row(id) when is_binary(id) do
    id = String.trim(id)

    filter =
      case Ecto.UUID.cast(id) do
        {:ok, uuid} -> [id: uuid]
        :error -> [key_id: id]
      end

    # authorize?: false — the operator's lookup at a shell on the host, only to
    # name the row; the action authorizes and reads it again under a lock.
    case KilnCMS.Firing.list_provenance_signing_keys(
           authorize?: false,
           query: [select: [:id, :key_id], filter: filter]
         ) do
      {:ok, [row]} -> {:ok, row}
      {:ok, []} -> {:error, "No stored provenance signing key has the id #{id}."}
      {:error, _reason} -> {:error, "The stored signing keys could not be read."}
    end
  end

  defp provenance_signing_key_row(_other), do: {:error, "Give the key's id as a string."}

  defp describe_key_error(error) do
    case SigningKeyRefused.reason(error) do
      nil -> Exception.message(error)
      reason -> refusal(reason) <> "."
    end
  end

  defp refusal(reason), do: Exception.message(SigningKeyRefused.exception(reason: reason))

  # `serving?` is an argument only so the test can take the `eval` branch.
  @doc false
  def run_conversion(type, source, target, opts, serving?) do
    run_opts = [
      dry_run?: opts[:apply] != true,
      skip_invalid?: opts[:skip_invalid] == true,
      overwrite?: opts[:overwrite] == true,
      lines?: opts[:lines] == true,
      renames: Map.new(opts[:map] || %{})
    ]

    result =
      with true <- serving? || {:error, @needs_running_node},
           {:ok, org_id} <- KilnCMS.CMS.FieldConversion.org_id(opts[:org]),
           {:ok, report} = ok <-
             KilnCMS.CMS.FieldConversion.run(org_id, type, source, target, run_opts) do
        IO.puts(KilnCMS.CMS.FieldConversion.describe(report))
        ok
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  @doc """
  The release side of `bin/backup <command>` (#2234; `KilnCMS.Backups.CLI`
  has the commands, flags, JSON keys and exit codes).

  Not typed by hand. `rel/overlays/bin/backup` joins its arguments with
  newlines, base64-encodes them and passes that string literal, so nothing
  an operator types ever becomes part of an Elixir expression:

      bin/kiln_cms eval 'KilnCMS.Release.backup("bGlzdAo=")'   # bin/backup list

  `list`, `verify` and `preflight` arrive through `eval` and start only the
  repo, and `preflight` still checks the files when the repo can't start;
  `run`, `rescan` and `prune` arrive through `rpc` into the serving node and
  are refused under `eval` before anything starts.

  Exit codes are the CLI's: 0, 1 (the command failed) or 2 (a usage error),
  carried by `exit({:shutdown, code})`. `bin/kiln_cms eval` and `rpc` both exit
  with exactly that code and print no stack trace; under `rpc` the exit stays
  in the call's own process, so the serving node is untouched. It never
  halts the VM, which under `rpc` would stop the server.
  """
  @spec backup(String.t()) :: :ok
  def backup(encoded), do: run_backup(encoded, serving?())

  @doc false
  # `serving?` is an argument only so the test can take the `eval` branch.
  # Options are test seams: `:with_repo` (`Ecto.Migrator.with_repo/2`),
  # `:logger_to_stderr` (a 0-arity function; default: move the `:default`
  # handler to stderr, only inside a release) and `:cli` (options
  # passed on to `KilnCMS.Backups.CLI.main/2`).
  @spec run_backup(String.t(), boolean(), keyword()) :: :ok
  def run_backup(encoded, serving?, opts \\ []) do
    case decode_backup_argv(encoded) do
      {:ok, argv} when serving? ->
        backup_in_node(argv, opts)

      {:ok, argv} ->
        backup_beside_node(argv, opts)

      :error ->
        IO.puts("bin/backup: malformed arguments")
        exit({:shutdown, 2})
    end
  end

  @doc false
  # Newline-joined, base64 (what `printf '%s\n' "$@" | base64` writes).
  @spec decode_backup_argv(term()) :: {:ok, [String.t()]} | :error
  def decode_backup_argv(encoded) when is_binary(encoded) do
    with {:ok, decoded} <- Base.decode64(encoded),
         true <- String.valid?(decoded) do
      {:ok, split_argv(decoded)}
    else
      _ -> :error
    end
  end

  def decode_backup_argv(_other), do: :error

  defp split_argv(""), do: []

  defp split_argv(decoded) do
    case decoded |> String.split("\n") |> Enum.reverse() do
      ["" | rest] -> Enum.reverse(rest)
      all -> Enum.reverse(all)
    end
  end

  # `rpc`: the CLI's output goes to the caller's group leader (the operator's
  # terminal), and a monitor on it lets `run --wait` stop once they leave.
  defp backup_in_node(argv, opts) do
    ref = Process.monitor(Process.group_leader())
    cli = Keyword.merge([mode: :rpc, caller_ref: ref], Keyword.get(opts, :cli, []))
    {code, output} = KilnCMS.Backups.CLI.main(argv, cli)
    gone? = KilnCMS.Backups.CLI.caller_gone?(ref)
    Process.demonitor(ref, [:flush])
    finish_backup(code, if(gone?, do: [], else: output))
  end

  # `eval`: what must run inside the node is refused before `load_app`, so
  # nothing (repo, cache setting, logger) is touched for it; only `list`,
  # `verify` and `preflight` start the repo.
  defp backup_beside_node(argv, opts) do
    cli = Keyword.merge([mode: :eval], Keyword.get(opts, :cli, []))

    case KilnCMS.Backups.CLI.parse(argv) do
      {:ok, :preflight, _args} ->
        finish_backup(preflight(argv, cli, opts))

      {:ok, command, _args} ->
        if KilnCMS.Backups.CLI.reads_database?(command),
          do: backup_with_repo(argv, cli, opts),
          else: finish_backup(KilnCMS.Backups.CLI.main(argv, cli))

      {:usage, _message} ->
        finish_backup(KilnCMS.Backups.CLI.main(argv, cli))
    end
  end

  @doc false
  # `bin/backup preflight` and `mix kiln.backup.preflight`: start only the
  # repo, run the command and return `{code, output}`. Without the repo it
  # still checks the files. A finished report is kept however the repo stops:
  # against a server that never answers, `with_repo/2` exits when its stop
  # times out. Once the checks have started they never run a second time: an
  # error after that is `internal`, with no detail. This VM logs nothing:
  # its output is the command's alone. `opts` are `run_backup/3`'s seams,
  # and `:quiet_logs`.
  @spec preflight([String.t()], keyword(), keyword()) :: {0 | 1 | 2, iodata()}
  def preflight(argv, cli, opts) do
    Keyword.get(opts, :quiet_logs, &quiet_logs/0).()
    load_app()
    preflight_logger(cli[:mode], opts)
    private_connection_errors()
    with_repo = Keyword.get(opts, :with_repo, &Ecto.Migrator.with_repo/2)
    ref = make_ref()

    # `with_repo/2` runs this in this process.
    run = fn _repo ->
      send(self(), {ref, :started})
      send(self(), {ref, :result, KilnCMS.Backups.CLI.main(argv, cli)})
    end

    :ok = attempt_with_repo(with_repo, run)

    receive do
      {^ref, :result, result} ->
        receive do: ({^ref, :started} -> result)
    after
      0 ->
        receive do
          {^ref, :started} -> KilnCMS.Backups.CLI.internal_failure(argv)
        after
          # It never ran: the repo couldn't be started.
          0 -> KilnCMS.Backups.CLI.main(argv, Keyword.put(cli, :database, :unavailable))
        end
    end
  end

  # Nothing this VM logs reaches its output, including what the database
  # connections log about themselves. The command's output is printed, not
  # logged.
  defp quiet_logs, do: :logger.set_primary_config(:level, :none)

  # A boundary: any start failure counts as an unavailable database, and only
  # that is reported.
  defp attempt_with_repo(with_repo, run) do
    with_repo.(KilnCMS.Repo, run)
    :ok
  catch
    _kind, _reason -> :ok
  end

  # Mix logs to stdout too, which a `--json` reader parses.
  defp preflight_logger(:mix, opts),
    do: Keyword.get(opts, :logger_to_stderr, fn -> logger_to_stderr(:default) end).()

  defp preflight_logger(_mode, opts),
    do: Keyword.get(opts, :logger_to_stderr, &default_logger_to_stderr/0).()

  # This command sets show_sensitive_data_on_connection_error to false,
  # whatever the config says. Only this short-lived VM's settings change,
  # before its repo starts.
  defp private_connection_errors do
    config = Application.get_env(@app, KilnCMS.Repo, [])

    Application.put_env(
      @app,
      KilnCMS.Repo,
      Keyword.put(config, :show_sensitive_data_on_connection_error, false)
    )
  end

  defp backup_with_repo(argv, cli, opts) do
    load_app()
    Keyword.get(opts, :logger_to_stderr, &default_logger_to_stderr/0).()
    with_repo = Keyword.get(opts, :with_repo, &Ecto.Migrator.with_repo/2)

    case with_repo.(hd(repos()), fn _repo -> KilnCMS.Backups.CLI.main(argv, cli) end) do
      {:ok, {code, output}, _apps} ->
        finish_backup(code, output)

      {:error, _reason} ->
        message = KilnCMS.Backups.CLI.unreachable_message()
        finish_backup(KilnCMS.Backups.CLI.failure(argv, "database_unreachable", message))
    end
  end

  defp finish_backup({code, output}), do: finish_backup(code, output)

  defp finish_backup(code, output) do
    IO.write(output)
    if code == 0, do: :ok, else: exit({:shutdown, code})
  end

  # Only inside a release: a test or a dev VM keeps its logger as it is.
  defp default_logger_to_stderr do
    if System.get_env("RELEASE_NAME") not in [nil, ""], do: logger_to_stderr(:default)
    :ok
  end

  @doc false
  # Under `eval`, the logger writes to stdout, which a `--json` reader parses.
  # `logger_std_h` can't change its `type` in place, so the handler is
  # removed and added back on `:standard_error` with the same config.
  @spec logger_to_stderr(atom()) :: :ok | {:error, term()}
  def logger_to_stderr(handler_id) do
    with {:ok, %{module: :logger_std_h, config: config} = handler} <-
           :logger.get_handler_config(handler_id),
         :ok <- :logger.remove_handler(handler_id) do
      handler = Map.drop(handler, [:id, :module])

      :logger.add_handler(handler_id, :logger_std_h, %{
        handler
        | config: Map.put(config, :type, :standard_error)
      })
    else
      {:ok, _other_handler} -> :ok
      {:error, _} = error -> error
    end
  end

  # No `load_app`/`with_repo` here: unlike the tasks above, an import cannot
  # run on the bare repo `eval` gives, so it refuses rather than starting a
  # second copy of the application next to the serving one. `serving?` is an
  # argument only so the test can take the `eval` branch.
  @doc false
  def run_import(command, path, opts, serving? \\ serving?()) do
    result =
      if serving? do
        command.(path, opts, &IO.puts/1)
      else
        {:error, @needs_running_node}
      end

    with {:error, message} <- result, do: IO.puts(message)
    result
  end

  defp serving? do
    Enum.any?(Application.started_applications(), &match?({@app, _, _}, &1))
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
    read_through_unless_serving(serving?())
  end

  @doc false
  # Under `bin/kiln_cms eval` only the repo runs (`Ecto.Migrator.with_repo/2`),
  # not the content cache, so any read through `KilnCMS.Cache` crashed on the
  # missing Cachex table (`reserved_paths/0` did, via `Slugs`). Such a VM reads
  # straight from the database instead. Called over `rpc` on a serving node,
  # the live cache is left as it is.
  @spec read_through_unless_serving(boolean()) :: :ok
  def read_through_unless_serving(true), do: :ok

  def read_through_unless_serving(false) do
    config = Application.get_env(@app, KilnCMS.Cache, [])
    Application.put_env(@app, KilnCMS.Cache, Keyword.put(config, :enabled, false))
  end
end
