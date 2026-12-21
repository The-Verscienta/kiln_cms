# credo:disable-for-this-file Credo.Check.Refactor.Nesting
defmodule KilnCMS.CMS.Changes.NotifyWebhooks do
  @moduledoc """
  After a content lifecycle action, dispatch a `<type>.<event>` webhook with
  the serialized content. Attach to an action and pass the event name:

      change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "published"}
      change {KilnCMS.CMS.Changes.NotifyWebhooks, event: "unpublished"}

  Defaults to `"published"`.

  Pass `only_when: :published` to dispatch only when the resulting record is in
  the `:published` state. This is used by the generic `update` action so edits
  to drafts (and autosaves) stay silent, while edits to live content emit a
  `<type>.updated` event.

  Pass `only_when: :was_published` to dispatch only when the record was
  `:published` **before** this action ran, regardless of what it transitions
  to. `:published` above checks the *resulting* record, which is the wrong
  side of a transition that always leaves one fixed state on the way out —
  `:archive` (`from: [:draft, :in_review, :published]`, always landing on
  `:archived`) is exactly that case (#914): a plain `only_when: :published`
  would never fire, since the resulting state is never `:published`, but the
  question that actually matters is whether delivery had anything to remove.

  ## What the payload carries

  The full map also carries `affected`: the published documents whose fired
  artifacts embed this one (`KilnCMS.Firing.References.affected/1`), each as
  `type`, `id`, `slug`, `locale`. A tombstone stays identity only.

  Pass `payload:` to choose:

    * `:full` (the default) — `ContentSerializer.to_map/1`, the document's
      public fields including its block tree.
    * `:tombstone` — `ContentSerializer.tombstone/1`: identity only (`id`,
      `slug`, `locale`, `state`, `updated_at`). For `archived` and `deleted`,
      which a mirror needs to hear about but which fire for drafts as readily
      as for live documents — a body there would POST unpublished content to
      every default subscriber.
    * `:full_when_published` — the full map when the resulting record is
      published, the tombstone otherwise. For `restored`: a document coming
      back from the trash straight onto the delivery path is something a
      mirror must re-ingest, and one coming back as a draft is not.

  ## A withdrawal says what was live

  An action that takes a document out of delivery folds its held edits into the
  row first (`KilnCMS.CMS.Changes.FoldWorkingCopy`), so the row it leaves behind
  is a draft nobody has published. `unpublished`, and the `archived` tombstone
  beside it, carry the content and the address the document was live with
  instead (`FoldWorkingCopy.live_row/1`); `state` and `updated_at` are the
  row's, as on every event. One payload for every endpoint, those that also
  subscribe to the events that carry drafts included: a draft's text goes out
  on those events, never on this one.
  """
  use Ash.Resource.Change

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.FoldWorkingCopy
  alias KilnCMS.CMS.ContentSerializer
  alias KilnCMS.CMS.Slugs
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.Firing.References
  alias KilnCMS.Seo.Patterns
  alias KilnCMS.Webhooks

  @impl true
  def change(changeset, opts, _context) do
    event = Keyword.get(opts, :event, "published")
    only_when = Keyword.get(opts, :only_when)
    payload = Keyword.get(opts, :payload, :full)

    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, record} ->
        if dispatch?(only_when, changeset, record) do
          live = FoldWorkingCopy.live_row(changeset)

          # Load the effective SEO calculations post-COMMIT so the payload carries
          # the type's #805 pattern, not just the stored column (#1132). `after_action`
          # runs inside the publishing transaction where a failing read aborts the
          # commit; `after_transaction` runs after COMMIT where a best-effort
          # notification belongs (see `WarnStrictHostFalseIgnored` on #660/#818), and the
          # read cannot undo the write. `Webhooks.dispatch` inserts Oban jobs —
          # inside the transaction the job and the publish commit or roll back
          # together; after COMMIT a crash between COMMIT and insert loses the
          # notification, which is the deliberate trade for a field on a
          # notification not being worth a lost publish.
          # `withdraws`: was the document on the delivery path before this
          # action? `archived` and `deleted` fire for drafts too, and a
          # draft's tombstone retracts nothing a consumer ever had (#1926).
          Webhooks.dispatch(
            "#{event_prefix(record)}.#{event}",
            payload(payload, record, live),
            record.org_id,
            withdraws: changeset.data.state == :published,
            live: live,
            # Off the action's own record, before `payload/3` re-reads the
            # row: the revision this write stamped, and the address the
            # document was live under (#3951).
            transition: KilnCMS.Readback.transition(changeset, record, event)
          )
        end

        {:ok, record}

      _changeset, other ->
        other
    end)
  end

  @doc """
  Dispatch `<type>.<event>` for a published `record` with the full payload,
  from outside an action — for `KilnCMS.Firing.FireWorker` announcing a
  re-fire (`KilnCMS.Firing.refire/3`, a notifying `KilnCMS.Firing.Sweep`) the
  way an edit of live content announces itself.

  Options:

    * `:reason` — added to the payload as `reason` when given (#2463), so a
      receiver can tell a re-render (`"refire"`) from an edit. An action's
      own dispatch carries no `reason` key, so its payload is unchanged.
    * `:announce` — passed to `KilnCMS.Webhooks.dispatch/4` (default `:full`).
  """
  @spec notify(struct(), String.t(), keyword()) :: :ok
  def notify(%{state: :published} = record, event, opts \\ []) do
    Webhooks.dispatch(
      "#{event_prefix(record)}.#{event}",
      :full |> payload(record, nil) |> put_reason(Keyword.get(opts, :reason)),
      record.org_id,
      withdraws: true,
      announce: Keyword.get(opts, :announce, :full)
    )
  end

  defp put_reason(payload, nil), do: payload
  defp put_reason(payload, reason), do: Map.put(payload, :reason, reason)

  # `live` is the row the document was live as, on an action that withdrew it.
  defp payload(:tombstone, record, nil), do: ContentSerializer.tombstone(record)

  defp payload(:tombstone, record, live) do
    record |> Map.merge(Map.take(live, [:slug, :locale])) |> ContentSerializer.tombstone()
  end

  defp payload(:full_when_published, %{state: :published} = record, live),
    do: payload(:full, record, live)

  defp payload(:full_when_published, record, live), do: payload(:tombstone, record, live)

  # `affected` (#1925): the published documents whose fired artifacts embed
  # this one, so a consumer can invalidate the formula page that lists an
  # edited herb instead of waiting out its TTL. On the full payloads only: a
  # tombstone is identity and nothing else by contract, and a published
  # document leaving delivery fires `unpublished` with a full payload anyway.
  # Read after COMMIT, like the SEO reload.
  defp payload(:full, record, live) do
    record
    |> reload()
    |> as_live(live)
    |> ContentSerializer.to_map()
    |> Map.put(:affected, References.affected(record))
  end

  # Re-read the record rather than `Ash.load/3`-ing the two calculations onto
  # the one the action returned, because that one carries only what its caller
  # selected. `TrashLive` lists trashed rows with a narrow select that leaves
  # out `blocks` — deliberately, it is the heavy column — and `Ash.load/3` on a
  # record whose union array is `%Ash.NotLoaded{}` raises inside Ash's
  # field-auth cleanup, which would take the restore down with it. A full
  # re-read is also what makes the payload the whole document rather than the
  # caller's projection of it.
  #
  # Runs after COMMIT (see `change/3`), so this is a plain read: a failure
  # costs the loaded fields, never the write. `ContentSerializer` drops
  # whatever is still unloaded.
  defp reload(record) do
    # authorize?: false — a system notification of a write that has already
    # happened, re-reading the record the actor just wrote, under its own org.
    # The payload goes to the operator's own endpoints, not to the actor.
    case Ash.get(record.__struct__, record.id,
           authorize?: false,
           tenant: record.org_id,
           load: [:effective_seo_title, :effective_seo_description]
         ) do
      {:ok, loaded} -> loaded
      _ -> record
    end
  end

  # Every content column a fold can write goes back to its live value, whether
  # or not this one did: the re-read runs after COMMIT, where an edit of the new
  # draft may already have landed. The effective SEO values follow, since a
  # type's pattern expands over those columns. The reader gates too: they say who
  # may see the content they travel with, and the draft's may be others by now.
  defp as_live(record, nil), do: record

  defp as_live(%resource{} = record, live) do
    live_fields =
      [:title, :blocks, :audience, :access_password_hash] ++
        WorkingCopy.held_attributes(resource)

    record = record |> Map.merge(Map.take(live, live_fields)) |> load_category()
    descriptor = fn -> Slugs.descriptor_for_record(record) end

    Enum.reduce([:seo_title, :seo_description], record, fn field, acc ->
      Map.put(acc, Patterns.calculation_name(field), Patterns.resolve(record, descriptor, field))
    end)
  end

  # The category `[category]` names in a pattern: the live key's. By its id, as
  # `Ash.load/3` would take the key from the row again.
  defp load_category(%{category_id: id} = record) when is_binary(id) do
    # authorize?: false — as `reload/1`: a name the live page showed, under the
    # record's own org, for the operator's own endpoints.
    case CMS.get_category(id, authorize?: false, tenant: record.org_id) do
      {:ok, category} -> Map.put(record, :category, category)
      _ -> Map.put(record, :category, nil)
    end
  end

  defp load_category(record), do: Map.put(record, :category, nil)

  defp dispatch?(nil, _changeset, _record), do: true
  defp dispatch?(:published, _changeset, %{state: :published}), do: true
  defp dispatch?(:published, _changeset, _record), do: false
  # `changeset.data` is the record as it was BEFORE this action's changes —
  # the pre-transition state, unlike `record` (the post-action result).
  defp dispatch?(:was_published, changeset, _record),
    do: changeset.data.state == :published

  # Derive the event namespace from the content type's module name
  # (`KilnCMS.CMS.Page` -> `"page"`), so every content type — including ones
  # generated via `mix kiln.gen.content` — dispatches webhooks without changes
  # here. Generic entries (D17) use their dynamic type's *name* instead
  # (`"recipe.published"`, not `"entry.published"`), so subscribers filter
  # dynamic types exactly like compiled ones.
  defp event_prefix(%resource{} = record) do
    if function_exported?(resource, :__kiln_dynamic_entry__, 0) do
      KilnCMS.Firing.Engine.public_type(record)
    else
      resource |> Module.split() |> List.last() |> Macro.underscore()
    end
  end
end
