defmodule Mix.Tasks.Kiln.Migrations.Check do
  @moduledoc """
  Fails when a new migration would break the release still running during a
  rolling deploy (#1716).

  During a rolling deploy the new release migrates the database while nodes of
  the *old* release are still serving. A migration is only safe if the old code
  keeps working against the new schema. Kiln's policy is **expand → migrate →
  contract across releases**, and it is written out in `docs/releasing.md`
  ("Migrations: expand, migrate, contract"). This task enforces the mechanical
  half of it.

  It reads every migration **added** relative to a base ref (default
  `origin/main`) under `priv/repo/migrations`, `priv/repo/tenant_migrations`
  and the same directories of every overlay under `projects/*/`. Historical
  migrations are never re-judged: only what the diff adds is checked. Ash
  codegen writes the migrations, so this reads the generated files, not the
  resources.

  ## What it flags

  Only the forward direction (`def up` or `def change`) is read; `def down` is
  a rollback and is expected to undo things. The forward direction includes
  every function of the migration module it reaches, directly, through a
  capture (`&helper/1`, `execute(&helper/0)`) or through other functions: a
  `drop table` in a `defp` that `up` calls is judged and reported at the
  `defp` (#2736). The SQL of `repo().query!` / `Ecto.Adapters.SQL.query!` is
  read like `execute`'s, including inside an `execute` closure, and an
  `execute(@attr)` reads the attribute.

    * `drop table(...)` / `drop_if_exists table(...)` — the old release still
      reads the table.
    * `rename table(...)`, `rename table(...), :col, to: :new` — a rename is a
      drop as far as the old release is concerned.
    * `remove :col` inside `alter table` — the old release still selects it.
    * `modify :col, type` that **changes the type** — the previous type comes
      from `from:` when present, else from the column's last `add`/`modify` in
      the migration history. A column whose previous type cannot be found is
      flagged too, so a human looks.
    * `modify ... null: false` — the old release may still insert `NULL`
      (unless `from:` says the column was already `null: false`).
    * `add ... null: false` without `default:` on an existing table — the old
      release's inserts do not set the column. (Columns of a table created in
      the same statement are fine.)
    * `execute` raw SQL (heuristic, for review) mentioning `DROP TABLE`,
      `DROP COLUMN`, `DROP VIEW`, `DROP SCHEMA`, `DROP TYPE`, `RENAME`,
      `ALTER COLUMN ... TYPE` or `SET NOT NULL`. Dropping and re-creating a
      function or trigger is not flagged.
    * A removed, renamed or retyped column that a `kiln_reporting_v1` view
      references (#2295): a column of a viewed content table, or one of the
      `field_definitions` / `type_definitions` columns the views read.
      Postgres refuses to alter or drop a column a view reads, so the
      migration fails at deploy even when the old release no longer reads the
      column. The views are found in the migration history (`CREATE OR REPLACE
      VIEW kiln_reporting_v1.<table>`). Both the `up` and the `down` of the
      migration are checked, in the Ecto DSL and in raw `ALTER TABLE ... DROP
      COLUMN / RENAME COLUMN / ALTER COLUMN ... TYPE`; each must drop the
      table's view and its `_field_values` twin earlier in the same function,
      or in a function of the module it calls earlier (and re-create them),
      which is a `kiln:contract-ok` change like any
      other. A `kiln:contract-ok` marker does not excuse this rule: only
      dropping the views does. For the definition tables, every viewed
      table's pair must be dropped.
    * A non-concurrent `create index` / `create unique_index` on a table in
      `large_tables/0` — a plain `CREATE INDEX` blocks writes to the table for
      the whole build.
    * `concurrently: true` in a migration without
      `@disable_ddl_transaction true` — Postgres refuses `CREATE INDEX
      CONCURRENTLY` inside a transaction, so the deploy would fail at boot.
      Not overridable.
    * Forward code this check cannot read, so fails closed on (#2736): SQL
      built at run time (`execute(sql)`, `"ALTER ..." <> x`, `execute_file`),
      a call into a module outside a short list of standard-library modules
      that never reach the database (an app module, `Oban.Migration`, `Code`),
      `apply`, a function held in a variable, and `use`/`import` of any module
      but `Ecto.Migration` and that list. Interpolation is read as before: its
      literal parts are the SQL and the interpolated values are taken to be
      names. A `kiln:contract-ok` marker excuses such a statement; whoever
      writes it vouches that the code also changes no column the reporting
      views read.

  ## Overrides

  An override is explicit, lives in the migration, and names *why* it is safe.
  Put the marker comment on the line directly above the statement it excuses
  (an `alter table` block, an `execute`, a single `remove`), or at the end of
  that statement's first line:

      # kiln:contract-ok since v0.12.0 — nothing reads webhook_endpoints.secret after 0.12.0

  The version is the **release that stopped reading** the old shape. It must
  parse and must not be newer than the project's current version in `mix.exs`
  (that is, it must have shipped), and the reason after the dash must be
  present. A marker covers the flagged operations of the one statement it sits
  on or above — an `alter table` block with three `remove`s is one statement.

  An index build on a large table takes a different marker, since no release
  "stops reading" anything:

      # kiln:lock-ok — table is created empty in this same release

  A marker that is malformed, names an unshipped release, or excuses nothing is
  itself an error, so markers cannot be pasted around as boilerplate.

  ## A patch release carries no contract step

  `--patch-release` judges the tree as the release `mix.exs` names. For a
  patch (`1.18.2`, or a candidate of one) it reads every migration added since
  the previous patch's tag (`v1.18.1`) and **does not honour
  `kiln:contract-ok`**: a statement the marker would excuse is reported as
  `contract_in_patch`. A patch is what an updater may apply to a site with
  nobody present and roll back by swapping the image (ADR 0121), and both
  depend on the patch leaving alone everything the release before it reads.
  A contract step waits for the next minor. `kiln:lock-ok` still works.

  For a minor or major release the flag checks nothing and says so: those may
  carry a marked contract step, which the per-pull-request run has judged.

  The per-pull-request run cannot enforce this. No pull request knows whether
  the next release is a patch, and a migration cherry-picked onto a backport
  branch is not "added" relative to that branch. So this runs when the release
  is cut: by hand before tagging (`docs/releasing.md`), and again in
  `.github/workflows/release.yml`.

  ## Usage

      mix kiln.migrations.check                    # added vs origin/main
      mix kiln.migrations.check --base v0.12.0     # added vs another ref
      mix kiln.migrations.check path/to/migration.exs ...
      mix kiln.migrations.check --all              # every migration (history audit)
      mix kiln.migrations.check --patch-release    # the release in mix.exs, if a patch

  `--all` judges the whole history, which predates the policy; it is a report,
  not a gate. The task uses only the standard library and `git`, so it runs
  in a checkout with no `deps/` or `_build/`.
  """
  @shortdoc "Fails on a new migration that breaks the running release (expand/contract)"

  use Mix.Task

  @switches [base: :string, all: :boolean, patch_release: :boolean]

  @migration_globs [
    "priv/repo/migrations",
    "priv/repo/tenant_migrations",
    "projects/*/priv/repo/migrations",
    "projects/*/priv/repo/tenant_migrations"
  ]

  # Tables that grow with content, traffic or time. A non-concurrent index
  # build takes a SHARE lock that blocks writes for the length of the build,
  # which on these is long enough to stall editors and API writes mid-deploy.
  # Add a table here when it is expected to reach ~1M rows on a real site.
  @large_tables ~w(
    block_embeddings
    document_chunk_embeddings
    content_links
    content_view_days
    content_views
    document_events
    entries
    entries_versions
    federation_deliveries
    federation_seen_signatures
    form_submissions
    idempotent_requests
    media_derivatives
    media_items
    missed_paths
    notifications
    oban_jobs
    pages
    pages_versions
    posts
    posts_versions
    published_artifacts
    reference_edges
    referrer_days
    search_queries
    tag_embeddings
    taggings
    throttle_counters
    tokens
    webhook_deliveries
  )

  # The base-table columns the `kiln_reporting_v1` views reference
  # (`KilnCMS.Reporting.ViewSql.pinned_columns/0`; a test keeps them equal).
  # Hard-coded because this task reads the migrations with the standard
  # library alone.
  @reporting_pinned ~w(id org_id title slug locale audience state published_at inserted_at
                       updated_at custom_fields archived_at access_password_hash
                       type_definition_id)

  # The columns the views read from tables that are not viewed content tables,
  # keyed by table (`KilnCMS.Reporting.ViewSql.pinned_other_columns/0`).
  @reporting_pinned_other %{
    "field_definitions" =>
      ~w(name org_id type_definition_id content_type private field_type multiple link_of_id
         group_of_id),
    "type_definitions" => ~w(id org_id name path_segment)
  }

  @contract_marker "kiln:contract-ok"
  @lock_marker "kiln:lock-ok"
  @dash ~S"(?:—|–|--|-)"
  @contract_re Regex.compile!(
                 "^#\\s*kiln:contract-ok\\s+since\\s+v(?<version>\\S+)\\s+#{@dash}\\s+(?<reason>\\S.*?)\\s*$",
                 "u"
               )
  @lock_re Regex.compile!("^#\\s*kiln:lock-ok\\s+#{@dash}\\s+(?<reason>\\S.*?)\\s*$", "u")

  @contract_rules [
    :drop_table,
    :rename,
    :remove_column,
    :type_change,
    :set_not_null,
    :add_not_null,
    :raw_sql,
    :unanalyzable
  ]

  # The parts of a `def` whose code runs.
  @function_blocks [:do, :else, :rescue, :catch, :after]

  # `repo().query!(sql)`, `Ecto.Adapters.SQL.query!(repo(), sql)`: raw SQL
  # outside `execute`.
  @query_funs [:query, :query!, :query_many, :query_many!]

  # Modules a forward direction may call without the check losing sight of
  # what it does: none of them reaches the database. Any other module's code
  # (an app module, `Oban.Migration`, `Code`, `System`) is out of view, so a
  # call into it is flagged. `use` and `import` are held to the same list, plus
  # `Ecto.Migration` itself.
  @transparent_modules ~w(
    Kernel Enum String IO Map List Keyword Integer Float Atom Tuple MapSet Stream
    Regex Path Logger Jason Application DateTime NaiveDateTime Date Time Calendar
    Base URI Access Ecto.UUID Ecto.Query
    :crypto :erlang :lists :maps :binary :string :unicode :io_lib :timer
  )

  @sql_patterns [
    {~r/\bDROP\s+(?:MATERIALIZED\s+)?(?:TABLE|COLUMN|VIEW|SCHEMA|TYPE)\b/i, "DROP"},
    {~r/\bRENAME\b/i, "RENAME"},
    {~r/\bALTER\s+COLUMN\s+\S+\s+(?:SET\s+DATA\s+)?TYPE\b/i, "ALTER COLUMN ... TYPE"},
    {~r/\bSET\s+NOT\s+NULL\b/i, "SET NOT NULL"}
  ]

  @typedoc "One problem in one migration."
  @type finding :: %{
          file: String.t(),
          line: pos_integer(),
          rule: atom(),
          message: String.t()
        }

  @impl Mix.Task
  def run(argv) do
    {opts, paths, invalid} = OptionParser.parse(argv, strict: @switches)

    if invalid != [] do
      Mix.raise("kiln.migrations.check: unknown option(s) #{inspect(invalid)}")
    end

    version = project_version()

    if opts[:patch_release],
      do: run_patch_release(opts, paths, version),
      else: check(chosen_files(opts, paths), version, false)
  end

  defp chosen_files(opts, paths) do
    cond do
      paths != [] -> Enum.flat_map(paths, &expand_path/1)
      opts[:all] -> migration_files()
      true -> added_files(opts[:base] || "origin/main")
    end
  end

  defp run_patch_release(opts, paths, version) do
    if paths != [] or opts[:all] do
      Mix.raise("kiln.migrations.check: --patch-release takes no paths and no --all")
    end

    case patch_base(version) do
      :not_a_patch ->
        Mix.shell().info(
          "kiln.migrations.check: #{version} is not a patch release; " <>
            "--patch-release has nothing to check."
        )

      {:ok, base} ->
        check(added_files(opts[:base] || base), version, true)
    end
  end

  @doc """
  The tag a patch release's migrations are compared with: the previous patch
  of its line. `{:ok, "v1.18.1"}` for `1.18.2` and for `1.18.2-rc.1`,
  `:not_a_patch` for `1.19.0`.
  """
  @spec patch_base(Version.t()) :: {:ok, String.t()} | :not_a_patch
  def patch_base(%Version{patch: 0}), do: :not_a_patch

  def patch_base(%Version{major: major, minor: minor, patch: patch}),
    do: {:ok, "v#{major}.#{minor}.#{patch - 1}"}

  defp check(files, version, patch?) do
    all_files = migration_files()
    history = history_index(Enum.uniq(all_files ++ files))
    viewed = viewed_tables(Enum.uniq(all_files ++ files))

    findings =
      Enum.flat_map(files, fn file ->
        check_source(File.read!(file),
          file: file,
          version: version,
          columns: columns_before(history, file),
          viewed_tables: viewed,
          patch: patch?
        )
      end)

    report(findings, files, patch?)
  end

  defp report([], files, _patch?) do
    Mix.shell().info(
      "kiln.migrations.check: #{length(files)} new migration(s), none breaks the running release."
    )
  end

  defp report(findings, files, patch?) do
    shell = Mix.shell()

    Enum.each(findings, fn f ->
      shell.error("#{f.file}:#{f.line}: [#{f.rule}] #{f.message}")
    end)

    if patch? and Enum.any?(findings, &(&1.rule == :contract_in_patch)) do
      Mix.raise("""
      kiln.migrations.check: #{length(findings)} problem(s) in #{length(files)} migration(s).

      A patch release carries no contract-phase migration, with or without a
      kiln:contract-ok marker: an updater may apply a patch unattended and roll
      it back by swapping the image. Hold the migration for the next minor.
      See docs/releasing.md, "Patch releases and backports".
      """)
    end

    Mix.raise("""
    kiln.migrations.check: #{length(findings)} problem(s) in #{length(files)} migration(s).

    A migration must keep the release that is still running working (expand,
    then migrate, then contract in a LATER release). See docs/releasing.md,
    "Migrations: expand, migrate, contract". If the contract step is deliberate
    and the old shape has not been read since a shipped release, say so above
    the statement:

        # kiln:contract-ok since vX.Y.Z -- <what stopped reading it, and why it is safe>
    """)
  end

  @doc "Tables whose non-concurrent index builds are flagged."
  @spec large_tables() :: [String.t()]
  def large_tables, do: @large_tables

  ## Discovery

  @doc """
  Every migration file in the checked directories, oldest first (by the
  timestamp prefix, across directories).
  """
  @spec migration_files() :: [String.t()]
  def migration_files do
    @migration_globs
    |> Enum.flat_map(&Path.wildcard(Path.join(&1, "*.exs")))
    |> Enum.sort_by(&{Path.basename(&1), &1})
  end

  @doc """
  Migration files added relative to `base`: tracked additions in the working
  tree (committed or not) plus untracked new files.

  A file present on the base and edited here is not "added" — a migration
  that has already run is never re-run, so editing it changes nothing on a
  deployed database.
  """
  @spec added_files(String.t()) :: [String.t()]
  def added_files(base) do
    case System.cmd("git", ["rev-parse", "--verify", "--quiet", base <> "^{commit}"],
           stderr_to_stdout: true
         ) do
      {_, 0} ->
        :ok

      _ ->
        Mix.raise(
          "kiln.migrations.check: base ref #{inspect(base)} does not resolve. " <>
            "Fetch it (git fetch origin main) or pass --base <ref>."
        )
    end

    pathspecs = Enum.map(@migration_globs, &Path.join(&1, "*.exs"))

    {diff, 0} =
      System.cmd(
        "git",
        ["diff", "--name-only", "--no-renames", "--diff-filter=A", base, "--" | pathspecs]
      )

    {untracked, 0} =
      System.cmd("git", ["ls-files", "--others", "--exclude-standard", "--" | pathspecs])

    (String.split(diff, "\n", trim: true) ++ String.split(untracked, "\n", trim: true))
    |> Enum.filter(&migration_path?/1)
    |> Enum.uniq()
    |> Enum.sort_by(&{Path.basename(&1), &1})
  end

  defp migration_path?(path) do
    dir = Path.dirname(path)
    String.ends_with?(path, ".exs") and Enum.any?(@migration_globs, &glob_match?(&1, dir))
  end

  defp glob_match?(glob, dir) do
    pattern =
      glob
      |> Regex.escape()
      |> String.replace("\\*", "[^/]+")

    Regex.match?(~r/^#{pattern}$/, dir)
  end

  defp expand_path(path) do
    if File.dir?(path), do: Path.wildcard(Path.join(path, "*.exs")) |> Enum.sort(), else: [path]
  end

  @doc "The project's version from `mix.exs` in the current directory."
  @spec project_version() :: Version.t()
  def project_version do
    with {:ok, source} <- File.read("mix.exs"),
         [_, version] <- Regex.run(~r/(?:@version|version:)\s+"([^"]+)"/, source),
         {:ok, parsed} <- Version.parse(version) do
      parsed
    else
      _ -> Mix.raise("kiln.migrations.check: cannot read the project version from mix.exs")
    end
  end

  ## Column history (for type-change detection)

  # %{basename_sort_key => [{table, column, type_string}]}, in file order.
  defp history_index(files) do
    files
    |> Enum.sort_by(&{Path.basename(&1), &1})
    |> Enum.map(fn file -> {Path.basename(file), column_events(File.read!(file))} end)
  end

  @doc """
  The `%{{table, column} => type}` state the migrations in `files` leave
  behind before `file` runs (ordered by timestamp prefix across directories).
  """
  @spec columns_before_file(Path.t(), [Path.t()]) :: %{{String.t(), String.t()} => String.t()}
  def columns_before_file(file, files \\ migration_files()) do
    files |> Enum.concat([file]) |> Enum.uniq() |> history_index() |> columns_before(file)
  end

  defp columns_before(history, file) do
    base = Path.basename(file)

    history
    |> Enum.take_while(fn {name, _} -> name < base end)
    |> Enum.flat_map(fn {_, events} -> events end)
    |> Enum.reduce(%{}, &apply_event/2)
  end

  defp apply_event({:set, table, column, type, _line}, acc),
    do: Map.put(acc, {table, column}, type)

  defp apply_event({:drop_table, table, _line}, acc),
    do: Map.reject(acc, fn {{t, _}, _} -> t == table end)

  defp apply_event({:create_table, _table, _line}, acc), do: acc

  @doc """
  The schema events a migration's forward direction declares, in source
  order: `{:create_table, table, line}`, `{:set, table, column, type, line}`
  (an `add` or `modify`) and `{:drop_table, table, line}`. Used to find a
  column's previous type, and which tables are new.
  """
  @spec column_events(String.t()) :: [tuple()]
  def column_events(source) do
    case parse(source) do
      {:ok, ast, _comments} -> ast |> forward_bodies() |> Enum.flat_map(&events(&1, nil))
      :error -> []
    end
  end

  defp events({op, meta, [table_ast, [{:do, block} | _]]}, _table)
       when op in [:create, :create_if_not_exists, :alter] do
    case table_name(table_ast) do
      nil ->
        []

      table when op == :alter ->
        events(block, table)

      table ->
        [{:create_table, table, meta[:line] || 0} | events(block, table)]
    end
  end

  defp events({op, meta, [{:table, _, _} = t | _]}, _) when op in [:drop, :drop_if_exists] do
    case table_name(t) do
      nil -> []
      table -> [{:drop_table, table, meta[:line] || 0}]
    end
  end

  defp events({op, meta, [col, type | _]}, table)
       when op in [:add, :add_if_not_exists, :modify] and is_binary(table) and is_atom(col) do
    [{:set, table, Atom.to_string(col), type_string(type), meta[:line] || 0}]
  end

  defp events({:__block__, _, stmts}, table), do: Enum.flat_map(stmts, &events(&1, table))
  defp events(_, _), do: []

  @doc "The base-table columns the reporting views reference."
  @spec reporting_pinned_columns() :: [String.t()]
  def reporting_pinned_columns, do: @reporting_pinned

  @doc "The columns the reporting views read from other tables, keyed by table."
  @spec reporting_pinned_other_columns() :: %{String.t() => [String.t()]}
  def reporting_pinned_other_columns, do: @reporting_pinned_other

  @doc """
  The tables that have a `kiln_reporting_v1` view, read from the SQL of the
  migrations in `files`.
  """
  @spec viewed_tables([Path.t()]) :: [String.t()]
  def viewed_tables(files) do
    files
    |> Enum.flat_map(fn file ->
      ~r/VIEW\s+kiln_reporting_v1\.([a-z0-9_]+)\s+WITH/i
      |> Regex.scan(File.read!(file), capture: :all_but_first)
      |> List.flatten()
    end)
    |> Enum.map(&String.replace_suffix(&1, "_field_values", ""))
    |> Enum.uniq()
  end

  ## Checking one migration

  @doc """
  Every problem in one migration's source.

  Options: `:file` (for messages), `:version` (the project's current
  `Version`, bounding a marker's `since`), `:columns` (the
  `%{{table, column} => type}` state before this migration; unknown columns
  make a `modify` without `from:` suspicious), `:large_tables`.
  """
  @spec check_source(String.t(), keyword()) :: [finding()]
  def check_source(source, opts) do
    file = Keyword.get(opts, :file, "migration.exs")

    case parse(source) do
      {:ok, ast, comments} ->
        bodies = forward_bodies(ast)
        own = Enum.flat_map(bodies, &events(&1, nil))
        attrs = attributes(ast)

        ctx = %{
          file: file,
          columns: Keyword.get(opts, :columns, %{}),
          own_events: own,
          new_tables: Map.new(for({:create_table, t, _} <- own, do: {t, true})),
          large: Keyword.get(opts, :large_tables, @large_tables),
          attrs: attrs,
          executes: executes(bodies, attrs),
          no_transaction?: disables_ddl_transaction?(ast)
        }

        viewed = Keyword.get(opts, :viewed_tables, [])
        {module_findings, module_units} = module_findings(ast, ctx)
        raw = Enum.uniq(Enum.flat_map(bodies, &walk(&1, nil, ctx)) ++ module_findings)
        pins = Enum.uniq(Enum.flat_map(all_bodies(ast), &pin_findings(&1, ctx, viewed)))
        units = Enum.flat_map(bodies, &units/1) ++ module_units

        {markers, marker_errors} =
          markers(comments, file, Keyword.get(opts, :version, Version.parse!("0.0.0")))

        apply_markers(raw, markers, units, file, Keyword.get(opts, :patch, false)) ++
          marker_errors ++ pins

      :error ->
        [%{file: file, line: 1, rule: :unparseable, message: "the migration does not parse"}]
    end
    |> Enum.sort_by(&{&1.line, &1.rule})
  end

  defp parse(source) do
    case Code.string_to_quoted_with_comments(source,
           token_metadata: true,
           columns: false,
           emit_warnings: false
         ) do
      {:ok, ast, comments} -> {:ok, ast, comments}
      _ -> :error
    end
  end

  # The bodies of `def up` and `def change` — the forward direction — with the
  # module's own functions they call inlined (#2736).
  defp forward_bodies(ast), do: root_bodies(ast, [:up, :change])

  # Every function body that changes the schema: `up`, `down` and `change`.
  defp all_bodies(ast), do: root_bodies(ast, [:up, :down, :change])

  defp root_bodies(ast, names) do
    fns = functions(ast)

    {_, bodies} =
      Macro.prewalk(ast, [], fn
        {:def, _, [{name, _, args}, [{:do, body} | _]]} = node, acc
        when is_atom(name) and (args == [] or is_nil(args)) ->
          if name in names,
            do: {node, [expand_root(name, body, fns) | acc]},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies)
  end

  ## Following the module's own functions (#2736)

  # A migration can move its statements into a `defp` and call it from `up`,
  # or hand `execute` a capture of one. Each root is judged with the bodies of
  # the local functions it reaches inlined at their first call site, so a
  # statement in a helper is a statement of `up`. Its line stays its own (the
  # report and a marker point at the helper), and `:kiln_pos` records the call
  # path (`[call_line, ..., own_line]`), which orders it among the root's
  # statements for the reporting-view rule. Each function is inlined once per
  # root, which also ends recursion and cycles.

  # %{{name, arity} => [clause_body]} for every def/defp/defmacro/defmacrop.
  defp functions(ast) do
    {_, fns} =
      Macro.prewalk(ast, %{}, fn
        {kind, _, [head, blocks]} = node, acc
        when kind in [:def, :defp, :defmacro, :defmacrop] and is_list(blocks) ->
          {node, add_function(acc, function_key(head), blocks)}

        node, acc ->
          {node, acc}
      end)

    fns
  end

  defp add_function(fns, nil, _blocks), do: fns

  defp add_function(fns, key, blocks) do
    bodies = for {block, body} <- blocks, block in @function_blocks, do: body
    Map.update(fns, key, bodies, &(&1 ++ bodies))
  end

  defp function_key({:when, _, [head | _]}), do: function_key(head)

  defp function_key({name, _, args}) when is_atom(name) and is_list(args),
    do: {name, length(args)}

  defp function_key({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {name, 0}
  defp function_key(_), do: nil

  defp expand_root(name, body, fns) do
    {ast, _seen} = inline(annotate(body, []), fns, MapSet.new([{name, 0}]))
    ast
  end

  # Every node with a line gets `kiln_pos: prefix ++ [line]`.
  defp annotate(ast, prefix) do
    Macro.prewalk(ast, fn
      {form, meta, args} when is_list(meta) ->
        case meta[:line] do
          nil -> {form, meta, args}
          line -> {form, Keyword.put(meta, :kiln_pos, prefix ++ [line]), args}
        end

      node ->
        node
    end)
  end

  defp position(meta), do: meta[:kiln_pos] || [meta[:line] || 0]

  # Only the forward half of `execute/2` runs in this direction.
  defp inline({:execute, meta, [sql | rest]}, fns, seen) do
    {sql, seen} = inline(sql, fns, seen)
    {{:execute, meta, [sql | rest]}, seen}
  end

  # `&helper/0`, `&__MODULE__.helper/1`: the body, as a closure.
  defp inline({:&, meta, [{:/, _, [callee, arity]}]} = node, fns, seen) when is_integer(arity) do
    case local_name(callee) do
      {:ok, name} when is_map_key(fns, {name, arity}) ->
        {block, seen} = inline_function({name, arity}, meta, fns, seen)
        {{:fn, [], [{:->, [], [[], block]}]}, seen}

      _ ->
        {node, seen}
    end
  end

  defp inline({callee, meta, args}, fns, seen) when is_list(args) do
    case local_name(callee) do
      {:ok, name} when is_map_key(fns, {name, length(args)}) ->
        {args, seen} = inline(args, fns, seen)
        {block, seen} = inline_function({name, length(args)}, meta, fns, seen)
        {{:__block__, [], [{:__block__, [], args}, block]}, seen}

      _ ->
        {callee, seen} = inline(callee, fns, seen)
        {args, seen} = inline(args, fns, seen)
        {{callee, meta, args}, seen}
    end
  end

  defp inline(list, fns, seen) when is_list(list),
    do: Enum.map_reduce(list, seen, &inline(&1, fns, &2))

  defp inline({a, b}, fns, seen) do
    {a, seen} = inline(a, fns, seen)
    {b, seen} = inline(b, fns, seen)
    {{a, b}, seen}
  end

  defp inline(other, _fns, seen), do: {other, seen}

  # A function already inlined in this root (or the root itself) is not
  # inlined again: its statements are judged once, where it is first reached.
  defp inline_function(key, meta, fns, seen) do
    if MapSet.member?(seen, key) do
      {{:__block__, [], []}, seen}
    else
      seen = MapSet.put(seen, key)
      prefix = position(meta)

      fns
      |> Map.fetch!(key)
      |> Enum.map(&annotate(&1, prefix))
      |> inline(fns, seen)
      |> then(fn {bodies, seen} -> {{:__block__, [], bodies}, seen} end)
    end
  end

  defp local_name(name) when is_atom(name), do: {:ok, name}
  defp local_name({:., _, [{:__MODULE__, _, ctx}, name]}) when is_atom(ctx), do: {:ok, name}
  defp local_name({{:., _, _} = dot, _, []}), do: local_name(dot)
  defp local_name({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {:ok, name}
  defp local_name(_), do: :error

  # %{name => value} for the module's attributes, so `execute(@sql)` reads.
  defp attributes(ast) do
    {_, attrs} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [value]}]} = node, acc when is_atom(name) ->
          {node, Map.put(acc, name, value)}

        node, acc ->
          {node, acc}
      end)

    attrs
  end

  # Every raw SQL statement in `bodies`, as {position, line, text}: `execute`
  # and `repo().query!`-style calls. SQL this check cannot read is "".
  defp executes(bodies, attrs) do
    {_, found} =
      Macro.prewalk(bodies, [], fn node, acc ->
        case sql_statement(node) do
          {meta, sql} ->
            {node, [{position(meta), meta[:line] || 0, readable_sql(sql, attrs)} | acc]}

          nil ->
            {node, acc}
        end
      end)

    found
  end

  defp readable_sql(sql, attrs) do
    case sql_value(sql, attrs) do
      {:ok, text} -> text
      :error -> ""
    end
  end

  # The SQL argument of a statement that runs raw SQL, or nil. A closure
  # handed to `execute` is not SQL; the statements inside it are.
  defp sql_statement({:execute, _, [{:fn, _, _} | _]}), do: nil
  defp sql_statement({:execute, meta, [sql | _]}), do: {meta, sql}

  defp sql_statement({{:., _, [{:__aliases__, _, [:Ecto, :Adapters, :SQL]}, fun]}, meta, args})
       when fun in @query_funs and length(args) >= 2,
       do: {meta, Enum.at(args, 1)}

  defp sql_statement({{:., _, [_receiver, fun]}, meta, [sql | _]}) when fun in @query_funs,
    do: {meta, sql}

  defp sql_statement(_), do: nil

  defp disables_ddl_transaction?(ast) do
    {_, found} =
      Macro.prewalk(ast, false, fn
        {:@, _, [{:disable_ddl_transaction, _, [true]}]} = node, _ -> {node, true}
        node, acc -> {node, acc}
      end)

    found
  end

  ## The walk

  # `table` is nil at the top level, `{:create, name}` inside `create table`
  # and `{:alter, name}` inside `alter table`.
  # A table whose name is not a literal (`alter table(name)` in a `for`) is
  # still checked, as "?".
  defp walk({op, _meta, [{:table, _, _} = table_ast, [{:do, block} | _]]}, _table, ctx)
       when op in [:create, :create_if_not_exists, :alter] do
    walk(block, {kind(op), table_name(table_ast) || "?"}, ctx)
  end

  defp walk({op, meta, [{index, _, [t | rest]}]}, _table, ctx)
       when op in [:create, :create_if_not_exists] and index in [:index, :unique_index] do
    index_findings(meta, table_name_value(t), List.last(rest), ctx)
  end

  defp walk({op, meta, [{:table, _, _} = t | _]}, _table, ctx)
       when op in [:drop, :drop_if_exists] do
    [
      finding(ctx, meta, :drop_table, "drops table #{inspect(table_name(t))}",
        hint: "the running release still reads it; drop it in a later release"
      )
    ]
  end

  defp walk({:rename, meta, [{:table, _, _} = t, [to: to]]}, _table, ctx) do
    [
      finding(
        ctx,
        meta,
        :rename,
        "renames table #{inspect(table_name(t))} to #{inspect(table_name(to))}",
        hint: "add the new table, backfill, and drop the old one a release later"
      )
    ]
  end

  defp walk({:rename, meta, [{:table, _, _} = t, col, [to: to]]}, _table, ctx) do
    [
      finding(
        ctx,
        meta,
        :rename,
        "renames column #{inspect(table_name(t))}.#{col} to #{to}",
        hint: "add the new column, backfill, and drop the old one a release later"
      )
    ]
  end

  defp walk({op, meta, [col | _]}, {:alter, table}, ctx)
       when op in [:remove, :remove_if_exists] do
    [
      finding(ctx, meta, :remove_column, "removes column #{table}.#{col}",
        hint: "the running release still selects it; remove it in a later release"
      )
    ]
  end

  # A table created in this same migration has no reader in the running
  # release, so adding to or reshaping it cannot break one. (Dropping or
  # renaming it is still reported: rare, and worth a look.)
  defp walk({op, _meta, _args}, {:alter, table}, ctx)
       when op in [:modify, :add, :add_if_not_exists] and is_map_key(ctx.new_tables, table),
       do: []

  defp walk({:modify, meta, [col, type | rest]}, {:alter, table}, ctx) do
    opts = keyword(List.first(rest))
    modify_findings(ctx, meta, table, col, type, opts)
  end

  defp walk({op, meta, [col, _type | rest]}, {:alter, table}, ctx)
       when op in [:add, :add_if_not_exists] do
    opts = keyword(List.first(rest))

    if Keyword.get(opts, :null) == false and not Keyword.has_key?(opts, :default) do
      [
        finding(ctx, meta, :add_not_null, "adds #{table}.#{col} as NOT NULL with no default",
          hint:
            "the running release's inserts do not set it; add a default, or add it " <>
              "nullable, backfill, and tighten it a release later"
        )
      ]
    else
      []
    end
  end

  # A closure runs its statements when the migration flushes; judge them.
  defp walk({:execute, _meta, [{:fn, _, _} = closure | _]}, table, ctx),
    do: walk(closure, table, ctx)

  defp walk({:execute, meta, [{:&, _, _} | _]}, _table, ctx) do
    [unanalyzable(ctx, meta, "`execute` is handed a function this check cannot follow")]
  end

  defp walk({:execute_file, meta, args}, _table, ctx) when is_list(args) do
    [unanalyzable(ctx, meta, "`execute_file` runs SQL from a file this check does not read")]
  end

  defp walk({:apply, meta, args}, _table, ctx) when is_list(args) do
    [unanalyzable(ctx, meta, "`apply` calls a function this check cannot follow")]
  end

  defp walk({{:., _, [_, :apply]}, meta, args}, _table, ctx) when is_list(args) do
    [unanalyzable(ctx, meta, "`apply` calls a function this check cannot follow")]
  end

  defp walk({:execute, meta, [sql | _]}, _table, ctx), do: sql_findings(ctx, meta, sql)

  # `repo().query!(sql)` and `Ecto.Adapters.SQL.query!(repo(), sql)`.
  defp walk({{:., _, [_, fun]}, meta, args} = node, _table, ctx)
       when fun in @query_funs and is_list(args) do
    case sql_statement(node) do
      {_, sql} -> sql_findings(ctx, meta, sql)
      nil -> [unanalyzable(ctx, meta, "a raw SQL call this check cannot read")]
    end
  end

  # A call into another module.
  defp walk({{:., _, [{:__aliases__, _, _} = module, fun]}, meta, args}, table, ctx)
       when is_atom(fun) and is_list(args),
       do: module_call(module, fun, meta, args, table, ctx)

  defp walk({{:., _, [module, fun]}, meta, args}, table, ctx)
       when is_atom(module) and is_atom(fun) and is_list(args),
       do: module_call(module, fun, meta, args, table, ctx)

  # A variable receiver: `row.id` is a field, `mod.drop()` a call chosen at
  # run time.
  defp walk({{:., _, [{name, _, c}, fun]}, meta, args}, _table, ctx)
       when is_atom(name) and is_atom(c) and is_atom(fun) and is_list(args) do
    if meta[:no_parens] == true and args == [], do: [], else: [dynamic_call(ctx, meta)]
  end

  # `repo().update_all(...)` and the like: the repo's data functions.
  defp walk({{:., _, [receiver, fun]}, _meta, args}, table, ctx)
       when is_atom(fun) and is_list(args),
       do: walk(receiver, table, ctx) ++ walk(args, table, ctx)

  # `fun.(...)`: an anonymous function this check cannot see into.
  defp walk({{:., _, [_fun]}, meta, args}, _table, ctx) when is_list(args),
    do: [dynamic_call(ctx, meta)]

  defp walk({:__block__, _, stmts}, table, ctx), do: Enum.flat_map(stmts, &walk(&1, table, ctx))

  defp walk({_, _, args}, table, ctx) when is_list(args),
    do: Enum.flat_map(args, &walk(&1, table, ctx))

  defp walk(list, table, ctx) when is_list(list), do: Enum.flat_map(list, &walk(&1, table, ctx))
  defp walk({a, b}, table, ctx), do: walk(a, table, ctx) ++ walk(b, table, ctx)
  defp walk(_, _, _), do: []

  defp kind(:alter), do: :alter
  defp kind(_), do: :create

  defp sql_findings(ctx, meta, sql) do
    case sql_value(sql, ctx.attrs) do
      {:ok, text} ->
        for {re, label} <- @sql_patterns, Regex.match?(re, text) do
          finding(ctx, meta, :raw_sql, "raw SQL contains #{label} (heuristic; review it)",
            hint:
              "if it drops, renames or retypes something the running release reads, it " <>
                "belongs in a later release"
          )
        end

      :error ->
        [unanalyzable(ctx, meta, "runs SQL built at run time (`#{short(sql)}`)")]
    end
  end

  defp module_call(receiver, fun, meta, args, table, ctx) do
    name = module_name(receiver)

    if name in @transparent_modules do
      walk(args, table, ctx)
    else
      [
        unanalyzable(
          ctx,
          meta,
          "calls #{name || short(receiver)}.#{fun}/#{length(args)}, whose code this check cannot read"
        )
        | walk(args, table, ctx)
      ]
    end
  end

  defp dynamic_call(ctx, meta),
    do: unanalyzable(ctx, meta, "calls a function chosen at run time")

  # `use` and `import` of a module outside the transparent list: either can
  # bring in functions (even an `up`) whose code is not in this file.
  defp module_findings(ast, ctx) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {op, meta, [module | _]} = node, acc when op in [:use, :import] ->
          name = module_name(module)

          if name in @transparent_modules or name == "Ecto.Migration" do
            {node, acc}
          else
            hit =
              unanalyzable(
                ctx,
                meta,
                "`#{op} #{name || short(module)}` brings in code this check cannot read"
              )

            {node, [{hit, {meta[:line] || 1, end_line(node)}} | acc]}
          end

        node, acc ->
          {node, acc}
      end)

    {Enum.map(found, &elem(&1, 0)), Enum.map(found, &elem(&1, 1))}
  end

  defp module_name({:__aliases__, _, parts}) do
    if Enum.all?(parts, &is_atom/1), do: Enum.map_join(parts, ".", &Atom.to_string/1)
  end

  defp module_name(module) when is_atom(module), do: inspect(module)
  defp module_name(_), do: nil

  defp short(ast), do: ast |> Macro.to_string() |> String.slice(0, 60)

  defp unanalyzable(ctx, meta, what) do
    finding(ctx, meta, :unanalyzable, "#{what}, so it cannot be judged",
      hint:
        "write the statement out in this migration (literal SQL, or the migration DSL in " <>
          "`up`/`change` or a function of this module), or, if it changes nothing the " <>
          "running release reads, say so with a kiln:contract-ok marker above it"
    )
  end

  defp modify_findings(ctx, meta, table, col, type, opts) do
    {from_type, from_opts} =
      case Keyword.fetch(opts, :from) do
        {:ok, {t, from_opts}} when is_list(from_opts) -> {type_string(t), from_opts}
        {:ok, t} -> {type_string(t), []}
        :error -> {previous_type(ctx, table, to_string(col), meta[:line] || 0), []}
      end

    new_type = type_string(type)

    type_findings(ctx, meta, "#{table}.#{col}", from_type, new_type) ++
      null_findings(ctx, meta, "#{table}.#{col}", opts, from_opts)
  end

  defp type_findings(ctx, meta, column, from_type, new_type) do
    cond do
      is_nil(from_type) ->
        [
          finding(
            ctx,
            meta,
            :type_change,
            "modifies #{column} to #{new_type}, and its previous type is unknown",
            hint: "add `from:` or check it is not a type change the running release cannot read"
          )
        ]

      from_type != new_type ->
        [
          finding(
            ctx,
            meta,
            :type_change,
            "changes #{column} from #{from_type} to #{new_type}",
            hint: "add a new column of the new type, backfill, and drop the old one later"
          )
        ]

      true ->
        []
    end
  end

  defp null_findings(ctx, meta, column, opts, from_opts) do
    if Keyword.get(opts, :null) == false and Keyword.get(from_opts, :null) != false do
      [
        finding(ctx, meta, :set_not_null, "makes #{column} NOT NULL",
          hint:
            "the running release may still write NULL; tighten it in the release " <>
              "after the one that always sets it (and backfill first)"
        )
      ]
    else
      []
    end
  end

  defp previous_type(ctx, table, column, line) do
    own =
      for {:set, ^table, ^column, type, l} <- ctx.own_events, l < line, do: type

    List.last(own) || Map.get(ctx.columns, {table, column})
  end

  defp index_findings(meta, table, opts, ctx) do
    opts = keyword(opts)
    concurrent? = Keyword.get(opts, :concurrently) == true
    new_table? = Map.has_key?(ctx.new_tables, table)

    cond do
      concurrent? and not ctx.no_transaction? ->
        [
          finding(
            ctx,
            meta,
            :concurrent_in_transaction,
            "builds an index concurrently without `@disable_ddl_transaction true`",
            hint:
              "Postgres refuses CREATE INDEX CONCURRENTLY in a transaction; the deploy " <>
                "would fail at boot"
          )
        ]

      not concurrent? and not new_table? and table in ctx.large ->
        [
          finding(
            ctx,
            meta,
            :index_on_large_table,
            "builds an index on large table #{table} without `concurrently: true`",
            hint:
              "a plain CREATE INDEX blocks writes for the whole build; use " <>
                "`concurrently: true` in custom_indexes (or `mix ash.codegen <name> --concurrent-indexes`)"
          )
        ]

      true ->
        []
    end
  end

  defp finding(ctx, meta, rule, message, hint: hint) do
    %{file: ctx.file, line: meta[:line] || 1, rule: rule, message: "#{message}; #{hint}"}
  end

  # A viewed column removed, renamed or retyped. Not a contract rule: a marker
  # cannot excuse it, because the statement fails whatever the old release
  # reads. Dropping the views earlier in the same function body is the way out
  # (a drop in `up` does nothing for `down`, which runs on its own).
  defp pin_findings(body, ctx, viewed) do
    ctx = %{ctx | executes: executes([body], ctx.attrs)}

    {_, found} =
      Macro.prewalk(body, [], fn
        {:alter, meta, [{:table, _, _} = t, [{:do, block} | _]]} = node, acc ->
          table = table_name(t)
          {node, pinned_changes(block, table, meta, ctx, viewed) ++ acc}

        {:rename, meta, [{:table, _, _} = t, col, [to: _]]} = node, acc ->
          {node, pinned_hit(table_name(t), to_string(col), "renames", meta, ctx, viewed) ++ acc}

        node, acc ->
          {node, acc}
      end)

    found ++ raw_pin_findings(ctx, viewed)
  end

  defp pinned_changes(block, table, meta, ctx, viewed) do
    block
    |> List.wrap()
    |> Enum.flat_map(fn
      {:__block__, _, stmts} -> stmts
      stmt -> [stmt]
    end)
    |> Enum.flat_map(fn
      {op, m, [col | _]} when op in [:remove, :remove_if_exists] and is_atom(col) ->
        pinned_hit(table, to_string(col), "removes", m, ctx, viewed, meta)

      {:modify, m, [col, type | rest]} when is_atom(col) ->
        opts = keyword(List.first(rest))

        from =
          case Keyword.fetch(opts, :from) do
            {:ok, {t, _}} -> type_string(t)
            {:ok, t} -> type_string(t)
            :error -> previous_type(ctx, table, to_string(col), m[:line] || 0)
          end

        if from == type_string(type),
          do: [],
          else: pinned_hit(table, to_string(col), "retypes", m, ctx, viewed, meta)

      _ ->
        []
    end)
  end

  @raw_alter ~r/\bALTER\s+TABLE\s+(?:ONLY\s+)?(?:IF\s+EXISTS\s+)?(?:"?public"?\.)?"?([a-z0-9_]+)"?\s+((?:(?!\bALTER\s+TABLE\b)[^;])*)/i
  @raw_actions [
    {~r/\bDROP\s+COLUMN\s+(?:IF\s+EXISTS\s+)?"?([a-z0-9_]+)"?/i, "removes"},
    {~r/\bRENAME\s+(?:COLUMN\s+)?"?([a-z0-9_]+)"?\s+TO\b/i, "renames"},
    {~r/\bALTER\s+(?:COLUMN\s+)?"?([a-z0-9_]+)"?\s+(?:SET\s+DATA\s+)?TYPE\b/i, "retypes"}
  ]

  # The same changes written as raw SQL in an `execute`.
  defp raw_pin_findings(ctx, viewed) do
    for {pos, line, sql} <- ctx.executes,
        [_, table, actions] <- Regex.scan(@raw_alter, sql),
        {re, verb} <- @raw_actions,
        [_, col] <- Regex.scan(re, actions),
        hit <- pinned_hit(table, col, verb, [line: line, kiln_pos: pos], ctx, viewed) do
      hit
    end
  end

  defp pinned_hit(table, col, verb, meta, ctx, viewed, outer \\ []) do
    line = meta[:line] || outer[:line] || 1
    pos = meta[:kiln_pos] || outer[:kiln_pos] || [line]

    case pinned_views(table, col, viewed) do
      [] ->
        []

      tables ->
        if Enum.all?(tables, &view_dropped_before?(ctx, &1, pos)) do
          []
        else
          [
            %{
              file: ctx.file,
              line: line,
              rule: :reporting_view_pin,
              message:
                "#{verb} #{table}.#{col}, which the kiln_reporting_v1 views reference; " <>
                  "Postgres refuses it while they exist. Drop kiln_reporting_v1." <>
                  "#{Enum.join(tables, " and ")} (each with its _field_values twin) earlier " <>
                  "in this function, re-create them after, and mark the contract change; " <>
                  "see docs/reporting.md"
            }
          ]
        end
    end
  end

  # The viewed content tables whose views read `table.col`: the table itself
  # for a content-table column, every viewed table for a definition-table one.
  defp pinned_views(table, col, viewed) do
    cond do
      table in viewed and col in @reporting_pinned -> [table]
      col in Map.get(@reporting_pinned_other, table, []) -> viewed
      true -> []
    end
  end

  # An `execute` ahead of `pos`, in the same function body (or a function of
  # the module it calls first), that drops the table's view and its
  # `_field_values` twin. Positions are call paths, compared as lists.
  defp view_dropped_before?(ctx, table, pos) do
    Enum.all?([table, "#{table}_field_values"], fn view ->
      Enum.any?(ctx.executes, fn {p, _line, sql} ->
        p < pos and sql =~ ~r/DROP\s+VIEW\s+(IF\s+EXISTS\s+)?kiln_reporting_v1\.#{view}\b/i
      end)
    end)
  end

  ## Markers

  # A statement a marker can bind to: {start_line, end_line}.
  defp units(body) do
    {_, acc} =
      Macro.prewalk(body, [], fn
        {name, meta, args} = node, acc when is_atom(name) and is_list(args) ->
          if meta[:line], do: {node, [{meta[:line], end_line(node)} | acc]}, else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp end_line(node) do
    {_, max} =
      Macro.prewalk(node, 0, fn
        {_, meta, _} = n, acc when is_list(meta) ->
          lines =
            [
              meta[:line],
              get_in(meta, [:end, :line]),
              get_in(meta, [:closing, :line]),
              get_in(meta, [:end_of_expression, :line])
            ]
            |> Enum.filter(&is_integer/1)

          {n, Enum.max([acc | lines])}

        n, acc ->
          {n, acc}
      end)

    max
  end

  defp markers(comments, file, version) do
    comments
    |> Enum.filter(&(&1.text =~ @contract_marker or &1.text =~ @lock_marker))
    |> Enum.map(&parse_marker(&1, file, version))
    |> Enum.split_with(&match?({:marker, _, _}, &1))
    |> then(fn {ok, errors} -> {ok, Enum.map(errors, fn {:error, f} -> f end)} end)
  end

  defp parse_marker(%{line: line, text: text}, file, version) do
    text = String.trim(text)

    cond do
      text =~ @contract_marker ->
        with %{"version" => v} <- Regex.named_captures(@contract_re, text),
             {:ok, since} <- Version.parse(v) do
          shipped_marker(since, version, file, line)
        else
          _ -> {:error, malformed(file, line, "# kiln:contract-ok since vX.Y.Z -- <reason>")}
        end

      Regex.match?(@lock_re, text) ->
        {:marker, :lock, line}

      true ->
        {:error, malformed(file, line, "# kiln:lock-ok -- <reason>")}
    end
  end

  defp shipped_marker(since, version, file, line) do
    if Version.compare(since, version) == :gt do
      {:error,
       %{
         file: file,
         line: line,
         rule: :marker_unshipped,
         message:
           "marker names v#{since}, which has not shipped (mix.exs is at #{version}); " <>
             "name the release that stopped reading the old shape"
       }}
    else
      {:marker, :contract, line}
    end
  end

  defp malformed(file, line, shape) do
    %{
      file: file,
      line: line,
      rule: :malformed_marker,
      message: "malformed override marker; the shape is `#{shape}`"
    }
  end

  # `patch?`: a contract marker excuses nothing in a patch release. What it
  # would have excused is kept, under a rule of its own, so the report says
  # the marker was seen and why it did not count.
  defp apply_markers(findings, markers, units, file, patch?) do
    bound =
      Enum.map(markers, fn {:marker, kind, line} ->
        unit =
          units
          |> Enum.filter(fn {start, _} -> start >= line end)
          |> Enum.sort_by(fn {start, stop} -> {start, -stop} end)
          |> List.first()

        {kind, line, unit}
      end)

    remaining = Enum.flat_map(findings, &excuse(&1, bound, patch?))

    unused =
      for {kind, line, unit} <- bound, not Enum.any?(findings, &covers?(kind, unit, &1)) do
        %{
          file: file,
          line: line,
          rule: :unused_marker,
          message:
            "override marker excuses nothing; put it directly above the statement it " <>
              "covers, or delete it"
        }
      end

    remaining ++ unused
  end

  # What is left of one finding once the markers are applied.
  defp excuse(finding, bound, patch?) do
    case Enum.find(bound, fn {kind, _line, unit} -> covers?(kind, unit, finding) end) do
      nil -> [finding]
      {:contract, _line, _unit} when patch? -> [contract_in_patch(finding)]
      _excused -> []
    end
  end

  defp contract_in_patch(finding) do
    %{
      finding
      | rule: :contract_in_patch,
        message:
          finding.message <>
            " (kiln:contract-ok does not excuse this in a patch release; " <>
            "it waits for the next minor)"
    }
  end

  defp covers?(_kind, nil, _finding), do: false

  defp covers?(:contract, {start, stop}, f),
    do: f.rule in @contract_rules and f.line >= start and f.line <= stop

  defp covers?(:lock, {start, stop}, f),
    do: f.rule == :index_on_large_table and f.line >= start and f.line <= stop

  ## AST helpers

  defp table_name({:table, _, [name | _]}), do: table_name_value(name)
  defp table_name(_), do: nil

  defp table_name_value(name) when is_atom(name) and not is_nil(name), do: Atom.to_string(name)
  defp table_name_value(name) when is_binary(name), do: name
  defp table_name_value(_), do: nil

  defp keyword(list) when is_list(list) do
    if Enum.all?(list, &match?({k, _} when is_atom(k), &1)), do: list, else: []
  end

  defp keyword(_), do: []

  # `references(:t, type: :uuid)` is a :uuid column; the constraint is not the type.
  defp type_string({:references, _, [_table | rest]}) do
    rest |> List.first() |> keyword() |> Keyword.get(:type, :bigint) |> type_string()
  end

  defp type_string(type) when is_atom(type), do: inspect(type)
  defp type_string(type), do: Macro.to_string(type)

  # The text of a SQL argument, or :error when it is built at run time.
  # Interpolations contribute their literal parts: the interpolated values are
  # taken to be names and values, not SQL. A module attribute, a `<>` of
  # readable parts, and a call to one of the module's functions whose body is
  # one readable value (inlined by then) are read through.
  defp sql_value(sql, attrs, depth \\ 0)
  defp sql_value(_sql, _attrs, depth) when depth > 16, do: :error
  defp sql_value(sql, _attrs, _depth) when is_binary(sql), do: {:ok, sql}

  defp sql_value({:<<>>, _, parts}, _attrs, _depth),
    do: {:ok, parts |> Enum.filter(&is_binary/1) |> Enum.join(" ")}

  defp sql_value({sigil, _, [{:<<>>, _, _} = string, _]}, attrs, depth)
       when sigil in [:sigil_S, :sigil_s],
       do: sql_value(string, attrs, depth + 1)

  defp sql_value({:@, _, [{name, _, ctx}]}, attrs, depth) when is_atom(name) and is_atom(ctx) do
    case Map.fetch(attrs, name) do
      {:ok, value} -> sql_value(value, attrs, depth + 1)
      :error -> :error
    end
  end

  defp sql_value({:<>, _, [left, right]}, attrs, depth) do
    with {:ok, l} <- sql_value(left, attrs, depth + 1),
         {:ok, r} <- sql_value(right, attrs, depth + 1),
         do: {:ok, l <> r}
  end

  defp sql_value({:__block__, _, _} = block, attrs, depth) do
    case flatten_block(block) do
      [one] -> sql_value(one, attrs, depth + 1)
      _ -> :error
    end
  end

  defp sql_value(_, _attrs, _depth), do: :error

  defp flatten_block({:__block__, _, stmts}), do: Enum.flat_map(stmts, &flatten_block/1)
  defp flatten_block(other), do: [other]
end
