# credo:disable-for-this-file Credo.Check.Refactor.CyclomaticComplexity
# credo:disable-for-this-file Credo.Check.Refactor.Nesting
defmodule KilnCMS.CMS.Changes.BustTypeRegistry do
  @moduledoc """
  Invalidates the cached dynamic-type registry (and the sitemap, whose URL set
  depends on which types exist) after any `TypeDefinition` write — create,
  update (incl. restore), or archive.

  Also runs on `FieldDefinition` writes (#480). It is a field, not a type, that
  decides whether a type is event-shaped and so has an `.ics` calendar, so the
  cached answer to that question has to drop when a `datetime_range` field is
  added or removed — otherwise a new event type has no calendar until a TTL
  passes, with nothing to explain why.

  Published payloads of an archived type may linger under their own
  `{name, slug}` cache keys until their short TTL passes; `get_by_path/2`
  stops resolving the type immediately, so only already-cached responses ride
  out the window.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.after_transaction(&bust_registry/2)
    |> Ash.Changeset.after_transaction(&bust_feeds/2)
    |> Ash.Changeset.after_transaction(&enqueue_seo_refire(&1, &2, context))
  end

  # Re-fire every published document of a type whose SEO pattern changed (#1135).
  # Only when `seo_title_pattern` or `seo_description_pattern` actually changed,
  # after COMMIT (so a re-fire queued before COMMIT isn’t undone), and a failure
  # here never fails the type save. `FieldDefinition` name changes are handled
  # separately — `[field:<name>]` in a pattern resolves off custom_fields, so a
  # rename there also needs a re-fire, but only when the name itself changed.
  defp enqueue_seo_refire(changeset, {:ok, record} = result, context) do
    cond do
      # TypeDefinition — check the two pattern attributes
      Map.has_key?(record, :seo_title_pattern) or Map.has_key?(record, :seo_description_pattern) ->
        if Ash.Changeset.changing_attribute?(changeset, :seo_title_pattern) or
             Ash.Changeset.changing_attribute?(changeset, :seo_description_pattern) do
          KilnCMS.Firing.Sweep.sweep_type(record.org_id, record.name)
        end

        result

      # FieldDefinition — re-fire whenever a field is deleted or retyped
      # (#3416), when the field name changed (affects
      # [field:<name>] tokens), and when what search indexes of it changed
      # (#1585): the `searchable` or `names_record` flag flipped, or a flagged
      # field was renamed or deleted. A re-fire recomputes each published document's
      # `search_text` (`Firing.Engine`), which is what the public search
      # reads; a draft catches up on its next save.
      Map.has_key?(record, :name) and
          (Map.has_key?(record, :content_type) or Map.has_key?(record, :type_definition_id)) ->
        # `private` (#2044): flipping it adds or drops the value on every
        # fired artifact, so the type re-fires rather than serving it on.
        # `multiple` too: flipping it reshapes the stored values in SQL
        # (`SyncFieldValues`), so published documents re-fire to pick up the
        # new shape — their artifacts, media usage edges and cached responses.
        cond do
          destroyed_or_retyped?(changeset) or
            Ash.Changeset.changing_attribute?(changeset, :name) or
            Ash.Changeset.changing_attribute?(changeset, :multiple) or
            reindex_search?(changeset, record) or
            replain?(changeset, record) or
            reconvert?(changeset, record) or
            rebyline?(changeset, record) or
            llm_changed?(changeset, record) or
              Ash.Changeset.changing_attribute?(changeset, :private) ->
            sweep_field_type(record, context, [])

          # `:fallback` on or off (#2905) changes only what the type's locale
          # variants inherit, so only they re-fire.
          refallback?(changeset, record) ->
            sweep_field_type(record, context, only: :translations)

          true ->
            :ok
        end

        result

      true ->
        result
    end
  rescue
    error ->
      require Logger
      Logger.warning("seo pattern re-fire enqueue failed: #{inspect(error)}")
      result
  end

  defp enqueue_seo_refire(_changeset, other, _context), do: other

  # Determine which type this field belongs to and sweep it.
  defp sweep_field_type(record, context, opts) do
    type =
      cond do
        not is_nil(Map.get(record, :type_definition_id)) ->
          # Dynamic type — look up its name via the definition id, as the
          # admin who renamed the field (#1659). FAIL CLOSED: a refusal
          # must not read as "no such type" and skip the re-fire, leaving
          # every document's `[field:…]` SEO tokens stale; it raises into
          # the rescue in `enqueue_seo_refire/3`, which logs it.
          case KilnCMS.CMS.get_type_definition(
                 record.type_definition_id,
                 context
                 |> Ash.Context.to_opts()
                 |> Keyword.merge(tenant: record.org_id, authorize_with: :error)
               ) do
            {:ok, type_def} -> type_def.name
            {:error, %Ash.Error.Forbidden{} = error} -> raise error
            _ -> nil
          end

        content_type = Map.get(record, :content_type) ->
          to_string(content_type)

        # A link field (R3) re-fires its reference field's type, a group
        # sub-field its group's, an item type or an item's sub-field
        # (#2282) its flexible field's — however deep it nests: its
        # values were moved or purged inside that type's documents.
        parent_id = KilnCMS.CMS.FieldDefinition.parent_id(record) ->
          link_parent_type(parent_id, record.org_id)

        true ->
          nil
      end

    # De-duplicated (#3416): every field delete re-fires its type now, so a
    # field-sync import deleting several fields of one type would otherwise
    # queue each document once per field.
    if type,
      do: KilnCMS.Firing.Sweep.sweep_type(record.org_id, type, Keyword.put(opts, :dedupe, true))
  end

  # The type a nested definition's values live in: walk up to the top-level
  # field that owns them (one hop for a link field or a group's sub-field, up to
  # `2 * max_flexible_depth` for a sub-field of a nested item type), then name
  # its type.
  defp link_parent_type(parent_id, org_id) do
    with %{} = parent <-
           KilnCMS.CMS.Validations.FlexibleField.parent(parent_id, org_id),
         %{} = owner <- KilnCMS.CMS.FlexiblePath.owner(parent, org_id) do
      KilnCMS.CMS.FlexiblePath.type_name(owner, org_id)
    end
  end

  # Any field deleted, retyped (#3416) or made formatted text, flagged or not, at any depth: a
  # top-level field, a group or item-type sub-field, a link field, an item type
  # (#2282). `SyncFieldValues` purges or reshapes the stored values in SQL, but
  # an already-fired artifact kept serving the deleted key, or the value under
  # its old type, until each document fired again for some other reason. The
  # flag-specific destroy arms below predate this and are now covered by it.
  defp destroyed_or_retyped?(changeset) do
    changeset.action_type == :destroy or
      Ash.Changeset.changing_attribute?(changeset, :field_type) or
      KilnCMS.CMS.Changes.SyncFieldValues.converts?(changeset)
  end

  # `names_record` too: a flagged field's value is in the `A` bucket of
  # `search_weighted`, which weights `search_vector` and is the alias and
  # compound legs' prefilter (`KilnCMS.CMS.Content.alias_filter/1`), so a
  # flip is not seen by either until each document is re-indexed.
  defp reindex_search?(changeset, record) do
    Enum.any?([:searchable, :names_record], &Ash.Changeset.changing_attribute?(changeset, &1)) or
      (changeset.action_type == :destroy and
         (Map.get(record, :searchable) == true or Map.get(record, :names_record) == true))
  end

  # A `deliver_plain` flip adds or drops `custom_fields_plain.<name>` on the
  # fired `:json` artifact (`KilnCMS.CMS.PlainFields`), which `/api/content`
  # and `/api/sync` serve verbatim — and deleting a flagged field drops it.
  # A `plain_breaks` flip rewrites the value's whitespace there.
  defp replain?(changeset, record) do
    Ash.Changeset.changing_attribute?(changeset, :deliver_plain) or
      Ash.Changeset.changing_attribute?(changeset, :plain_breaks) or
      (changeset.action_type == :destroy and Map.get(record, :deliver_plain) == true)
  end

  # The same for `deliver_portable` and `custom_fields_portable.<name>`
  # (`KilnCMS.CMS.PortableFields`) — a switch to `format: :plain` included,
  # which clears the flag (`Changes.ClearDeliverPortable`).
  defp reconvert?(changeset, record) do
    Ash.Changeset.changing_attribute?(changeset, :deliver_portable) or
      (changeset.action_type == :destroy and Map.get(record, :deliver_portable) == true)
  end

  # A `localization` change to or from `:fallback` (#2905) adds or drops the
  # values a locale variant inherits for the field, and their
  # `inherited_fields` entry, on its fired artifacts
  # (`KilnCMS.I18n.FieldFallback`) — and deleting a `:fallback` field drops
  # them. Between `:localized` and `:shared` nothing renders differently: a
  # shared value is copied into the variants when the source publishes. Not on
  # create: a new field holds no value anywhere, so there is nothing to inherit.
  #
  # Leaving a mode a newer release wrote (#3890) re-fires too: the artifacts
  # may be the ones that release fired, under a mode nothing here can tell.
  defp refallback?(changeset, record) do
    (changeset.action_type == :update and
       Ash.Changeset.changing_attribute?(changeset, :localization) and
       (:fallback in [
          Ash.Changeset.get_data(changeset, :localization),
          Map.get(record, :localization)
        ] or
          :localization in KilnCMS.CMS.FieldDefinition.unknown_settings(changeset.data))) or
      (changeset.action_type == :destroy and Map.get(record, :localization) == :fallback)
  end

  # A `deliver_llm` flip adds or drops the field's text on the fired `:llm` and
  # `:json_ld` artifacts (`KilnCMS.Firing.AnswerText`, #2282), and deleting a
  # flagged field drops it. The text those artifacts carry is also made of
  # labels, order and which sub-fields count, so for a flagged top-level field
  # a change to its `label` or `position` re-fires too, as does a nested row
  # (sub-field, item type, an item type's sub-field) whose owner chain reaches
  # a flagged field when it is created, deleted, or changes its `label`,
  # `position`, `item_setting` or `field_type`. A nested write on an unflagged
  # owner is no business of the artifacts: it costs one owner read and no sweep.
  @llm_shaping [:label, :position, :item_setting, :field_type]

  defp llm_changed?(changeset, record) do
    cond do
      Ash.Changeset.changing_attribute?(changeset, :deliver_llm) ->
        true

      changeset.action_type == :destroy and Map.get(record, :deliver_llm) == true ->
        true

      KilnCMS.CMS.FieldDefinition.top_level?(record) ->
        Map.get(record, :deliver_llm) == true and
          Enum.any?([:label, :position], &Ash.Changeset.changing_attribute?(changeset, &1))

      true ->
        (changeset.action_type in [:create, :destroy] or
           Enum.any?(@llm_shaping, &Ash.Changeset.changing_attribute?(changeset, &1))) and
          flagged_owner?(record)
    end
  end

  defp flagged_owner?(record) do
    case KilnCMS.CMS.FlexiblePath.owner(record, record.org_id) do
      %{deliver_llm: true} -> true
      _unflagged_or_broken -> false
    end
  end

  # A `schema_org_property` change adds or drops `author` / `contributor` on
  # the fired `:json_ld` artifact (`KilnCMS.Firing.Bylines`, #2044) — and
  # deleting a flagged field drops them.
  defp rebyline?(changeset, record) do
    Ash.Changeset.changing_attribute?(changeset, :schema_org_property) or
      (changeset.action_type == :destroy and not is_nil(Map.get(record, :schema_org_property)))
  end

  # The feed *documents* (#719). `has_published_feed` is the other half of
  # `KilnCMS.Feeds.syndicated?/2`: turning it off stops `/recipes/feed.xml`
  # resolving at once, but the already-built site-wide feed kept listing recipe
  # entries until its TTL — and turning it on left the new type missing from
  # that feed for five minutes, with nothing on either page to explain why.
  #
  # After the transaction, not beside the busts above, for two reasons: a bust
  # that runs before COMMIT can be undone by a concurrent reader re-caching the
  # pre-write answer (see `BustFeedSettings`), and `bust_all_feeds/1` walks the
  # keyspace, which has no business happening with a Postgres transaction open.
  #
  # Through `AfterCommit` because "after the transaction" is not after the
  # commit when the write runs inside an outer one (`Promotion.promote!/2`
  # archives the definition inside its row-move transaction).
  defp bust_feeds(_changeset, {:ok, record} = result) do
    KilnCMS.AfterCommit.run(fn -> KilnCMS.Cache.bust_all_feeds(record.org_id) end)
    result
  end

  defp bust_feeds(_changeset, other), do: other

  # The type registry, sitemap and llms.txt are all per-org (#336): bust the
  # writing type's own site so its editors/delivery see the change at once
  # (another org's cached registry is unaffected). After the commit, for
  # `bust_feeds/2`'s first reason — this used to be an `after_action`, where a
  # registry read between the bust and the COMMIT re-cached the old type set.
  #
  # The head generation too (#2765): a page's feed and calendar `<link>`s and
  # its type's label come from the registry at render time, not from anything
  # on the row, so without it a revalidating client kept a 304 for the old
  # `<head>`. #1208 added this bump (#1079) and #1227 lost it. It fires on every type
  # and field write, which costs each page of the site one 200; those writes
  # are rare.
  defp bust_registry(_changeset, {:ok, record} = result) do
    KilnCMS.AfterCommit.run(fn ->
      KilnCMS.Cache.bust_type_registry(record.org_id)
      KilnCMS.Cache.bust_sitemap(record.org_id)
      KilnCMS.Cache.bust_llms(record.org_id)
      KilnCMS.Cache.bump_head_generation(record.org_id)
    end)

    result
  end

  defp bust_registry(_changeset, other), do: other
end
