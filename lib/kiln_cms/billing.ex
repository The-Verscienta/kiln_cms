defmodule KilnCMS.Billing do
  @moduledoc """
  Paid memberships (#337 Phase 2) — the billing loop that turns a
  self-registered `:viewer` into an entitled reader.

  A paid member is not a new identity model: it is a self-registered user whose
  active subscription grants one of the gated audiences from
  `KilnCMS.CMS.Audiences`. This domain owns the tiers on sale
  (`KilnCMS.Billing.MembershipTier`) and the provider credentials
  (`KilnCMS.Billing.Settings`); the payment provider owns money, dunning, tax and
  invoices, reached through the `KilnCMS.Billing.Provider` seam.

  ## Disabled until configured

  Nothing here activates on its own. `configured?/0` is false until an admin
  stores both secrets in `/editor/billing`, and every surface reads it: the join
  page renders no tiers, checkout 404s, and the webhook route 404s. That mirrors
  the posture of `KilnCMS.Seo.Generator` and `Kiln.Updates` — a fresh install
  makes no outbound calls and exposes no payment surface.

  ## Two scopes, deliberately

  Credentials are **instance-wide** (one provider account per instance — #337
  open question 1) and gate on the global `User.role`. Tiers are **per-site** and
  gate on `KilnCMS.CMS.Checks.OrgAdmin`. See both resources' moduledocs; mixing
  the two up is the hazard `KilnCMS.CMS.SiteBranding` documents.

  See `docs/memberships.md`.
  """
  use Ash.Domain

  require Ash.Query
  require Logger

  alias KilnCMS.Billing.Settings
  alias KilnCMS.ErrorSummary

  # The checkout path, the webhook receiver, the reconcile sweep and GDPR
  # erasure all reach billing with no actor of their own. `Settings` admits
  # this actor for `:read`/`:init`; `Membership` and `MembershipEvent` admit it
  # for the actions closed to every person (#1402).
  defp system_actor, do: system()

  # See `with_actor/2`.
  @actor_override {__MODULE__, :actor_override}

  @doc """
  The actor billing's own pipeline runs as (#1402, #1659): the webhook worker
  and the event resolution behind it, the membership transition and its
  entitlement trail, the entitlement recompute's reads, and GDPR erasure.

  A `KilnCMS.SystemActor` labelled `:billing`, admitted by name on
  `Billing.Settings`, `Billing.Membership`, `Billing.MembershipEvent` and
  `Billing.WebhookEvent` (see `docs/policy-matrix.md`, "The system actor"),
  rather than `authorize?: false`, which would skip every policy on them.
  Writes to `Accounts.User` and `Accounts.OrgMembership` keep their bypass,
  each with its reason at the call site.
  """
  @spec system() :: KilnCMS.SystemActor.t() | nil
  def system do
    case Process.get(@actor_override, :unset) do
      :unset -> KilnCMS.SystemActor.new(:billing)
      actor -> actor
    end
  end

  @doc false
  # Test seam (#1659): run `fun` with `system/0` answering `actor` in this
  # process, so a test can take the grant away and prove the migrated reads
  # fail CLOSED (raise, error, retry) rather than filtering to `[]` or `nil`,
  # which is how a refused read answers. Process-local, and nothing on a
  # request path calls it; code that could call it could equally pass any
  # actor it liked.
  @spec with_actor(term(), (-> result)) :: result when result: term()
  def with_actor(actor, fun) do
    previous = Process.get(@actor_override, :unset)
    Process.put(@actor_override, actor)

    try do
      fun.()
    after
      if previous == :unset,
        do: Process.delete(@actor_override),
        else: Process.put(@actor_override, previous)
    end
  end

  resources do
    resource KilnCMS.Billing.Settings do
      define :init_settings, action: :init
      define :list_settings, action: :read
      define :store_billing_secret, action: :store_secret, args: [:key, :value]

      define :configure_billing_key_source,
        action: :configure_key_source,
        args: [:key, :provider, {:optional, :config}]

      define :record_billing_verification, action: :record_verification
      define :clear_billing_credentials, action: :clear_credentials
    end

    resource KilnCMS.Billing.MembershipTier do
      define :create_tier, action: :create
      define :update_tier, action: :update
      define :destroy_tier, action: :destroy
      define :list_tiers, action: :read
      define :list_active_tiers, action: :active
      define :get_tier, action: :read, get_by: [:id]
      define :get_tier_by_slug, action: :read, get_by: [:slug]
      define :tier_by_price, action: :by_price, args: [:provider_price_id]
    end

    resource KilnCMS.Billing.Membership do
      define :start_membership, action: :start
      define :list_memberships, action: :read
      define :get_membership, action: :read, get_by: [:id]
      define :memberships_for_user, action: :for_user, args: [:user_id]
      # Cross-org, all statuses — GDPR export and erasure only.
      define :memberships_for_export, action: :all_for_user, args: [:user_id]
      define :entitling_memberships_for_user, action: :entitling_for_user, args: [:user_id]

      define :membership_by_subscription,
        action: :by_subscription,
        args: [:provider_subscription_id]

      define :memberships_by_customer, action: :by_customer, args: [:provider_customer_id]
      define :stale_memberships, action: :stale, args: [:before]
      # System-only (`system/0`) — the webhook worker and reconcile sweep.
      define :apply_provider_state, action: :apply_provider_state
      # The reconcile sweep's bookkeeping — system-only (`system/0`).
      define :record_reconcile_check, action: :record_reconcile_check
      # GDPR erasure — system-only (`system/0`).
      define :anonymize_membership_row, action: :anonymize
      define :comp_membership, action: :comp
      define :uncomp_membership, action: :uncomp
    end

    resource KilnCMS.Billing.WebhookEvent do
      # All system-only: the receiver runs `authorize?: false` (a webhook has
      # no actor; the provider's HMAC is the grant), the worker runs as
      # `system/0`.
      define :receive_webhook_event, action: :receive
      define :claim_webhook_event, action: :claim
      define :mark_webhook_event_processed, action: :mark_processed
      define :mark_webhook_event_ignored, action: :mark_ignored
      define :mark_webhook_event_failed, action: :mark_failed
      # The sweeper's (#3159), reachable only through its AshOban triggers.
      define :redrive_webhook_event, action: :redrive
      define :give_up_webhook_event, action: :give_up
      define :get_webhook_event, action: :read, get_by: [:id]
      define :webhook_event_by_event_id, action: :by_event_id, args: [:provider_event_id]
      define :recent_webhook_events, action: :recent
      define :purgeable_webhook_events, action: :purgeable, args: [:before]
      # The retention purge's delete (#3303); see `purge_webhook_events/1`.
      define :purge_webhook_event, action: :purge
      define :destroy_webhook_event, action: :destroy
    end

    resource KilnCMS.Billing.MembershipEvent do
      define :append_membership_event, action: :append
      define :membership_events, action: :for_membership, args: [:membership_id]
      define :recent_membership_events, action: :recent
      define :anonymize_membership_event_actor, action: :anonymize_actor
    end
  end

  @doc """
  The settings singleton, or nil before first use. Read as the system actor
  (#1402): the platform-admin policy guards the UI path, while the checkout and
  webhook paths have no actor of their own.
  """
  @spec get_settings() :: Settings.t() | nil
  def get_settings do
    # The row is a singleton (unique `singleton` column), so a bare read returns
    # at most one record. `Settings` admits this actor for `:read` and `:init`
    # only — its write path stays platform-admin — and every secret column is
    # vault-encrypted and `sensitive?`; the struct never leaves the server. The
    # one web caller (`BillingLive`, via `ensure_settings!/0`) is itself
    # platform-admin-gated.
    case list_settings!(actor: system_actor()) do
      [settings | _rest] -> settings
      [] -> nil
    end
  end

  @doc """
  The settings singleton, created on first call.

  Called only from the admin console. Never from a read on a public path — that
  would turn page views into `INSERT`s, the hazard noted on
  `KilnCMS.CMS.SiteBranding`.
  """
  @spec ensure_settings!() :: Settings.t()
  def ensure_settings! do
    get_settings() || create_settings!()
  end

  defp create_settings! do
    # `ensure_settings!/0` takes no actor, so the system actor stands in — and
    # `Settings` admits it for `:init` by name (#1402). Its callers are
    # `BillingLive` (which mounts behind `platform_admin?`) and
    # `verify_credentials/1` (which pre-checks its actor against `Settings`'
    # policy before calling), and `:init` accepts no attributes — it inserts the
    # empty singleton row, which the identity makes a no-op on a race. Nothing
    # caller-supplied reaches it.
    init_settings!(%{}, actor: system_actor())
  rescue
    # Lost a concurrent-creation race on the singleton identity: the row exists
    # now, so read it.
    e in [Ash.Error.Invalid, Ash.Error.Unknown] ->
      get_settings() || reraise(e, __STACKTRACE__)
  end

  @doc """
  Both resolved provider secrets — the single resolution point.

  Returns `{:error, :not_configured}` before setup, or the underlying
  `KilnCMS.Keys` error (unset env var, unreadable file, failed decrypt) so the
  console can explain what to fix via `KilnCMS.Keys.describe_error/1`.
  """
  @spec credentials() :: {:ok, KilnCMS.Billing.Provider.config()} | {:error, term()}
  def credentials do
    with {:ok, secret_key} <- KilnCMS.Keys.fetch(:billing_secret_key),
         {:ok, webhook_secret} <- KilnCMS.Keys.fetch(:billing_webhook_secret) do
      {:ok, %{secret_key: secret_key, webhook_secret: webhook_secret}}
    end
  end

  @doc """
  Whether billing is usable: the settings row exists and both secrets resolve.

  Every payment surface gates on this, so an unconfigured instance never renders
  a dead checkout button or accepts a webhook.
  """
  @spec configured?() :: boolean()
  def configured?, do: match?({:ok, _credentials}, credentials())

  @doc """
  The secrets that are set up but can't be read, each with its `KilnCMS.Keys`
  error; never the secret itself.

  Tells the two reasons `configured?/0` is false apart (#3992): a secret counts
  as set up when it is stored, or points at an environment variable or a file.
  One that is merely missing (no settings row, the empty row the console
  creates, or after a disconnect) is not listed.
  """
  @spec unreadable_secrets() :: [{:secret_key | :webhook_secret, term()}]
  def unreadable_secrets do
    case get_settings() do
      nil ->
        []

      settings ->
        for secret <- Settings.secrets(),
            secret_set_up?(settings, secret),
            {:error, reason} <- [KilnCMS.Keys.fetch_billing(settings, secret)],
            do: {secret, reason}
    end
  end

  @doc """
  Whether `settings` holds anything to disconnect: a secret that is stored, or
  that points at an environment variable or a file, readable or not (#4035).

  Unlike `configured?/0`, true when only one of the two is set up, or when one
  can't be read.
  """
  @spec any_secret_set_up?(Settings.t()) :: boolean()
  def any_secret_set_up?(settings),
    do: Enum.any?(Settings.secrets(), &secret_set_up?(settings, &1))

  defp secret_set_up?(settings, secret) do
    {provider_field, _config_field, encrypted_field} = Settings.fields(secret)

    Map.fetch!(settings, provider_field) != :database or
      not is_nil(Map.fetch!(settings, encrypted_field))
  end

  @doc """
  Confirm the stored credentials work, and record which account they belong to.

  Backs the console's "Test connection" so a mistyped key fails at save time
  rather than at a member's first checkout.

  Takes the requesting actor. A caller `Settings`' policy refuses is turned
  away up front, before any side effect — no singleton row is created, no key
  decrypted, no provider dialed — as `{:error, :forbidden}` (#1309). The stamps
  themselves are still written through the policy with the same actor, so the
  policy stays the authority; a stamp that fails anyway (a DB error) comes back
  as `{:error, {:stamp_failed, error}}` on the success path and is logged on
  the failure path, where the provider's reason is the one the caller needs.
  """
  @spec verify_credentials(KilnCMS.Accounts.User.t()) :: {:ok, Settings.t()} | {:error, term()}
  def verify_credentials(actor) do
    if Ash.can?({Settings, :record_verification}, actor) do
      do_verify_credentials(actor)
    else
      {:error, :forbidden}
    end
  end

  defp do_verify_credentials(actor) do
    settings = ensure_settings!()

    with {:ok, config} <- credentials(),
         {:ok, account} <- provider().retrieve_account(config) do
      attrs = %{
        provider_account_id: account["id"],
        # Derived from the key prefix, not the response: the account object has
        # no reliable live/test flag, whereas the key itself is unambiguous.
        livemode: live_key?(config.secret_key),
        verification_error: nil
      }

      case record_billing_verification(settings, attrs, actor: actor) do
        {:ok, verified} -> {:ok, verified}
        {:error, error} -> {:error, {:stamp_failed, error}}
      end
    else
      {:error, reason} ->
        # The provider's reason is what the operator must see; a stamp that
        # fails on top of it (a DB error — authz was pre-checked above) would
        # otherwise vanish, so it goes to the log.
        case record_billing_verification(
               settings,
               %{verification_error: describe_error(reason)},
               actor: actor
             ) do
          {:ok, _stamped} ->
            :ok

          {:error, error} ->
            Logger.warning(
              "Billing verification failed AND the failure stamp was not saved: " <>
                inspect(error)
            )
        end

        {:error, reason}
    end
  end

  @doc """
  An operator-facing explanation of a credential or provider failure.

  Delegates key-resolution problems to `KilnCMS.Keys.describe_error/1` and adds
  the provider-transport cases, so the console never renders a raw tuple — or a
  provider error string, which can carry account details.
  """
  @spec describe_error(term()) :: String.t()
  def describe_error({:http_status, 401, _body}),
    do: "The payment provider rejected these credentials (401). Check the secret key."

  def describe_error({:http_status, status, _body}),
    do: "The payment provider returned HTTP #{status}."

  def describe_error(reason) when reason in [:timeout, :closed],
    do: "The payment provider did not respond in time."

  def describe_error(:forbidden),
    do: "Your account may not record verification results. Sign in as a platform admin."

  def describe_error({:stamp_failed, _error}),
    do:
      "Connected to the payment provider, but the result could not be saved. Check the server logs."

  def describe_error(%{__exception__: true} = error),
    do: "Could not reach the payment provider: #{KilnCMS.FetchError.message(error)}"

  def describe_error(reason), do: KilnCMS.Keys.describe_error(reason)

  @doc false
  # A failed provider call or transition, as the billing workers log and store
  # it. An Ash error for a write we refused is kept as it is. From anything else
  # only what kind of failure it was: a client's error can quote the request
  # (the secret key is in a header), an answer's body carries account details,
  # and a database error quotes the row.
  @spec failure(term()) :: term()
  def failure(%module{} = error) do
    cond do
      not ash_error?(module) -> KilnCMS.FetchError.strip(error)
      ErrorSummary.foreign?(error) -> {:exception, ErrorSummary.describe(error)}
      true -> error
    end
  end

  # `KilnCMS.Billing.WebhookWorker` made this text (`ErrorSummary`, or
  # `FetchError`).
  def failure({kind, text}) when kind in [:exception, :exit, :throw] and is_binary(text),
    do: {kind, text}

  def failure(reason), do: KilnCMS.FetchError.strip(reason)

  defp ash_error?(module), do: match?(["Ash", "Error" | _rest], Module.split(module))

  # A live secret key is `sk_live_…` (or `rk_live_…` for a restricted key). Any
  # other prefix — including a test key — is treated as not-live, so the console
  # never claims live mode it can't prove. `credentials/0` resolves through
  # `KilnCMS.Keys.fetch/1`, which yields a binary or an error tuple, so the
  # guard is the whole contract — there is no non-binary case to fall back to.
  defp live_key?(secret_key) when is_binary(secret_key),
    do: String.contains?(secret_key, "_live_")

  @doc """
  The memberships an erasure has to end: every one the account holds, on
  every site and in any status (`opts` are the code interface's, for
  `KilnCMS.Accounts.ErasureBackfill` to narrow the read with a `:query`).

  Read as `system/0` with `authorize_with: :error`, so a refused read raises
  rather than answering `[]`, which would read as "no memberships" and let the
  erasure report success (#3991). A failure is logged, then travels on
  unchanged, as in `anonymize_membership/1`. The read spans every site, so the
  log has none to name.
  """
  @spec memberships_to_anonymize!(Ash.UUID.t(), keyword()) :: [struct()]
  def memberships_to_anonymize!(user_id, opts \\ []) do
    memberships_for_export!(
      user_id,
      Keyword.merge(opts, actor: system_actor(), authorize_with: :error)
    )
  catch
    kind, reason ->
      Logger.error(
        "billing could not read the memberships to anonymize, across every site: " <>
          ErrorSummary.describe(kind, reason)
      )

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc """
  Terminate a membership for GDPR erasure, re-scoped to its own organization.

  Local only — see `KilnCMS.Accounts.Changes.AnonymizeUser` for why this does not
  cancel at the payment provider.

  **Fails closed** (#3991): a refused or failed update is logged with the site
  it happened on, then travels on unchanged. Inside the erasure's transaction
  Ash reports a failed write by rolling back (a throw, not an exception), and
  that has to reach a caller that ends the transaction; catching it here is
  only to say where it began. The log names the kind of error
  (`KilnCMS.ErrorSummary`) and never its message: Postgres quotes the failing
  row, provider ids included.
  """
  @spec anonymize_membership(struct()) :: :ok
  def anonymize_membership(membership) do
    # `Membership`'s policy closes `:anonymize` to every PERSON, admin
    # included (`forbid_if always()`), and admits the system actor by name
    # (#1402). The caller is `Accounts.Changes.AnonymizeUser` — an
    # admin-policied erasure with no actor to hand down. `accept []`, tenant
    # re-scoped to the row's own org.
    anonymize_membership_row!(membership, actor: system_actor(), tenant: membership.org_id)
    :ok
  catch
    kind, reason ->
      Logger.error(
        "billing anonymize_membership failed for org #{membership.org_id}: " <>
          ErrorSummary.describe(kind, reason)
      )

      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  @doc """
  Clear the acting admin from every membership event they caused (GDPR erasure).

  The events themselves survive as a pseudonymous entitlement trail — the same
  retention decision `KilnCMS.History.anonymize_actor/1` makes for document
  events (#219). Cross-org, so it sweeps each organization in turn.

  **Fails closed**, as `KilnCMS.History.anonymize_actor/1` does. A bulk update
  authorizes its query as a filter by default, so a lost grant would match no
  rows and report success: an erasure that erased nothing. With
  `authorize_query_with: :error` that is a raise instead. One org's failure
  does not stop the others; any failure raises at the end, so the erasure is
  seen as incomplete and retried (the sweep is idempotent).
  """
  @spec anonymize_actor(Ash.UUID.t()) :: :ok
  def anonymize_actor(user_id) do
    # The read and the bulk update both run as the system actor (#1402):
    # `MembershipEvent` is append-only to every PERSON (`forbid_if always()` on
    # create/update) and admits this actor by name, and the caller is
    # `Accounts.Changes.AnonymizeUser` (`User.:anonymize`, admin-policied) with
    # no actor in hand. `user_id` is the row being erased, not input; the filter
    # carries the grant, `accept []`, and each org's sweep is scoped to its own
    # tenant.
    failed =
      Enum.reject(KilnCMS.Accounts.list_org_ids(), fn org_id ->
        try do
          KilnCMS.Billing.MembershipEvent
          |> Ash.Query.for_read(:read, %{}, actor: system_actor(), tenant: org_id)
          |> Ash.Query.filter(actor_id == ^user_id)
          |> Ash.bulk_update!(:anonymize_actor, %{},
            # Same actor as the read above.
            actor: system_actor(),
            authorize_query_with: :error,
            authorize_changeset_with: :error,
            tenant: org_id,
            return_records?: false,
            return_errors?: true
          )

          true
        rescue
          error ->
            Logger.error(
              "billing anonymize_actor failed for org #{org_id}: " <>
                ErrorSummary.describe(error)
            )

            false
        end
      end)

    if failed != [] do
      raise "billing anonymize_actor incomplete for orgs #{inspect(failed)} — retry the erasure"
    end

    :ok
  end

  # Rows per page of the retention purge: one keyset read and one `DELETE`.
  @purge_chunk 500

  @doc """
  Delete recorded provider webhook events past their retention (#3303).

  Only settled ones: `:processed` and `:ignored` rows whose `inserted_at` is
  older than `KilnCMS.Billing.WebhookEvent.retention_days/0`. Unsettled and
  given-up rows are kept for an operator. Called daily by
  `KilnCMS.Billing.WebhookEventPurgeWorker`.

  Pages through the rows by id, `:chunk_size` (#{@purge_chunk}) at a time, and
  deletes each page in one statement, so a first run over a large backlog
  neither holds one long transaction nor loads every row.

  **Fails closed.** Both the read and the delete run as `system/0` with
  authorization as an error, not a filter: a lost grant raises rather than
  selecting nothing and reporting `{:ok, 0}`, a purge that purged nothing.

  Options: `:before` (a cutoff in place of the retention period) and
  `:chunk_size`. Returns `{:ok, deleted_count}`.
  """
  @spec purge_webhook_events(keyword()) :: {:ok, non_neg_integer()}
  def purge_webhook_events(opts \\ []) do
    cutoff =
      Keyword.get_lazy(opts, :before, fn ->
        DateTime.add(
          DateTime.utc_now(),
          -KilnCMS.Billing.WebhookEvent.retention_days() * 86_400,
          :second
        )
      end)

    {:ok, purge_pages(cutoff, Keyword.get(opts, :chunk_size, @purge_chunk), nil, 0)}
  end

  defp purge_pages(cutoff, chunk, after_id, deleted) do
    # `system/0` is admitted on `WebhookEvent` for `:purgeable` and `:purge`
    # only. The cutoff is computed here, never caller input from a request.
    page =
      purgeable_webhook_events!(cutoff,
        actor: system_actor(),
        authorize_with: :error,
        query: [
          filter: if(after_id, do: [id: [greater_than: after_id]], else: []),
          sort: [id: :asc],
          limit: chunk,
          select: [:id]
        ]
      )

    case page do
      [] ->
        deleted

      page ->
        %Ash.BulkResult{status: :success} =
          purge_webhook_event!(page,
            actor: system_actor(),
            bulk_options: [
              authorize_query_with: :error,
              authorize_changeset_with: :error,
              strategy: [:atomic_batches, :stream],
              batch_size: chunk,
              return_errors?: true
            ]
          )

        purge_pages(cutoff, chunk, List.last(page).id, deleted + length(page))
    end
  end

  @doc "The configured `KilnCMS.Billing.Provider` implementation."
  @spec provider() :: module()
  def provider, do: config(:provider, KilnCMS.Billing.Providers.Stripe)

  @doc false
  # Extra Req options (e.g. a `Req.Test` plug in the test env).
  def req_options, do: config(:req_options, [])

  defp config(key, default),
    do: Keyword.get(Application.get_env(:kiln_cms, __MODULE__, []), key, default)
end
