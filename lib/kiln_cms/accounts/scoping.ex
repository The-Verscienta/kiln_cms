defmodule KilnCMS.Accounts.Scoping do
  @moduledoc """
  Resolves an actor's *effective* content-type scope for the request's site
  (granular RBAC #332 × multi-tenancy #336).

  A scope axis (`:editable_types` — which types an editor may author;
  `:readable_types` — which types an editor may see beyond published;
  `field_grants` — which attributes they may change per type) lives in three
  places, resolved most-specific-first:

    1. the user's `KilnCMS.Accounts.OrgMembership` for the request's org —
       the **per-org, per-user** value, so one account can be a blog editor on
       site A and unrestricted on site B;
    2. the membership's assigned `KilnCMS.Accounts.Role` (slice 4) — the named
       bundle, so "Blog editor" is defined once and assigned many times;
    3. `KilnCMS.Accounts.User` itself — the pre-#336 single-org column, kept
       as the final fallback.

  A **non-empty** value wins at each level (empty means "unrestricted", which
  is indistinguishable from "unconfigured" — narrowing is always possible at a
  more specific level, widening means clearing the broader level); the
  `field_grants` map resolves **per type key** across the levels.

  **Affiliation is fail-closed.** A user who holds memberships — the multi-org
  model — gets NO editorial scope on an org they have no membership for: the
  org resolves from the client-controlled host, so falling back to the (often
  empty = unrestricted) user column there would let a scoped editor escape
  their restriction by switching hosts. A user with no memberships at all
  (pre-#336 data that missed the backfill) keeps the user-column behavior
  everywhere. The tenant comes from the query/changeset under authorization;
  a tenant-less request resolves against the default org — the same org those
  writes stamp.

  Called from the content policy checks (`EditableContentType` /
  `ReadableContentType`) and the `EnforceFieldGrants` change — the single
  choke points every surface (LiveView, JSON:API, GraphQL, MCP) authorizes
  through. The membership lookup is one indexed `(user_id, organization_id)`
  get (role loaded alongside), memoized per process for a few seconds
  (several checks run per request), and short-circuits for non-editor actors
  — the anonymous delivery hot path never pays it.

  **Only an `:active` membership grants anything** (#2251). A registration
  awaiting approval (`:pending`) or turned away (`:rejected`) is a membership
  row, so it still makes the account *affiliated* — `:none` on every other
  site, the default org included — but on its own site it resolves to no tier,
  no audiences, a `:denied` scope and an empty grant, exactly what a foreign
  org gets.

  **A membership that cannot be read is not "no membership".** Every function
  here that looks one up raises `KilnCMS.Accounts.Scoping.LookupError` when the
  read fails, instead of answering from the account's own columns or as for a
  foreign org. An answer would be a wrong one either way: too much for a member
  whose site narrows them, and too little for the callers that ask "is this an
  editor?" in order to restrict one (the field grants, the second-factor
  requirement). Nothing is memoized, so the next call reads again, and nothing
  here retries: the caller may be inside a transaction the failure aborted.
  In a policy check, a change or a preparation the raise fails the action; at
  the web layer it is a 503, from the action or from here alike, except on the
  public delivery routes (`KilnCMSWeb.UnreadableMembership`). Two functions
  answer instead: `audiences/2`, `[]` (it only ever adds, and public pages ask
  it), and `fetch_tier/2`, `{:error, error}`, for a job that would otherwise
  act on the wrong answer.
  """

  require Ash.Expr
  require Ash.Query
  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Organization
  alias KilnCMS.Accounts.RoleGrant

  defmodule LookupError do
    @moduledoc """
    Raised when an account's memberships could not be read, so its tier, scope
    or grants on a site are unknown (`KilnCMS.Accounts.Scoping`).

    The message names the ids and the kind of error only: the error itself can
    quote the query. An Ash error itself, so an action that fails on it keeps it
    as it is inside `Ash.Error.Unknown`, and a caller can tell it by its type.

    `plug_status: 503`, which `Ash.Error.Unknown` takes over from the errors it
    holds: the same request may succeed a moment later, and it is neither a
    refusal nor a missing page. `KilnCMSWeb.AshLookupErrors` says the same to
    the APIs.
    """
    use Splode.Error,
      fields: [:user_id, :org_id, :kind, plug_status: 503],
      class: :unknown

    @type t :: %__MODULE__{}

    @impl true
    def message(%{user_id: user_id, org_id: org_id, kind: kind}) do
      "the memberships of user #{inspect(user_id)} could not be read for " <>
        "org #{inspect(org_id)} (#{kind})"
    end
  end

  @axes [:editable_types, :readable_types]

  @typedoc """
  What names the org a question is asked on. `subject_org_id/1` lists the shapes
  and what each resolves to; any other raises `ArgumentError`.
  """
  @type org_subject :: String.t() | map() | nil

  # How long a resolved affiliation may be reused within one process. Bounds
  # both the per-request duplicate lookups (policy checks + changes each
  # resolve) and staleness in long-lived LiveView processes.
  @memo_ttl_ms 5_000

  @doc """
  Whether `type_name` is inside the actor's effective scope for `axis`.

  An empty effective scope means unrestricted (`true` for every type); a
  non-empty scope admits only the listed type names; a foreign-org actor (no
  membership for the request's org while holding memberships elsewhere) is
  denied every type. A `nil` type name (a resource outside the content macro)
  only passes an unrestricted scope.

  `subject` names the org the question is asked on: a bare org id, an
  `%Organization{}`, or anything carrying a tenant (query, changeset, action
  input, a plain `%{tenant: org}` map). `nil`, or a tenant-less subject, means
  the default org. Any other shape (an integer, a list, a `User`) raises
  `ArgumentError` rather than silently judging the default site
  (`subject_org_id/1`).
  """
  @spec permitted?(map(), org_subject(), atom(), String.t() | nil) :: boolean()
  def permitted?(actor, subject, axis, type_name) when axis in @axes do
    case scope(actor, subject, axis) do
      :denied -> false
      [] -> true
      scope -> type_name in scope
    end
  end

  @doc """
  Whether a **non-empty** effective scope for `axis` names `type_name`.

  Unlike `permitted?/4`, an empty (unrestricted) scope returns `false` — used
  where only an explicit grant should carry extra meaning (e.g. an explicit
  `editable_types` entry implies editorial visibility, but "may author
  everything" must not dissolve a `readable_types` restriction).
  """
  @spec explicitly_permits?(map(), org_subject(), atom(), String.t() | nil) :: boolean()
  def explicitly_permits?(actor, subject, axis, type_name) when axis in @axes do
    case scope(actor, subject, axis) do
      :denied -> false
      [] -> false
      scope -> type_name in scope
    end
  end

  @typedoc """
  The content-type scope groups an editor reads editorially: `:all` (no
  `readable_types` restriction) or the group names (`"post"`, `"entry"`, …).
  """
  @type read_groups :: :all | [String.t()]

  @typedoc """
  An account's relationship to one org, as a bulk caller read it itself:
  `{:member, membership}` (its row on the org, `custom_role` loaded),
  `:foreign_org` (rows elsewhere only) or `:unaffiliated` (no rows at all).
  """
  @type affiliation :: {:member, map()} | :foreign_org | :unaffiliated

  @doc """
  The scope groups the actor reads **editorially** on the subject's org: the
  same grant `KilnCMS.CMS.Checks.ReadableContentType` makes for content, as a
  value rather than one type at a time.

    * an empty effective `readable_types` scope is `:all` (unrestricted);
    * a non-empty one is its groups plus every group an **explicit**
      `editable_types` entry names (an editor always reads what they were
      granted to author; an empty editable scope widens nothing);
    * a foreign org, or a membership that is not `:active`, is `[]`.

  The tier is not part of it: the caller decides who is an editor
  (`KilnCMS.CMS.EditorialReadScope`). Used for what hangs off content by
  type rather than by row (comments, tasks), where the decision has to be a
  filter over many types at once.
  """
  @spec editorial_read_groups(map(), org_subject()) :: read_groups()
  def editorial_read_groups(actor, subject) do
    org_id = subject_org_id(subject)
    read_groups(actor, affiliation(actor, org_id))
  end

  @doc """
  `effective_tier/2` and `editorial_read_groups/2` together, decided from an
  affiliation the caller read itself, for a roster over many accounts at once
  (the mention roster, the assignee picker) that must not read memberships
  once per account.

  The membership in `{:member, membership}` must have `custom_role` loaded:
  a role's scope is part of the answer, and a `%Ash.NotLoaded{}` would read as
  "no role" and widen the scope to the user column. It raises instead.
  """
  @spec editorial_read_for_affiliation(map(), org_subject(), affiliation()) ::
          {:admin | :editor | :viewer | :none, read_groups()}
  def editorial_read_for_affiliation(%{} = user, org, affiliation) do
    with {:member, %{custom_role: %Ash.NotLoaded{}}} <- affiliation do
      raise ArgumentError,
            "Scoping.editorial_read_for_affiliation/3 needs the membership's custom_role loaded"
    end

    org_id = subject_org_id(org)
    {tier, _source, _record} = decide(user, fn -> {org_id, affiliation} end)
    {tier, read_groups(user, affiliation)}
  end

  defp read_groups(actor, affiliation) do
    case scope_in(actor, affiliation, :readable_types) do
      :denied ->
        []

      [] ->
        :all

      readable ->
        case scope_in(actor, affiliation, :editable_types) do
          editable when is_list(editable) -> Enum.uniq(readable ++ editable)
          :denied -> readable
        end
    end
  end

  @doc """
  The actor's effective per-field write grant for `type_name` (slice 3).

  `field_grants` is a map of content-type name → list of attribute names the
  editor may change (`%{"post" => ["title", "blocks"]}`). Resolution is
  **per type key** across the levels (membership → role → user) — an override
  for one type at a more specific level never discards a broader level's
  restriction on a *different* type. Returns `nil` when no level grants an
  entry for `type_name` (no per-field restriction), the list of permitted
  attribute names otherwise, and `[]` (nothing changeable) for a foreign-org
  actor. Non-list grant values are ignored defensively — the write-time shape
  validation is the real guard.

  `subject` takes the same shapes as `effective_tier/2` — the changeset under
  authorization (how `Changes.EnforceFieldGrants` calls it), a raw org id, an
  `%Organization{}`, or nil for the default org — so a caller outside a write
  (e.g. `KilnCMS.CMS.Duplication`) can resolve the same grant.
  """
  @spec field_grant(
          map(),
          org_subject(),
          String.t() | :unknown | nil
        ) :: [String.t()] | nil
  def field_grant(_actor, _subject, nil), do: nil

  def field_grant(actor, subject, type_name),
    do: resolve_grant(actor, subject, type_name, :field_grants)

  # A type that can't be named (`ContentTypes.grant_key/1`) may be one the actor
  # has a grant for: none of its fields then, rather than all.
  defp resolve_grant(actor, subject, :unknown, attribute) do
    restricted? =
      case affiliation(actor, subject_org_id(subject)) do
        {:member, %{status: :active} = membership} ->
          Enum.any?([membership, role_of(membership), actor], &any_grant?(&1, attribute))

        :unaffiliated ->
          any_grant?(actor, attribute)

        _none ->
          true
      end

    if restricted?, do: []
  end

  # Membership → role → user, per type key, for either grant map.
  defp resolve_grant(actor, subject, type_name, attribute) do
    case affiliation(actor, subject_org_id(subject)) do
      {:member, %{status: :active} = membership} ->
        grant_key(membership, type_name, attribute) ||
          grant_key(role_of(membership), type_name, attribute) ||
          grant_key(actor, type_name, attribute)

      :unaffiliated ->
        grant_key(actor, type_name, attribute)

      # A foreign org, or a registration not (yet) approved here.
      _none ->
        []
    end
  end

  @doc """
  The actor's effective per-custom-field READ restriction for `type_name`
  (#2281): the same shape and the same membership → role → user resolution as
  `field_grant/3`, over `field_read_grants`. `nil` means unrestricted, a list
  names the private custom fields that stay visible (`[]` hides all of them),
  and a foreign-org actor gets `[]`. See `KilnCMS.CMS.FieldAccess`.
  """
  @spec field_read_grant(
          map(),
          org_subject(),
          String.t() | :unknown | nil
        ) :: [String.t()] | nil
  def field_read_grant(_actor, _subject, nil), do: nil

  def field_read_grant(actor, subject, type_name),
    do: resolve_grant(actor, subject, type_name, :field_read_grants)

  @doc """
  Is the actor under a READ restriction (`field_read_grant/3`) for any type at
  all on the subject's org? For a document whose type is not known by name.
  """
  @spec field_read_restricted?(
          map(),
          org_subject()
        ) :: boolean()
  def field_read_restricted?(actor, subject),
    do: field_read_grant(actor, subject, :unknown) != nil

  defp any_grant?(source, attribute) do
    case source && Map.get(source, attribute) do
      grants when is_map(grants) -> Enum.any?(grants, fn {_type, fields} -> is_list(fields) end)
      _none -> false
    end
  end

  @doc """
  The consumer **audiences** the actor holds on the org the subject runs under
  (#337 Phase 2).

  The read axis, resolved per-org rather than globally:

    * a **member** gets their `KilnCMS.Accounts.OrgMembership.audiences` for that
      org — so paying on one site grants access on that site only;
    * a **foreign-org** actor (holds memberships, none here) gets `[]` —
      **fail-closed**, matching every other axis in this module. The org resolves
      from a client-controlled host, so falling back to the global column there
      would let a member of one site read another's gated content by switching
      hosts;
    * an **unaffiliated** actor (no memberships at all) gets `[]` too. Until 1.0
      it read the global `User.audiences` column instead; 0.12 deprecated that
      fallback and 1.0 removed it (#1543). `KilnCMS.Accounts.LegacyAudiencesWorker`
      moves any account still relying on it onto a default-org membership after
      each deploy, so an upgrade strands nobody.

  Audiences are granted only through a membership: billing
  (`KilnCMS.Billing.Entitlements`) and the console's audience checkboxes
  (`KilnCMS.Accounts.SiteAudiences`) both write the per-org value.

  Anonymous callers short-circuit to `[]` without a lookup — the delivery hot path
  never pays for this.

  A membership that cannot be read is `[]` too, logged: unlike the rest of this
  module it does not raise. An empty list grants nothing, and a signed-in
  reader keeps the public pages. Not memoized, so the next call reads again.
  """
  @spec audiences(map() | nil, org_subject()) :: [atom()]
  def audiences(nil, _subject), do: []

  # An erased account reads nothing gated, whatever a row it left still holds
  # (#2774); erasure empties them, and this answers before they are read.
  def audiences(%{anonymized_at: %DateTime{}}, _subject), do: []

  def audiences(actor, subject) do
    case affiliation(actor, subject_org_id(subject)) do
      {:member, %{status: :active} = membership} -> list_of(membership, :audiences)
      # A registration awaiting approval reads nothing gated, whatever its row
      # holds (#2251).
      {:member, _not_active} -> []
      :unaffiliated -> []
      :foreign_org -> []
    end
  rescue
    error in LookupError ->
      Logger.warning("Reading as no audiences: #{Exception.message(error)}")
      []
  end

  # Atoms only: an audience this release does not know (a
  # `KilnCMS.Types.UnknownAtom`, #3508) is dropped, so it reads nothing gated.
  # It would otherwise reach `audience in ^audiences`
  # (`KilnCMS.CMS.Checks.InAudience`) as a filter value.
  defp list_of(source, key) do
    case Map.get(source, key) do
      list when is_list(list) -> Enum.filter(list, &is_atom/1)
      _other -> []
    end
  end

  @doc """
  The actor's **effective capability tier** on the org the subject runs under
  (#419 — per-org tiers): `:admin` | `:editor` | `:viewer` | `:none`.

    * a **platform admin** (`User.role == :admin`) is `:admin` everywhere —
      the operator break-glass; org administration itself stays global;
    * a member's tier on an org is their **membership's** `role` there (what
      `/editor/team` assigns);
    * an affiliated user has **no tier** (`:none`) on an org they hold no
      membership for — fail-closed, matching the scope axes;
    * a user with **no memberships at all** keeps `User.role`, but only on the
      **default org** (pre-#336 single-org data): on any *other* org a
      membership-less account is `:none`, so a legacy global editor can't reach
      a second site by switching hosts;
    * an **erased** account (`anonymized_at` set) is `:none` everywhere
      (#2774), whatever its rows still hold.

  `subject` may be the query/changeset under authorization, a raw org id
  (what the web layer passes from `current_org`), an `%Organization{}`, or nil
  (default org).

  Every branch resolves **temporary tiers** (`KilnCMS.Accounts.RoleGrant`) through
  `RoleGrant.effective_role/1`, here, at the moment of the decision — on the user
  for the platform and legacy branches, on the membership for the member branch.
  A loaded `role` is always the standing tier, and a LiveView holds the actor it
  mounted with, so the grant's expiry has to be compared with the clock now
  rather than trusted from any earlier read.

  Raises `LookupError` when the memberships cannot be read: `:none` always
  means the account holds no tier here. `fetch_tier/2` answers the error.
  """
  @spec effective_tier(
          map() | nil,
          org_subject()
        ) :: :admin | :editor | :viewer | :none
  def effective_tier(actor, subject), do: elem(tier_source(actor, subject), 0)

  @doc """
  `effective_tier/2` as `{:ok, tier}`, or `{:error, %LookupError{}}` when the
  memberships cannot be read. For a job or a step that acts on the tier for
  good, or has its own way to report "not now": it must never record "not an
  admin" or "not a member" from a read that failed.
  """
  @spec fetch_tier(map() | nil, org_subject()) ::
          {:ok, :admin | :editor | :viewer | :none} | {:error, Exception.t()}
  def fetch_tier(actor, subject) do
    {:ok, effective_tier(actor, subject)}
  rescue
    error in LookupError -> {:error, error}
  end

  @doc "Whether `error` is a `LookupError`, or an Ash error that holds one."
  @spec lookup_error?(term()) :: boolean()
  def lookup_error?(%LookupError{}), do: true

  def lookup_error?(%{__exception__: true, errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &lookup_error?/1)

  def lookup_error?(_other), do: false

  @doc """
  Raises `error` when it is or holds a `LookupError`, and gives it back otherwise. For
  a broad rescue around something done as the actor: what it answers instead ("not
  found", "not allowed") would be wrong when nobody could tell.
  """
  @spec raise_unreadable(error) :: error when error: term()
  def raise_unreadable(error), do: if(lookup_error?(error), do: raise(error), else: error)

  @typedoc "Which branch of `effective_tier/2` decided a tier."
  @type tier_source :: :platform | :member | :legacy | :none

  @typedoc "A tier and the row whose grant columns govern it — see `tier_source/2`."
  @type sourced_tier :: {:admin | :editor | :viewer | :none, tier_source(), map() | nil}

  @typedoc "One change ahead: at `at`, the tier becomes `tier`."
  @type tier_change :: {DateTime.t(), :admin | :editor | :viewer | :none}

  @doc """
  `effective_tier/2` together with **where it came from** — for a page that has
  to explain a tier, not only act on it (#2142).

  Returns `{tier, source, record}`:

    * `{:admin, :platform, user}` — a platform admin, standing or by a live
      grant on the user;
    * `{tier, :member, membership}` — the membership's tier on this org;
    * `{:none, :member, membership}` — a membership on this org that is not
      `:active` (a registration awaiting approval, or rejected, #2251): the row
      is the source, and it grants nothing;
    * `{tier, :legacy, user}` — a membership-less account on the default org,
      from `User.role`;
    * `{:none, :none, nil}` — no tier here (foreign org, a membership-less
      account off the default org, an erased account, no actor).

  `record` is the row whose grant columns govern the tier. `effective_tier/2`
  IS `elem(tier_source(actor, subject), 0)`, so a page rendering from this
  cannot disagree with the decision it describes.
  """
  @spec tier_source(
          map() | nil,
          org_subject()
        ) :: sourced_tier()
  def tier_source(%{} = actor, subject) do
    decide(actor, fn ->
      org = subject_org_id(subject)
      {org, affiliation(actor, org)}
    end)
  end

  def tier_source(_actor, _subject), do: {:none, :none, nil}

  @doc """
  `effective_tier/2` without the platform branch: the tier an `:active`
  membership on the org grants, or `:none`. What a check that decides on an
  org the row or an argument names asks instead of `effective_tier/2` while
  platform-admin power is refused there
  (`KilnCMS.Accounts.ConsoleOrigin.refuses?/1`, ADR 0093). The legacy branch is
  left out too: a membership-less account's global role on the default org is
  its platform role.
  """
  @spec membership_tier(map() | nil, org_subject()) ::
          :admin | :editor | :viewer | :none
  def membership_tier(%{anonymized_at: %DateTime{}}, _subject), do: :none

  def membership_tier(%{} = actor, subject) do
    case affiliation(actor, subject_org_id(subject)) do
      {:member, %{status: :active} = membership} -> RoleGrant.effective_role(membership) || :none
      _other -> :none
    end
  end

  def membership_tier(_actor, _subject), do: :none

  @doc """
  `membership_tier/2` with every grant set aside: the **standing** `role` of
  an `:active` membership on the org, or `:none`. A live temporary grant on
  the membership does not count, nor does one on the account (the platform
  branch is left out already). What a power that outlasts a grant asks: a
  site admin's invitation (`KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg`,
  #2451) would still stand after the grant that sent it lapsed.
  """
  @spec standing_membership_tier(map() | nil, org_subject()) ::
          :admin | :editor | :viewer | :none
  def standing_membership_tier(%{anonymized_at: %DateTime{}}, _subject), do: :none

  def standing_membership_tier(%{} = actor, subject) do
    case affiliation(actor, subject_org_id(subject)) do
      {:member, %{status: :active, role: role}} when role in [:admin, :editor, :viewer] -> role
      _other -> :none
    end
  end

  def standing_membership_tier(_actor, _subject), do: :none

  @doc """
  `tier_source/2` for a page that has just read the user's membership on
  `org_id` itself (`nil`: none there) — the team page, an account's sites.

  The same decision, fed the given row instead of the memoized lookup the
  policy checks share, so a page that re-reads after a write shows the tier the
  write left rather than one remembered from a few seconds before. Display only:
  no policy check calls it.
  """
  @spec tier_source_for_membership(map(), org_subject(), map() | nil) ::
          sourced_tier()
  def tier_source_for_membership(%{} = user, org, membership),
    do: decide(user, fn -> with_loaded_affiliation(user, org, membership) end)

  @doc """
  The changes ahead in `effective_tier/2` as the live grants behind it expire —
  the "until Friday, then viewer" of a temporary tier (#2142). `[]` when nothing
  is due to change.

  Each grant that is live now (the user's, and the membership's on this org)
  expires at its own time; at each expiry the tier is decided again with every
  grant expired by then removed, and a change is listed only when the tier
  actually differs from the one before it. So a temporary platform admin whose
  membership here is standing admin has no change ahead, and one whose live
  membership grant outlasts the platform grant steps down through it.
  Each entry is this module's own decision, asked for a later moment, so a
  console page also uses it to know when to close (`KilnCMSWeb.RoleExpiry`).
  """
  @spec tier_changes(
          map() | nil,
          org_subject()
        ) :: [tier_change()]
  # A standing platform admin is one on every site whatever a membership says,
  # so nothing is ahead and no membership need be read.
  def tier_changes(%{role: :admin, granted_role: nil}, _subject), do: []

  def tier_changes(%{} = actor, subject) do
    org = subject_org_id(subject)
    changes(actor, org, affiliation(actor, org))
  end

  def tier_changes(_actor, _subject), do: []

  @doc "`tier_changes/2` from an already-read membership, as `tier_source_for_membership/3`."
  @spec tier_changes_for_membership(map(), org_subject(), map() | nil) ::
          [tier_change()]
  def tier_changes_for_membership(%{} = user, org, membership) do
    {org_id, affiliation} = with_loaded_affiliation(user, org, membership)
    changes(user, org_id, affiliation)
  end

  # The one decision every entry point shares. `resolve` returns `{org_id,
  # affiliation}` and is a thunk so the platform branch — most policy checks'
  # hot path — pays neither the org resolution nor the membership lookup.
  #
  # An erased account has no tier anywhere (#2774). Erasure demotes its
  # account and every membership it held, so this is the second line: a row
  # erased by an earlier release, before `KilnCMS.Accounts.ErasureBackfill`
  # reaches it, still says admin. An actor read without `anonymized_at`
  # (a partial struct) is decided as before.
  defp decide(%{anonymized_at: %DateTime{}}, _resolve), do: {:none, :none, nil}

  defp decide(actor, resolve) do
    if RoleGrant.effective_role(actor) == :admin,
      do: {:admin, :platform, actor},
      else: member_tier(actor, resolve.())
  end

  defp member_tier(actor, {org, affiliation}) do
    case affiliation do
      # `|| :none`: a `role` this release does not know (#3508) is no tier.
      {:member, %{status: :active} = membership} ->
        {RoleGrant.effective_role(membership) || :none, :member, membership}

      # A registration awaiting approval, or rejected (#2251): the row is the
      # source, and it grants nothing.
      {:member, membership} ->
        {:none, :member, membership}

      :unaffiliated ->
        legacy_tier(actor, org)

      :foreign_org ->
        {:none, :none, nil}
    end
  end

  defp with_loaded_affiliation(user, org, membership) do
    org_id = subject_org_id(org)
    {org_id, loaded_affiliation(user, org_id, membership)}
  end

  defp loaded_affiliation(_user, _org_id, %{} = membership), do: {:member, membership}

  # No membership on this org: whether the user holds one elsewhere decides
  # foreign-org vs legacy — asked now, not from the memo.
  defp loaded_affiliation(%{id: user_id}, org_id, nil) when is_binary(user_id),
    do: if(any_membership?(user_id, org_id), do: :foreign_org, else: :unaffiliated)

  defp loaded_affiliation(_user, _org_id, nil), do: :unaffiliated

  defp changes(actor, org, affiliation) do
    membership =
      case affiliation do
        {:member, membership} -> membership
        _other -> nil
      end

    {current, _source, _record} = decide(actor, fn -> {org, affiliation} end)

    [actor, membership]
    |> Enum.filter(&(is_map(&1) and RoleGrant.live?(&1)))
    |> Enum.map(& &1.granted_role_expires_at)
    |> Enum.sort(DateTime)
    |> Enum.dedup_by(&DateTime.to_unix(&1, :microsecond))
    |> Enum.map_reduce(current, fn at, previous ->
      actor_then = expire_by(actor, at)

      affiliation_then =
        if membership, do: {:member, expire_by(membership, at)}, else: affiliation

      {tier, _source, _record} = decide(actor_then, fn -> {org, affiliation_then} end)
      {if(tier != previous, do: {at, tier}), tier}
    end)
    |> elem(0)
    |> Enum.reject(&is_nil/1)
  end

  # `record` as it will be at `at`: a grant expiring by then is gone.
  defp expire_by(record, at) do
    case Map.get(record, :granted_role_expires_at) do
      %DateTime{} = expires_at ->
        if DateTime.compare(expires_at, at) == :gt,
          do: record,
          else: Map.merge(record, %{granted_role: nil, granted_role_expires_at: nil})

      _none ->
        record
    end
  end

  @doc """
  The users whose `effective_tier/2` on `org` is one of `tiers` — its inverse,
  for "who on this site can …" rosters: the review-request recipients
  (`KilnCMS.Notifications`) and the task assignee picker, which must offer
  exactly the people `KilnCMS.CMS.Validations.AssigneeIsEditor` then accepts.

  An erased account (`anonymized_at` set) is never on a roster (#2774),
  whatever its rows still say: it has no tier anywhere (`effective_tier/2`).

  The same three branches, as one query (so one row per user however many
  match):

    * **platform admins** (`User.role == :admin`), when `:admin` is asked for
      — a membership never demotes them, so the member branch leaves them out;
    * **members** whose membership `role` on `org` is one of `tiers`;
    * on the **default org** only, accounts with **no memberships at all**
      whose global `role` is one of `tiers` (pre-#336 single-org data).

  A system read: `User`'s and `OrgMembership`'s read policies are self-only,
  and a roster is by definition about other people. `org` takes the shapes
  `KilnCMS.Accounts.org_id/1` does — nil is the default org.
  """
  @spec users_with_tier(struct() | String.t() | nil, [:admin | :editor | :viewer]) :: [struct()]
  def users_with_tier(org, tiers) when is_list(tiers) do
    # authorize?: false — a roster over every account (who to notify, who may
    # review). A system grant on `Accounts.User` would be a standing read of
    # every account on the deployment — wider than this query (#1402).
    org |> users_with_tier_query(tiers) |> Ash.read!(authorize?: false)
  end

  @doc """
  Whether `user_id` is on `users_with_tier(org, tiers)` now: the same query,
  narrowed to that one account and asked as an existence check, so a caller
  holding one id does not load the whole roster.

  The review-request mail asks it when the job runs (#3037): the recipient
  must still be one of the site's admins. A read that fails raises, so a
  caller never reads a failure as "not on the roster".
  """
  @spec has_tier?(struct() | String.t() | nil, String.t(), [:admin | :editor | :viewer]) ::
          boolean()
  def has_tier?(org, user_id, tiers) when is_binary(user_id) and is_list(tiers) do
    # authorize?: false — the roster read of `users_with_tier/2`, narrowed to
    # one account; the same reason holds (#1402).
    org
    |> users_with_tier_query(tiers)
    |> Ash.Query.filter(id == ^user_id)
    |> Ash.exists?(authorize?: false)
  end

  @doc """
  `users_with_tier/2` less the accounts held after a database restore
  (`KilnCMS.Accounts.RestoreHold`): who to **notify**. A held account keeps
  its tier, so it stays on `users_with_tier/2` (the people a `:user` field may
  name, the assignee picker, the second-factor rosters), but it cannot sign in,
  and a restore can bring back an account whose access was removed after the
  backup: nothing is sent to it until a platform admin approves it.

  A system read, as `users_with_tier/2` is.
  """
  @spec recipients_with_tier(struct() | String.t() | nil, [:admin | :editor | :viewer]) ::
          [struct()]
  def recipients_with_tier(org, tiers) when is_list(tiers) do
    # authorize?: false — the roster read of `users_with_tier/2`, narrowed to
    # the accounts not held; the same reason holds (#1402).
    org
    |> users_with_tier_query(tiers)
    |> Ash.Query.filter(not restore_held?)
    |> Ash.read!(authorize?: false)
  end

  @doc """
  `users_with_tier/2` as a query, not yet run, for a caller that narrows it
  further (the Security posture page's second-factor check, #2252). Reading it
  is the caller's system read to justify, as `users_with_tier/2` does.
  """
  @spec users_with_tier_query(struct() | String.t() | nil, [:admin | :editor | :viewer]) ::
          Ash.Query.t()
  def users_with_tier_query(org, tiers) when is_list(tiers) do
    # An erased account is on no roster, whatever its rows say (#2774).
    Ash.Query.filter(Accounts.User, is_nil(anonymized_at) and ^tiered(org, tiers))
  end

  # The three branches of `users_with_tier_query/2`, as one expression.
  defp tiered(org, tiers) do
    org_id = Accounts.org_id(org)
    platform? = :admin in tiers
    legacy? = org_id == Accounts.default_org_id()

    # Every `role` test goes through `RoleGrant.expression/1`, which is
    # `effective_role/1` in SQL — a temporary admin belongs on the admin roster
    # while their grant is live and not a minute longer. The rows come back as
    # stored, so a caller that needs the tier a row matched on asks
    # `RoleGrant.effective_role/1`, not `user.role`.
    #
    # The `exists/2` clause resolves the same expression against the membership's
    # own columns, which are named identically for exactly this reason.
    admin_tier = RoleGrant.expression([:admin])
    wanted = RoleGrant.expression(tiers)

    Ash.Expr.expr(
      (^platform? and ^admin_tier) or
        (not (^admin_tier) and
           exists(
             org_memberships,
             organization_id == ^org_id and status == :active and ^wanted
           )) or
        (^legacy? and ^wanted and not exists(org_memberships, true))
    )
  end

  @doc """
  Every **platform admin**: an account whose `User.role` is `:admin`, standing
  or by a live temporary grant (`RoleGrant.expression/1`), that has not been
  erased or held after a database restore (`KilnCMS.Accounts.RestoreHold`).
  Who is told about a deployment-wide security event (#2245), a reused API key
  and a backup's report: they are the people who can act on one. A held
  account keeps its role but cannot sign in to act, and a restore can bring
  back an admin whose access was removed after the backup.

  A system read, as `users_with_tier/2` is: a roster is about other people.
  """
  @spec platform_admins() :: [struct()]
  def platform_admins do
    admin = RoleGrant.expression([:admin])

    query =
      Ash.Query.filter(Accounts.User, ^admin and is_nil(anonymized_at) and not restore_held?)

    # authorize?: false — a roster of who to alert, never returned to a caller;
    # User's read policy is self-only, as for users_with_tier/2.
    Accounts.list_users!(authorize?: false, query: query)
  end

  @doc """
  The **member admins** of `org`: accounts holding an `:active` membership
  there whose effective tier on it is `:admin` (standing or by a live grant on
  the membership), and which are neither platform admins, erased, nor held
  after a database restore (`KilnCMS.Accounts.RestoreHold`, as for
  `platform_admins/0`). The site's own administrators, and who a site-level
  security alert (#2245) goes to.

  Literal on purpose: a platform admin is admin on every site but is not
  listed here (they get the platform's alerts instead), and a site whose only
  admin is a platform admin has no member admins — `[]`, with no fallback.
  A legacy membership-less account is not listed either: it holds no
  membership to be a member admin by.

  `org` takes the shapes `KilnCMS.Accounts.org_id/1` does. A system read.
  """
  @spec site_member_admins(struct() | String.t() | nil) :: [struct()]
  def site_member_admins(org) do
    org_id = Accounts.org_id(org)
    admin = RoleGrant.expression([:admin])

    query =
      Ash.Query.filter(
        Accounts.User,
        is_nil(anonymized_at) and not restore_held? and not (^admin) and
          exists(org_memberships, organization_id == ^org_id and status == :active and ^admin)
      )

    # authorize?: false — a roster of who to alert, never returned to a caller;
    # User's and OrgMembership's read policies are self-only.
    Accounts.list_users!(authorize?: false, query: query)
  end

  @doc """
  The orgs `user` is an **admin** of (#2408): `:all` for a platform admin
  (standing or by a live grant on the user — admin on every site, as
  `effective_tier/2` has it), otherwise the ids of the orgs where they hold an
  `:active` membership whose effective tier is `:admin` (standing or by a live
  grant on the membership, `RoleGrant.expression/1`). `[]` for an erased
  account, an account that is nobody's admin, and anything that is not an
  account.

  The inverse of `effective_tier/2` over every org at once, as one indexed
  query. A legacy membership-less admin is a platform admin, so it is `:all`.
  Not memoized: the breached-password check (`KilnCMS.Accounts.PasswordPolicy`)
  asks once per password set, and a stale answer there would under-protect.
  A read that fails raises; the caller decides which way to fail.
  """
  @spec admin_org_ids(map() | nil) :: :all | [String.t()]
  def admin_org_ids(%{anonymized_at: %DateTime{}}), do: []

  def admin_org_ids(%{id: user_id} = user) when is_binary(user_id) do
    if platform_admin?(user),
      do: :all,
      else: member_admin_org_ids(user_id)
  end

  def admin_org_ids(_user), do: []

  @doc """
  Whether `user` is a platform admin: the case `admin_org_ids/1` answers
  `:all`, decided from the record alone, with no read.
  """
  @spec platform_admin?(map() | nil) :: boolean()
  def platform_admin?(%{anonymized_at: %DateTime{}}), do: false

  def platform_admin?(%{id: user_id} = user) when is_binary(user_id),
    do: RoleGrant.effective_role(user) == :admin

  def platform_admin?(_user), do: false

  defp member_admin_org_ids(user_id) do
    admin = RoleGrant.expression([:admin])

    query =
      Accounts.OrgMembership
      |> Ash.Query.filter(status == :active and ^admin)
      |> Ash.Query.select([:organization_id])

    # authorize?: false — part of the tier resolution, like `any_membership?/1`:
    # OrgMembership's read is self-only and the caller may hold no actor (a
    # password reset), and a refused read would answer "admin of nothing" and
    # skip the stricter policy.
    user_id
    |> Accounts.list_memberships_for_user!(authorize?: false, query: query)
    |> Enum.map(& &1.organization_id)
    |> Enum.uniq()
  end

  # A membership-less account's global role applies only on the default org.
  defp legacy_tier(actor, org) do
    if org == Accounts.default_org_id(),
      do: {RoleGrant.effective_role(actor) || :none, :legacy, actor},
      else: {:none, :none, nil}
  end

  @doc """
  The org id `subject` runs under: the one resolution every function here that
  takes a `t:org_subject/0` uses, so the tier, the scopes, the field grants and
  the audiences of one policy check are all judged on the same org. Public so a
  policy check that pairs the tier with a per-org setting
  (`KilnCMS.CMS.Checks.EditorMayPublish`) asks about that org too.

  | `subject` | Org |
  |---|---|
  | `nil` | the default org |
  | a binary | that id |
  | an `%Organization{}` | its id |
  | an `Ash.Query`, `Ash.Changeset` or `Ash.ActionInput`, or a plain map | its `to_tenant`, else its `tenant`: an id, or an `%Organization{}` or plain map with one. The default org when it has neither |
  | anything else | raises `ArgumentError` |

  A tenant-less subject is the default org because that is the org a
  tenant-less write stamps (`global?: true`). That includes a plain map with
  neither key, so pass an org's own id, not a map holding it under another
  name. A value that cannot carry a tenant, or whose tenant is not an org
  (a number, a list, a `User`, a content record, a socket, an organization
  with no id) raises rather than being judged on the default org, where a
  member of another site would get the wrong answer silently (#2599, #3174).
  The message names the kind of value only: the value may be a record.
  """
  @spec subject_org_id(org_subject()) :: String.t()
  def subject_org_id(nil), do: Accounts.default_org_id()
  def subject_org_id(org_id) when is_binary(org_id), do: org_id
  def subject_org_id(%Organization{id: id}) when is_binary(id), do: id

  def subject_org_id(%module{} = subject)
      when module in [Ash.Query, Ash.Changeset, Ash.ActionInput],
      do: carried_org_id(subject)

  def subject_org_id(subject) when is_map(subject) and not is_struct(subject),
    do: carried_org_id(subject)

  def subject_org_id(subject), do: unresolvable!(kind(subject))

  # `to_tenant` is the id Ash derived from `tenant` (`Ash.ToTenant`), so it wins.
  defp carried_org_id(subject) do
    tenant =
      case Map.get(subject, :to_tenant) do
        nil -> Map.get(subject, :tenant)
        to_tenant -> to_tenant
      end

    case tenant do
      nil -> Accounts.default_org_id()
      org_id when is_binary(org_id) -> org_id
      %Organization{id: id} when is_binary(id) -> id
      %{id: id} = org when is_binary(id) and not is_struct(org) -> id
      _other -> unresolvable!("#{kind(subject)} whose tenant is #{kind(tenant)}")
    end
  end

  @spec unresolvable!(String.t()) :: no_return()
  defp unresolvable!(what) do
    raise ArgumentError,
          "Scoping cannot resolve an org from #{what}; pass an org id, " <>
            "an %Organization{} with an id, or a query, changeset, action input or map with a tenant"
  end

  # Never the value: a record or a socket would put its contents in the log.
  defp kind(%Organization{}), do: "an %Organization{} with no id"
  defp kind(%module{}), do: "a #{inspect(module)} struct"
  defp kind(term) when is_map(term), do: "a map"
  defp kind(term) when is_atom(term), do: "an atom"
  defp kind(term) when is_number(term), do: "a number"
  defp kind(term) when is_list(term), do: "a list"
  defp kind(term) when is_tuple(term), do: "a tuple"
  defp kind(_term), do: "a value of another type"

  defp scope(actor, subject, axis),
    do: scope_in(actor, affiliation(actor, subject_org_id(subject)), axis)

  defp scope_in(actor, affiliation, axis) do
    case affiliation do
      {:member, %{status: :active} = membership} ->
        list_axis(membership, axis) || list_axis(role_of(membership), axis) ||
          list_axis(actor, axis) || []

      :unaffiliated ->
        list_axis(actor, axis) || []

      # A foreign org, or a registration not (yet) approved here (#2251).
      _none ->
        :denied
    end
  end

  # A list axis counts as configured only when non-empty.
  defp list_axis(nil, _axis), do: nil

  defp list_axis(source, axis) do
    case Map.get(source, axis) do
      scope when is_list(scope) and scope != [] -> scope
      _ -> nil
    end
  end

  defp grant_key(nil, _type_name, _attribute), do: nil

  defp grant_key(source, type_name, attribute) do
    with grants when is_map(grants) <- Map.get(source, attribute),
         fields when is_list(fields) <- Map.get(grants, type_name) do
      fields
    else
      _ -> nil
    end
  end

  defp role_of(%{custom_role: %{} = role}), do: role
  defp role_of(_membership), do: nil

  # ── membership affiliation ─────────────────────────────────────────────────

  # The actor's relationship to the org, memoized per process:
  #   {:member, membership} — a membership row exists for this org, in any
  #                           status (the callers above grant only `:active`);
  #   :foreign_org          — the user holds memberships, none for this org;
  #   :unaffiliated         — the user holds no memberships at all (legacy).
  defp affiliation(%{id: user_id}, org_id) when is_binary(user_id) and is_binary(org_id) do
    memo({__MODULE__, user_id, org_id}, fn -> resolve_affiliation(user_id, org_id) end)
  end

  defp affiliation(_actor, _org_id), do: :unaffiliated

  # Raises `LookupError` when either read fails, which also skips the memo.
  defp resolve_affiliation(user_id, org_id) do
    # authorize?: false — this IS the authorization: the policy checks call it
    # to resolve the actor's tier, so it cannot itself be authorized without
    # recursing. It must also never be refused: a filtered membership read
    # would answer "no membership" and resolve to the legacy global role
    # instead of the per-site one.
    membership =
      lookup!(user_id, org_id, fn ->
        Accounts.get_org_membership(user_id, org_id,
          authorize?: false,
          not_found_error?: false,
          load: [:custom_role]
        )
      end)

    cond do
      membership -> {:member, membership}
      any_membership?(user_id, org_id) -> :foreign_org
      true -> :unaffiliated
    end
  end

  # `org_id` only names the question in the error.
  defp any_membership?(user_id, org_id) do
    # authorize?: false — part of the tier resolution the policy checks call
    # (see `resolve_affiliation/2`), so it cannot be authorized without
    # recursing, and a refused read would demote a foreign-org member to
    # `:unaffiliated`.
    lookup!(user_id, org_id, fn ->
      Accounts.list_memberships_for_user(user_id, authorize?: false, query: [limit: 1])
    end) != []
  end

  # What a membership read found, or `LookupError`. A failure arrives as an
  # error, a raise or (a connection pool that is gone) an exit, and all three
  # mean the same: not known.
  defp lookup!(user_id, org_id, read) do
    result =
      try do
        read.()
      rescue
        error -> {:error, error}
      catch
        :exit, _reason -> {:error, :exit}
      end

    case result do
      {:ok, found} ->
        found

      {:error, error} ->
        raise LookupError, user_id: user_id, org_id: org_id, kind: error_kind(error)
    end
  end

  # The type only: an Ash error's text can quote the query and its values.
  defp error_kind(%module{}), do: inspect(module)
  defp error_kind(:exit), do: "exit"
  defp error_kind(_other), do: "error"

  defp memo(key, fun) do
    now = System.monotonic_time(:millisecond)
    ttl = memo_ttl_ms()

    case Process.get(key) do
      {value, at} when now - at < ttl ->
        value

      _ ->
        value = fun.()
        Process.put(key, {value, now})
        value
    end
  end

  @doc """
  Drop what this process remembers of the actor's membership on `subject`, so
  the next question reads it. For a long-lived process about to do something
  that a change of the last few seconds must already stop.
  """
  @spec forget(map(), org_subject()) :: :ok
  def forget(%{id: user_id}, subject) do
    Process.delete({__MODULE__, user_id, subject_org_id(subject)})
    :ok
  end

  # Config-overridable so tests (which mutate memberships/roles mid-process)
  # can turn the memo off; production keeps the default.
  defp memo_ttl_ms do
    :kiln_cms |> Application.get_env(__MODULE__, []) |> Keyword.get(:memo_ttl_ms, @memo_ttl_ms)
  end
end
