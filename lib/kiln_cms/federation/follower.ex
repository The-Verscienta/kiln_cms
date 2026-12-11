defmodule KilnCMS.Federation.Follower do
  @moduledoc """
  A remote actor following this site (#491).

  One row per `(org, actor_uri)`. `inbox_uri` is where deliveries go — usually
  the actor's personal inbox, but a `sharedInbox` when the remote server
  publishes one, which is how a single POST reaches every follower on a large
  instance instead of one POST each.

  ## Failures are expected, and bounded

  Instances disappear without saying so — that is the normal case, not the
  exception. `consecutive_failures` counts exhausted deliveries and any success
  resets it; past `KilnCMS.Federation.drop_follower_after/0` the row is
  dropped. Without that ceiling a site accumulates dead followers forever and
  every publish pays to time out against all of them.
  """
  use Ash.Resource,
    domain: KilnCMS.Federation,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "federation_followers"
    repo KilnCMS.Repo

    # `:at_inbox`, the read a shared-inbox delivery settles against (#3187).
    # Its filter is an OR of two arms, one per column, so it takes both: with
    # only the shared-inbox index the personal-inbox arm has no index path and
    # the whole read scans the org's followers (up to `max_followers`) on
    # every settle. The planner combines the two in a BitmapOr. The personal
    # one is a full index, not partial on `shared_inbox_uri IS NULL`: the arm
    # also matches `''`, and a partial predicate Postgres cannot prove from
    # the arm's clauses would never be used. Built concurrently so a deploy
    # does not block follower writes.
    custom_indexes do
      index [:org_id, :shared_inbox_uri],
        name: "federation_followers_org_shared_inbox_index",
        concurrently: true

      index [:org_id, :inbox_uri],
        name: "federation_followers_org_inbox_index",
        concurrently: true
    end
  end

  actions do
    defaults [:read, :destroy]

    default_accept []

    # Followers a publish fans out to: not yet at the drop ceiling. The rule
    # lives here so the fan-out (`AnnounceWorker`) and the federation page's
    # "will be delivered to" count read the same set (#967).
    read :deliverable do
      description "Followers a publish should be delivered to."
      # A preparation, not a `filter expr(...)`: the ceiling is the domain
      # module's, and referring to it in a `filter` at DSL-build time is a
      # compile-time dependency Follower → Federation → Follower (deadlock).
      prepare fn query, _context ->
        require Ash.Query
        ceiling = KilnCMS.Federation.drop_follower_after()

        query
        |> Ash.Query.filter(consecutive_failures < ^ceiling)
        |> Ash.Query.sort(inserted_at: :asc)
      end
    end

    # Every follower a delivery to `inbox_uri` reaches (#2753): the inverse of
    # `delivery_inbox/1`, and it must stay that — a follower whose shared inbox
    # is the URI, or one with no usable shared inbox (nil or "") whose personal
    # inbox is. The fan-out writes one ledger row per distinct inbox, and the
    # delivery worker reads this to credit or charge everyone that one POST
    # stood for.
    read :at_inbox do
      description "Followers whose deliveries go to the given inbox."
      argument :inbox_uri, :string, allow_nil?: false

      filter expr(
               (shared_inbox_uri == ^arg(:inbox_uri) and shared_inbox_uri != "") or
                 ((is_nil(shared_inbox_uri) or shared_inbox_uri == "") and
                    inbox_uri == ^arg(:inbox_uri))
             )
    end

    create :follow do
      description "Record (or refresh) a remote actor's follow."
      upsert? true
      upsert_identity :one_per_actor
      upsert_fields [:inbox_uri, :shared_inbox_uri, :consecutive_failures]

      argument :actor_uri, :string, allow_nil?: false
      argument :inbox_uri, :string, allow_nil?: false
      argument :shared_inbox_uri, :string

      change set_attribute(:actor_uri, arg(:actor_uri))
      change set_attribute(:inbox_uri, arg(:inbox_uri))
      change set_attribute(:shared_inbox_uri, arg(:shared_inbox_uri))
      # A re-follow clears the failure count: the remote server is plainly
      # talking to us again, whatever happened before.
      change set_attribute(:consecutive_failures, 0)
    end

    # Both bookkeeping updates are atomic (#2753): a delivery to a shared inbox
    # charges or credits every follower there in one `UPDATE ... SET
    # consecutive_failures = consecutive_failures + 1`, so two deliveries
    # settling at once cannot lose an increment.
    update :record_failure do
      accept []
      change increment(:consecutive_failures)
      change set_attribute(:last_failed_at, &DateTime.utc_now/0)
    end

    update :record_success do
      accept []
      change set_attribute(:consecutive_failures, 0)
      change set_attribute(:last_delivered_at, &DateTime.utc_now/0)
    end
  end

  # The follower list is kept by the system (#1659): the inbox records a remote
  # `Follow` (an HTTP signature authenticates it, and there is no Kiln user
  # behind it to be an actor), the fan-out reads who to deliver to, the
  # delivery worker keeps the failure count and drops a dead follower, and a
  # block removes the followers it covers. Every one of those runs as
  # `KilnCMS.SystemActor`, admitted with `authorize_if` — never a `bypass`,
  # which would skip every policy below it for anyone it matches. The tenant
  # filter still applies, so a system actor sees one org's followers at a time.
  policies do
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: [:federation, :operator]}
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :federation}
    end
  end

  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    attribute :actor_uri, :string do
      constraints max_length: KilnCMS.Limits.url()
      allow_nil? false
      public? true
    end

    attribute :inbox_uri, :string do
      constraints max_length: KilnCMS.Limits.url()
      allow_nil? false
      public? true
    end

    # Preferred when present: one POST reaches every follower on that instance.
    attribute :shared_inbox_uri, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.url()]

    attribute :consecutive_failures, :integer do
      default 0
      allow_nil? false
      public? true
    end

    attribute :last_delivered_at, :utc_datetime_usec, public?: true
    attribute :last_failed_at, :utc_datetime_usec, public?: true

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
    identity :one_per_actor, [:org_id, :actor_uri]
  end

  @doc "Where a delivery to this follower should be POSTed."
  @spec delivery_inbox(t()) :: String.t()
  def delivery_inbox(%{shared_inbox_uri: shared}) when is_binary(shared) and shared != "",
    do: shared

  def delivery_inbox(%{inbox_uri: inbox}), do: inbox
end
