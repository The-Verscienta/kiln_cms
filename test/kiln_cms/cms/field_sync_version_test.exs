defmodule KilnCMS.CMS.FieldSyncVersionTest do
  @moduledoc """
  Pins the keys a version-1 field sync document carries (#2656, ADR 0047):
  a field's, a section layout's and a dynamic type's attributes, a field's
  child lists and an owner entry's keys (#2882).

  Every released reader of version 1 (1.9.0 onward) accepts exactly these
  keys and refuses any other as `unknown key(s)`. The lists are read from the
  create actions, so a new attribute on `FieldDefinition`, `FieldSection` or
  `TypeDefinition` changes what an export writes without anyone touching
  `KilnCMS.CMS.FieldSync`. This test is where that change is noticed.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.CMS.FieldSync

  # The keys 1.9.0 shipped. Edit these lists only together with a decision.
  @v1_field_keys ~w(
    allow_custom compute default default_field default_source deliver_plain
    deliver_portable field_type format help_text inverse_label inverse_name
    label localization max_items max_sources min_items multiple name
    names_record on_target_delete option_labels options plain_breaks position
    private required required_when schema_org_property searchable section
    target_type target_types validation visible_when widget width
  )

  # Added since 1.9.0 under ADR 0047's second option: version 1 stays, and a
  # release that predates a key refuses a file carrying it as unknown.
  #   * `step`, `prefix`, `suffix` (#2432): a number's editor options.
  #   * `item_setting` (#2282): a flexible field's per-item setting flag. The
  #     export writes it only when `true`, so a site without flexible fields
  #     exports the same file as before; a file carrying it needs 1.10+.
  #     (`item_types` is a nested list, not a field key.)
  #   * `edit_inline` (#2283): a reference's record card. Written only when
  #     `true`, so a file of a site that never ticks it is unchanged.
  #   * `deliver_llm` (#2282): the `:llm`/`:json_ld` opt-in. Written only when
  #     `true`, so a file of a site that never ticks it is unchanged.
  @added_field_keys ~w(deliver_llm edit_inline item_setting prefix step suffix)

  @v1_section_keys ~w(display initially name)

  @v1_type_keys ~w(
    alias_pattern default_review_after_days description has_excerpt
    has_published_feed icon label name nofollow_default noindex_default
    path_segment plural_label schema_org_type seo_description_pattern
    seo_title_pattern slug_pattern title_template
  )

  # The lists of child rows a field may carry. 1.9.0 shipped `link_fields`
  # and `group_fields`; a reader refuses a field carrying any other as an
  # unknown key.
  #   * `item_types` (#2282): a flexible field's item types. Only a
  #     `:flexible` field carries it, so a site without one exports the same
  #     file as before; a file carrying it needs 1.10+.
  @v1_child_lists ~w(group_fields link_fields)
  @added_child_lists ~w(item_types)

  # The keys of one entry of `"owners"`, all shipped in 1.9.0. A reader
  # matches the ones it knows and ignores any other: a new owner key is
  # dropped by an older build, which still reports the import as a success.
  @v1_owner_keys ~w(definition fields kind sections type)

  test "the document is still version 1" do
    assert FieldSync.version() == 1
  end

  test "a field carries the keys version 1 shipped with" do
    assert_keys(FieldSync.field_keys(), Enum.sort(@v1_field_keys ++ @added_field_keys), "field")
  end

  test "a section layout carries the keys version 1 shipped with" do
    assert_keys(FieldSync.section_keys(), @v1_section_keys, "section")
  end

  test "a dynamic type's definition carries the keys version 1 shipped with" do
    assert_keys(FieldSync.type_keys(), @v1_type_keys, "type definition")
  end

  test "a field's child lists are the ones version 1 shipped with" do
    assert FieldSync.child_list_keys() == Enum.sort(@v1_child_lists ++ @added_child_lists)

    assert_keys(
      FieldSync.child_list_keys(),
      Enum.sort(@v1_child_lists ++ @added_child_lists),
      "child list"
    )
  end

  test "an owner entry carries the keys version 1 shipped with" do
    assert FieldSync.document_owner_keys() == @v1_owner_keys
    assert_keys(FieldSync.document_owner_keys(), @v1_owner_keys, "owner")
  end

  defp assert_keys(actual, pinned, what) do
    added = actual -- pinned
    removed = pinned -- actual

    assert added == [] and removed == [], """
    The #{what} keys of a field sync document changed.
      added:   #{inspect(added)}
      removed: #{inspect(removed)}

    A released Kiln refuses a version-1 file carrying a field, section or
    type-definition key, or a field child list, it does not know, and fills a
    key the file leaves out with the attribute's default. A new owner key
    (beside kind, type, definition, fields, sections) is ignored by older
    builds: they import the file without it and report success, so what the
    key carries is silently lost there. Decide before updating the pinned
    list in #{Path.relative_to_cwd(__ENV__.file)}:

      * leave the attribute out of the document (KilnCMS.CMS.FieldSync drops
        field keys through @owner_keys and section keys through
        @section_owner_keys; a type definition key would need a list of
        its own, since type_keys/0 has none);
      * keep version 1 and accept that older builds refuse new files by the
        unknown key, as docs/field-sync.md describes; or
      * bump the version, with a reader that still accepts every older one
        (FieldSync.parse/1 matches the version exactly today).

    See docs/decisions/0047-the-field-sync-file-stays-version-1-and-a-new-attribute-does-not-bump-it.md.
    """
  end
end
