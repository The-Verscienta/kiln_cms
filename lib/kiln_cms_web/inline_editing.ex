defmodule KilnCMSWeb.InlineEditing do
  @moduledoc """
  Shared inline block-editing engine for the front-end editing surfaces:
  `KilnCMSWeb.InContextEditLive` (Kiln's own rendered page, #354) and
  `KilnCMSWeb.PresentationLive` (an external front end in an iframe, #355).

  Both hold the document's **full** block list as `BlockUnion` input maps
  (`block_inputs/1`) so a single-field edit rewrites only that field of one block
  and every sibling round-trips byte-for-byte — a partial form-params merge would
  drop blocks. `write/4` persists that working set through the same Ash actions
  (`:update` explicit save / `:autosave` debounced draft), so policies (#332) and
  PaperTrail versioning are native, and optimistic-lock conflicts surface as
  `:conflict` rather than clobbering a concurrent edit.
  """

  alias KilnCMS.CMS.TypedBlocks
  alias KilnCMSWeb.AccessHold

  # The block types with a single inline-editable field, mapped to `{field,
  # mode}` (mode drives the client editor: plain text vs rich text).
  @inline_fields %{
    "heading" => {"text", :text},
    "quote" => {"text", :text},
    "rich_text" => {"body", :html}
  }

  @doc "The inline-editable block types → `{field, mode}`."
  @spec inline_fields() :: %{String.t() => {String.t(), :text | :html}}
  def inline_fields, do: @inline_fields

  @doc "The document's typed blocks as `BlockUnion` input maps (the save working set)."
  @spec block_inputs([struct()]) :: [map()]
  def block_inputs(typed), do: Enum.map(typed, &TypedBlocks.input_map/1)

  @doc """
  Flatten typed blocks to render descriptors `%{id, index, type, field, mode,
  value, struct}`, keeping each block's absolute position. `field`/`mode` are nil
  for read-only block types.
  """
  @spec editable_blocks([struct()]) :: [map()]
  def editable_blocks(typed) do
    typed
    |> Enum.with_index()
    |> Enum.map(fn {block, index} ->
      type = to_string(block._type)
      {field, mode} = Map.get(@inline_fields, type, {nil, nil})

      %{
        id: block.id,
        index: index,
        type: type,
        field: field,
        mode: mode,
        value: inline_value(block, field),
        struct: block
      }
    end)
  end

  @doc "The current text/HTML for an inline field; `\"\"` when unset, nil for read-only."
  @spec inline_value(struct(), String.t() | nil) :: String.t() | nil
  def inline_value(_block, nil), do: nil

  # Rich text seeds the editor with HTML: canonical Portable Text rendered, or
  # legacy_html for un-migrated blocks. Writes flow back to `body` (the pushed
  # TipTap JSON is converted by the block cast).
  def inline_value(block, "body") do
    case Map.get(block, :body) do
      [_ | _] = body -> KilnCMS.Blocks.PortableText.to_html(body)
      _ -> Map.get(block, :legacy_html) || ""
    end
  end

  def inline_value(block, field), do: Map.get(block, String.to_existing_atom(field)) || ""

  @doc """
  `inline_value/2` read from a working-set input map (`block_inputs/1`, as
  `put_block_field/4` left it) instead of the typed block: what a region
  reopened over an unsaved edit has to draw (#3376). Rich text comes back as
  HTML, from the Portable Text body or the `legacy_html` fallback.
  """
  @spec input_value(map(), String.t()) :: String.t()
  def input_value(input, "body") do
    case Map.get(input, "body") do
      [_ | _] = body -> KilnCMS.Blocks.PortableText.to_html(body)
      _ -> Map.get(input, "legacy_html") || ""
    end
  end

  def input_value(input, field), do: Map.get(input, field) || ""

  @doc "Set `field` of the block at `index` in the working set."
  @spec put_block_field([map()], non_neg_integer(), String.t(), term()) :: [map()]
  def put_block_field(block_inputs, index, "body", value) do
    # Compatibility shim: a pre-round-trip client (stale tab across a deploy)
    # pushes rich text as an HTML string. It becomes Portable Text when that is
    # faithful; only HTML that would not survive the conversion goes to the
    # `legacy_html` fallback (kept at 1.0, #1543) — never letting the body cast degrade
    # it to [] and drop the edit.
    if is_binary(value) and String.starts_with?(String.trim_leading(value), "<") do
      put_html(block_inputs, index, value)
    else
      # Normalize to Portable Text here: an existing block (id set) goes
      # through the embedded-resource update cast, where body must already
      # be the {:array, :map} shape. Clear legacy_html — body is now the
      # single source of truth for this block.
      body = KilnCMS.Blocks.PortableText.from_tiptap(value)

      List.update_at(
        block_inputs,
        index,
        &(&1 |> Map.put("body", body) |> Map.put("legacy_html", nil))
      )
    end
  end

  def put_block_field(block_inputs, index, field, value) do
    List.update_at(block_inputs, index, &Map.put(&1, field, value))
  end

  defp put_html(block_inputs, index, html) do
    update =
      case KilnCMS.Blocks.PortableText.from_html_faithful(html) do
        {:ok, body} -> &(&1 |> Map.put("body", body) |> Map.put("legacy_html", nil))
        {:error, _reason} -> &(&1 |> Map.put("legacy_html", html) |> Map.delete("body"))
      end

    List.update_at(block_inputs, index, update)
  end

  @doc "Stable-id region element id, keyed by `version` so a save remounts it."
  @spec region_id(map(), non_neg_integer()) :: String.t()
  def region_id(block, version), do: "region-#{block.id}-v#{version}"

  @doc """
  Persist `block_inputs` through the `action` (`:update` / `:autosave`) as `actor`.
  Returns `{:ok, record}`, `:conflict` (optimistic-lock/StaleRecord — reload
  before saving), or `{:error, error}`.
  """
  @spec write(struct(), :update | :autosave, [map()], term()) ::
          {:ok, struct()} | :conflict | {:error, term()}
  def write(record, action, block_inputs, actor) do
    write_changes(record, action, %{blocks: block_inputs}, actor)
  end

  @doc """
  Like `write/4` but persists an arbitrary `changes` map (e.g. blocks **and**
  document scalars such as `title`) — the Presentation console (#355) edits both.
  """
  @spec write_changes(struct(), :update | :autosave, map(), term()) ::
          {:ok, struct()} | :conflict | {:error, term()}
  def write_changes(record, action, changes, actor) when is_map(changes) do
    record
    # Scope the update to the record's own org (epic #336); `org_id` is
    # writable? false, so the tenant is the only way to keep the write in the
    # right site. Covers both the in-context editor and the Presentation console.
    |> Ash.Changeset.for_update(action, changes, actor: actor, tenant: record.org_id)
    # So that a page that can't read the person's access next knows of the write.
    |> AccessHold.note_stored(changes)
    |> Ash.update()
    |> case do
      {:ok, updated} ->
        {:ok, updated}

      {:error, error} ->
        if stale_conflict?(error),
          do: :conflict,
          else: {:error, AccessHold.raise_unreadable(error)}
    end
  end

  @doc "True when a failed update was rejected by the optimistic lock (not validation)."
  @spec stale_conflict?(term()) :: boolean()
  def stale_conflict?(%Ash.Error.Changes.StaleRecord{}), do: true

  def stale_conflict?(%{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &stale_conflict?/1)

  def stale_conflict?(_other), do: false

  @doc """
  True when a read by id found nothing: the record was moved to the trash or
  purged while an editor had it open (#2332). A write such an editor tries is
  refused as stale (`stale_conflict?/1`), so the editors read the record again
  and ask this to tell the two apart.
  """
  @spec not_found?(term()) :: boolean()
  def not_found?(%Ash.Error.Query.NotFound{}), do: true

  def not_found?(%{errors: [_ | _] = errors}),
    do: Enum.all?(errors, &not_found?/1)

  def not_found?(_other), do: false
end
