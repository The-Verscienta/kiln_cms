defmodule KilnCMS.Automation.RuleWorker do
  @moduledoc """
  Performs one editorial automation rule's reaction, off the publish request
  path (#342). Enqueued by `KilnCMS.Automation.handle_event/2` — one job per
  matching rule per event, so a slow or failing reaction is isolated and retried
  by Oban without affecting the content action or the other rules.

  Reactions:

    * `:send_email` — deliver a Swoosh email (`config` `"to"`/`"subject"`/`"body"`,
      with `{{title}}`/`{{slug}}`/`{{id}}`/`{{type}}`/`{{event}}` interpolation).
    * `:broadcast` — `Phoenix.PubSub` broadcast on `config["topic"]` (default
      `"automation"`) as `{:automation_event, event, payload}`.
    * `:invalidate_cache` — bust the record's content cache (+ sitemap/llms).
    * `:reindex` — re-fire the record (refreshes artifacts + search indexes) via
      `KilnCMS.Firing.FireWorker`.
    * `:social_post` — announce the publish on the site's Bluesky / Mastodon
      accounts (#497; `config` `"provider"` required, `"template"` optional).
      **At most once** per {rule, account, document, publish}, and never
      retried on an ambiguous outcome — see `KilnCMS.Social`. A document that is
      not published when the job runs is skipped, whatever the rule's trigger.
    * `:newsletter` — send the published document to subscribers via
      `KilnCMS.Newsletter` (#376; `config` `"segment_id"`/`"subject"`, both
      optional). Deduped per {rule, content, publish revision}.
    * `:flag_duplicates` / `:suggest_tags` / `:suggest_links` /
      `:suggest_metadata` — the editorial-intelligence reactions (#377); see
      below.

  ## Where an intelligence reaction's findings land (#946)

  All four intelligence reactions deliver through `deliver_findings/2`, which
  fans out on `config["deliver_as"]`:

    * `"email"` (default — an existing rule with no `deliver_as` key behaves
      exactly as before) — an HTML email to `config["to"]`, unchanged.
    * `"comment"` — `CMS.add_comment/2` on the document under review, with no
      actor and `block_id: nil` (there is no single block a document-level
      finding is about): `RouteToBlockThread` groups every such comment on
      the same document into its own thread, the same way it groups a
      block's. Threads, resolves, and is visible to whoever opens the
      document next — the whole reason #946 exists.
    * `"task"` — `CMS.assign_task/2` on the document, assignee from
      `config["assignee"]`, due `config["due_in_days"]` (default 3) days out.

  Neither `Comment` nor `Task` has an actor to stamp when automation is the
  writer — `author_id`/`creator_id` are nullable for exactly this case
  (`created_by_rule_id` carries the honest provenance instead: see those
  attributes on `KilnCMS.CMS.Comment`/`KilnCMS.CMS.Task`). Both targets'
  `body`/`note` are plain strings capped at `KilnCMS.Limits.paragraph()`, so
  a finding's HTML body is turned to text (`html_to_text/1`) before it lands
  there — the finder bodies themselves don't change shape.

  Failing to create the comment/task is logged and dropped, same posture as
  a failed email delivery: these reactions are advisory, and the expensive
  generation work already happened (see the moduledoc section below).

  ## The editorial-intelligence reactions suggest, and never write

  `docs/automation.md` states it as a rule and this is where it is enforced:
  these four compute something about the document under review and **email the
  findings**. None of them touches the record.

  That is the design answer to why #377's automation form was held back.
  Generated metadata lands in `<meta>` tags on the public site, so a successful
  prompt injection through the body buys SEO cloaking on the operator's own
  domain — and human-in-the-loop is the *primary* control against that; the
  output constraints in `KilnCMS.Seo.Draft` are only the second layer. A
  reaction that wrote `seo_description` unattended on a state transition would
  delete the primary control. So automation makes the **computation**
  unattended — the editor no longer has to open the panel and ask — while
  accepting a value stays a click in the editor, where a human sees it first.

  They read the document as it stands when the job runs. On `unpublished` that is
  the draft, with any edits the working copy held folded in, so the findings
  describe the draft and not the page that was taken down.

  For the same reason these reactions are advisory about their own failures: a
  provider outage, an exhausted budget bucket or an unconfigured generator is
  logged and dropped, not retried. Retrying a nice-to-have suggestion five
  times per document costs real tokens to tell an editor something they can ask
  for directly. The one failure that does retry is a suppression list that
  cannot be read when the findings go by email (#3051, below): it is asked
  before the document is loaded, so the retry happens before any generation.

  ## Suppressed recipients (#3051)

  `:send_email` and the intelligence reactions delivering by email ask the
  instance-wide suppression list and the rule's site's own
  (`KilnCMS.Mail.check_suppression/2`) about `config["to"]` before sending; an
  intelligence reaction asks before it loads the document or generates
  anything. A suppressed address is a skip: the job completes, its payload is
  dropped as on any finish, and a warning names the rule and the site, never
  the address. A list that cannot be read raises, so the job retries.
  Findings delivered as a comment or a task are not checked: there is no mail.

  ## How this worker is authorized (#1309, #1402)

  An Oban worker has no request actor, so it runs as
  `%KilnCMS.SystemActor{subsystem: :automation}`. The resources a reaction
  actually touches admit that actor by name — `Automation.Rule` (read only),
  `CMS.Comment` and `CMS.Task` (create and read, never update),
  `Social.Account` (read only), `Newsletter.NewsletterSend` (create only) — so those calls now run *under* the policies.

  What still runs `authorize?: false`, and why it is safe rather than an
  escalation:

    * **Tenant is always the rule's own.** The rule itself is read under the
      job's `org_id` (what `Automation.dispatch/3` read it under; a pre-#336 job
      that carries none falls back to the default org), and every read/write
      after that carries `tenant: rule.org_id`, so a rule can only touch its
      own site's rows.
    * **The target document is chosen by the event, not the rule.** `payload["id"]`
      / the event's type come from the content action that fired. The one
      record a rule's `config` does name is the newsletter `segment_id`, and
      `Newsletter.send_as_newsletter/2` resolves that under the document's own
      tenant, so it cannot point across sites.
    * **Rules are authored only by org admins** (`KilnCMS.Automation.Rule` is
      admin-only to write), and every target a reaction touches is one an
      `OrgAdmin` is already granted in that org — so neither the actor nor the
      remaining bypasses grant the rule's author anything their own session
      couldn't do. Ash *validations* (e.g. `AssigneeIsEditor` on `Task`) run
      whatever the actor is, including under a bypass.
    * The one tenant-less read (`Accounts.User` in `editor/3`) is a
      by-primary-key lookup of a global row; the candidate's tier is then
      resolved on the rule's own org (`Scoping.effective_tier/2`). Left as a
      bypass deliberately: `User`'s read policy is self-only, and admitting
      the system actor there would be a standing grant over every account on
      the deployment — far wider than this one lookup of one id, of which only
      a boolean leaves.
    * The **content** reads (`ContentTypes.get_record/3`) are the document the
      event names. Admitting the system actor on the `Content` read policy
      would be a standing corpus-wide grant, drafts included, to every system
      caller — wider than these calls, which are one id under the rule's own
      tenant.
  """
  use Oban.Worker, queue: :default, max_attempts: 5

  import Swoosh.Email

  require Logger

  alias KilnCMS.Automation
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Jobs.PrivateArgs

  # A reaction has no request actor. See "How this worker is authorized".
  defp system_actor, do: KilnCMS.SystemActor.new(:automation)

  # The payload is the event-time snapshot of the document, drafts included
  # (#2992). A reaction needs that snapshot (a `{{title}}` template, a
  # `:broadcast`), so it cannot be read back by id; it is read sealed
  # (`Automation.job_payload/1`; a pre-1.12 job's clear `"payload"` is cancelled,
  # #3445) and dropped from the job's row once the job is finished, whichever
  # way it finishes.
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"rule_id" => rule_id, "event" => event} = args} = job) do
    PrivateArgs.finishing(job, PrivateArgs.keys(__MODULE__), fn ->
      case Automation.job_payload(args) do
        {:ok, payload} -> perform_rule(rule_id, event, payload, args)
        {:error, reason} -> {:cancel, Automation.describe_payload_error(reason)}
      end
    end)
  end

  defp perform_rule(rule_id, event, payload, args) do
    # `org_id` scopes the rule read to its own site (epic #336); a pre-#336 job
    # carries none and reads under the default org (a non-default org's rule
    # from that era is treated as gone). `rule_id` was enqueued by
    # `Automation.dispatch/3`, not supplied by a user. `Automation.Rule`
    # admits this worker's system actor for reads (#1402) — authoring a rule
    # is still admin-only.
    case Automation.get_rule(rule_id,
           actor: system_actor(),
           tenant: args["org_id"] || KilnCMS.Accounts.default_org_id()
         ) do
      {:ok, %{enabled: true} = rule} -> run(rule, event, payload)
      # Rule deleted or disabled since the event fired — nothing to do.
      _ -> :ok
    end
  end

  defp run(%{action: :send_email, config: config, org_id: org_id, id: rule_id}, event, payload) do
    case check_rule_recipient(config, org_id) do
      :ok ->
        # Subject is a header: render it as plain text with CR/LF stripped so a
        # content title can't inject extra headers. Body is HTML: escape markup.
        send_rule_email(
          config,
          org_id,
          email_subject(config, event, payload),
          email_body(config, event, payload)
        )

      {:skip, :suppressed} ->
        suppressed_recipient(rule_id, org_id)
    end
  end

  defp run(%{action: :broadcast, config: config}, event, payload) do
    # Namespace the admin-supplied topic so a rule can't broadcast onto an
    # internal topic (e.g. "content_preview:…") and crash unrelated subscribers.
    Phoenix.PubSub.broadcast(
      KilnCMS.PubSub,
      broadcast_topic(config),
      {:automation_event, event, payload}
    )
  end

  defp run(%{action: :invalidate_cache, org_id: org_id}, event, payload) do
    type = event_type(event)
    slug = payload["slug"]

    # Bust the rule's own site (epic #336).
    if is_binary(type) and is_binary(slug), do: KilnCMS.Cache.bust(org_id, type, slug)
    KilnCMS.Cache.bust_sitemap(org_id)
    KilnCMS.Cache.bust_llms(org_id)
    :ok
  end

  # "On publish → send the newsletter" (#376 / #337 phase 2). Loads the live
  # record (the payload is a serialized snapshot) and hands it to the existing
  # newsletter machinery, which refuses unpublished/gated/unfired content. The
  # `automation` key makes {rule, content, publish revision} unique on the send
  # ledger, so a re-fired event or re-delivered job can't double-send; a
  # genuinely new publish (fresh `published_at`) sends again.
  # How long after publish we keep waiting for the fired artifact.
  @fire_wait_limit_s 30 * 60

  defp run(%{action: :newsletter, config: config, org_id: org_id, id: rule_id}, event, payload) do
    with type when is_binary(type) <- event_type(event),
         id when is_binary(id) <- payload["id"],
         # The type may have been deleted/archived since the event fired — the
         # storage lookup is nil-safe where `get_record` would raise (same
         # guard the :reindex clause uses).
         storage when not is_nil(storage) <- ContentTypes.storage_type(type, org_id),
         # authorize?: false — the one content record the event names, under the
         # rule's own tenant; a system content grant would read every draft
         # (moduledoc, "How this worker is authorized").
         {:ok, record} <- ContentTypes.get_record(type, id, authorize?: false, tenant: org_id),
         :ok <- default_locale_only(record, event) do
      KilnCMS.Newsletter.send_as_newsletter(record,
        segment_id: config["segment_id"],
        subject: config["subject"],
        automation: %{rule_id: rule_id, published_at: record.published_at},
        # The campaign is created under `NewsletterSend`'s policy (#1655),
        # which admits the system actor for `:create` only.
        actor: system_actor()
      )
      |> settle_newsletter(record, event)
    else
      # A transient read failure (DB blip) must retry, not silently drop the
      # campaign; the nil/skip guards above fall through to a clean :ok.
      {:error, error} -> {:error, error}
      :skipped_locale -> :ok
      _ -> :ok
    end
  end

  # Embedding-driven editorial intelligence (#377): notify editors of
  # near-duplicate content — a lightweight review gate ("on in_review → email
  # any suspiciously similar documents"). Silent when nothing is found.
  #
  # `in_review` is exactly the state with no stored vector, so this is the
  # branch that computes an embedding per block rather than reading one — on
  # `KilnCMS.LLM.Budget`'s `"search_embedding"` bucket since #1076, the same
  # #943 shape `suggest_metadata` below uses for `KilnCMS.Seo`'s.
  defp run(%{action: :flag_duplicates} = rule, event, payload) do
    intelligence(rule, event, payload, &duplicate_findings/2)
  end

  # Tag suggestions for the document under review (#377), from the existing
  # taxonomy ranked by semantic similarity. Silent when nothing to suggest.
  #
  # Same computed-centroid cost as `:flag_duplicates` above, plus one more
  # inference per taxonomy tag not already in `KilnCMS.Search.VectorCache` —
  # both against the same `"search_embedding"` budget (#1076).
  defp run(%{action: :suggest_tags} = rule, event, payload) do
    intelligence(rule, event, payload, &tag_findings/2)
  end

  # #377 box 1, auto internal-linking, in its automation form: the same
  # `KilnCMS.Seo.Links` suggester the editor panel lazy-loads, run on the
  # transition instead of on a panel open, and mailed as copyable paths.
  #
  # Deterministic and local — the semantic leg is pgvector over content this
  # deployment already indexed, and the keyword fallback is Postgres full-text.
  # No model, no egress, works on a default install.
  defp run(%{action: :suggest_links} = rule, event, payload) do
    intelligence(rule, event, payload, &link_findings/2)
  end

  # #377 box 2, metadata generation on a state transition. Runs the same
  # `KilnCMS.Seo.draft/2` the editor's "Suggest with AI" button runs and mails
  # the proposal. **Nothing is written** — see the moduledoc.
  defp run(%{action: :suggest_metadata} = rule, event, payload) do
    intelligence(rule, event, payload, &metadata_findings/2)
  end

  # "On publish → announce it" (#497). Loads the live record (the payload is a
  # serialized snapshot) and hands it to `KilnCMS.Social.Announcer`, which claims
  # a ledger row before it posts and refuses unpublished, gated, locked and
  # non-default-locale documents.
  #
  # Every outcome that is not a transient read failure returns `:ok`. This job
  # must not retry: Oban retrying a post whose response was lost is exactly how
  # one announcement becomes two, and the ledger already records the ambiguity
  # for a human. `{:error, _}` is reserved for "we never got as far as trying".
  defp run(%{action: :social_post, config: config, org_id: org_id, id: rule_id}, event, payload) do
    with type when is_binary(type) <- event_type(event),
         id when is_binary(id) <- payload["id"],
         provider when not is_nil(provider) <- social_provider(config),
         true <- KilnCMS.Social.configured?(org_id),
         storage when not is_nil(storage) <- ContentTypes.storage_type(type, org_id),
         {:ok, record} <-
           ContentTypes.get_record(type, id,
             # authorize?: false — the one content record the event names, under
             # the rule's own tenant; a system content grant would read every
             # draft (moduledoc, "How this worker is authorized").
             authorize?: false,
             tenant: org_id,
             # `KilnCMS.Social.Composer` posts the type's #805 default where the
             # record has no description of its own (#1102); the calculation's
             # `load/3` is what makes `[category]` resolve to the same name the
             # document's own page shows.
             load: KilnCMS.Seo.Patterns.loads()
           ) do
      announce_to(record, provider, org_id, rule_id, config["template"])
    else
      # A transient read failure (a DB blip) is worth retrying — nothing was
      # posted, so a retry cannot duplicate anything.
      {:error, error} -> {:error, error}
      _ -> :ok
    end
  end

  defp run(%{action: :reindex, org_id: org_id}, event, payload) do
    with type when is_binary(type) <- event_type(event),
         id when is_binary(id) <- payload["id"],
         storage when not is_nil(storage) <- ContentTypes.storage_type(type, org_id) do
      # Re-fire under the rule's own site (epic #336).
      %{"org_id" => org_id, "type" => to_string(storage), "id" => id}
      |> KilnCMS.Firing.FireWorker.new()
      |> Oban.insert()

      :ok
    else
      _ -> :ok
    end
  end

  # "When health goes overdue, put it in someone's queue"
  # (docs/content-lifecycles.md). The remediation half of content lifecycles:
  # the sweep detects staleness, this turns it into work in the tool the team
  # already uses.
  #
  # ## Idempotent, because the trigger repeats
  #
  # The health sweep re-fires every day a record stays overdue — that is what
  # makes it a reminder rather than a one-shot notification. So this asks
  # whether an open task of the same kind already exists on that content before
  # creating one. Without that, a guide nobody has got to in a fortnight
  # carries fourteen identical tasks, and the queue that was meant to surface
  # the problem is the problem.
  #
  # The check-then-create is not atomic, and deliberately isn't defended with a
  # unique index: the sweep is a single daily job per org, so the only way to
  # race it is to run two sweeps at once, and the cost of losing that race is
  # one duplicate reminder — not worth a partial unique index on a table that is
  # otherwise free of them.
  defp run(%{action: :create_task, config: config, org_id: org_id}, event, payload) do
    with type when is_binary(type) <- event_type(event),
         id when is_binary(id) <- payload["id"],
         {:ok, []} <- open_lifecycle_tasks(type, id, org_id),
         {:ok, assignee_id} <- task_assignee(config, payload, org_id, type) do
      create_lifecycle_task(config, type, id, assignee_id, event, payload, org_id)
    else
      # An open task is already carrying this — the reminder has landed.
      {:ok, [_ | _]} -> :ok
      # Whether one is open, or whether a candidate may take the task, could not
      # be read. Nothing was created, so a retry cannot duplicate anything.
      {:error, error} -> {:error, error}
      _ -> :ok
    end
  end

  defp open_lifecycle_tasks(type, id, org_id) do
    open =
      KilnCMS.CMS.list_open_tasks_of_kind!(type, id, :lifecycle_review,
        # `CMS.Task` admits this worker's system actor for reads (#1402); the
        # probe is what stops a duplicate reminder being created blind.
        actor: system_actor(),
        tenant: org_id
      )

    {:ok, open}
  rescue
    error ->
      Logger.warning("Lifecycle task lookup failed for #{type}/#{id}: #{inspect(error)}")
      # Never create blind after a failed probe: a storm of duplicates is worse
      # than a late reminder. The job asks again.
      {:error, {:open_tasks, inspect(error.__struct__)}}
  end

  # The content's author, when they are still an editor who can open this type
  # — "the person who wrote it should re-read it" is the right default, and
  # `AssigneeIsEditor` / `AssigneeReadsContentType` are what decide whether
  # that is still true. Otherwise the rule's configured assignee, which is what
  # makes the rule usable on imported content with no author, or content whose
  # author has since left or been scoped away from the type.
  #
  # `:error` when neither qualifies, and `{:error, error}` when one could not be
  # read: passing over the author then would hand their task to someone else,
  # and passing over both would drop it.
  defp task_assignee(config, payload, org_id, type) do
    [payload["author_id"], config["assignee_id"]]
    |> Enum.filter(&is_binary/1)
    |> Enum.reduce_while(:error, fn id, :error ->
      case editor(id, org_id, type) do
        {:ok, true} -> {:halt, {:ok, id}}
        {:ok, false} -> {:cont, :error}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  #
  # The candidate's effective tier and editorial read scope on the rule's org —
  # the same resolutions `AssigneeIsEditor` and `AssigneeReadsContentType` make
  # at the write, so an author who passes here is not then refused there (and
  # an org-granted editor who is a global viewer is not skipped over).
  #
  # An account held after a database restore (`KilnCMS.Accounts.RestoreHold`)
  # keeps its tier, so `AssigneeIsEditor` would accept it, but it can't sign in
  # to work the task: it is passed over here, and the rule's next candidate
  # gets the task.
  defp editor(id, org_id, type) do
    with {:ok, id} <- Ecto.UUID.cast(id),
         # authorize?: false — a tenant-less by-id lookup of one global `User` row,
         # of which only a boolean leaves; `User` reads are self-only, and a system
         # grant there would cover every account on the deployment.
         {:ok, %{} = user} <-
           Ash.get(KilnCMS.Accounts.User, id, authorize?: false, not_found_error?: false) do
      {:ok,
       not KilnCMS.Accounts.RestoreHold.held?(user) and
         KilnCMS.Accounts.Scoping.effective_tier(user, org_id) in [:editor, :admin] and
         KilnCMS.CMS.EditorialReadScope.reader?(user, org_id, type)}
    else
      # Not an id at all (a mistake in the rule's config), or nobody's.
      not_an_id when not_an_id in [:error, {:ok, nil}] -> {:ok, false}
      {:error, error} -> {:error, error}
    end
  rescue
    # The candidate's memberships could not be read: not a "no".
    error in KilnCMS.Accounts.Scoping.LookupError -> {:error, error}
  end

  defp create_lifecycle_task(config, type, id, assignee_id, event, payload, org_id) do
    due_in = task_due_in_days(config)

    attrs = %{
      content_type: type,
      content_id: id,
      assignee_id: assignee_id,
      kind: :lifecycle_review,
      due_on: Date.add(Date.utc_today(), due_in),
      note: task_note(config, event, payload),
      # A lifecycle review is not finished by publishing — a republish of the
      # same stale document is exactly what the review exists to question. So
      # it opts out of #501's auto-complete-on-publish default.
      auto_complete_on_publish: false
    }

    # A stand-in actor, kept deliberately (#1402). A system actor would be
    # authorized here — `CMS.Task` admits it for creates — but it carries no
    # `:id`, so `:assign`'s stamping change would leave `creator_id` unset and
    # this task would lose the one "who" it has. Unlike the intelligence
    # reactions below it sets no `created_by_rule_id`, so nothing else would
    # carry the provenance. The assignee is the most meaningful stand-in for a
    # rule-generated lifecycle review: they are who acts on it, and they have
    # already passed `editor/3` — which is the same resolution
    # `AssigneeIsEditor` then makes at the write.
    #
    # authorize?: false — the stand-in is a bare `%{id: _}` map, not an actor
    # any policy could resolve a tier for; `AssigneeIsEditor` still validates
    # the assignee under the bypass.
    case KilnCMS.CMS.assign_task(attrs,
           actor: %{id: assignee_id},
           authorize?: false,
           tenant: org_id
         ) do
      {:ok, _task} ->
        :ok

      # Refused on what the task says (its assignee may not take it): the same
      # answer next time.
      {:error, %Ash.Error.Invalid{} = error} ->
        Logger.warning("Lifecycle task creation failed for #{type}/#{id}: #{inspect(error)}")
        :ok

      # Something could not be read or written, so nothing was created and the
      # job runs again. A retry looks for an open task first, so it cannot
      # leave two.
      {:error, error} ->
        Logger.warning("Lifecycle task not created for #{type}/#{id}: #{inspect(error)}")
        {:error, {:create_task, inspect(error.__struct__)}}
    end
  end

  # Bounded so a typo in a rule's config cannot schedule a review for the year
  # 3000 (or for yesterday, which would arrive already overdue).
  defp task_due_in_days(config) do
    case config["due_in_days"] do
      n when is_integer(n) and n >= 1 and n <= 365 -> n
      _ -> 7
    end
  end

  # `{{type}}` and `{{event}}` resolve from the event string, so a rule can say
  # "Expired: {{title}}" and "Review due — {{title}}" with one template if it
  # wants to serve both triggers.
  defp task_note(config, event, payload) do
    template = config["note"] || "Review due — {{title}}"
    render(template, event, payload, :text)
  end

  # System read of the rule's own site's accounts (`Social.Account` is
  # admin-only, and only an admin could have authored the rule) — bypass
  # rationale in the moduledoc.
  defp announce_to(record, provider, org_id, rule_id, template) do
    # `Social.Account` admits this worker's system actor for reads (#1402) —
    # the credentials' write path stays admin-only.
    KilnCMS.Social.accounts_for_provider!(provider, actor: system_actor(), tenant: org_id)
    |> Enum.each(fn account ->
      case KilnCMS.Social.Announcer.announce(record, account,
             automation_rule_id: rule_id,
             template: template
           ) do
        {:ok, _post} ->
          :ok

        # The claim was already taken — a re-delivered job or a re-fire wave.
        # This is the guarantee working, not a failure.
        {:error, :already_announced} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "Social announce failed for #{account.provider} " <>
              "#{record.__struct__}/#{record.id}: #{inspect(reason)}"
          )
      end
    end)
  end

  # The rule names its provider as a string; only the ones with an
  # implementation are accepted, and an unknown value is dropped rather than
  # turned into an atom.
  defp social_provider(%{"provider" => provider}) when is_binary(provider) do
    Enum.find(KilnCMS.Social.Account.providers(), &(to_string(&1) == provider))
  end

  defp social_provider(_config), do: nil

  # Content is modeled per-locale, and every locale variant's publish emits its
  # own event — without this guard one article published in three languages
  # would email the whole list three times. Campaigns follow the default-locale
  # variant; per-locale campaigns can use a content_type-scoped rule + segment.
  defp default_locale_only(record, event) do
    if Map.get(record, :locale, KilnCMS.I18n.default_locale()) == KilnCMS.I18n.default_locale() do
      :ok
    else
      Logger.info("Automation newsletter rule skipped #{event}: non-default locale variant")
      :skipped_locale
    end
  end

  defp settle_newsletter({:ok, _send}, _record, _event), do: :ok
  defp settle_newsletter({:error, :already_sent}, _record, _event), do: :ok

  # Publish fires artifacts on a sibling Oban job — retry briefly until the
  # :web artifact exists. Oban snoozes don't consume attempts, so bound the
  # loop by the publish's age: past the window, firing is broken and retrying
  # can't help.
  defp settle_newsletter({:error, :not_fired}, record, event) do
    if recent_publish?(record) do
      {:snooze, 30}
    else
      Logger.warning(
        "Automation newsletter rule gave up on #{event}: no fired artifact " <>
          "#{inspect(@fire_wait_limit_s)}s after publish"
      )

      :ok
    end
  end

  # Nobody confirmed to send to (#1775) is settled, not retried: a retry
  # cannot conjure a subscriber, and the refusal wrote no ledger row, so the
  # next publish revision still gets its campaign. A REFUSED recipient read is
  # a Forbidden, which falls to the last clause and retries (#1659).
  defp settle_newsletter({:error, reason}, _record, event)
       when reason in [:not_published, :gated, :no_recipients] do
    Logger.info("Automation newsletter rule skipped #{event}: #{inspect(reason)}")
    :ok
  end

  defp settle_newsletter({:error, other}, _record, _event), do: {:error, other}

  defp recent_publish?(%{published_at: %DateTime{} = at}),
    do: DateTime.diff(DateTime.utc_now(), at) < @fire_wait_limit_s

  defp recent_publish?(_record), do: false

  # The public content type from a `<type>.<verb>` event name.
  defp event_type(event), do: event |> String.split(".", parts: 2) |> List.first()

  # ── editorial intelligence (#377) ─────────────────────────────────────────

  # Load the live document, run the finder, and email the findings (if any).
  # A transient read failure returns the error so Oban retries; a vanished
  # type/document or empty findings is a clean no-op.
  #
  # A findings email to a suppressed `to` is skipped before the document is
  # even loaded (#3051): nothing would be delivered, so nothing is generated.
  # An unreadable suppression list raises here, before any tokens are spent,
  # so the retry it causes cannot bill a second generation
  # (`deliver_as_email/3` explains why a failure after generation is
  # swallowed instead).
  defp intelligence(%{config: config, org_id: org_id, id: rule_id}, event, payload, finder) do
    case check_findings_recipient(config, org_id) do
      :ok -> find_and_deliver(config, org_id, rule_id, event, payload, finder)
      {:skip, :suppressed} -> suppressed_recipient(rule_id, org_id)
    end
  end

  defp find_and_deliver(config, org_id, rule_id, event, payload, finder) do
    case load_document(event, payload, org_id) do
      {:ok, record} ->
        context = %{
          org_id: org_id,
          rule_id: rule_id,
          config: config,
          content_type: event_type(event),
          content_id: record.id
        }

        record
        |> finder.(context)
        |> attribute(context)
        |> deliver_findings(context)

      {:error, error} ->
        {:error, error}

      :skip ->
        :ok
    end
  end

  defp load_document(event, payload, org_id) do
    with type when is_binary(type) <- event_type(event),
         id when is_binary(id) <- payload["id"],
         storage when not is_nil(storage) <- ContentTypes.storage_type(type, org_id) do
      # authorize?: false — the one content record the event names, under the
      # rule's own tenant; a system content grant would read every draft
      # (moduledoc, "How this worker is authorized").
      ContentTypes.get_record(type, id, authorize?: false, tenant: org_id, load: [:tags])
    else
      _ -> :skip
    end
  end

  # Name the rule and the org in the skip reason. A rule refused by its
  # unattended share (#943) is not a blip — it is a steady state that can hold
  # for the rest of the window, every window — and an unattributed line leaves
  # an admin with several `suggest_metadata` rules unable to tell which one is
  # being refused, or for which site. That is #944's failure mode wearing a log
  # message.
  defp attribute({:skip, reason}, %{rule_id: rule_id, org_id: org_id}) do
    {:skip, "#{reason} (rule #{rule_id}, org #{org_id})"}
  end

  defp attribute(findings, _context), do: findings

  defp deliver_findings(:none, _context), do: :ok

  # A reason the finder couldn't run at all — an unconfigured generator, an
  # exhausted budget, a provider that fell over. Logged and dropped rather than
  # returned as an error: see the moduledoc on why these reactions don't retry.
  defp deliver_findings({:skip, reason}, _context) do
    Logger.info("Automation intelligence rule produced nothing: #{reason}")
    :ok
  end

  # Fan out on `deliver_as` (#946; see the moduledoc section). Every branch
  # keeps the same no-retry posture as the original email-only path: the
  # expensive generation already happened, so a delivery failure here is
  # logged and dropped rather than raised for Oban to retry.
  #
  # `Map.get(config, "deliver_as") || "email"`, not `Map.get(config,
  # "deliver_as", "email")` — matches `ActionConfig.deliver_as_required/1`'s
  # normalization exactly (#1252 review: the two used to disagree on an
  # explicit `"deliver_as": null`, masked only by this `case`'s `_email`
  # wildcard happening to route `nil` the same place `"email"` does; a future
  # explicit `else` branch here would have silently stopped honoring that).
  defp deliver_findings({subject, html_body}, context) do
    case Map.get(context.config, "deliver_as") || "email" do
      "comment" -> deliver_as_comment(subject, html_body, context)
      "task" -> deliver_as_task(subject, html_body, context)
      _email -> deliver_as_email(subject, html_body, context)
    end
  end

  # The original path, unchanged: an HTML email to `config["to"]`.
  # `Mail.deliver_for_worker/2` *raises* on a transient failure (greylisting, a
  # DNS blip, a refused relay) so Oban retries the job — and a retry re-enters
  # `run/3` from the top, which for `:suggest_metadata` means generating the
  # draft again. A greylisted relay during a bulk move to `in_review` would
  # then bill five generations, and ship five copies of each body off-site, to
  # deliver one email. Only these reactions swallow it; a `:send_email` or
  # `:newsletter` rule is the message, here the message is advisory.
  defp deliver_as_email(subject, html_body, context) do
    send_rule_email(context.config, context.org_id, escape(subject, :text), html_body)
  rescue
    error in [KilnCMS.Mail.TransientDeliveryError, KilnCMS.Mail.MailerCrashError] ->
      Logger.warning(
        "Automation intelligence rule couldn't deliver its findings; dropping rather " <>
          "than retrying a generation that already ran: #{Exception.message(error)}"
      )

      :ok
  end

  # The suppression lists (#3051) for a rule's `to`: the instance-wide one and
  # the rule's own site's (`KilnCMS.Mail.check_suppression/2`). A list that
  # cannot be read raises, which retries the job. No `to` is `:ok` here:
  # `send_rule_email/4` is what logs a missing address and skips.
  defp check_rule_recipient(config, org_id) do
    case config["to"] do
      to when is_binary(to) and to != "" -> KilnCMS.Mail.check_suppression(to, org_id: org_id)
      _ -> :ok
    end
  end

  # Only findings delivered by email have a recipient to check; a comment or a
  # task lands in the editor whatever the `to` says. Mirrors
  # `deliver_findings/2`'s fan-out exactly: anything that isn't a comment or a
  # task (an unknown `deliver_as` included) is emailed, so it is checked.
  defp check_findings_recipient(config, org_id) do
    case Map.get(config, "deliver_as") || "email" do
      "comment" -> :ok
      "task" -> :ok
      _email -> check_rule_recipient(config, org_id)
    end
  end

  # Completed, not cancelled or retried: the list is doing its job, and a
  # cancelled job would read as a failure. A warning, because an admin typed
  # this address and the rule now delivers nothing. The rule and the site,
  # never the address.
  defp suppressed_recipient(rule_id, org_id) do
    Logger.warning(
      "Automation rule #{rule_id} sent nothing: its `to` address is suppressed " <>
        "(org #{org_id}); clear it on /editor/mail or /editor/site-mail"
    )

    :ok
  end

  # One delivery skeleton for every emailing reaction, so header/policy
  # changes (from-address, missing-`to` handling) can't diverge per action.
  #
  # `org_id` is the rule's site: its mail goes out through that site's own relay
  # when it has one (#1322).
  defp send_rule_email(config, org_id, subject_text, html) do
    to = config["to"]

    if is_binary(to) and to != "" do
      new()
      |> from(Application.fetch_env!(:kiln_cms, :email_from))
      |> to(to)
      |> subject(subject_text)
      |> html_body(html)
      |> KilnCMS.Mail.deliver_for_worker(org_id: org_id)
    else
      Logger.warning("Automation email rule missing a `to` address; skipping.")
      :ok
    end
  end

  # A document-level comment (#946): no actor (automation has none) and no
  # `block_id` (the finding is about the whole document, not one block) —
  # `RouteToBlockThread` groups it with any earlier automation comment on the
  # same document into their own thread. `created_by_rule_id` is the honest
  # provenance in place of a user.
  defp deliver_as_comment(subject, html_body, context) do
    body = findings_text(subject, html_body)

    deliver_advisory(
      fn ->
        CMS.add_comment(
          %{
            content_type: context.content_type,
            content_id: context.content_id,
            block_id: nil,
            body: body,
            created_by_rule_id: context.rule_id
          },
          # `CMS.Comment` admits this worker's system actor for creates
          # (#1402). It stamps no `author_id` — the actor deliberately has no
          # `:id` — so `created_by_rule_id` carries the provenance, exactly as
          # it did under the bypass this replaced.
          actor: system_actor(),
          tenant: context.org_id
        )
      end,
      "post its findings as a comment"
    )
  end

  # A task assigned to `config["assignee"]`, due `config["due_in_days"]` (#946)
  # — `ActionConfig` requires `assignee` whenever `deliver_as` is `"task"`, but
  # a since-deleted/demoted user or a stale config can still slip past it (the
  # save-time check can't see a change that happens later), so a rejection
  # from `AssigneeIsEditor` or a missing/invalid `assignee` lands here rather
  # than crashing the job — same advisory posture as every other branch.
  #
  # `kind: :intelligence_finding` (#1252 review) so this doesn't default to
  # `:manual` and read, to any current or future "my assigned work" filter, as
  # if a colleague personally handed the assignee this task.
  defp deliver_as_task(subject, html_body, context) do
    note = findings_text(subject, html_body)
    config = context.config

    deliver_advisory(
      fn ->
        CMS.assign_task(
          %{
            content_type: context.content_type,
            content_id: context.content_id,
            assignee_id: config["assignee"],
            due_on: Date.add(Date.utc_today(), due_in_days(config)),
            note: note,
            created_by_rule_id: context.rule_id,
            kind: :intelligence_finding
          },
          # `CMS.Task` admits this worker's system actor for creates (#1402);
          # `AssigneeIsEditor` still vets `assignee`, since validations run
          # whatever the actor is. An actor with an `:id` may not set
          # `created_by_rule_id` (`:assign`'s anti-spoof validation) — the
          # system actor has none, which is exactly why it may.
          actor: system_actor(),
          tenant: context.org_id
        )
      end,
      "assign its findings as a task"
    )
  end

  # The shared advisory-delivery scaffold `deliver_as_comment/3` and
  # `deliver_as_task/3` used to duplicate (#1252 review): both an `{:error,
  # _}` from the Ash call and anything raised while building or saving the
  # record — `findings_text/2` runs finder-generated HTML through
  # `Floki.parse_fragment!/1`, which raises on malformed markup, and the Ash
  # pipeline itself can raise (e.g. `RouteToBlockThread`'s advisory-lock query
  # hitting a transient DB error) — are logged and dropped rather than
  # retried, same posture as the transient mail error in `deliver_as_email/3`:
  # the expensive generation already happened, so a delivery-layer failure
  # here shouldn't cost it again.
  defp deliver_advisory(fun, verb) do
    case fun.() do
      {:ok, _record} ->
        :ok

      {:error, error} ->
        Logger.warning(
          "Automation intelligence rule couldn't #{verb}: #{Exception.message(error)}"
        )

        :ok
    end
  rescue
    error ->
      Logger.warning("Automation intelligence rule couldn't #{verb}: #{Exception.message(error)}")
      :ok
  end

  defp due_in_days(%{"due_in_days" => n}) when is_integer(n) and n > 0, do: n
  defp due_in_days(_config), do: 3

  # `Comment.body` / `Task.note` are plain strings capped at
  # `KilnCMS.Limits.paragraph()` (both fields, same limit) — the finder bodies
  # are HTML (see `link_findings/2` etc. below), so this turns one into the
  # other rather than changing what the finders return.
  defp findings_text(subject, html_body) do
    (subject <> "\n\n" <> html_to_text(html_body))
    |> String.slice(0, KilnCMS.Limits.paragraph())
  end

  # `KilnCMS.CMS.VersionDiff` has its own private HTML→text stripper too
  # (`strip_html/1`, a bare regex tag-strip with no entity decoding, for
  # diffing a legacy field's plain-text fallback projection) — not reused
  # here on purpose (#1252 review flagged the two as undiscoverable
  # duplicates of each other; cross-referenced rather than merged, since
  # `VersionDiff`'s callers compare before/after text and entity-decoding or
  # newline-normalizing that output risks diff noise this module has no
  # reason to introduce). This one is deliberately minimal, scoped to the
  # small, fixed set of tags the finders below actually emit (`p`, `ul`,
  # `li`, `strong`, `em`, `code`). Block/list boundaries become newlines
  # first so the result reads as more than one run-on line; `Floki.text/1`
  # then strips the remaining markup and decodes entities (so
  # `escape(_, :html)`'s `&amp;` round-trips back to `&`) — the
  # newline-preservation is the one thing `VersionDiff.strip_html/1`
  # deliberately doesn't do (both decode entities as of #1252 review), which
  # is why they aren't one function.
  defp html_to_text(html) do
    text =
      html
      |> String.replace(~r/<li[^>]*>/i, "\n- ")
      |> String.replace(~r{</(p|li|ul|div)>}i, "\n")
      |> String.replace(~r{<br\s*/?>}i, "\n")
      |> Floki.parse_fragment!()
      |> Floki.text()

    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  # ── #377 box 1: auto internal-linking ─────────────────────────────────────

  # `unattended?: true` + the per-rule identity — the same #1076 shape
  # `duplicate_findings/2`/`tag_findings/2` below use — so an `in_review`
  # rule draws on the embedding reserve rather than the full org allowance
  # when the semantic leg falls onto the uncached-centroid path (a draft has
  # no stored vector yet). See `KilnCMS.Search.Related`'s moduledoc (#1076).
  defp link_findings(record, context) do
    case KilnCMS.Seo.Links.suggest(record,
           unattended?: true,
           user_id: budget_identity(context)
         ) do
      [] ->
        :none

      suggestions ->
        items =
          Enum.map_join(suggestions, "", fn s ->
            "<li><code>#{escape(s.path, :html)}</code> — #{escape(s.title || s.slug, :html)}" <>
              " <em>(#{s.source})</em></li>"
          end)

        {"Internal links to consider for \"#{record.title}\"",
         "<p>Pages worth linking to from <strong>#{escape(record.title, :html)}</strong>:</p>" <>
           "<ul>#{items}</ul>" <>
           "<p>These are paths to paste into the body — nothing was inserted. " <>
           "Insertion is a client-side editor command by design; see " <>
           "<code>KilnCMS.Seo.Links</code>.</p>"}
    end
  end

  # ── #377 box 2: metadata generation on a state transition ─────────────────

  # Off on a default install (`generator: nil`), so a rule created against a
  # deployment that never configured drafting is inert rather than broken.
  #
  # Per site (#1557): a site with its own AI provider is judged by that, not by
  # the operator's config — and its provider counts as egress, so the rule's
  # `allow_egress` opt-in applies to it too.
  defp metadata_findings(record, context) do
    seo = KilnCMS.Seo.summary(context.org_id)

    cond do
      not seo.enabled? ->
        {:skip, "SEO drafting is not configured (config :kiln_cms, KilnCMS.Seo, generator:)"}

      seo.egress? and not egress_allowed?(context.config) ->
        # The panel is one editor deciding to spend one request. A rule is every
        # matching document, forever, with nobody watching — a materially
        # different egress posture than the one the operator agreed to when they
        # configured a third-party provider for the *panel*. Opting in per rule
        # keeps a provider switch from silently turning the whole publish
        # pipeline into an outbound feed.
        {:skip,
         "refusing to send content to #{seo.endpoint_host || seo.provider || "this site's AI provider"} " <>
           "unattended: set the rule's config `allow_egress` to true to permit it"}

      true ->
        draft_findings(record, context)
    end
  end

  # Strictly the JSON boolean. Every other key in that textarea is a string, so
  # `"allow_egress": "true"` is the natural mistake — and it fails closed, which
  # from the outside looks like a rule that is enabled, green, and silently
  # emails nothing forever. Warn loudly about the near-miss so it's diagnosable;
  # don't coerce it, because "what counts as true" is the wrong thing to be
  # generous about on an egress gate.
  defp egress_allowed?(%{"allow_egress" => true}), do: true

  defp egress_allowed?(%{"allow_egress" => other}) do
    Logger.warning(
      "Automation rule's `allow_egress` must be the JSON boolean true, got #{inspect(other)}; " <>
        "treating it as not permitted."
    )

    false
  end

  defp egress_allowed?(_config), do: false

  defp draft_findings(record, context) do
    document = KilnCMS.Seo.Document.from_record(record, content_type: context.content_type)

    opts = [
      org_id: context.org_id,
      user_id: budget_identity(context),
      # Nobody is waiting on this one, so it draws on the sub-ceiling rather
      # than the whole org allowance (#943).
      unattended?: true
    ]

    case KilnCMS.Seo.draft(document, opts) do
      {:ok, draft} ->
        {metadata_subject(record), metadata_body(record, draft)}

      # Spelled out rather than inspected: this one is a standing setting
      # (`unattended_share: 0.0`), not an overload, and "rate limited, retry in
      # 3600000ms" would send an operator to wait out a window that will never
      # help.
      {:error, :unattended_disabled} ->
        budget_skip(:unattended_disabled, seo_budget_labels())

      {:error, {:rate_limited, _ms} = reason} ->
        budget_skip(reason, seo_budget_labels())

      {:error, reason} ->
        {:skip, "SEO draft failed: #{inspect(reason)}"}
    end
  end

  # Two ceilings, for two different runaways.
  #
  # Keying the per-user bucket by rule id gives each rule its own ceiling, so
  # one hot rule can't starve the *other rules*. That is all it does — every
  # rule together could still drain the org's whole allowance, and the first an
  # editor would know of it is their own "Suggest with AI" returning a
  # rate-limit error caused by a background rule they can't see and (since
  # `/editor/automation` is admin-only) can't inspect.
  #
  # `unattended?: true` is the other half: unattended callers additionally pass
  # a bucket sized at `KilnCMS.Seo.unattended_share/0` of the per-org count, so
  # the units past that share are reserved for people. The per-org bucket still
  # applies on top, so the operator's total ceiling is the one they configured.
  defp budget_identity(%{rule_id: rule_id}), do: "automation:#{rule_id}"

  defp metadata_subject(record), do: "Suggested SEO metadata for \"#{record.title}\""

  # Every value here is model output over an untrusted body, so all of it is
  # escaped — the same posture `KilnCMS.Seo.Draft.normalize/1` takes on the
  # values themselves.
  defp metadata_body(record, draft) do
    rows =
      [
        {"Title", draft.seo_title},
        {"Description", draft.seo_description},
        {"Keywords", KilnCMS.Seo.Draft.keywords_string(draft)}
      ]
      |> Enum.reject(fn {_label, value} -> value in [nil, ""] end)
      |> Enum.map_join("", fn {label, value} ->
        "<li><strong>#{label}:</strong> #{escape(value, :html)}</li>"
      end)

    "<p>Proposed metadata for <strong>#{escape(record.title, :html)}</strong>:</p>" <>
      "<ul>#{rows}</ul>" <>
      "<p><strong>Nothing was written.</strong> Open the SEO panel in the editor to " <>
      "review and accept these — generated metadata is served to search engines, " <>
      "so a human sees it before the public does.</p>"
  end

  # `unattended?: true` + the per-rule identity is the same #943 shape
  # `draft_findings/2` below uses for `KilnCMS.Seo.draft/2` — see
  # `KilnCMS.Search.Related`'s moduledoc and `budget_identity/1` (#1076).
  defp duplicate_findings(record, context) do
    case KilnCMS.Search.Related.near_duplicates(record,
           unattended?: true,
           user_id: budget_identity(context)
         ) do
      [] ->
        :none

      {:error, reason} ->
        embedding_budget_skip(reason)

      dups ->
        items =
          Enum.map_join(dups, "", fn d ->
            "<li>#{escape(d.title || d.slug, :html)} (#{escape(d.type, :html)}/#{escape(d.slug, :html)})</li>"
          end)

        {"Review note: possible duplicates of \"#{record.title}\"",
         "<p>Content similar to <strong>#{escape(record.title, :html)}</strong> already exists:</p>" <>
           "<ul>#{items}</ul>"}
    end
  end

  defp tag_findings(record, context) do
    case KilnCMS.Search.Related.suggest_tags(record,
           unattended?: true,
           user_id: budget_identity(context)
         ) do
      [] ->
        :none

      {:error, reason} ->
        embedding_budget_skip(reason)

      suggestions ->
        items = Enum.map_join(suggestions, "", &"<li>#{escape(&1.tag.name, :html)}</li>")

        {"Tag suggestions for \"#{record.title}\"",
         "<p>Suggested tags for <strong>#{escape(record.title, :html)}</strong>:</p>" <>
           "<ul>#{items}</ul>"}
    end
  end

  defp embedding_budget_skip(reason), do: budget_skip(reason, embedding_budget_labels())

  # Translates a `KilnCMS.LLM.Budget` block into a `{:skip, message}` naming
  # the config key an operator would change — shared by every unattended
  # reaction that budgets a model call, so `draft_findings/2`'s (#943) and
  # `embedding_budget_skip/1`'s (#1076) messages can't drift apart. The
  # unattended-disabled case is a standing setting, not an overload, and
  # "rate limited, retry in 3600000ms" would send an operator to wait out a
  # window that will never help — spelled out rather than inspected either way.
  defp budget_skip(:unattended_disabled, %{feature: feature, module: module, share_key: share_key}) do
    {:skip,
     "#{feature} is switched off for unattended callers " <>
       "(config :kiln_cms, #{inspect(module)}, #{share_key}: 0.0)"}
  end

  defp budget_skip({:rate_limited, _ms}, %{feature: feature, share: share, org_limit_key: key}) do
    {:skip,
     "#{feature} budget spent: unattended rules stop once the org reaches " <>
       "#{share} of #{key}, so the rest stays available to editors"}
  end

  defp seo_budget_labels do
    %{
      feature: "SEO drafting",
      module: KilnCMS.Seo,
      share_key: :unattended_share,
      share: KilnCMS.Seo.unattended_share(),
      org_limit_key: "per_org_limit"
    }
  end

  defp embedding_budget_labels do
    %{
      feature: "embedding",
      module: KilnCMS.Search,
      share_key: :embedding_unattended_share,
      share: KilnCMS.Search.embedding_unattended_share(),
      org_limit_key: "embedding_per_org_limit"
    }
  end

  defp default_body do
    "<p>The content <strong>{{title}}</strong> ({{type}}) emitted <em>{{event}}</em>.</p>"
  end

  # Shared by `run/3` and `preview/4`, so the preview renders the mail the
  # reaction sends and not a copy of it.
  defp email_subject(config, event, payload),
    do: render(config["subject"] || "Kiln automation: {{title}}", event, payload, :text)

  defp email_body(config, event, payload),
    do: render(config["body"] || default_body(), event, payload, :html)

  defp broadcast_topic(config), do: "automation:" <> (config["topic"] || "automation")

  # ── preview ──────────────────────────────────────────────────────────────

  @typedoc """
  One thing a rule would do, as `preview/4` describes it. Nothing in it has
  happened: no mail is sent, no post made, no task written.
  """
  @type effect ::
          {:email, %{to: String.t() | nil, subject: String.t(), body_html: String.t()}}
          | {:broadcast, %{topic: String.t(), event: String.t()}}
          | {:newsletter, %{subject: String.t(), segment_id: String.t() | nil}}
          | {:social,
             %{provider: String.t() | nil, accounts: non_neg_integer(), text: String.t() | nil}}
          | {:task, %{assignee_id: String.t(), due_on: Date.t(), note: String.t()}}
          | {:invalidate_cache, %{type: String.t() | nil, slug: String.t() | nil}}
          | {:reindex, %{}}
          | {:analysis, %{action: atom(), deliver_as: String.t()}}
          | {:skipped, atom()}

  @doc """
  What `rule` would do if `event` fired for `record` — computed by the same
  templating, defaults and assignee rules `perform/1` uses, with every side
  effect left out.

  `rule` is anything with `:action`, `:config` and `:org_id` (the builder's
  unsaved draft included); `payload` is the event payload as the job would
  carry it, JSON-shaped (`KilnCMS.CMS.ContentSerializer.to_map/1`, round-
  tripped). `record` is the loaded document, which the social composer needs.

  Deliberately not previewed: the four intelligence reactions report
  `{:analysis, …}` without running — a similarity search or a model call on
  every keystroke in the builder would spend what the rule spends, and
  `suggest_metadata` may send the page off-site.

  Sits beside `run/3` so a change to what a reaction does is made next to
  the description of it.
  """
  @spec preview(map(), String.t(), map(), struct()) :: [effect()]
  def preview(%{action: :send_email, config: config}, event, payload, _record) do
    [
      {:email,
       %{
         to: config["to"],
         subject: email_subject(config, event, payload),
         body_html: email_body(config, event, payload)
       }}
    ]
  end

  def preview(%{action: :broadcast, config: config}, event, _payload, _record),
    do: [{:broadcast, %{topic: broadcast_topic(config), event: event}}]

  def preview(%{action: :invalidate_cache}, event, payload, _record),
    do: [{:invalidate_cache, %{type: event_type(event), slug: payload["slug"]}}]

  def preview(%{action: :reindex}, _event, _payload, _record), do: [{:reindex, %{}}]

  def preview(%{action: :newsletter, config: config}, event, _payload, record) do
    case default_locale_only(record, event) do
      :ok ->
        [
          {:newsletter,
           %{subject: config["subject"] || record.title, segment_id: config["segment_id"]}}
        ]

      _skipped ->
        [{:skipped, :non_default_locale}]
    end
  end

  def preview(%{action: :social_post, config: config, org_id: org_id}, _event, _payload, record) do
    provider = social_provider(config)

    accounts =
      if provider,
        do:
          KilnCMS.Social.accounts_for_provider!(provider, actor: system_actor(), tenant: org_id),
        else: []

    module = provider && KilnCMS.Social.Announcer.provider_module(provider)

    text =
      module &&
        KilnCMS.Social.Composer.compose(
          record,
          KilnCMS.Social.canonical_url(record),
          module.max_length(),
          config["template"]
        )

    [
      {:social,
       %{provider: provider && to_string(provider), accounts: length(accounts), text: text}}
    ]
  end

  def preview(%{action: :create_task, config: config, org_id: org_id}, event, payload, _record) do
    # The same two guards `run/3` applies, in its order: an open review task
    # already carries this content, or nobody can hold one.
    with {:ok, []} <- open_lifecycle_tasks(event_type(event), payload["id"], org_id),
         {:ok, assignee_id} <- task_assignee(config, payload, org_id, event_type(event)) do
      [
        {:task,
         %{
           assignee_id: assignee_id,
           due_on: Date.add(Date.utc_today(), task_due_in_days(config)),
           note: task_note(config, event, payload)
         }}
      ]
    else
      {:ok, [_ | _]} -> [{:skipped, :task_already_open}]
      :error -> [{:skipped, :no_assignee}]
      # Not "nobody can hold one": the preview fails as any page does then.
      {:error, %{__exception__: true} = error} -> raise error
      {:error, reason} -> raise "the rule could not be previewed: #{inspect(reason)}"
    end
  end

  def preview(%{action: action, config: config}, _event, _payload, _record)
      when action in [:flag_duplicates, :suggest_tags, :suggest_links, :suggest_metadata],
      do: [{:analysis, %{action: action, deliver_as: config["deliver_as"] || "email"}}]

  def preview(_rule, _event, _payload, _record), do: [{:skipped, :unknown_action}]

  @template_tokens ~w(title slug id type event)

  @doc """
  The `{{placeholder}}` names a rule's subject, body and task note interpolate.

  Public so the admin form offers exactly these as insert chips; `render/4`
  builds its values from the same list.
  """
  @spec template_tokens() :: [String.t()]
  def template_tokens, do: @template_tokens

  # Minimal, safe templating: substitute a fixed set of payload fields. `:html`
  # escapes markup (email body); `:text` strips CR/LF so a value can't inject a
  # header when the result is used as a Subject.
  defp render(template, event, payload, mode) do
    vars = Map.new(@template_tokens, &{&1, template_value(&1, event, payload)})

    Regex.replace(~r/\{\{(\w+)\}\}/, template, fn whole, key ->
      case Map.fetch(vars, key) do
        {:ok, value} when not is_nil(value) -> escape(value, mode)
        _ -> whole
      end
    end)
  end

  defp template_value("type", event, _payload), do: event_type(event)
  defp template_value("event", event, _payload), do: event
  defp template_value(field, _event, payload), do: payload[field]

  defp escape(value, :html) do
    value |> to_string() |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
  end

  defp escape(value, :text) do
    value |> to_string() |> String.replace(~r/[\r\n]+/, " ")
  end
end
