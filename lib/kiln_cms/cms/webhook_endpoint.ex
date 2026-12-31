defmodule KilnCMS.CMS.WebhookEndpoint do
  @moduledoc """
  A registered outbound webhook. When content is published, KilnCMS POSTs a
  signed payload to every active endpoint subscribed to that event (e.g.
  `"page.published"`). Admin-managed; the per-endpoint signing secret signs
  deliveries (HMAC-SHA256) so receivers can verify authenticity.

  The secret is stored encrypted (`secret_encrypted`, `KilnCMS.Keys.Vault`) and
  read through `secret/1`. It used to be a plaintext column: `sensitive?` kept
  it out of logs and inspected changesets, but not out of a database dump, a
  backup or a read replica, and anyone holding it can sign deliveries a
  receiver will accept as Kiln's.

  The URL is encrypted too (#2794): an incoming webhook's URL is its credential.
  The struct holds it decrypted, but read it with `url/1`, never as
  `endpoint.url`: until a later release drops the plaintext column, that one may
  hold a newer URL.
  """
  require Logger

  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAdmin.Resource]

  # Lifecycle verbs a content type can emit. `<type>.<verb>` is the event name.
  # `in_review` / `returned_to_draft` are the review-workflow transitions (#375).
  # `created`, `archived`, `deleted` and `restored` are the record's own
  # lifecycle, so a mirror can track a document from birth to the trash and
  # back rather than only while it is live.
  @verbs ~w(published unpublished updated in_review returned_to_draft
            created archived deleted restored)

  # Verbs a NEW endpoint subscribes to by default. The review-transition events
  # and `created` carry the full serialized body of a NOT-yet-published
  # document, so they are explicit opt-in — a receiver set up for publish
  # mirroring must never be POSTed draft/embargoed content it didn't ask for.
  # `archived` and `deleted` carry an identity-only tombstone and `restored`
  # carries a body only when the document is live again
  # (`KilnCMS.CMS.Changes.NotifyWebhooks`), so they are safe defaults — and a
  # mirror that never hears about a deletion keeps serving it.
  @default_verbs ~w(published unpublished updated archived deleted restored)

  # The complement: the verbs whose events carry an unpublished body. Every
  # surface that lists events (the console's "includes unpublished content"
  # hint, #1776) reads this rather than keeping its own copy.
  @draft_verbs @verbs -- @default_verbs

  # The verbs that take a document OFF a consumer (#1926): exempt from
  # auto-disable, retried longer, surfaced when lost (`KilnCMS.Webhooks`). Not
  # `restored`: that one puts a document back.
  @retraction_verbs ~w(unpublished archived deleted)

  # Domain events that are NOT a content type crossed with a verb. Editorial
  # tasks (#501) and content releases (#500) dispatch through the same
  # `KilnCMS.Webhooks.dispatch/3` funnel with a literal type segment, so they are
  # selectable here exactly like `page.published`.
  @task_events ~w(task.assigned task.overdue)
  # `release.failed` is the abort. It is deliberately a first-class event rather
  # than a log line: a scheduled release that aborts unattended changes nothing
  # on the site, so nothing else about the system tells anybody it was supposed
  # to. It carries `mode` (`"publish"` / `"rollback"`) and the failure reason.
  @release_events ~w(release.published release.rolled_back release.failed)
  # Content experiments (#499). One event, on conclusion — an experiment that is
  # merely running has nothing a subscriber could act on.
  @experiment_events ~w(experiment.concluded)
  # Admin-defined public forms (`KilnCMS.Forms`): a submission, not a document.
  @form_events ~w(form.submitted)
  # Taxonomy (#1965): `<tag|tag_group|category>.<verb>`. The namespaces are
  # discovered (`KilnCMS.CMS.Taxonomy.event_types/0`), the verbs are these.
  # Opt-in like the domain events above: not in `default_events/1`.
  @taxonomy_verbs ~w(created updated deleted)

  @doc "The lifecycle verbs every content type can emit."
  def verbs, do: @verbs

  @doc """
  The lifecycle verbs whose events carry the full body of a document that is
  not published: `created`, `in_review` and `returned_to_draft`. They are left
  out of `default_events/1`, so an endpoint receives them only when an admin
  selects them.
  """
  def draft_verbs, do: @draft_verbs

  @doc """
  Whether `event` (e.g. `"page.in_review"`) carries unpublished content: a
  content-type event whose verb is one of `draft_verbs/0`.
  """
  @spec carries_drafts?(String.t()) :: boolean()
  def carries_drafts?(event) when is_binary(event) do
    case content_event_parts(event) do
      {_type, verb} -> verb in @draft_verbs
      nil -> false
    end
  end

  @doc """
  Whether `event` carries what a visitor typed into a public form:
  `form.submitted`. The security log names it when an endpoint starts
  receiving it (#4042).
  """
  @spec carries_submissions?(String.t()) :: boolean()
  def carries_submissions?(event) when is_binary(event), do: event in @form_events

  @doc """
  The lifecycle verbs whose events withdraw a document from a consumer:
  `unpublished`, `archived` and `deleted` (#1926).
  """
  def retraction_verbs, do: @retraction_verbs

  @doc """
  The taxonomy events (#1965): each taxonomy resource's namespace crossed with
  `created` / `updated` / `deleted` — `"tag.created"`, `"tag_group.updated"`,
  `"category.deleted"`, …
  """
  @spec taxonomy_events() :: [String.t()]
  def taxonomy_events do
    for type <- KilnCMS.CMS.Taxonomy.event_types(), verb <- @taxonomy_verbs, do: "#{type}.#{verb}"
  end

  @doc """
  The events that are about something other than a document and are not
  tasks: content releases, experiments, form submissions, memberships and
  taxonomy. Exact names, not namespaces: a new type can't take one of these
  namespaces as its name (`reserved_namespaces/0`, #1994), but a type created
  before that rule may already be called `experiment`, and its
  `experiment.published` is a content event.

  Automation reads this (#1995): `release.published` has a content verb, so
  matched on its verb alone it counted as a publish of a document of "type"
  `release`, and every "any content type" rule fired for it.
  """
  @spec domain_events() :: [String.t()]
  def domain_events do
    @release_events ++
      @experiment_events ++
      @form_events ++
      KilnCMS.Billing.MembershipWebhooks.events() ++ taxonomy_events() ++ security_events()
  end

  @doc """
  The security alert events (#2245): `security.<kind>` for each site alert
  kind and `security.alerts_silenced` (`KilnCMS.Security.Alerts.webhook_events/0`).
  Opt-in, never in `default_events/1`, and sent only by the alert delivery
  (`KilnCMS.Webhooks.enqueue_security!/4`), never by `KilnCMS.Webhooks.dispatch/4`.
  They reserve the `security` namespace (`reserved_namespaces/0`).
  """
  @spec security_events() :: [String.t()]
  def security_events, do: KilnCMS.Security.Alerts.webhook_events()

  @doc """
  The namespaces of every built-in event that is not a content type's:
  `release`, `experiment`, `form`, `membership`, the taxonomy namespaces and
  `task` (#1994). A content type's events are `<name>.<verb>`, so a type named
  `release` would send `release.published` to every endpoint subscribed to
  releases, with a document where a release belongs, and receivers could not
  tell the two apart. `KilnCMS.CMS.Validations.AvailableTypeName` refuses
  these as a new type's name.

  Derived from the same lists as `events/1`, so a new event family is
  reserved when it is added to `domain_events/0` (or, like tasks, here).
  """
  @spec reserved_namespaces() :: [String.t()]
  def reserved_namespaces do
    (domain_events() ++ @task_events)
    |> Enum.map(fn event -> event |> event_parts() |> elem(0) end)
    |> Enum.uniq()
  end

  @doc """
  Whether `event` is a taxonomy event. Its verb reads like a content verb
  (`created`, `deleted`), but a tag is not a document: a taxonomy event never
  carries a draft and never retracts anything.
  """
  @spec taxonomy_event?(String.t()) :: boolean()
  def taxonomy_event?(event) when is_binary(event) do
    case event_parts(event) do
      {type, verb} -> verb in @taxonomy_verbs and type in KilnCMS.CMS.Taxonomy.event_types()
      nil -> false
    end
  end

  def taxonomy_event?(_event), do: false

  @doc """
  `{type, verb}` for a content-document event, `nil` for anything else: a
  taxonomy event (`taxonomy_event?/1`) or one without a dot (`"ping"`). What
  the draft and retraction checks parse with.
  """
  @spec content_event_parts(String.t()) :: {String.t(), String.t()} | nil
  def content_event_parts(event) when is_binary(event) do
    if taxonomy_event?(event), do: nil, else: event_parts(event)
  end

  @doc """
  `{type, verb}` for a `<type>.<verb>` event name, `nil` for one without a
  dot (`"ping"`). The one parse every verb check goes through.
  """
  @spec event_parts(String.t()) :: {String.t(), String.t()} | nil
  def event_parts(event) when is_binary(event) do
    case String.split(event, ".", parts: 2) do
      [type, verb] -> {type, verb}
      _ -> nil
    end
  end

  @doc """
  Whether this endpoint takes a delivery of `event` — the one rule both the
  dispatch scan and the delivery worker apply (#1926).

  An active endpoint takes everything it is sent. An inactive one takes a
  `"ping"` (so an admin can test it) and, when the PIPELINE switched it off
  (`auto_disabled_at` set), a retraction. One an admin switched off has no
  stamp and takes neither.
  """
  @spec receives?(struct(), String.t(), boolean()) :: boolean()
  def receives?(endpoint, event, retraction?)
  def receives?(%{active: true}, _event, _retraction?), do: true
  def receives?(_endpoint, "ping", _retraction?), do: true
  def receives?(%{auto_disabled_at: %DateTime{}}, _event, true), do: true
  def receives?(_endpoint, _event, _retraction?), do: false

  @doc """
  Every selectable event name: each registered content type — compiled and
  admin-defined dynamic (D17) — crossed with each lifecycle verb (e.g.
  `"page.published"`, `"recipe.updated"`), plus `form.submitted` for
  admin-defined public forms, `task.assigned`/`task.overdue` for editorial
  tasks (#501), `release.published`/`release.rolled_back`/`release.failed` for
  content releases (#500), `experiment.concluded` for A/B experiments
  (#499), `membership.activated`/`membership.canceled` for paid
  memberships (`KilnCMS.Billing.MembershipWebhooks`), and
  `tag.*`/`tag_group.*`/`category.*` (`created`, `updated`, `deleted`) for
  taxonomy (`taxonomy_events/0`, #1965), and `security.*` for the site's
  security alerts (`security_events/0`, #2245). Derived at
  runtime so generated and admin-defined types get events for free.

  Dynamic types are per-org (epic #336), so the console passes the request's
  org — `org_id` defaults to the sole org for tenant-less callers.
  """
  def events(org_id \\ KilnCMS.Accounts.default_org_id()) do
    types = KilnCMS.CMS.ContentTypes.all_for_org(org_id)
    content = for ct <- types, verb <- @verbs, do: "#{ct.type}.#{verb}"

    content ++
      @form_events ++
      @task_events ++
      @release_events ++
      @experiment_events ++
      KilnCMS.Billing.MembershipWebhooks.events() ++ taxonomy_events() ++ security_events()
  end

  @doc """
  The default subscription for a new endpoint: the published-content lifecycle,
  the body-less `archived` / `deleted` tombstones and `restored`, plus form
  submissions. The review-transition events (`in_review` /
  `returned_to_draft`, #375) and `created` carry unpublished draft bodies and
  are therefore **opt-in only** — select them explicitly on the endpoint.

  `org` (an organization, its id, or `nil` for the default org) decides which
  dynamic types are included. This is the one source of the default: the
  `:create` action fills it in for the changeset's tenant when no `events` are
  given, so the code interface, AshAdmin and any other programmatic create get
  it, and the console's new-webhook form pre-checks exactly this list (#1776).
  The attribute `default` calls it with no org, because Ash evaluates an
  attribute default without the tenant; the `:create` change replaces it.
  """
  def default_events(org \\ nil) do
    types = KilnCMS.CMS.ContentTypes.all_for_org(org)
    content = for ct <- types, verb <- @default_verbs, do: "#{ct.type}.#{verb}"
    content ++ @form_events
  end

  # AshAdmin: keep system config out of the content groups (issue #25). The
  # encrypted secret is sensitive? and stays redacted by default. The URL is
  # not a column either (#2245): a Slack-style incoming webhook URL is itself
  # the credential, and a table lists every endpoint's at once.
  admin do
    resource_group :system
    table_columns [:format, :active, :inserted_at]
  end

  postgres do
    table "webhook_endpoints"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]
    default_accept [:url, :events, :active]

    # Not the atomic default: an endpoint subscribed to security alerts that
    # is deleted raises an `alerts_silenced` notice in the transaction (#2245).
    destroy :destroy do
      primary? true
      require_atomic? false
      # Only an endpoint of the request's org (#2385).
      validate KilnCMS.CMS.Validations.WebhookEndpointInRequestOrg
      change KilnCMS.Security.Changes.NoticeWebhookSilenced

      # The durable record (#3800), in this transaction: who and
      # which endpoint, never its URL.
      change KilnCMS.Security.Changes.RecordWebhookEndpointChange
    end

    create :create do
      primary? true
      # `format` is set here and nowhere else (#2245): turning a receiver that
      # verifies Kiln's signed JSON into one that gets Slack text would break
      # it, so a different format is a new endpoint. `:update` keeps
      # `default_accept`, which leaves `format` out.
      accept [:url, :events, :active, :format]
      # Not `allow_nil? false` on the attribute: the column stays nullable while
      # nodes of the previous release insert without it (#2794).
      require_attributes [:url]

      # No `events` given: subscribe to the defaults for THIS tenant's types.
      # The attribute default can only see the default org's (see
      # `default_events/1`). A Slack endpoint's default is every security
      # event (#2245): it may take nothing else.
      change fn changeset, _context ->
        cond do
          Ash.Changeset.changing_attribute?(changeset, :events) ->
            changeset

          Ash.Changeset.get_attribute(changeset, :format) == :slack ->
            Ash.Changeset.force_change_attribute(changeset, :events, security_events())

          true ->
            Ash.Changeset.force_change_attribute(
              changeset,
              :events,
              default_events(changeset.tenant)
            )
        end
      end

      # A receiver-shared signing secret, generated once and stored encrypted.
      change set_attribute(:secret_encrypted, &__MODULE__.generate_encrypted_secret/0)
      validate KilnCMS.CMS.Validations.WebhookUrl
      validate KilnCMS.CMS.Validations.WebhookFormatEvents

      # The durable record (#3800), in this transaction: who and
      # which endpoint, never its URL.
      change KilnCMS.Security.Changes.RecordWebhookEndpointChange
    end

    update :update do
      primary? true
      require_atomic? false
      # Only an endpoint of the request's org (#2385).
      validate KilnCMS.CMS.Validations.WebhookEndpointInRequestOrg
      # A submitted URL replaces both columns; none submitted touches neither.
      change KilnCMS.CMS.Changes.StoreWebhookUrl
      validate KilnCMS.CMS.Validations.WebhookUrl
      validate KilnCMS.CMS.Validations.WebhookFormatEvents
      # Any edit gives the endpoint a clean failure count. The auto-disable
      # stamp is only cleared when the endpoint ends up active: an admin fixing
      # the URL of an auto-disabled endpoint and leaving it off to ping first
      # must not turn it into one "switched off by hand", which would cut it
      # off from retractions (#1926).
      change set_attribute(:consecutive_failures, 0)

      change fn changeset, _context ->
        if Ash.Changeset.get_attribute(changeset, :active) do
          Ash.Changeset.force_change_attribute(changeset, :auto_disabled_at, nil)
        else
          changeset
        end
      end

      # Re-pointed, switched off or unsubscribed from security alerts (#2245).
      change KilnCMS.Security.Changes.NoticeWebhookSilenced

      # The durable record (#3800, #4031), in this transaction: another URL,
      # switched on or off, or other events, each of which can send drafts
      # somewhere they did not go. Never the URL, old or new.
      change KilnCMS.Security.Changes.RecordWebhookEndpointChange
    end

    # Replace the signing secret (#2347). The old one stops working at once: no
    # dual-secret window, because rotation is the remedy for a leaked secret.
    # `accept []` keeps `default_accept` (url, events, active) out of this
    # action, so it is not a second, unvalidated way to re-point an endpoint.
    # The old ciphertext is never decrypted, so an endpoint whose secret no
    # longer opens (`SECRET_KEY_BASE` lost) can be rotated back to health.
    # Health counters are left as they are.
    update :rotate_secret do
      require_atomic? false
      accept []

      # Only an endpoint of the request's org (#2385): the admin check judges
      # that org, not the endpoint's.
      validate KilnCMS.CMS.Validations.WebhookEndpointInRequestOrg

      # Slack checks no signature, so there is nobody to give a new secret to:
      # the URL is the credential (#3807). Only `:slack`: a format this release
      # does not know may well verify one.
      validate attribute_does_not_equal(:format, :slack) do
        message "Slack endpoints have no signing secret to rotate: regenerate the URL in Slack, then set it on this endpoint"
      end

      change set_attribute(:secret_encrypted, &__MODULE__.generate_encrypted_secret/0)

      # A receiver of security alerts stops verifying them until it has the
      # new secret (#2245).
      change KilnCMS.Security.Changes.NoticeWebhookSilenced

      # The durable record (#2383): an entry in the site's security log, in
      # this transaction, so a rotation that cannot be logged rolls back. Who
      # and which endpoint; never the secret, old or new, nor the URL.
      change {KilnCMS.Security.Changes.Record,
              type: :webhook_secret_rotated,
              target: fn endpoint, _changeset -> {"webhook_endpoint", endpoint.id} end,
              metadata: fn endpoint, _changeset ->
                %{"format" => __MODULE__.format_name(endpoint.format)}
              end}

      change after_action(fn _changeset, endpoint, context ->
               actor = context.actor

               Logger.info(
                 "webhook secret rotated endpoint_id=#{endpoint.id} org_id=#{endpoint.org_id} " <>
                   "actor_id=#{is_map(actor) && Map.get(actor, :id)}"
               )

               {:ok, endpoint}
             end)
    end

    # A delivery got through: an ACTIVE endpoint is healthy again (system
    # action, called by the delivery pipeline as `KilnCMS.Webhooks.system/0`).
    # Decided on the row as it is in the database, not on the caller's copy:
    # the worker read the endpoint before its POST, and a concurrent exhaustion
    # may have auto-disabled it since. Clearing the stamp on an inactive
    # endpoint would leave it looking switched off by an admin and stop
    # retractions reaching it (#1926), so a ping or a retraction that gets
    # through to an inactive endpoint changes nothing.
    update :record_delivery_success do
      change atomic_update(
               :consecutive_failures,
               expr(if active == true, do: 0, else: consecutive_failures)
             )

      change atomic_update(
               :auto_disabled_at,
               expr(if active == true, do: nil, else: auto_disabled_at)
             )
    end

    # A delivery exhausted its retries. After the configured run of these in a
    # row, the endpoint is auto-disabled — a dead receiver shouldn't burn the
    # queue every publish, forever (system action).
    #
    # Decided on the row as it is in the database, like
    # `:record_delivery_success`, not on the worker's copy read before its
    # POST (#2737): a success may have reset the count since, and concurrent
    # exhaustions must each count. An endpoint that is no longer active
    # (auto-disabled by a concurrent failure, or switched off since) is left
    # as it is.
    #
    # The returned record carries `:auto_disabled` metadata: true only for the
    # update that switched the endpoint off. The stamp is this update's own
    # `now`, so a later failure against the row cannot be mistaken for the one
    # that crossed the threshold, and the alerts fire once.
    update :record_delivery_failure do
      require_atomic? false

      change fn changeset, _context ->
        now = DateTime.utc_now()
        threshold = KilnCMS.Webhooks.auto_disable_after()

        changeset
        |> Ash.Changeset.atomic_update(
          :consecutive_failures,
          expr(if active == true, do: consecutive_failures + 1, else: consecutive_failures)
        )
        |> Ash.Changeset.atomic_update(
          :active,
          expr(
            if active == true and consecutive_failures + 1 >= ^threshold, do: false, else: active
          )
        )
        |> Ash.Changeset.atomic_update(
          :auto_disabled_at,
          expr(
            if active == true and consecutive_failures + 1 >= ^threshold,
              do: ^now,
              else: auto_disabled_at
          )
        )
        |> Ash.Changeset.after_action(fn _changeset, endpoint ->
          disabled? = endpoint.active == false and endpoint.auto_disabled_at == now
          {:ok, Ash.Resource.put_metadata(endpoint, :auto_disabled, disabled?)}
        end)
      end

      # Auto-disabling an endpoint subscribed to security alerts (#2245).
      # After the hook above, so it reads `:auto_disabled`.
      change KilnCMS.Security.Changes.NoticeWebhookSilenced
    end
  end

  policies do
    # Webhook configuration is admin-only.
    #
    # The delivery pipeline (`KilnCMS.Webhooks.system/0`, #1659) reads endpoints
    # (the dispatch scan and the worker's lookup) and keeps their health
    # counters. It may NOT create, edit or delete one: minting a destination
    # for the site's content, or re-pointing one, stays an admin act. Narrowed
    # inside this policy rather than in a second one, because Ash ANDs
    # policies (a second could not lift this one's refusal) and widening this
    # one outright would hand system code the endpoint's write path.
    policy always() do
      authorize_if KilnCMS.CMS.Checks.OrgAdmin

      forbid_unless action([:read, :record_delivery_success, :record_delivery_failure])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :webhooks}
    end
  end

  # Multi-tenancy (epic #336): an endpoint belongs to one site, so a publish only
  # dispatches to its own org's endpoints. `global?: true` keeps the tenant
  # optional; the dispatch scan (`KilnCMS.Webhooks.dispatch`, as the system
  # actor) is scoped to the publishing record's org.
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set from the tenant on a scoped create,
    # else the default org; never accepted from input (absent from `default_accept`).
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    # `sensitive?` (#2245): kept out of `inspect`, changeset logs and error
    # reports. An incoming-webhook URL (Slack, Teams, Discord) carries its own
    # token, so for those receivers the URL is the credential.
    #
    # Stored as vault ciphertext in `url_encrypted` (#2794); the struct holds
    # the plaintext. Read it through `url/1`. `nil` when it does not decrypt.
    # Not filterable or sortable: ciphertext compares equal to nothing, so a
    # filter would quietly match no endpoint instead of failing.
    attribute :url, KilnCMS.Keys.Vault.EncryptedString,
      source: :url_encrypted,
      public?: true,
      sensitive?: true,
      filterable?: false,
      sortable?: false,
      constraints: [max_length: KilnCMS.Limits.url()]

    # The plaintext column the URL lived in before (#2794). Expand/contract:
    # every URL this release writes clears it, `KilnCMS.Webhooks.UrlBackfill`
    # moves what is left, and a later release drops it. Never set it to anything
    # but `nil`.
    attribute :legacy_url, :string,
      source: :url,
      public?: false,
      sensitive?: true,
      writable?: false,
      filterable?: false,
      sortable?: false

    # The body a delivery is rendered as (#2245): `:kiln`, the signed JSON
    # envelope, or `:slack`, an incoming-webhook message. Set at create only.
    # `KnownAtom`, not `:atom` (docs/releasing.md, "New values in an atom
    # column"): a format a later release adds loads here as an `UnknownAtom`
    # after a rollback instead of failing every read of the table. Delivery
    # treats one as nothing it can render.
    attribute :format, KilnCMS.Types.KnownAtom do
      allow_nil? false
      default :kiln
      public? true
      constraints one_of: [:kiln, :slack]
    end

    # Subscribed event names; defaults to the published-content lifecycle only
    # (`default_events/1`) — draft-carrying review events are explicit opt-in.
    attribute :events, {:array, :string} do
      default &KilnCMS.CMS.WebhookEndpoint.default_events/0
      public? true
    end

    attribute :active, :boolean, default: true, public?: true

    # The signing secret, encrypted at rest with `KilnCMS.Keys.Vault`. Read it
    # with `secret/1`. Set once at create and never accepted as input.
    # `Vault.Ciphertext`, not plain `:binary`, so `mix kiln.vault.reencrypt`
    # walks it across a `SECRET_KEY_BASE` rotation (#1487) instead of leaving
    # every endpoint's signing secret orphaned. Same storage, so no migration.
    attribute :secret_encrypted, KilnCMS.Keys.Vault.Ciphertext do
      allow_nil? false
      sensitive? true
      writable? false
      public? false
    end

    # Health: exhausted deliveries in a row (reset by any success or edit).
    # At `KilnCMS.Webhooks.auto_disable_after/0` the endpoint is auto-disabled
    # and `auto_disabled_at` stamped, so the admin UI can say why it's off.
    attribute :consecutive_failures, :integer, allow_nil?: false, default: 0, public?: true
    attribute :auto_disabled_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  relationships do
    # The owning organization — the tenant axis is the `org_id` attribute above.
    belongs_to :organization, KilnCMS.Accounts.Organization do
      source_attribute :org_id
      define_attribute? false
      attribute_writable? false
      public? false
    end
  end

  # The format as the security log stores it: a string, and the stored text of
  # a format this release does not know.
  @doc false
  def format_name(%KilnCMS.Types.UnknownAtom{value: value}), do: value
  def format_name(format) when is_atom(format), do: Atom.to_string(format)

  @doc false
  def generate_secret, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc false
  def generate_encrypted_secret, do: KilnCMS.Keys.Vault.encrypt(generate_secret())

  @doc """
  The fields `url/1` reads. A query that selects its fields must select these.
  """
  @spec url_fields() :: [atom()]
  def url_fields, do: [:url, :legacy_url]

  @doc """
  The URL deliveries go to, or `nil` when it can't be read (the
  `SECRET_KEY_BASE` it was encrypted under is gone). The one place that decides
  between the two columns (#2794).

  The plaintext column wins when it holds something. Every URL this release
  writes clears it, so what is there is either a row
  `KilnCMS.Webhooks.UrlBackfill` has not reached, equal to the ciphertext, or one
  a node of the previous release wrote since, newer than it.

  Raises when either field was not selected (`url_fields/0`): the ciphertext
  alone may be a URL the endpoint no longer has.
  """
  @spec url(struct()) :: String.t() | nil
  def url(%{legacy_url: %Ash.NotLoaded{}}), do: raise_not_loaded()
  def url(%{url: %Ash.NotLoaded{}}), do: raise_not_loaded()
  def url(%{legacy_url: legacy}) when is_binary(legacy), do: legacy
  def url(%{legacy_url: nil, url: url}), do: url

  defp raise_not_loaded do
    raise ArgumentError,
          "a webhook endpoint's URL needs #{inspect(url_fields())} selected " <>
            "(KilnCMS.CMS.WebhookEndpoint.url_fields/0)"
  end

  @doc """
  The endpoint's signing secret, decrypted — or `nil` when there is none, or
  when it no longer opens (the `SECRET_KEY_BASE` it was encrypted under has
  been rotated away; see `docs/secrets-rotation.md`). A delivery with no secret
  is refused rather than sent unsigned.
  """
  @spec secret(struct()) :: String.t() | nil
  def secret(%{secret_encrypted: encrypted}) when is_binary(encrypted) do
    case KilnCMS.Keys.Vault.decrypt(encrypted) do
      {:ok, secret} -> secret
      {:error, :decrypt_failed} -> nil
    end
  end

  def secret(_endpoint), do: nil
end
