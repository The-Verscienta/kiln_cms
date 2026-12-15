defmodule KilnCMS.Federation do
  @moduledoc """
  ActivityPub federation — a Kiln site as a fediverse actor (#491, phase 1).

  A site with federation on is followable from Mastodon (and anything else
  speaking ActivityPub): it publishes a WebFinger record, an actor document,
  and an outbox of its published content, and it delivers `Create` / `Update` /
  `Delete` activities to its followers as content is published, edited and
  unpublished.

  ## Two switches, both off

  Federation is off unless an operator says otherwise **twice**:

    * deployment-wide, `KILN_FEDERATION_ENABLED` (see `enabled?/0`). Off means
      every federation route 404s, exactly as `KilnCMS.Provenance` does — an
      instance that cannot federate should be indistinguishable from one built
      without the feature, not one advertising a closed door;
    * per site, a `KilnCMS.Federation.SiteFederation` row. Absent is off.

  The deployment switch exists because federation is an egress decision, not an
  editorial one: turning it on makes the server sign and POST to servers chosen
  by strangers who followed you. An operator who cannot allow that must be able
  to say so once, without trusting every tenant admin to agree.

  ## What federates

  Published, `:public`-audience, default-locale content of a type that already
  syndicates a feed (`KilnCMS.Feeds.syndicated_types/1`). Each of those is a
  deliberate narrowing:

    * **published + public** — an audience-gated record is published and
      paywalled, and an outbox is the most public surface there is;
    * **default locale only** — a record in three languages is three rows, and
      federating all three re-notifies every follower three times per publish
      (the same guard the newsletter reaction and the feeds make);
    * **types that syndicate** — an operator who chose not to put a type in the
      site's feed did not choose to broadcast it to the fediverse either.

  ## Where it hangs off

  `handle_event/3` is called from `KilnCMS.Webhooks.dispatch/3`, the single
  funnel every editorial event already flows through, beside
  `KilnCMS.Automation.handle_event/3`. It runs inside the publish transaction,
  so it is enqueue-only and never raises — a federation problem must not fail a
  publish.

  Deliberately **not** built on the `"firing"` PubSub broadcast: that message
  carries no `org_id` and fires on every re-fire, including cache warms and the
  `:reindex` automation, so it would re-announce content nobody edited.

  ## Phase 1 boundaries

  Inbound is limited to `Follow` and `Undo{Follow}` — enough that following a
  Kiln site from Mastodon works, which is the demo the feature exists for.
  Replies, likes, boosts and announces are accepted-and-ignored rather than
  rejected (a 202 with no action), so a remote server's retry queue does not
  fill up over something we simply do not implement yet. Moderated inbound
  replies are phase 3 and intersect the visitor-comments non-goal; see #491.
  """
  use Ash.Domain, otp_app: :kiln_cms

  resources do
    resource KilnCMS.Federation.SiteFederation do
      define :list_site_federation, action: :read
      define :save_site_federation, action: :save
      define :enable_site_federation, action: :enable, args: [:origin, :username]
      define :disable_site_federation, action: :disable
      define :rekey_site_federation, action: :rekey
      define :record_site_delivery, action: :record_delivery
    end

    resource KilnCMS.Federation.Follower do
      define :list_followers, action: :read
      define :get_follower, action: :read, get_by: [:id]
      define :deliverable_followers, action: :deliverable
      define :followers_at_inbox, action: :at_inbox, args: [:inbox_uri]
      define :follow, action: :follow, args: [:actor_uri, :inbox_uri]
      define :destroy_follower, action: :destroy
      define :record_follower_failure, action: :record_failure
      define :record_follower_success, action: :record_success
    end

    # Actor / instance blocks (#967): the durable "not this one".
    resource KilnCMS.Federation.Block do
      define :list_blocks, action: :read
      define :block, action: :block
      define :unblock, action: :destroy
    end

    # The replay nonce store (#967). System-only; see the resource.
    resource KilnCMS.Federation.SeenSignature do
      define :record_seen_signature, action: :record
    end

    resource KilnCMS.Federation.Delivery do
      define :get_federation_delivery, action: :read, get_by: [:id]
      define :list_federation_deliveries, action: :read
      define :create_federation_delivery, action: :create
      define :settle_federation_delivery, action: :settle
    end

    # Which object id a withdrawn document federates under next (#3712).
    # Durable, never pruned; written by `AnnounceWorker` as the system.
    resource KilnCMS.Federation.FederatedObject do
      define :list_federated_objects, action: :read
      define :federated_objects_for_documents, action: :for_documents, args: [:document_ids]
      define :record_object_tombstone, action: :tombstone, args: [:document_id]
      define :mint_object_suffix, action: :mint, args: [:object_suffix]
    end
  end

  @doc """
  Whether this **deployment** allows federation at all.

  Read at runtime, not compile time, so a release flips it with a restart and
  no rebuild. Defaults to `false`.
  """
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, false)

  @doc """
  Consecutive failed deliveries before a follower is dropped.

  Dead instances are the normal case in the fediverse, not the exception — a
  server disappears and never says so. Without a ceiling its rows accumulate
  forever and every publish pays for them.
  """
  @spec drop_follower_after() :: pos_integer()
  def drop_follower_after, do: Keyword.get(config(), :drop_follower_after, 12)

  @doc """
  The site's federation settings, if federation is on for this deployment AND
  this site and the site has minted its identity — the one query
  `Inbox.settings/1`, `AnnounceWorker.site_settings/1` and
  `DeliveryWorker.site_settings/1` used to carry three near-identical copies of
  (#967).

  `{:ok, settings}` or `:off`. Pass `require_key?: true` for a caller that is
  about to *sign* — the delivery workers — and a site that is on but whose
  private key the vault cannot open answers `:key_unreadable` instead (#1487):
  a `SECRET_KEY_BASE` rotated without the re-encryption step, which is a
  different fault with a different fix from federation being switched off. The
  inbox, which only verifies, still answers either way.
  """
  @spec active_settings(Ash.UUID.t(), keyword()) :: {:ok, struct()} | :off | :key_unreadable
  def active_settings(org_id, opts \\ []) do
    with true <- enabled?(),
         {:ok, [%{enabled: true, origin: origin} = settings]} when is_binary(origin) <-
           list_site_federation(actor: system(), tenant: org_id) do
      cond do
        not Keyword.get(opts, :require_key?, false) -> {:ok, settings}
        is_binary(KilnCMS.Federation.SiteFederation.private_key_pem(settings)) -> {:ok, settings}
        true -> :key_unreadable
      end
    else
      _ -> :off
    end
  end

  # Ledger rows per `bulk_create` batch and DeliveryWorker jobs per
  # `Oban.insert_all`. `insert_all` does not chunk on its own, and one INSERT of
  # a big site's fan-out would pass Postgres's 65,535-parameter limit — which,
  # inside the transaction below, would roll the whole fan-out back on every
  # retry. The same size `KilnCMS.Firing.Sweep` enqueues in.
  @fan_out_batch 500

  @doc """
  Queue `activity` for every deliverable follower of `org_id`: one ledger row
  and one `KilnCMS.Federation.DeliveryWorker` job per **distinct inbox**
  (#2753). The fan-out `AnnounceWorker` (a document's `Create`/`Update`/
  `Delete`) and `ActorUpdateWorker` (the actor's own `Update` after a re-key,
  #1487) share.

  `:deliverable` (#967) is the read that names who gets it, rather than the
  rule restated here. The signature is added by the delivery worker at send
  time, with whatever key the site holds then.

  ## One POST per inbox

  Followers on an instance that publishes a `sharedInbox` all deliver to it
  (`Follower.delivery_inbox/1`), and one POST there reaches every one of them —
  everything sent through here is addressed to the public collection and the
  followers collection, which is what a shared inbox fans out on. The row's
  `follower_id` says whose bookkeeping its outcome lands on:

    * set — the inbox had exactly one follower when the row was written, and
      the outcome is exactly that follower's. An `Accept` (written by
      `KilnCMS.Federation.Inbox`, not here) always sets it, and goes to the
      follower's personal inbox (#3186);
    * `nil` — several followers shared the inbox, and the outcome is every
      follower whose `delivery_inbox/1` is the row's `inbox_uri` when the
      delivery settles (`Follower`'s `:at_inbox`).

  ## All or nothing

  The ledger rows and the jobs are written in one transaction, so a failure
  part-way leaves nothing behind and the calling worker's retry starts clean
  instead of re-sending to everyone already queued. Returns `:ok`, or
  `{:error, reason}` when the ledger write failed and was rolled back — the
  callers return that as their job result, so Oban retries. A database error
  inserting the jobs raises out of the transaction, which rolls it back the
  same way.

  What this does not close: the worker dying after the commit and before Oban
  records its success. The retry then fans out a second time — one extra POST
  per inbox, carrying a document activity id the receiver has already seen.

  `opts`: `:batch_size` (default #{@fan_out_batch}) — rows per ledger batch and
  jobs per insert.
  """
  @spec deliver_to_followers(map(), atom(), Ash.UUID.t() | nil, Ash.UUID.t(), keyword()) ::
          :ok | {:error, term()}
  def deliver_to_followers(activity, activity_type, document_id, org_id, opts \\ []) do
    batch_size = Keyword.get(opts, :batch_size, @fan_out_batch)

    # This runs inside a worker, as the system, after the gates that matter
    # have passed (federation on for the deployment and the site). The
    # follower read and the ledger writes are scoped by `tenant: org_id`, and
    # the system actor is admitted to exactly those (#1659).
    inputs =
      deliverable_followers!(actor: system(), tenant: org_id)
      |> Enum.group_by(&KilnCMS.Federation.Follower.delivery_inbox/1)
      # Sorted so the batches are the same on every attempt.
      |> Enum.sort_by(fn {inbox, _followers} -> inbox end)
      |> Enum.map(fn {inbox, followers} ->
        %{
          follower_id: covered_follower_id(followers),
          inbox_uri: inbox,
          activity_type: activity_type,
          activity: activity,
          document_id: document_id
        }
      end)

    case inputs do
      [] -> :ok
      inputs -> queue_deliveries(inputs, org_id, batch_size)
    end
  end

  @doc """
  The `KilnCMS.Federation.FederatedObject` row of each of `document_ids` in
  `org_id`, keyed by document id (#3712). A document with no row has never
  been withdrawn and federates under its bare object id.

  One query however many ids, read as the system: the outbox asks for a whole
  page at once. `{:error, reason}` rather than a raise: the object route and
  the outbox are anonymous, and a failed read there is a 404, not a 500.
  """
  @spec federated_objects(Ash.UUID.t(), [Ash.UUID.t()]) ::
          {:ok, %{Ash.UUID.t() => struct()}} | {:error, term()}
  def federated_objects(_org_id, []), do: {:ok, %{}}

  def federated_objects(org_id, document_ids) do
    case federated_objects_for_documents(Enum.uniq(document_ids),
           actor: system(),
           tenant: org_id
         ) do
      {:ok, objects} -> {:ok, Map.new(objects, &{&1.document_id, &1})}
      {:error, error} -> {:error, error}
    end
  end

  # A group of one keeps its follower: an inbox only that follower uses gets
  # the per-follower bookkeeping it always had, and the delivery worker's
  # org-wide `:at_inbox` read is left to the inboxes that actually are shared.
  defp covered_follower_id([follower]), do: follower.id
  defp covered_follower_id(_followers), do: nil

  defp queue_deliveries(inputs, org_id, batch_size) do
    KilnCMS.Repo.transaction(fn ->
      case create_federation_delivery(inputs,
             actor: system(),
             tenant: org_id,
             # Only the ids come back: the jobs need nothing else, and the
             # full rows would decode one copy of the activity per inbox.
             bulk_options: [
               batch_size: batch_size,
               return_records?: true,
               select: [:id],
               return_errors?: true,
               stop_on_error?: true
             ]
           ) do
        %Ash.BulkResult{status: :success, records: deliveries} ->
          insert_delivery_jobs(deliveries, org_id, batch_size)

        %Ash.BulkResult{errors: errors} ->
          KilnCMS.Repo.rollback(Ash.Error.to_error_class(errors))
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp insert_delivery_jobs(deliveries, org_id, batch_size) do
    deliveries
    |> Enum.map(
      &KilnCMS.Federation.DeliveryWorker.new(%{"org_id" => org_id, "delivery_id" => &1.id})
    )
    |> Enum.chunk_every(batch_size)
    |> Enum.each(&Oban.insert_all/1)
  end

  @doc """
  Whether `actor_uri` — or the instance it lives on — is blocked for `org_id`
  (#967). Read as the system: this is the inbox asking before it writes.
  """
  @spec blocked?(String.t(), Ash.UUID.t()) :: boolean()
  def blocked?(actor_uri, org_id) when is_binary(actor_uri) do
    host = actor_host(actor_uri)

    require Ash.Query

    KilnCMS.Federation.Block
    |> Ash.Query.filter(
      (kind == :actor and value == ^actor_uri) or (kind == :instance and value == ^host)
    )
    |> Ash.exists?(actor: system(), tenant: org_id)
  end

  @doc """
  Block an actor URI or an instance host for `org_id`, and drop every follower
  it covers so deliveries stop with the block (#967). Authorized as `opts`'
  actor (admin) for the block; the follower removal runs as the system, since
  it is a consequence of the block, not a second decision.
  """
  @spec block_and_drop(:actor | :instance, String.t(), String.t() | nil, keyword()) ::
          {:ok, struct()} | {:error, term()}
  def block_and_drop(kind, value, reason, opts) when kind in [:actor, :instance] do
    tenant = Keyword.fetch!(opts, :tenant)

    with {:ok, block} <- block(%{kind: kind, value: value, reason: reason}, opts) do
      drop_covered_followers(block, KilnCMS.Accounts.org_id(tenant))
      {:ok, block}
    end
  end

  defp drop_covered_followers(%{kind: :actor, value: uri}, org_id) do
    require Ash.Query

    KilnCMS.Federation.Follower
    |> Ash.Query.filter(actor_uri == ^uri)
    |> Ash.bulk_destroy!(:destroy, %{}, actor: system(), tenant: org_id, strategy: :atomic)
  end

  defp drop_covered_followers(%{kind: :instance, value: host}, org_id) do
    # Hosts are compared in Elixir: `actor_uri` is a URL and the host is a
    # substring of it, and a follower list is bounded by `max_followers/0`.
    list_followers!(actor: system(), tenant: org_id)
    |> Enum.filter(&(actor_host(&1.actor_uri) == host))
    |> Enum.each(&destroy_follower(&1, actor: system(), tenant: org_id))
  end

  @doc "The lowercased host of an actor URI, or `nil` for something that is not a URL."
  @spec actor_host(String.t()) :: String.t() | nil
  def actor_host(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  @doc """
  React to an editorial event by enqueuing federation deliveries.

  Called from `KilnCMS.Webhooks.dispatch/3` inside the publish transaction:
  enqueue-only, and it swallows its own errors for the same reason
  `KilnCMS.Automation.handle_event/3` does — a federation fault is not a reason
  to fail someone's publish.
  """
  @spec handle_event(String.t(), map(), Ash.ToTenant.t() | nil) :: :ok
  def handle_event(event, payload, org \\ KilnCMS.Accounts.default_org_id()) do
    if enabled?(), do: KilnCMS.Federation.Announcer.announce(event, payload, org)
    :ok
  rescue
    error ->
      require Logger

      Logger.warning("Federation.handle_event/3 failed for #{event}: #{Exception.message(error)}")

      :ok
  end

  @doc """
  The most followers one site will accept.

  A ceiling rather than none, because a follower row is a **delivery target on
  every publish**: `one_per_actor` dedups an exact actor URI, so a single
  attacker-controlled domain serving many actor URLs becomes many rows, and the
  site's own editorial calendar becomes the trigger for a signed flood. Past
  this, new follows are refused rather than the site becoming an amplifier.
  """
  @spec max_followers() :: pos_integer()
  def max_followers, do: Keyword.get(config(), :max_followers, 50_000)

  @doc """
  Extra `Req` options for outbound federation requests.

  Empty in production. Tests point it at a `Req.Test` stub, which is how the
  signing, delivery and follower bookkeeping get exercised end to end without a
  live fediverse server — the same seam webhooks, oEmbed and link checking use.
  """
  @spec req_options() :: keyword()
  def req_options, do: Keyword.get(config(), :req_options, [])

  defp config, do: Application.get_env(:kiln_cms, __MODULE__, [])

  @doc """
  The actor federation's own bookkeeping runs as (#1659): the inbox, the
  fan-out, the delivery worker, the replay-nonce store and its sweeper.

  A `KilnCMS.SystemActor`, admitted by name on each federation resource — see
  `docs/policy-matrix.md`, "The system actor" — rather than
  `authorize?: false`, which would skip every policy on the resource.
  """
  @spec system() :: KilnCMS.SystemActor.t()
  def system, do: KilnCMS.SystemActor.new(:federation)
end
