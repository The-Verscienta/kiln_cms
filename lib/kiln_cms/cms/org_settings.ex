# The injected `quote` is intentionally one long block — it mirrors a complete
# settings-resource definition, which is most readable kept together rather than
# fragmented across helpers. Same reasoning as `KilnCMS.CMS.Content` and
# `KilnCMS.CMS.Taxonomy`.
# credo:disable-for-this-file Credo.Check.Refactor.LongQuoteBlocks
defmodule KilnCMS.CMS.OrgSettings do
  @moduledoc """
  The shape every one-row-per-org settings resource shares (#1080).

  `SiteBranding`, `SiteCodeInjection`, `FormSpamSettings`,
  `SiteEditorialSettings`, `SiteLinkCheck`, `SiteCompliance`, `FeedSettings`,
  `SiteEmbedSettings` and `Federation.SiteFederation` are nine views of one
  idea: an admin-written row per organization, created lazily by an upsert on
  `:save` and never by a read, tenant-scoped, with the operator's config
  underneath as the default. They had grown into nine hand-copied blocks of
  the same DSL — the multitenancy strategy, the `writable?: false` `org_id`
  boundary, the `:one_per_org` identity, the upsert-on-identity `:save`, the
  `OrgAdmin` write policy, the `belongs_to :organization` — and the copying was
  the danger, not the length: the `global?` line is what keeps a tenant's row
  out of another tenant's read, and a tenth resource that omitted it would
  compile clean and be a cross-tenant read. #1077 also had to fix the resolver
  fallback direction on one of these and the same reasoning was not applied to
  the others, because nothing made them move together.

  This macro emits the shared half. A resource keeps its own body for what is
  genuinely its own — the settings attributes, extra actions, validations,
  `changes`, `paper_trail`/`oban` blocks — and Spark merges the two (repeating
  a DSL section appends to it), exactly as `KilnCMS.CMS.Taxonomy` does for the
  taxonomy resources.

  ## Options

    * `:table` (required) — the Postgres table.
    * `:accept` (required) — the settings attributes an admin writes:
      `default_accept`, and the `:save` upsert's fields unless
      `:upsert_fields` says otherwise.
    * `:upsert_fields` — what a conflicting `:save` overwrites. Defaults to
      `:accept`; a resource whose `:save` also derives a stored field (a
      measured icon size, a script hash) lists it here.
    * `:read` — who may read the row: `:public` (`authorize_if always()` — the
      value is rendered into public pages anyway), `:editor` (`OrgEditor`) or
      `:admin` (`OrgAdmin`, the default). Writes are always `OrgAdmin`.
    * `:update?` — whether to emit the primary `update :update`. Defaults to
      `true`.
    * `:save_arguments` — `[{name, type}]` or `[{name, type, opts}]` arguments
      declared on `:save` and `:update` alike (a paired value a change derives
      a stored field from; `opts` is the argument's own, e.g. `sensitive?: true`
      for a secret a change encrypts into a column).
    * `:save_changes` — change modules run on `:save` and `:update` (not
      `:destroy`; a resource-wide bust belongs in its own `changes do` block).
    * `:admin_columns` — AshAdmin `table_columns`; when given, the
      `AshAdmin.Resource` extension and its `admin` block are emitted.
    * `:extensions` — further Ash extensions (`AshOban`, `AshPaperTrail.Resource`).
      With `AshOban`, the `AshOban.Checks.AshObanInteraction` bypass is emitted
      *above* the read and write policies, so the resource's triggers run
      (#4058). A bypass in the resource's own body would land below them, and
      a bypass only skips the policies after it.
    * `:domain` — defaults to `KilnCMS.CMS`.
    * `:audit` — the security audit event (#2241) every person's write to the row
      records, in the transaction: `:org_setting` (the default;
      `org_setting_changed`, naming the setting and no value) or `:sso_config`
      (`sso_config_changed`, for the site's identity provider). See
      `KilnCMS.Security.Changes.RecordOrgSetting`. Or `{:change, module}`: the
      resource's own audit change, attached in the same three places, for a
      setting whose event says more than its name (the admin allowlist's
      `admin_allowlist_changed`, #2248). It replaces the default, so it is
      still one event per write and still declared here.
    * `:system_actions` — actions `KilnCMS.SystemActor` may run (#1659), each
      with the subsystem(s) whose code calls it (#1747), as a keyword list:
      `[read: [:federation, :operator], record_delivery: :federation]`.
      Defaults to `[]`: no system grant. The named actions are admitted with
      `forbid_unless action(...)` + `authorize_if {KilnCMS.Checks.SystemActor,
      subsystem: ..., action: ...}` *inside* the read and write policies below,
      never a bypass — Ash ANDs policies, so a second policy in the resource
      body could not lift these ones' refusal. A resource that sets it needs a
      row in `docs/policy-matrix.md` ("The system actor") naming the same
      subsystems.

  ## The read side

  Three of these are read on every public request through a cached, layered
  resolver — `KilnCMS.Branding`, `KilnCMS.CodeInjection`, `KilnCMS.Feeds` —
  and that resolver's load-bearing details (never cache a `nil`; a mid-deploy
  missing table degrades rather than 500s; *what* it degrades to is a
  per-setting decision) are one function now too: `KilnCMS.OrgSettings.resolve/2`.
  """

  @doc """
  Every resource built on this macro, discovered rather than listed — the same
  way `KilnCMS.CMS.Taxonomy.searchable/0` finds taxonomy resources. A test
  pins that every one-row-per-org resource in the app is one of these, so the
  next one cannot be hand-rolled without failing it.
  """
  @spec all() :: [module()]
  def all do
    [KilnCMS.CMS, KilnCMS.Federation]
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.filter(
      &(Code.ensure_loaded?(&1) and function_exported?(&1, :__kiln_org_settings__, 0))
    )
    |> Enum.sort()
  end

  # `system_actions:` as `[{action, [subsystem]}]`, each list sorted. Refuses
  # the pre-#1747 bare list of actions (a grant with no subsystem), so an old
  # call site fails the build rather than admitting nobody.
  @doc false
  def system_grants!(system_actions) do
    unless Keyword.keyword?(system_actions) do
      raise ArgumentError,
            "OrgSettings :system_actions must be a keyword list of action => subsystem(s), " <>
              "e.g. [read: :feeds] (#1747), got: #{inspect(system_actions)}"
    end

    for {action, subsystems} <- system_actions do
      subsystems = List.wrap(subsystems)

      unless subsystems != [] and
               Enum.all?(subsystems, &(is_atom(&1) and &1 not in [nil, true, false])) do
        raise ArgumentError,
              "OrgSettings :system_actions #{inspect(action)} must name its subsystem(s) " <>
                "as an atom or a non-empty list of atoms, got: #{inspect(subsystems)}"
      end

      {action, subsystems |> Enum.uniq() |> Enum.sort()}
    end
  end

  # For a person the first clause of each policy has already decided, so these
  # are unreachable; for a system actor every action but the named ones forbids
  # at the `forbid_unless`.
  #
  # Actions that share a subsystem list share a clause; `action:` narrows a
  # clause to its own actions only when the resource grants more than one list,
  # so a subsystem admitted to one action is never admitted to another by
  # sitting below the same `forbid_unless`.
  defp system_clauses([]), do: nil

  defp system_clauses(system_actions) do
    groups =
      system_actions
      |> Enum.group_by(fn {_action, subsystems} -> subsystems end, &elem(&1, 0))
      |> Enum.sort()

    grants =
      for {subsystems, actions} <- groups do
        check_opts =
          if length(groups) == 1,
            do: [subsystem: subsystems],
            else: [subsystem: subsystems, action: Enum.sort(actions)]

        quote do
          authorize_if {KilnCMS.Checks.SystemActor, unquote(check_opts)}
        end
      end

    quote do
      forbid_unless action(unquote(Keyword.keys(system_actions)))
      unquote_splicing(grants)
    end
  end

  defmacro __using__(opts) do
    table = Keyword.fetch!(opts, :table)
    accept = Keyword.fetch!(opts, :accept)
    upsert_fields = Keyword.get(opts, :upsert_fields, accept)
    read = Keyword.get(opts, :read, :admin)
    update? = Keyword.get(opts, :update?, true)
    save_arguments = Keyword.get(opts, :save_arguments, [])
    save_changes = Keyword.get(opts, :save_changes, [])
    admin_columns = Keyword.get(opts, :admin_columns)
    extra_extensions = Keyword.get(opts, :extensions, [])
    domain = Keyword.get(opts, :domain, KilnCMS.CMS)
    system_actions = opts |> Keyword.get(:system_actions, []) |> system_grants!()
    audit = Keyword.get(opts, :audit, :org_setting)

    unless audit in [:org_setting, :sso_config] or match?({:change, _module}, audit) do
      raise ArgumentError,
            "OrgSettings :audit must be :org_setting, :sso_config or {:change, module}, " <>
              "got #{inspect(audit)}"
    end

    # The audit event of every write (#2241): one choke point for all of them.
    audit_decl =
      case audit do
        :org_setting ->
          quote do
            change KilnCMS.Security.Changes.RecordOrgSetting
          end

        :sso_config ->
          quote do
            change {KilnCMS.Security.Changes.RecordOrgSetting,
                    type: :sso_config_changed, provider: "site_oidc"}
          end

        {:change, module} ->
          quote do
            change unquote(module)
          end
      end

    unless read in [:public, :editor, :admin] do
      raise ArgumentError,
            "OrgSettings :read must be :public, :editor or :admin, got #{inspect(read)}"
    end

    extensions =
      if admin_columns, do: [AshAdmin.Resource | extra_extensions], else: extra_extensions

    read_check =
      case read do
        :public -> quote(do: always())
        :editor -> quote(do: KilnCMS.CMS.Checks.OrgEditor)
        :admin -> quote(do: KilnCMS.CMS.Checks.OrgAdmin)
      end

    argument_decls =
      for argument <- save_arguments do
        # A two-tuple is its own AST; a three-tuple arrives quoted as `{:{}, _, _}`.
        {name, type, argument_opts} =
          case argument do
            {name, type} -> {name, type, []}
            {:{}, _meta, [name, type, argument_opts]} -> {name, type, argument_opts}
          end

        quote do
          argument unquote(name), unquote(type), unquote(argument_opts)
        end
      end

    change_decls =
      for mod <- save_changes do
        quote do
          change unquote(mod)
        end
      end

    # Conditional DSL is spliced as a prebuilt fragment (or `nil`, a no-op),
    # the way `KilnCMS.CMS.Taxonomy` handles its sorted read.
    admin_block =
      if admin_columns do
        quote do
          admin do
            resource_group :content
            table_columns unquote(admin_columns)
          end
        end
      end

    # The resource's triggers run with no actor (#4058). Matched on the context
    # AshOban's own scheduler and worker set, so it admits no person.
    oban_bypass =
      if Enum.any?(extra_extensions, &(Macro.expand(&1, __CALLER__) == AshOban)) do
        quote do
          bypass AshOban.Checks.AshObanInteraction do
            authorize_if always()
          end
        end
      end

    # The system grant, spliced into both policies (or `nil`, a no-op).
    system_clauses = system_clauses(system_actions)

    update_action =
      if update? do
        quote do
          update :update do
            primary? true
            require_atomic? false
            unquote_splicing(argument_decls)
            unquote_splicing(change_decls)
            unquote(audit_decl)
          end
        end
      end

    quote do
      use Ash.Resource,
        domain: unquote(domain),
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: unquote(extensions)

      unquote(admin_block)

      postgres do
        table unquote(table)
        repo KilnCMS.Repo
      end

      actions do
        defaults [:read]

        default_accept unquote(accept)

        # The row is created lazily by this upsert on the one-per-org identity
        # — never by a read, so a site that never opened the page costs
        # nothing, and looking at a page is not a write.
        create :save do
          primary? true
          upsert? true
          upsert_identity :one_per_org
          upsert_fields unquote(upsert_fields)
          unquote_splicing(argument_decls)
          unquote_splicing(change_decls)
          unquote(audit_decl)
        end

        unquote(update_action)

        destroy :destroy do
          primary? true
          require_atomic? false
          unquote(audit_decl)
        end
      end

      policies do
        # First: a bypass skips only the policies below it.
        unquote(oban_bypass)

        policy action_type(:read) do
          authorize_if unquote(read_check)
          unquote(system_clauses)
        end

        # Changing what a whole site does is an admin act, on every one of these.
        policy action_type([:create, :update, :destroy]) do
          authorize_if KilnCMS.CMS.Checks.OrgAdmin
          unquote(system_clauses)
        end
      end

      # The tenancy boundary (epic #336). `global?` is the security-relevant
      # line: it is what keeps one org's row out of another org's read, and it
      # is emitted here so a new settings resource cannot omit it.
      multitenancy do
        strategy :attribute
        attribute :org_id
        global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
      end

      attributes do
        uuid_primary_key :id

        # Set from the tenant (or the default org); never accepted from input.
        attribute :org_id, :uuid do
          allow_nil? false
          default &KilnCMS.Accounts.default_org_id/0
          writable? false
          public? false
        end

        timestamps()
      end

      relationships do
        belongs_to :organization, KilnCMS.Accounts.Organization do
          source_attribute :org_id
          define_attribute? false
          attribute_writable? false
          public? false
        end
      end

      identities do
        identity :one_per_org, [:org_id]
      end

      @doc false
      # Marker for `KilnCMS.CMS.OrgSettings.all/0`.
      def __kiln_org_settings__, do: %{table: unquote(table), read: unquote(read)}
    end
  end
end
