defmodule KilnCMS.CMS.FieldGrantSync do
  @moduledoc """
  Config-sync for the per-field grants of custom roles (#2439): the sibling of
  `KilnCMS.CMS.FieldSync`. Field definitions travel in one document; which
  role may write or read which field travels in this one, made by
  `mix kiln.fields.export --grants` and read by the same `mix
  kiln.fields.import`, which tells the two apart by `"format"`.

  ## The document

      {
        "format": "kiln-role-field-grants",
        "version": 1,
        "roles": [
          {"name": "Blog editor",
           "field_grants": {"post": ["title", "custom_fields.summary"]},
           "field_read_grants": {"post": ["custom_fields.internal_notes"]}}
        ]
      }

  Why a document of its own (docs/field-sync.md, "Role field grants"):

    * **Authority.** A role is platform-admin only (`KilnCMS.Accounts.Role`);
      field definitions are any site admin's. One file would make every field
      import need the stronger right, or fail.
    * **Older builds.** A field-definitions reader ignores a top-level key it
      does not know, so a `"roles"` key would be dropped without a word by an
      older target. This format is refused there as not its document.
    * **What it moves.** Field sync moves a model; this moves access rules.
      Their diffs are read by different people.

  ## What is matched, and what is carried

  Roles are matched by **name**, unique per site. Only `field_grants` and
  `field_read_grants` travel; a role's other axes, its description and its
  members stay as each environment has them. A role in the file is written
  with **exactly** the file's two maps (a type key the file leaves out is
  removed, which lifts that type's restriction): both keys are required, so
  a file cannot lift a role's restrictions by leaving a map out. A grant the
  file adds to a type's list is written as any other difference: only the
  removal of a whole type key is gated (below), since that one turns a
  restricted type into an unrestricted one without naming what it lets in.

  **Removing a type key widens access**: a role with no entry for a type is
  unrestricted on it. So a role whose stored map has a type key the file's
  lacks is *blocked*, and nothing is written, unless `allow_widening?: true`
  (`--allow-widening`). Every other difference is written as the file says.

  A role the target does not have is refused, and nothing is written: an
  import never creates a role (who holds it is a decision for each
  environment). A role the target has and the file does not list is kept,
  and listed. Roles are never deleted.

  **Membership grants are not carried.** A membership is one person on one
  site; people differ between environments, and matching them by email would
  let a staging file change a production account's access.

  A grant may name a type or field the target does not have. The role stores
  it as it is, as the team screen does, with a warning: it grants nothing
  until a field of that name exists (the pickers show it as not found).

  The import runs through `KilnCMS.Accounts.update_role/3` as the actor, so
  the role's policies (platform admin) and validations (the grant shape, a
  read grant names a private field) apply. A dry run is the whole import in a
  transaction it rolls back; an apply is one transaction. Narrowing a role
  ends its members' live sessions (`Changes.EvictRoleMembers`) once the
  transaction commits, never in a dry run.
  """

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ConsoleOrigin
  alias KilnCMS.AfterCommit
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldDefinition
  alias KilnCMS.Repo

  @format "kiln-role-field-grants"
  @version 1
  @maps ~w(field_grants field_read_grants)
  @role_keys ["name" | @maps]

  @type report :: map()

  @doc "The `format` marker of the document."
  @spec format() :: String.t()
  def format, do: @format

  @doc "The document version this release reads and writes."
  @spec version() :: pos_integer()
  def version, do: @version

  # --- export ----------------------------------------------------------------

  @doc """
  The site's custom roles' field grants as a document map, roles by name.

  Options: `actor:` (a platform admin), `tenant:` (the org id).
  """
  @spec export(keyword()) :: {:ok, map()} | {:error, :forbidden}
  def export(opts) do
    with {:ok, roles} <- roles(opts) do
      docs = roles |> Enum.sort_by(& &1.name) |> Enum.map(&role_doc/1)
      {:ok, %{"format" => @format, "version" => @version, "roles" => docs}}
    end
  end

  defp role_doc(role),
    do: Map.new(@role_keys, &{&1, if(&1 == "name", do: role.name, else: stored(role, &1))})

  # The role read is a filter: an actor its policy refuses reads no roles
  # rather than an error, which would export an empty document and refuse
  # every role of an import as missing. So the right is asked first, as a
  # role write: the import writes roles, and the export hands out what a
  # write would need.
  defp roles(opts) do
    org_id = org_id(opts)

    if Accounts.can_create_role?(opts[:actor], %{org_id: org_id}),
      do: Accounts.list_roles_for_org(org_id, actor: opts[:actor]),
      else: {:error, :forbidden}
  end

  defp org_id(opts), do: opts[:tenant] || Accounts.default_org_id()

  defp stored(role, key), do: Map.get(role, String.to_existing_atom(key)) || %{}

  # --- import ----------------------------------------------------------------

  @doc """
  Plan, and optionally apply, a grants document. Returns `{:ok, report}`, or
  `{:error, report}` when the document is invalid or a write was refused
  (`report.errors`); nothing is written in any `:error` case.

  Options: `actor:` (a platform admin), `tenant:`, `apply?:` (default
  `false` — a dry run), `allow_widening?:` (let the file remove a type key
  from a role's map, lifting that type's restriction).
  """
  @spec import_doc(map(), keyword()) :: {:ok, report()} | {:error, :forbidden | report()}
  def import_doc(doc, opts) do
    apply? = Keyword.get(opts, :apply?, false)

    with {:ok, stored} <- roles(opts) do
      case parse(doc) do
        {:error, problems} ->
          {:error, %{empty_report(apply?) | errors: document_errors(problems)}}

        {:ok, file_roles} ->
          plan_and_run(file_roles, stored, opts, apply?)
      end
    end
  end

  defp document_errors(problems), do: Enum.map(problems, &%{path: "document", messages: [&1]})

  defp empty_report(apply?),
    do: %{
      dry_run?: not apply?,
      applied?: false,
      ops: [],
      counts: %{},
      blocked: [],
      errors: [],
      untouched: [],
      warnings: []
    }

  # --- parsing ---------------------------------------------------------------

  defp parse(%{"format" => @format, "version" => @version, "roles" => roles})
       when is_list(roles) do
    {parsed, problems} =
      roles
      |> Enum.with_index()
      |> Enum.map(fn {role, i} -> parse_role(role, "roles[#{i}]") end)
      |> Enum.split_with(&match?({:ok, _}, &1))

    problems = Enum.flat_map(problems, fn {:error, ps} -> ps end) ++ duplicates(parsed)

    if problems == [], do: {:ok, Enum.map(parsed, &elem(&1, 1))}, else: {:error, problems}
  end

  defp parse(%{"format" => @format, "version" => version}),
    do:
      {:error,
       ["unsupported document version #{inspect(version)} (this release reads #{@version})"]}

  defp parse(_other), do: {:error, ["not a #{@format} document"]}

  defp parse_role(%{"name" => name} = role, path) when is_binary(name) do
    here = "#{path} (#{name})"

    problems =
      case Map.keys(role) -- @role_keys do
        [] -> []
        unknown -> ["#{here}: unknown key(s) #{Enum.join(Enum.sort(unknown), ", ")}"]
      end ++ Enum.flat_map(@maps, &map_problems(role, &1, here))

    if problems == [], do: {:ok, Map.take(role, @role_keys)}, else: {:error, problems}
  end

  defp parse_role(_other, path),
    do: {:error, ["#{path}: a role must be an object with a \"name\""]}

  # Both maps are required: a missing one would clear the role's restriction
  # on every type, which a file must say in so many words (`{}`).
  defp map_problems(role, key, here) do
    case Map.fetch(role, key) do
      :error ->
        ["#{here}: \"#{key}\" is missing (write {} for no restriction)"]

      {:ok, %{} = grants} ->
        for {type, entries} <- grants,
            not (is_list(entries) and Enum.all?(entries, &is_binary/1)),
            do: "#{here}: #{key}.#{type} must be a list of strings"

      {:ok, _other} ->
        ["#{here}: \"#{key}\" must be an object of type => list"]
    end
  end

  defp duplicates(parsed) do
    for {name, n} <- Enum.frequencies_by(parsed, fn {:ok, role} -> role["name"] end),
        n > 1,
        do: "role #{inspect(name)} is listed #{n} times"
  end

  # --- planning --------------------------------------------------------------

  defp plan_and_run(file_roles, stored, opts, apply?) do
    by_name = Map.new(stored, &{&1.name, &1})
    listed = MapSet.new(file_roles, & &1["name"])

    ops =
      for role <- file_roles, record = by_name[role["name"]], record != nil, do: op(role, record)

    errors =
      for %{"name" => name} <- file_roles,
          not Map.has_key?(by_name, name),
          do: %{
            path: "role/#{name}",
            messages: ["no role of that name on this site; add it under Team first"]
          }

    blocked = for %{removed: [_ | _]} = op <- ops, do: widening(op)

    report = %{
      empty_report(apply?)
      | ops: ops,
        blocked: blocked,
        counts: Enum.frequencies_by(ops, & &1.op),
        untouched:
          for(r <- Enum.sort_by(stored, & &1.name), r.name not in listed, do: "role/#{r.name}"),
        warnings: warnings(file_roles, org_id(opts), opts[:actor]),
        errors: errors
    }

    cond do
      errors != [] -> {:error, report}
      blocked != [] and not Keyword.get(opts, :allow_widening?, false) -> {:error, report}
      true -> execute(report, opts, apply?)
    end
  end

  defp widening(%{path: path, removed: removed}),
    do: %{
      path: path,
      reason:
        "the file removes #{Enum.join(removed, ", ")}, which lifts the role's " <>
          "restriction on that type (pass --allow-widening)"
    }

  defp op(role, record) do
    changes =
      for key <- @maps,
          type <- Enum.uniq(Map.keys(role[key]) ++ Map.keys(stored(record, key))),
          Map.get(role[key], type) != Map.get(stored(record, key), type),
          do: "#{key}.#{type}"

    removed =
      for key <- @maps,
          type <- Map.keys(stored(record, key)),
          not Map.has_key?(role[key], type),
          do: "#{key}.#{type}"

    %{
      op: if(changes == [], do: :unchanged, else: :update),
      kind: :role,
      path: "role/#{role["name"]}",
      attrs: Map.take(role, @maps),
      changes: Enum.sort(changes),
      removed: Enum.sort(removed),
      existing: record
    }
  end

  # A grant naming a type or a top-level custom field this site does not
  # have. Stored all the same (the role resource allows it); said out loud.
  defp warnings(file_roles, org_id, actor) do
    for role <- file_roles,
        key <- @maps,
        {type, entries} <- Enum.sort(role[key]),
        message <- type_warnings(ContentTypes.get(type, org_id), type, entries, org_id, actor),
        do: %{path: "role/#{role["name"]}", messages: ["#{key}.#{message}"]}
  end

  defp type_warnings(nil, type, _entries, _org_id, _actor),
    do: ["#{type}: this site has no type #{inspect(type)}; the grant stays unused until it does"]

  defp type_warnings(type_info, type, entries, org_id, actor) do
    named =
      for entry <- entries,
          ["custom_fields", field | _sub] <- [String.split(entry, ".")],
          uniq: true,
          do: field

    case named do
      [] ->
        []

      _some ->
        have = MapSet.new(top_field_names(type_info, org_id, actor))

        for field <- named, not MapSet.member?(have, field) do
          "#{type}: no custom field #{inspect(field)} on #{type} yet; " <>
            "the grant stays unused until there is one"
        end
    end
  end

  defp top_field_names(type_info, org_id, actor) do
    # The caller's own read: it is a platform admin (checked in `roles/1`).
    opts = [actor: actor, tenant: org_id]

    definitions =
      case type_info do
        %{source: :dynamic, definition: %{id: id}} ->
          CMS.field_definitions_for_definition!(id, opts)

        %{type: atom} ->
          CMS.field_definitions_for!(atom, opts)
      end

    for d <- definitions, is_nil(FieldDefinition.parent_id(d)), do: d.name
  end

  # --- applying --------------------------------------------------------------

  defp execute(report, opts, apply?) do
    result =
      AfterCommit.deferring(fn ->
        Repo.transaction(fn -> in_transaction(report, opts, apply?) end)
      end)

    case result do
      {:ok, :ok} ->
        {:ok, %{report | applied?: true}}

      {:error, :dry_run} ->
        {:ok, report}

      {:error, {:errors, errors}} ->
        {:error, %{report | errors: errors}}

      # An Ash action that fails inside our transaction can abort it and
      # surface its own error here, not through `Repo.rollback/1`.
      {:error, error} ->
        {:error, %{report | errors: [%{path: "document", messages: messages(error)}]}}
    end
  end

  defp in_transaction(report, opts, apply?) do
    case run_ops(report.ops, opts) do
      :ok when apply? -> :ok
      :ok -> Repo.rollback(:dry_run)
      {:error, errors} -> Repo.rollback({:errors, errors})
    end
  end

  defp run_ops(ops, opts) do
    write = [actor: opts[:actor], context: AfterCommit.context()]

    Enum.reduce_while(ops, :ok, fn
      %{op: :unchanged}, :ok ->
        {:cont, :ok}

      %{op: :update, existing: role, attrs: attrs, path: path}, :ok ->
        case Accounts.update_role(role, attrs, write) do
          {:ok, _role} -> {:cont, :ok}
          {:error, error} -> {:halt, {:error, [%{path: path, messages: messages(error)}]}}
        end
    end)
  end

  defp messages(%{errors: errors}) when is_list(errors),
    do: Enum.map(errors, &Exception.message/1)

  defp messages(error), do: [Exception.message(error)]

  # --- command line glue -----------------------------------------------------

  @doc "The refusal a forbidden export or import of this document prints."
  @spec forbidden_message(term()) :: String.t()
  def forbidden_message(actor) do
    if ConsoleOrigin.withholds?(actor),
      do:
        "Role grants cannot be changed on this node while the console shares an origin " <>
          "with delivered pages: set KILN_CONSOLE_HOST (docs/account-administration.md).",
      else: "That user cannot manage roles (platform admin only)."
  end

  # --- text ------------------------------------------------------------------

  @doc "A plain-text rendering of a report: the diff, then warnings and errors."
  @spec describe(report()) :: String.t()
  def describe(report) do
    lines =
      for %{op: :update, path: path, changes: changes} <- report.ops,
          do: "~ #{path}: #{Enum.join(changes, ", ")}"

    kept = for path <- report.untouched, do: "? #{path} (not in the file)"

    summary =
      "#{Map.get(report.counts, :update, 0)} role(s) to update, " <>
        "#{Map.get(report.counts, :unchanged, 0)} unchanged" <>
        if(report.untouched == [],
          do: "",
          else: ", #{length(report.untouched)} not in the file (kept)"
        )

    warnings =
      for %{path: path, messages: ms} <- report.warnings, m <- ms, do: "WARNING #{path}: #{m}"

    blocked =
      for %{path: path, reason: reason} <- report.blocked, do: "BLOCKED #{path}: #{reason}"

    errors =
      for %{path: path, messages: ms} <- report.errors,
          do: "ERROR #{path}: #{Enum.join(ms, "; ")}"

    Enum.join(lines ++ kept ++ [summary] ++ warnings ++ blocked ++ errors, "\n")
  end
end
