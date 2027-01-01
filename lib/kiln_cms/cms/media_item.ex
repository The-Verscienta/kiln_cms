defmodule KilnCMS.CMS.MediaItem do
  @moduledoc """
  A media library item. Metadata only — the binary lives in object storage
  (local dev or S3/MinIO). The processing pipeline (`KilnCMS.ImageProcessor` +
  `Media.VariantWorker`) derives responsive variants and a focal-aware `card`
  crop centered on `focal_x`/`focal_y` (set by clicking the preview in the
  media library); `Media.Transform` provides in-admin rotate/flip edits — see
  docs/media-pipeline.md.

  Not every item is an image: #481 added documents and #494 added video, audio
  and WebVTT caption tracks, each with its own upload validator and (for A/V)
  its own background worker, `Media.AVWorker`. `KilnCMS.MediaKind.of/1` is the
  one place that decides which kind a row is, from its `content_type`.

  Deletes are soft (AshArchival): `destroy` stamps `archived_at` and hides the
  row from reads, but keeps both the record and its storage blobs intact. That
  preserves referential integrity for published content still pointing at the
  item (`featured_image` FKs, block image URLs) until an admin restores it or
  permanently `:purge`s it.
  """
  use Ash.Resource,
    domain: KilnCMS.CMS,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [
      AshArchival.Resource,
      AshJsonApi.Resource,
      AshGraphql.Resource,
      AshAdmin.Resource
    ],
    # The primary `:read` carries `Preparations.ExcludeQuarantinedOnMcp`
    # (#3340), on purpose. It is a no-op unless the query is a `/mcp` tool's
    # own, so the relationship loads and policy checks that run the primary
    # read are unchanged.
    primary_read_warning?: false

  graphql do
    type :media_item

    # Nothing lists media items as a to-many relationship today; this prices one
    # per row if something does (`KilnCMSWeb.GraphqlLimits.list_complexity/3`).
    complexity {KilnCMSWeb.GraphqlLimits, :list_complexity}

    # No top-level queries (D7 — deliberate). Media is resolved only as a nested
    # `featuredImage` on content; the library itself isn't a public listing
    # endpoint (that's an admin concern via AshAdmin / the JSON:API).

    # The metadata write, mirroring the JSON:API `PATCH` below (#330 reversed
    # D7 for writes). Uploads themselves are not GraphQL: they are REST
    # (`POST /api/media`), where the body limit, the per-upload rate limit and
    # "authorize before reading the body" can be scoped to one route — see
    # `KilnCMSWeb.MediaUploadController`.
    mutations do
      update :update_media_item, :update_metadata
    end
  end

  json_api do
    type "media_item"

    # AshJsonApi rejects anything not declared here (mirrors content.ex).
    # `uploaded_by` stays excluded: User is deliberately not a JSON:API
    # resource (PII redaction, #183) — the uploader surfaces as the
    # `uploaded_by_id` attribute only.
    includes [:tags]

    routes do
      base "/media-items"

      # Collection + single-record reads + full-text search for headless
      # consumers. Filtering/sorting/pagination are derived from the `:read`
      # action and public fields — documented in `docs/json-api.md`.
      index :read
      index :search, route: "/search"
      # Faceted library browse (#1316): kind / tag / uploader / date range /
      # unused, the same filters the admin media library offers. Arguments are
      # plain query params, like `/search`.
      index :library, route: "/library"
      # `/:id` last so it can't shadow the static `/search`/`/library` sub-paths.
      get :read

      # Metadata edits for API clients: alt text, caption, decorative flag,
      # focal point and tags. `:update_metadata`, never `:update`, which also
      # accepts `storage_key`/`url`/`variants` for the pipeline's own writes —
      # a client able to set `storage_key` could point its row at another
      # item's private blob. Creating media is `POST /api/media`
      # (`KilnCMSWeb.MediaUploadController`): JSON:API has no file upload.
      patch :update_metadata
    end
  end

  # Let `:trashed` see soft-deleted rows, and `:purge` and the pipeline's
  # `:purge_quarantined` actually hard-delete (left out, the latter would only
  # stamp `archived_at`, and a refused upload would sit in the trash).
  archive do
    exclude_read_actions([:trashed])
    exclude_destroy_actions([:purge, :purge_quarantined])
  end

  # Content-focused AshAdmin overrides (issue #25). Group media with the other
  # content resources, show the columns a developer scanning the library cares
  # about (and hide the raw `variants` map / `storage_key` / focal point), and
  # label items by filename wherever they're referenced.
  admin do
    resource_group :content

    table_columns [:filename, :content_type, :byte_size, :width, :height, :alt, :inserted_at]

    format_fields inserted_at: {KilnCMS.CMS.Admin, :format_datetime, []},
                  updated_at: {KilnCMS.CMS.Admin, :format_datetime, []}

    relationship_display_fields [:filename]
    label_field :filename

    read_actions [:read, :search, :trashed]
    create_actions [:create]
    update_actions [:update, :restore]
    # No `:purge` here (#3295): the action drops only the row, and the
    # caller removes the original, variant and transform blobs
    # (`MediaLive.purge_item/3`). AshAdmin would purge the row and orphan
    # every file, so media is purged only from the console's trash.
    # `:destroy` is the soft delete and keeps the files for a restore.
    destroy_actions [:destroy]

    form do
      field :caption, type: :long_text
      field :alt, type: :short_text
    end
  end

  postgres do
    table "media_items"
    repo KilnCMS.Repo

    # GIN index backing the `:search` action — its expression matches the
    # `to_tsvector(...)` over filename/alt/caption in that action's filter.
    # `all_tenants?: true` keeps `org_id` OUT of the GIN (a GIN can't lead with a
    # plain `org_id` column); the tenant filter rides the query's `WHERE org_id`
    # as a post-filter (mirrors the HNSW/trigram handling in `content.ex`).
    custom_indexes do
      index [
              "to_tsvector('english', coalesce(filename, '') || ' ' || coalesce(alt, '') || ' ' || coalesce(caption, ''))"
            ],
            name: "media_items_search_gin_index",
            using: "gin",
            all_tenants?: true

      # Backs the `:library` uploader facet and the library UI's distinct-
      # uploaders read (#1316). Postgres doesn't index FK columns for you
      # (same rationale as 20260702000129's author_id/category_id indexes);
      # without `all_tenants?` the derived index is `(org_id, uploaded_by_id)`,
      # which is exactly the shape both org-scoped queries seek.
      index [:uploaded_by_id], name: "media_items_uploaded_by_index"

      # Each user column the registration-erasure check scans
      # (`KilnCMS.Accounts.Registrations.Erasure`, #2526) gets an index it
      # LEADS: the check's `EXISTS (… WHERE col = $user)` has no `org_id`, so
      # `all_tenants?` keeps the tenant column out (Postgres 17 has no skip
      # scan). It runs under the account's row lock. CONCURRENTLY: a plain
      # build blocks this table's writes.
      index [:uploaded_by_id],
        name: "media_items_uploaded_by_id_account_ref_index",
        all_tenants?: true,
        concurrently: true

      # The derive sweep's per-site read (`:derivation_due`, #3295): the few
      # rows with derivation outstanding, least recently attempted first.
      index [:derive_attempted_at],
        name: "media_items_derive_pending_index",
        where: "derive_pending_since IS NOT NULL",
        concurrently: true
    end
  end

  # `:audience` is deliberately excluded from `@create_accept` (used only by
  # `:create`, below) — see that action's comment.
  @writable_fields [
    :filename,
    :content_type,
    :byte_size,
    :width,
    :height,
    :duration_seconds,
    :variants,
    # Written only by `Media.VariantWorker` alongside `variants` (#1000). Not
    # `public?`, so it is writable-by-the-pipeline without being part of the
    # headless surface.
    :variant_failures,
    :alt,
    :caption,
    :decorative,
    :storage_key,
    :url,
    :focal_x,
    :focal_y
  ]
  # `:quarantined` (#1122) is accepted on `:create` only — `Ingest` sets it when
  # it stages an A/V upload to private storage ahead of the deferred metadata
  # strip — and released only by the system `:release_quarantine` action below,
  # never through the editor's `:update`.
  #
  # `:storage_profile_id` (#1559) likewise: which store the file went to is
  # decided once, by `Ingest` at upload, and never changes after — every later
  # write keeps its files in the same store. `:image_backend` (#1955) is the
  # same decision for an image an external backend took.
  @create_accept @writable_fields ++ [:quarantined, :storage_profile_id, :image_backend]

  actions do
    # Not atomic: the `BustMediaCache` after-commit hook runs an in-BEAM side effect.
    destroy :destroy, primary?: true, require_atomic?: false

    default_accept @writable_fields ++ [:audience]

    # Primary read, paginated for the headless JSON:API media library (offset +
    # keyset, bounded page size). `required?: false` keeps `CMS.list_media_items`
    # returning a plain list for internal callers; only `page:`-passing callers
    # (the JSON:API layer) get a paginator.
    read :read do
      primary? true

      pagination offset?: true,
                 keyset?: true,
                 countable: true,
                 required?: false,
                 max_page_size: 100,
                 default_limit: 25

      # `/mcp` (`read_media`) never lists a quarantined upload, whoever asks.
      prepare KilnCMS.CMS.Preparations.ExcludeQuarantinedOnMcp
    end

    # No `:audience` (unlike `default_accept`, below, which every other
    # action uses): gating goes through `:update` only, where
    # `Changes.MigrateMediaStorage` can enforce "documents only" and
    # "private storage must be configured" against the transition it's
    # actually performing. A bare `create` with `audience: :member` would
    # skip both checks and the storage relocation entirely — the row would
    # claim to be gated while its blob sits wherever the caller's
    # `storage_key`/`url` point, public bucket included.
    create :create do
      primary? true
      accept @create_accept

      # The complete-set half of the tag arguments (no merge verbs — a create
      # has no existing links to merge against), mirroring content's `:create`
      # exactly: omitting it here is the create/update asymmetry content.ex's
      # generator comment documents (#639) — a caller passing `tag_ids` to the
      # create would get `NoSuchInput` while the equivalent update succeeded.
      argument :tag_ids, {:array, :uuid}

      change {KilnCMS.CMS.Changes.NormalizeManagedArguments, arguments: [:tag_ids]}
      change manage_relationship(:tag_ids, :tags, type: :append_and_remove)

      # Who uploaded it (#1316) — the library's uploader filter. Same posture
      # as content's `relate_actor(:author)`: nullable, so actorless system
      # ingests (seeds, workers) and rows predating the column are valid
      # without one. The `where:` opt-out exists for callers that DO carry an
      # actor who nonetheless isn't the uploader — the portability importer
      # runs as the operating admin but must not claim a migrated archive
      # (same principle as its `:reassign_author` byline handling). The
      # function is a validation: `{:error, _}` skips the change.
      change relate_actor(:uploaded_by, allow_nil?: true),
        where: fn changeset, _context ->
          if changeset.context[:skip_uploader_stamp],
            do: {:error, "uploader stamp suppressed"},
            else: :ok
        end
    end

    # Not atomic: the `BustMediaCache` after-commit hook runs an in-BEAM side effect
    # (and `manage_relationship` can't run atomically either).
    update :update do
      primary? true
      require_atomic? false
      # A trashed item refuses the edit (#2891, ADR 0052): `StaleRecord`.
      change filter(expr(is_nil(^ref(:archived_at))))

      # Tagging (#1316), reusing the shared polymorphic `Tagging` join — the
      # same argument trio content's `:update` carries (#521/#639): the
      # complete-set `tag_ids` replaces, the verbs merge, and combining them
      # is refused rather than resolved by declaration order.
      argument :tag_ids, {:array, :uuid}
      argument :add_tag_ids, {:array, :uuid}
      argument :remove_tag_ids, {:array, :uuid}

      validate {KilnCMS.CMS.Validations.MergeArguments,
                complete: :tag_ids, add: :add_tag_ids, remove: :remove_tag_ids}

      # Must precede the manages: they snapshot the argument at change-time.
      change {KilnCMS.CMS.Changes.NormalizeManagedArguments,
              arguments: [:tag_ids, :add_tag_ids, :remove_tag_ids]}

      # So a write that carries only tags still runs the filtered `UPDATE`,
      # and a trashed item is refused rather than tagged (#3900).
      change {KilnCMS.CMS.Changes.TouchOnManagedArguments,
              arguments: [:tag_ids, :add_tag_ids, :remove_tag_ids]}

      change manage_relationship(:tag_ids, :tags, type: :append_and_remove)
      change manage_relationship(:add_tag_ids, :tags, type: :append)

      # Not `type: :remove` — removing an already-detached tag must stay an
      # idempotent no-op (mirrors content's remove verb).
      change manage_relationship(:remove_tag_ids, :tags,
               on_lookup: :ignore,
               on_match: :unrelate,
               on_no_match: :ignore,
               on_missing: :ignore
             )
    end

    # What an API client may change about an item after upload: the fields an
    # editor edits in the media library's drawer, and nothing the pipeline
    # owns. Deliberately narrower than `:update` (see the JSON:API route).
    # Same tag trio and rules as `:update`. `audience` is left out: gating a
    # document relocates its blob between stores, and it stays an editor-UI
    # act until an API caller needs it.
    update :update_metadata do
      require_atomic? false
      # A trashed item refuses the edit (#2891, ADR 0052): `StaleRecord`.
      change filter(expr(is_nil(^ref(:archived_at))))
      accept [:alt, :caption, :decorative, :focal_x, :focal_y]

      argument :tag_ids, {:array, :uuid}
      argument :add_tag_ids, {:array, :uuid}
      argument :remove_tag_ids, {:array, :uuid}

      validate {KilnCMS.CMS.Validations.MergeArguments,
                complete: :tag_ids, add: :add_tag_ids, remove: :remove_tag_ids}

      change {KilnCMS.CMS.Changes.NormalizeManagedArguments,
              arguments: [:tag_ids, :add_tag_ids, :remove_tag_ids]}

      # So a write that carries only tags still runs the filtered `UPDATE`,
      # and a trashed item is refused rather than tagged (#3900).
      change {KilnCMS.CMS.Changes.TouchOnManagedArguments,
              arguments: [:tag_ids, :add_tag_ids, :remove_tag_ids]}

      change manage_relationship(:tag_ids, :tags, type: :append_and_remove)
      change manage_relationship(:add_tag_ids, :tags, type: :append)

      change manage_relationship(:remove_tag_ids, :tags,
               on_lookup: :ignore,
               on_match: :unrelate,
               on_no_match: :ignore,
               on_missing: :ignore
             )

      # A moved focal point is only half-applied until the focal-aware crops
      # are re-derived around it — what `Media.Transform.set_focal_point/4`
      # does for the library's click-to-set. In the transaction, so a refused
      # write queues nothing.
      change KilnCMS.CMS.Changes.RederiveOnFocalChange
    end

    # Soft-deleted ("trashed") media — the only read that bypasses AshArchival's
    # automatic `is_nil(archived_at)` filter.
    read :trashed do
      filter expr(not is_nil(^ref(:archived_at)))
    end

    # Bring a soft-deleted item back by clearing its archival timestamp.
    update :restore do
      accept []
      require_atomic? false
      # Only a row still in the trash (#2611), as `:purge` above: a held
      # struct whose row someone restored or purged meanwhile is a
      # `StaleRecord`, which the media trash reports as such, rather than a
      # restore that "succeeds" on a live item.
      change filter(expr(not is_nil(^ref(:archived_at))))
      change set_attribute(:archived_at, nil)
    end

    # System-only counter write (#481), same posture as
    # `KilnCMS.Analytics.ContentView`'s upserting counters — never in
    # `default_accept`, called only with `authorize?: false` from
    # `KilnCMSWeb.MediaDownloadController`.
    update :increment_downloads do
      accept []
      # Not atomic: `MigrateMediaStorage`'s `on: [:update]` hook applies to
      # every update-type action (mirrors `:restore` above, which sets the
      # same flag for the same reason) — and once an action isn't atomic,
      # `atomic_update/2`'s SQL expression is never sent, so the increment
      # has to be computed in Elixir instead (a `before_action` read of
      # `changeset.data`, same pattern `GenerateDkim` uses for a conditional
      # attribute write). This trades the single-statement atomicity of a
      # real `download_count + 1` for a rare lost-increment race under truly
      # concurrent downloads of the same document — the same tolerance
      # `KilnCMS.Analytics.ContentView`'s counters already accept.
      require_atomic? false

      change fn changeset, _context ->
        Ash.Changeset.before_action(changeset, fn cs ->
          Ash.Changeset.force_change_attribute(cs, :download_count, cs.data.download_count + 1)
        end)
      end
    end

    # System-only (#1122): `KilnCMS.Media.AVStripWorker` calls this once the
    # deferred strip has run and the stripped blob is at the item's public key.
    # Also carries the stripped size, for the same reason the synchronous path
    # records the stripped copy's size rather than the upload's. Never in
    # `default_accept`; the policy below admits only `KilnCMS.Media.system/0`
    # (#1659) to it.
    update :release_quarantine do
      accept [:byte_size]
      require_atomic? false
      # Only a row still quarantined. A second strip of the same upload that
      # comes back after the item was released gets a `StaleRecord`, and takes
      # back the copy it stored unless the row still names it.
      change filter(expr(quarantined == true))
      change set_attribute(:quarantined, false)
    end

    # System-only (#1659): what the media pipeline derives from an upload.
    # `KilnCMS.Media.AVWorker` writes an audio or video file's duration and
    # dimensions with it, before its poster (`:record_poster`); images are
    # recorded by `:complete_derivation`. Its own action
    # rather than `:update` so the pipeline's grant cannot reach `:audience`
    # (gating relocates the blob), the tags or the editor's fields. Derived
    # files are recorded only while the item is public, decided under the row's
    # lock (`Changes.RecordDerivedFiles`).
    update :record_processing do
      accept [:width, :height, :duration_seconds, :variants, :variant_failures]
      # Not atomic: `MigrateMediaStorage`'s `on: [:update]` hook applies to
      # every update-type action (see `:increment_downloads`).
      require_atomic? false
      change KilnCMS.CMS.Changes.RecordDerivedFiles
    end

    # ## Outstanding derivation (#3295)
    #
    # `derive_pending_since` says derivation was asked for and has not
    # completed. The four writes below keep it, all through
    # `KilnCMS.Media.Derivation` or `KilnCMS.Media.DeriveSweepWorker`, and all
    # are admitted to `KilnCMS.Media.system/0` alone by a policy above the
    # admin bypass. The counters are set with `atomic_update`: the struct a
    # caller holds is often older than the sweep's last write, and a plain
    # change equal to the struct's own value is dropped.

    # Something asked for derivation: a new request, so a new timestamp, and
    # the sweep's backoff starts over.
    update :request_derivation do
      accept []
      require_atomic? false
      change set_attribute(:derive_pending_since, &DateTime.utc_now/0)
      change atomic_update(:derive_attempted_at, expr(nil))
      change atomic_update(:derive_attempts, expr(0))
    end

    # A worker's run is complete: what it derived, and the request it answers
    # cleared, in one statement. Only while the row still holds the request
    # and the file the worker read (`Changes.SameDerivationRequest`); a newer
    # request stays pending, and an older run's output never replaces its
    # result. Either is a `StaleRecord`.
    update :complete_derivation do
      accept [:width, :height, :duration_seconds, :variants, :variant_failures]
      require_atomic? false
      change KilnCMS.CMS.Changes.SameDerivationRequest
      change set_attribute(:derive_pending_since, nil)
      change atomic_update(:derive_attempted_at, expr(nil))
      change atomic_update(:derive_attempts, expr(0))
    end

    # A video's generated poster, added to `variants`. The row is checked by
    # the write itself: an item gated, quarantined, moved to another file or
    # given a poster since the worker read it is a `StaleRecord`, and the
    # worker deletes the frame it stored.
    update :record_poster do
      accept []
      require_atomic? false
      argument :poster, :map, allow_nil?: false
      change KilnCMS.CMS.Changes.AddGeneratedPoster
    end

    # The sweep enqueues this item again, in the same transaction.
    update :record_derivation_attempt do
      accept []
      require_atomic? false
      change KilnCMS.CMS.Changes.SameDerivationRequest
      change set_attribute(:derive_attempted_at, &DateTime.utc_now/0)
      change atomic_update(:derive_attempts, expr(derive_attempts + 1))
    end

    # The sweep gives the item up: no longer pending, nothing derived.
    update :abandon_derivation do
      accept []
      require_atomic? false
      change KilnCMS.CMS.Changes.SameDerivationRequest
      change set_attribute(:derive_pending_since, nil)
    end

    # One site's items the sweep should ask for again: pending since before
    # `requested_before` (a request's own job gets that long), with no job
    # waiting, and past their backoff, which is 1 hour after the first attempt
    # and doubles to 24. Whatever its age, an item stays among them until an
    # attempt was made `give_up_days` or more after its request. A trashed item
    # is not among them, nor one still quarantined: its strip asks once it is
    # released.
    read :derivation_due do
      argument :requested_before, :utc_datetime_usec, allow_nil?: false
      argument :give_up_days, :integer, allow_nil?: false
      argument :now, :utc_datetime_usec, allow_nil?: false

      filter expr(
               not is_nil(derive_pending_since) and
                 derive_pending_since < ^arg(:requested_before) and
                 quarantined == false and not is_nil(storage_key) and
                 (is_nil(derive_attempted_at) or
                    (derive_attempted_at <
                       datetime_add(derive_pending_since, ^arg(:give_up_days), :day) and
                       fragment(
                         "? + least(interval '1 hour' * power(2, least(?, 6) - 1), interval '24 hours') <= ?",
                         derive_attempted_at,
                         derive_attempts,
                         ^arg(:now)
                       ))) and
                 not derivation_job_waiting?
             )
    end

    # One site's items whose last attempt was made `give_up_days` or more
    # after their request, and is over. Also one that old with no file, which
    # nothing can attempt. Not a held upload, whose attempts are its strip's.
    read :derivation_given_up do
      argument :give_up_days, :integer, allow_nil?: false
      argument :now, :utc_datetime_usec, allow_nil?: false

      filter expr(
               not is_nil(derive_pending_since) and quarantined == false and
                 (derive_attempted_at >=
                    datetime_add(derive_pending_since, ^arg(:give_up_days), :day) or
                    (is_nil(storage_key) and
                       datetime_add(derive_pending_since, ^arg(:give_up_days), :day) <= ^arg(:now))) and
                 not derivation_job_waiting?
             )
    end

    # ## Held uploads whose strip has to be tried again (#3990)
    #
    # A held (quarantined) upload keeps its strip's attempts in the same two
    # columns, which it doesn't otherwise use: derivation is asked for once it
    # is released, and that resets both. `derive_attempts` counts the strips
    # that had the file and failed, which is what lets `QuarantineReaper`
    # delete one, so all three writes take only a row that is still held.

    # The sweep enqueues the upload's strip again, in the same transaction.
    update :record_strip_attempt do
      accept []
      require_atomic? false
      change KilnCMS.CMS.Changes.SameStripAttempt
      change set_attribute(:derive_attempted_at, &DateTime.utc_now/0)
    end

    # A strip the sweep enqueued has read the whole file and starts on it: from
    # here a failure, or a killed job, is one that storage had no part in.
    update :count_strip_attempt do
      accept []
      require_atomic? false
      change KilnCMS.CMS.Changes.SameStripAttempt
      change atomic_update(:derive_attempts, expr(derive_attempts + 1))
    end

    # The same strip is done and its copy goes to public storage: from here a
    # failure is that store's, so the count is taken back first.
    update :excuse_strip_attempt do
      accept []
      require_atomic? false
      change KilnCMS.CMS.Changes.SameStripAttempt

      change atomic_update(
               :derive_attempts,
               expr(fragment("greatest(? - 1, 0)", derive_attempts))
             )
    end

    # ## A restricted file's earlier public copies
    #
    # System-only: `KilnCMS.Media.PublicCopyRemoval` keeps
    # `leftover_public_keys` with it. `left` are public files of the item that
    # could not be deleted, `removed` ones that are gone now. Decided from the
    # row under its lock (`Changes.NoteLeftoverPublicCopies`), so two jobs of
    # one item don't undo each other. A trashed item is written too: its
    # earlier copy is as reachable as a live item's.
    update :note_public_copies do
      accept []
      require_atomic? false
      argument :left, {:array, :string}, default: []
      argument :removed, {:array, :string}, default: []
      change KilnCMS.CMS.Changes.NoteLeftoverPublicCopies
    end

    # One site's held uploads whose strip the sweep should ask for again: held
    # since before `requested_before` (the upload's own job gets that long),
    # and with no strip waiting or running. Each wait is half of the time from
    # the upload to the last attempt, up to 7 days: it grows whether or not
    # attempts are counted, so a file whose transfer never fits the strip's
    # time limit (#4021) ends up being moved about once a week. No upper
    # age or count: `QuarantineReaper` decides when one goes. A trashed item is
    # not among them.
    read :strip_due do
      argument :requested_before, :utc_datetime_usec, allow_nil?: false
      argument :now, :utc_datetime_usec, allow_nil?: false

      filter expr(
               quarantined == true and not is_nil(storage_key) and
                 inserted_at < ^arg(:requested_before) and
                 (is_nil(derive_attempted_at) or
                    fragment(
                      "? + least((? - ?) / 2, interval '7 days') <= ?",
                      derive_attempted_at,
                      derive_attempted_at,
                      inserted_at,
                      ^arg(:now)
                    )) and
                 not strip_job_waiting?
             )
    end

    # System-only (#1955): `KilnCMS.Media.Adoption` hands an image backend a
    # row whose image it already holds — imported by URL, so Kiln has no file
    # for it and can't rotate, derive or delete it. Only such a row: one with
    # no `storage_key` and no backend yet. Everything else got its store at
    # upload and keeps it (`:create`'s comment), so this never moves a file
    # Kiln holds and never re-points one a backend already has.
    update :adopt_into_image_backend do
      accept [:image_backend, :storage_key, :url]
      require_atomic? false

      validate fn changeset, _context ->
        cond do
          not is_nil(changeset.data.storage_key) ->
            {:error, field: :storage_key, message: "already names a stored file"}

          not is_nil(changeset.data.image_backend) ->
            {:error, field: :image_backend, message: "is already set"}

          is_nil(Ash.Changeset.get_attribute(changeset, :image_backend)) ->
            {:error, field: :image_backend, message: "is required"}

          is_nil(Ash.Changeset.get_attribute(changeset, :storage_key)) ->
            {:error, field: :storage_key, message: "is required"}

          true ->
            :ok
        end
      end
    end

    # The quarantined rows `KilnCMS.Media.QuarantineReaper` looks at: every
    # site's, older than `cutoff`. It removes those whose file is gone or whose
    # strip keeps failing (#3990). Cross-org by nature, so it is one of the
    # sanctioned `multitenancy :bypass` reads; a tenant-less read of the
    # primary `:read` is refused under strict tenancy (#419), which is how the
    # reaper had been failing in production. Admitted to
    # `KilnCMS.Media.system/0` alone, by a policy above the admin bypass.
    read :quarantine_expired do
      argument :cutoff, :utc_datetime_usec, allow_nil?: false
      multitenancy :bypass
      filter expr(quarantined == true and inserted_at < ^arg(:cutoff))
    end

    # Permanent hard delete (bypasses archival). The caller is responsible for
    # removing the storage blobs; admin-only via the destroy policy. The row is
    # locked and read back first, so with `return_destroyed?: true` the caller
    # gets the files the row named when it went, not when the trash was listed.
    destroy :purge do
      # Not atomic: the `BustMediaCache` after-commit hook runs an in-BEAM side effect.
      require_atomic? false
      # Only a row still in the trash (#2531, #2610). AshArchival leaves
      # `:purge` unfiltered, so a held struct whose row someone restored
      # meanwhile hard-deleted a live item. A miss is a `StaleRecord`, and the
      # caller keeps the blobs. The pipeline's purge of an untrashed upload is
      # `:purge_quarantined` below, not a branch here: a branch would apply to
      # the admin trash too.
      change filter(expr(not is_nil(^ref(:archived_at))))
      change KilnCMS.CMS.Changes.LockMediaRow
      # After the lock: reads the row it put on the changeset.
      change KilnCMS.CMS.Changes.QueueLeftoverPublicCopyRemoval
    end

    # The media pipeline's hard delete (#1659, #2610): `AVStripWorker` purges
    # an upload its strip refused, `QuarantineReaper` one stuck in quarantine.
    # Neither was ever trashed. Only a row still quarantined, so a held struct
    # whose quarantine was released meanwhile is a `StaleRecord`, not a
    # deleted library item. System-only, by a policy above the admin bypass.
    destroy :purge_quarantined do
      # Not atomic: the `BustMediaCache` after-commit hook runs an in-BEAM side effect.
      require_atomic? false
      change filter(expr(quarantined == true))
    end

    # Faceted library browse (#1316): every argument is optional and absent
    # means "don't filter on that axis" — the same `is_nil(^arg(…)) or …`
    # shape content's search facets use. Goes through the same read policy as
    # `:read`, and backs both the admin media library's filter chips and the
    # JSON:API `/media-items/library` route.
    read :library do
      argument :kind, :atom, constraints: [one_of: [:image, :video, :audio, :captions, :document]]

      argument :tag_ids, {:array, :uuid}
      argument :uploaded_by_id, :uuid
      # Dates, not datetimes: the filter chips (and any sane API caller) think
      # in days. Both bounds are inclusive of the named day.
      argument :uploaded_after, :date
      argument :uploaded_before, :date
      # Three-state: `true` → only items with no recorded reference, `false` →
      # only referenced items, absent → both. "Used" is defined by the
      # reference-edge graph the fire path maintains (see
      # `KilnCMS.Firing.References`), with that graph's exact lifecycle: edges
      # are written when a document FIRES and replaced only on its next fire —
      # so an item referenced only by never-published drafts counts as unused,
      # while an edge from a document since unpublished or even hard-purged
      # keeps counting as a use (nothing deletes edges on unpublish/purge;
      # references.ex documents that trade). One divergence from the drawer:
      # `References.usages/3` additionally drops edges whose referring RECORD
      # no longer exists (`live_referrers/2`), which this WHERE clause cannot
      # — that check fans out per referrer type, dynamic types included. So
      # for the narrow purged-referrer case the facet counts a use the drawer
      # no longer lists — INDEFINITELY: rebuild-on-fire replaces only the
      # firing document's own edges, so nothing ever removes a purged
      # document's, and no later fire of anything else clears them.
      argument :unused, :boolean

      # Exposed on the public API — bound the response like `:search`.
      pagination offset?: true,
                 keyset?: true,
                 countable: true,
                 required?: false,
                 max_page_size: 100,
                 default_limit: 25

      filter expr(
               # A raw subquery rather than an `exists(...)` over a
               # relationship to `Firing.ReferenceEdge`: that resource's
               # read policy is editors-only (it maps the draft link graph),
               # and a relationship referenced in a filter is authorized —
               # which would break this world-readable action for anonymous
               # API callers. The subquery leaks only "something published
               # references this", which the published page itself shows.
               (is_nil(^arg(:kind)) or kind == ^arg(:kind)) and
                 (is_nil(^arg(:tag_ids)) or exists(tags, ^ref(:id) in ^arg(:tag_ids))) and
                 (is_nil(^arg(:uploaded_by_id)) or
                    ^ref(:uploaded_by_id) == ^arg(:uploaded_by_id)) and
                 (is_nil(^arg(:uploaded_after)) or
                    fragment("? >= ?::date", ^ref(:inserted_at), ^arg(:uploaded_after))) and
                 (is_nil(^arg(:uploaded_before)) or
                    fragment(
                      "? < (?::date + interval '1 day')",
                      ^ref(:inserted_at),
                      ^arg(:uploaded_before)
                    )) and
                 (is_nil(^arg(:unused)) or
                    ^arg(:unused) !=
                      fragment(
                        "EXISTS (SELECT 1 FROM reference_edges re WHERE re.to_type = 'media' AND re.to_id = ? AND re.org_id = ?)",
                        ^ref(:id),
                        ^ref(:org_id)
                      ))
             )
    end

    # Full-text search over filename + alt + caption. World-readable like the
    # default read (media is referenced by published content).
    read :search do
      argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()

      # Exposed on the public API — bound the response like Content's :search.
      pagination offset?: true,
                 keyset?: true,
                 countable: true,
                 required?: false,
                 max_page_size: 100,
                 default_limit: 25

      filter expr(
               fragment(
                 "to_tsvector('english', coalesce(?, '') || ' ' || coalesce(?, '') || ' ' || coalesce(?, '')) @@ plainto_tsquery('english', ?)",
                 ^ref(:filename),
                 ^ref(:alt),
                 ^ref(:caption),
                 ^arg(:query)
               )
             )

      prepare fn query, _context ->
                q = Ash.Query.get_argument(query, :query)

                query
                |> Ash.Query.sort([
                  {:search_rank, {%{query: q}, :desc}},
                  {:inserted_at, :desc}
                ])
                |> KilnCMS.CMS.Content.cap_unbounded()
              end,
              only_when_valid?: true

      # `/mcp` (`search_media`) never lists a quarantined upload, whoever asks.
      prepare KilnCMS.CMS.Preparations.ExcludeQuarantinedOnMcp
    end
  end

  policies do
    # The reaper's cross-org scan (#1659) is the media pipeline's alone. Above
    # the admin bypass on purpose: an admin of one site must not list every
    # site's quarantined uploads through it.
    policy action(:quarantine_expired) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end

    # The pipeline's purge of an untrashed quarantined upload (#2610) is the
    # pipeline's alone, and only while the item is quarantined. Above the
    # admin bypass on purpose: an admin deletes through the trash (`:purge`),
    # which requires the item to be trashed.
    policy action(:purge_quarantined) do
      forbid_unless {KilnCMS.Checks.SystemActor, subsystem: :media}
      authorize_if expr(quarantined == true)
    end

    # Outstanding derivation (#3295) is the media pipeline's alone, reads and
    # writes. Above the admin bypass on purpose: the marker decides what the
    # sweep downloads and when it stops, and the two completing writes put
    # derived files on the row. A held upload's strip attempts (#3990) likewise:
    # they decide when the reaper may delete it. And the note of a restricted
    # file's earlier public copies: it is what tells an editor the file can
    # still be fetched, so no person sets or clears it.
    policy action([
             :request_derivation,
             :complete_derivation,
             :record_poster,
             :record_derivation_attempt,
             :abandon_derivation,
             :derivation_due,
             :derivation_given_up,
             :record_strip_attempt,
             :count_strip_attempt,
             :excuse_strip_attempt,
             :strip_due,
             :note_public_copies
           ]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end

    # Read-scoped API keys can never write media, and no key may delete it —
    # before the admin bypass so a key on an admin account can't skip it
    # (mirrors the content policy; see Checks.ApiKeyWithoutWriteAccess).
    policy action_type([:create, :update]) do
      forbid_if KilnCMS.Accounts.Checks.ApiKeyWithoutWriteAccess
      authorize_if always()
    end

    policy action_type(:destroy) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if always()
    end

    # Admins may do anything.
    bypass KilnCMS.CMS.Checks.OrgAdmin do
      authorize_if always()
    end

    # Media is world-readable **by default** — items are referenced by
    # published content and served to public/headless frontends. `audience`
    # (#481) narrows that for a gated document: editors always see the full
    # library (they need it to pick media for content, gated or not), a
    # `:public` item stays open to everyone, and anything else is checked
    # against the actor's held audiences the same way gated content is
    # (`Checks.MediaInAudience`).
    #
    # A **quarantined** item (#1122) — an A/V upload whose metadata strip is
    # still pending, its blob held in private storage — is readable by editors
    # (the library shows it as processing) and by nobody else, whatever its
    # audience: the row would otherwise hand a stranger a working `url` the
    # moment the strip finished, and hand an audience-holder the unstripped
    # private blob before it did. Written into the policy, not a UI filter,
    # because the JSON:API and GraphQL surfaces read through this too.
    #
    # The system actor reads `read`, `quarantine_expired` and the derive
    # sweep's three reads, nothing else (#1659, #3295, #3990). The media pipeline (`KilnCMS.Media.system/0`) re-reads the item
    # a worker was enqueued for, quarantined or gated included, and the reaper
    # scans for stale quarantines. The publish gate `Validations.MediaAltText`
    # asks which of a document's media ids are marked decorative, and it also
    # runs for `:publish_scheduled`, whose caller (the AshOban scheduler) has no
    # actor. Admitted with `authorize_if`, never a `bypass`, and narrowed by
    # name so a read action added later is not admitted by default: through
    # `library` or `search` it reads only what a stranger may, and `trashed`
    # stays admin-only (below).
    policy action_type(:read) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor
      authorize_if expr(^ref(:audience) == :public and ^ref(:quarantined) == false)
      authorize_if KilnCMS.CMS.Checks.MediaInAudience

      forbid_unless action([
                      :read,
                      :quarantine_expired,
                      :derivation_due,
                      :derivation_given_up,
                      :strip_due
                    ])

      authorize_if {KilnCMS.Checks.SystemActor, subsystem: [:media, :publish_gate]}
    end

    # Uploading and editing media metadata is reserved for editors (and admins
    # via the bypass above). The media pipeline writes only its own
    # actions, never `:update` (which can gate an item) or `:update_metadata`.
    policy action_type([:create, :update]) do
      authorize_if KilnCMS.CMS.Checks.OrgEditor

      forbid_unless action([
                      :record_processing,
                      :release_quarantine,
                      :adopt_into_image_backend,
                      :request_derivation,
                      :complete_derivation,
                      :record_poster,
                      :record_derivation_attempt,
                      :abandon_derivation,
                      :record_strip_attempt,
                      :count_strip_attempt,
                      :excuse_strip_attempt,
                      :note_public_copies
                    ])

      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end

    # Deletes are admin-only (allowed by the bypass; denied here for all other
    # roles). Covers both the soft `:destroy` and the permanent `:purge`.
    #
    # One exception (#1659, #2610): the media pipeline runs
    # `:purge_quarantined`, and only that, on an item still **quarantined** —
    # an A/V upload whose strip refused it, or one the reaper found stuck (the
    # quarantine itself is checked by that action's policy above). Never a
    # released item: those are in the library, may be referenced by content,
    # and deleting them stays an admin act.
    policy action_type(:destroy) do
      forbid_unless action(:purge_quarantined)
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end

    # Trash browsing and restore are admin-only too (mirrors delete).
    policy action([:trashed, :restore]) do
      forbid_if always()
    end

    # The download counter is written exclusively by
    # `KilnCMSWeb.MediaDownloadController` with `authorize?: false` — no actor
    # should ever be able to bump it directly (mirrors `ContentView`'s
    # system-only counter writes).
    policy action([:increment_downloads]) do
      forbid_if always()
    end

    # Releasing a quarantine is the strip worker's act alone (#1122), as
    # `KilnCMS.Media.system/0` (#1659): an editor who could release one would
    # be publishing an unstripped upload. Recording what the pipeline derived
    # is likewise the pipeline's (an editor edits through `:update`).
    policy action([:release_quarantine, :record_processing]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end

    # Adopting a row into an image backend (#1955) is the media pipeline's
    # bulk act, run by `mix kiln.media.adopt_image_backend` — not an editor's.
    policy action(:adopt_into_image_backend) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :media}
    end
  end

  preparations do
    # The content an item features on is reachable by a public relationship,
    # and its stored custom values include keys not every reader may learn about.
    prepare KilnCMS.CMS.Preparations.RefuseCustomFieldsProbe
  end

  # A media write can invalidate any page that embeds this item's enriched media
  # (the delivery cache stores resolved srcset/alt/dimensions), so bust the
  # published-content cache when a rendered-media attribute changes — alt text,
  # dimensions, variants, storage location, focal point, decorative flag,
  # content type or audience — or when the item appears/disappears (create/
  # destroy/purge). Attribute-only writes like `download_count` must not keep
  # the cache cold on every download (#1137).
  changes do
    # `on:` filters by action TYPE, not name — `:purge` and `:purge_quarantined`
    # (above) are `:destroy` actions, so `:destroy` here already covers them.
    change KilnCMS.CMS.Changes.BustMediaCache, on: [:create, :destroy]

    # Not atomic: relocates the blob between public/private storage — see the
    # module (#481).
    #
    # Declared before every other change of an update, because the order here is
    # the order their `after_transaction` hooks run in, and one that raises
    # stops the rest. This one's deletes the files the item no longer uses, which
    # must not depend on the ones below: they look up referrers and clear caches.
    # (`:record_processing`'s own `RecordDerivedFiles` runs before all of
    # them: an action's changes come before the resource's.)
    change KilnCMS.CMS.Changes.MigrateMediaStorage, on: [:update]

    # `where:` wraps a list of validations (AND-combined) or a plain 2-arity
    # function — there is no OR-composable `changing/1` expression, so this is
    # the function form rather than `where: changing(:a) or changing(:b)`. The
    # function is a VALIDATION, not a predicate: it must return `:ok` for the
    # change to apply and `{:error, _}` (any reason) to skip it.
    change KilnCMS.CMS.Changes.BustMediaCache,
      on: [:update],
      where: fn changeset, _context ->
        rendered_media_field_changed? =
          Enum.any?(
            [
              :alt,
              :width,
              :height,
              :variants,
              :variant_failures,
              :storage_key,
              :url,
              :focal_x,
              :focal_y,
              :audience,
              :decorative,
              :content_type
            ],
            &Ash.Changeset.changing_attribute?(changeset, &1)
          )

        if rendered_media_field_changed?,
          do: :ok,
          else: {:error, "no rendered-media field changed"}
      end

    # Re-fire the published documents whose artifacts embed this item's
    # delivered shape (dimensions, focal point, variants) when it changes.
    change KilnCMS.CMS.Changes.RefireMediaReferrers, on: [:update]
  end

  # Multi-tenancy (epic #336): media is per-site, partitioned by `org_id` (Ash
  # `:attribute` strategy — same axis as content). `global?: true` keeps a tenant
  # OPTIONAL: tenant-less reads/writes (editor, seeds, public delivery) keep
  # working and land in the default org (see the `org_id` default).
  multitenancy do
    strategy :attribute
    attribute :org_id
    global? !Application.compile_env(:kiln_cms, :strict_tenancy, true)
  end

  attributes do
    uuid_primary_key :id

    # The owning organization (epic #336). Set automatically from the tenant on a
    # scoped create, else defaults to the sole org; never accepted from input
    # (`writable?: false`, absent from `default_accept`) — the cross-site boundary.
    attribute :org_id, :uuid do
      allow_nil? false
      default &KilnCMS.Accounts.default_org_id/0
      writable? false
      public? false
    end

    attribute :filename, :string,
      allow_nil?: false,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    attribute :content_type, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    attribute :byte_size, :integer, public?: true

    # Intrinsic pixel dimensions of the original. Written by
    # `Media.VariantWorker` for a raster image and by `Media.AVWorker` for a
    # video (#494); nil for audio, documents, and anything neither worker
    # could measure (no ffmpeg installed, an unreadable file).
    attribute :width, :integer, public?: true
    attribute :height, :integer, public?: true

    # Playback duration in seconds (#494) — video and audio only, and only
    # when ffprobe was available to measure it. Float rather than integer
    # because that is what ffprobe reports and rounding at write time would
    # lose the distinction between a 0.4s sting and an empty file.
    attribute :duration_seconds, :float, public?: true

    # Generated responsive variants, keyed by label:
    # %{"thumb" => %{"key" => ..., "url" => ..., "width" => ..., "height" => ...}}
    attribute :variants, :map, default: %{}, public?: true

    # Variants this source cannot be encoded to, keyed identically to `variants`
    # above — `%{"full.webp" => "image too large", "thumb.avif" => "..."}`
    # (#1000, widened from the full-size case alone by #1036). Written by
    # `KilnCMS.Media.VariantWorker` from what `ImageProcessor.process/3`
    # reports, and read by `KilnCMS.Media.Regeneration.current?/1` so a
    # missing-only run can tell "not written yet" (re-enqueue it) from "will
    # never be written" (leave it alone). Without that distinction one of the
    # two has to be wrong: either an item that lost a variant is never
    # repaired, or an un-encodable panorama is re-decoded on every run for
    # ever. Per-`{label, format}` rather than per-format alone, since an
    # encoder can reject one label's dimensions (a full-size panorama past a
    # WebP ceiling) while accepting a smaller label's.
    #
    # `public?: false` — it names an internal encoder limit, and `variants` is
    # public, so a headless consumer iterating one must not find the other's
    # failures mixed in. No length constraint: it is written by the pipeline
    # from a fixed set of format names, never from user input (#542).
    attribute :variant_failures, :map, default: %{}, public?: false

    attribute :alt, :string, public?: true, constraints: [max_length: KilnCMS.Limits.line()]

    attribute :caption, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.paragraph()]

    # Alt-text enforcement (#403). A decorative image — a divider, a texture, a
    # visual echo of adjacent text — correctly has NO alt text: a screen reader
    # should skip it, which HTML spells `alt=""`. That is indistinguishable from
    # "nobody got round to it" unless someone says so, and every form and import
    # in the world coerces a blank input to one or the other. So it's a recorded
    # decision rather than an inference from an empty string, and the publish
    # check (`Validations.MediaAltText`) treats it as satisfied.
    attribute :decorative, :boolean, allow_nil?: false, default: false, public?: true

    # The CDN/public url is the client-facing pointer; the raw storage key
    # is an internal implementation detail (#481: a gated item's key lives
    # in *private* storage, so exposing it would name something outside
    # every public interface for no reason a client needs). `public? false`
    # only affects JSON:API/GraphQL exposure — `storage_key` still flows
    # through `@writable_fields` for the internal writes that set it
    # (upload, `Media.Transform`, `Changes.MigrateMediaStorage`).
    attribute :storage_key, :string, public?: false
    attribute :url, :string, public?: true, constraints: [max_length: KilnCMS.Limits.url()]

    # Which store `storage_key` (and every variant key) is in (#1559): `nil` for
    # the operator's (`S3_*` / the Local adapter), else the site's own
    # `StorageProfile`. Read through `KilnCMS.Storage.SiteProfiles.for_item/1`;
    # a row keeps its store when the site's setting changes, so nothing is
    # stranded. Nullable with no default, so adding it rewrote no existing row
    # — they are all the operator's, which is what `nil` says. No foreign key
    # for the same reason: validating one scans the whole table under a lock.
    attribute :storage_profile_id, :uuid, public?: false

    # The image backend holding this item's file (#1955) — a
    # `Kiln.ImageBackend.name/0`, resolved by `KilnCMS.Storage.locate/1`.
    # `nil` for every file in the operator's or a site's own store, which is
    # every row that predates it: nullable, no default, so adding it rewrote
    # nothing. A name, not a module: rows outlive module renames.
    attribute :image_backend, :string, public?: false, constraints: [max_length: 64]

    # #1122. `true` while a deferred A/V metadata strip is pending: the blob is
    # in PRIVATE storage under `storage_key`, `url` points at nothing yet, and
    # the read policy above hides the row from everyone but editors. Cleared by
    # `:release_quarantine` once the stripped blob is at the public key.
    # `public? false`: not a headless-surface field.
    attribute :quarantined, :boolean do
      default false
      allow_nil? false
      public? false
    end

    # Derivation asked for and not completed (#3295): when it was last asked
    # for, or `nil` for nothing outstanding, which is also every row from
    # before the columns existed. `derive_attempted_at` and `derive_attempts`
    # are the sweep's backoff since that request. Written only by the
    # system actions above; the timestamp doubles as the request's identity,
    # so a run that finishes late can't clear a newer one.
    attribute :derive_pending_since, :utc_datetime_usec, public?: false, writable?: false
    attribute :derive_attempted_at, :utc_datetime_usec, public?: false, writable?: false

    attribute :derive_attempts, :integer do
      default 0
      allow_nil? false
      public? false
      writable? false
    end

    # Public files this item used before it was restricted to an audience (its
    # original, a video's poster) that Kiln could not delete yet, so anyone
    # with the old address can still fetch them. `nil` for none, which is
    # every row from before the column existed. Written only by
    # `:note_public_copies`, for `KilnCMS.Media.PublicCopyRemoval`; the console
    # shows it on the item.
    attribute :leftover_public_keys, {:array, :string}, public?: false, writable?: false

    # Focal point (0.0–1.0) for smart cropping. Constrained since the upload
    # API made it client-writable; the library's own writes already clamp
    # (`Media.Transform`).
    attribute :focal_x, :float,
      default: 0.5,
      public?: true,
      constraints: [min: 0.0, max: 1.0]

    attribute :focal_y, :float,
      default: 0.5,
      public?: true,
      constraints: [min: 0.0, max: 1.0]

    # Consumer-facing access tier (#481, `KilnCMS.CMS.Audiences`) — the same
    # gate published content uses, applied to a document instead. `:public`
    # (the default) keeps every image and unrestricted document world-
    # readable, matching pre-#481 behavior exactly. Changing it moves the
    # underlying blob between public/private storage — see
    # `Changes.MigrateMediaStorage`; only a non-image item may hold a
    # non-public value (enforced there, not here, since the change needs to
    # know the transition to give a useful error).
    #
    # A `KnownAtom`, as content's `audience` is: one this release doesn't know
    # (a newer release's, or one since taken out of `config :kiln_cms,
    # :audiences`) loads, equals no atom and so is never `:public`, and is in no
    # reader's audiences. Staff alone reach the file, in private storage.
    attribute :audience, KilnCMS.Types.KnownAtom do
      constraints one_of: KilnCMS.CMS.Audiences.all()
      default :public
      allow_nil? false
      public? true
    end

    # Aggregate, count-only download total (#481) — privacy-first like every
    # other counter in this codebase (no per-viewer identity). Written only
    # by the `:increment_downloads` action from
    # `KilnCMSWeb.MediaDownloadController`; never accepted from outside.
    attribute :download_count, :integer do
      default 0
      allow_nil? false
      public? true
      writable? false
    end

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

    # Who uploaded it (#1316). Nullable — system ingests and rows predating
    # the column have none. Public, but NOT in the json_api `includes` list
    # (User is deliberately not a JSON:API resource — PII redaction, #183, the
    # same reason content's `author` isn't includable): headless consumers see
    # only the `uploaded_by_id` attribute.
    belongs_to :uploaded_by, KilnCMS.Accounts.User do
      allow_nil? true
      public? true
    end

    # Many-to-many: free-form tags via the shared polymorphic `Tagging` join
    # (#1316) — the same table and `Tag` resource content uses, so the media
    # library's tag filter and the content tag picker share one taxonomy.
    many_to_many :tags, KilnCMS.CMS.Tag do
      through KilnCMS.CMS.Tagging
      source_attribute_on_join_resource :subject_id
      destination_attribute_on_join_resource :tag_id
      public? true
    end

    # One-to-many inverse of `belongs_to :featured_image` — the content items
    # using this media item as their lead image.
    has_many :featured_pages, KilnCMS.CMS.Page do
      destination_attribute :featured_image_id
      public? true
    end

    has_many :featured_posts, KilnCMS.CMS.Post do
      destination_attribute :featured_image_id
      public? true
    end
  end

  calculations do
    # Whether a derivation job for the item is still waiting or running
    # (#3295). Uncorrelated but for the id, so a scan of many rows is one hash
    # join against the `:media` queue's unfinished jobs, which the
    # `(state, queue, …)` index finds.
    calculate :derivation_job_waiting?,
              :boolean,
              expr(
                fragment(
                  "EXISTS (SELECT 1 FROM oban_jobs j WHERE j.state IN ('suspended', 'available', 'scheduled', 'executing', 'retryable') AND j.queue = 'media' AND j.worker IN ('KilnCMS.Media.AVWorker', 'KilnCMS.Media.VariantWorker') AND j.args->>'media_item_id' = ?::text)",
                  id
                )
              ),
              public?: false

    # The same for a held upload's metadata strip (#3990).
    calculate :strip_job_waiting?,
              :boolean,
              expr(
                fragment(
                  "EXISTS (SELECT 1 FROM oban_jobs j WHERE j.state IN ('suspended', 'available', 'scheduled', 'executing', 'retryable') AND j.queue = 'media' AND j.worker = 'KilnCMS.Media.AVStripWorker' AND j.args->>'media_item_id' = ?::text)",
                  id
                )
              ),
              public?: false

    # The `KilnCMS.MediaKind.of/1` bucket, as SQL (#1316) — the CASE mirrors
    # that function clause-for-clause (NULL is an image; a blank string falls
    # through to document; case-insensitive like its `ilike` twins in
    # `ContentEditorLive`). Public so the JSON:API can filter/select it
    # (`filter[kind]=image`), and what the `:library` action's kind facet
    # runs on.
    calculate :kind,
              :atom,
              expr(
                fragment(
                  "CASE WHEN ? IS NULL OR ? ILIKE 'image/%' THEN 'image' WHEN lower(?) = 'text/vtt' THEN 'captions' WHEN ? ILIKE 'video/%' THEN 'video' WHEN ? ILIKE 'audio/%' THEN 'audio' ELSE 'document' END",
                  ^ref(:content_type),
                  ^ref(:content_type),
                  ^ref(:content_type),
                  ^ref(:content_type),
                  ^ref(:content_type)
                )
              ) do
      public? true
      constraints one_of: [:image, :video, :audio, :captions, :document]
    end

    # Full-text relevance for the `:search` action — ts_rank over the same
    # filename/alt/caption tsvector the action filters on. Internal.
    calculate :search_rank,
              :float,
              expr(
                fragment(
                  "ts_rank(to_tsvector('english', coalesce(?, '') || ' ' || coalesce(?, '') || ' ' || coalesce(?, '')), plainto_tsquery('english', ?))",
                  ^ref(:filename),
                  ^ref(:alt),
                  ^ref(:caption),
                  ^arg(:query)
                )
              ) do
      argument :query, :string, allow_nil?: false, constraints: KilnCMS.Limits.search_text()
    end
  end
end
