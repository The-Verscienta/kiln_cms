defmodule KilnCMS.Seo.Bulk do
  @moduledoc """
  The SEO bulk editor's data side (#2259, `/editor/seo`): one content type's
  documents a page at a time, filtered by locale, status and SEO problem, and
  saved row by row through the same writes the content editor's Save makes.

  ## Saving is the editor's Save, per row

  `save/4` writes a draft (or in-review) document through the type's `:update`
  and a **published** one into its working copy (`:save_working_copy`'s
  `fields`), exactly as `KilnCMSWeb.ContentEditorLive` does: the SEO title,
  description, keywords and social image are *held* fields
  (`KilnCMS.CMS.WorkingCopy`), so a bulk edit of a live page changes nothing
  readers see until someone presses **Publish changes** in the editor. Both
  paths run the actor's policies (`editable_types` included), the
  `optimistic_lock` on `lock_version`, field grants
  (`Changes.EnforceFieldGrants`, which the working-copy save reaches through
  `Changes.StageWorkingFields`' `:update` probe) and the version history. A
  struct older than the row comes back `{:error, :stale}` — never a silent
  overwrite.

  ## The values a row shows and a filter judges

  Both read the editor's view of the document: on a live page with a pending
  working copy, the held value when the copy holds that field
  (`WorkingCopy.view/1`), otherwise the column. The issue filters run in SQL on
  that same effective value, so a page of results is a page of matches however
  many documents the type has.

  The bounds are the SEO panel's own — `KilnCMS.Seo.title_max/0`,
  `description_max/0` and `KilnCMS.Seo.Checks.Meta`'s minimums — and a row's
  findings come from `KilnCMS.Seo.Analyzer`, run over the row's fields with an
  empty body: the checks on these four fields need no body, and loading and
  walking fifty block trees per page would.
  """

  import Ash.Expr

  alias Kiln.Advisory.Body
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.I18n.FieldLocalization
  alias KilnCMS.Seo.Analyzer
  alias KilnCMS.Seo.Checks.Meta

  @fields ~w(seo_title seo_description seo_keywords seo_image)
  @field_atoms Enum.map(@fields, &String.to_atom/1)

  @issues ~w(title_missing title_short title_long description_missing description_short
             description_long keyphrase_missing image_missing)

  @states ~w(draft in_review published archived)

  @page_size 50

  @type field :: String.t()
  @type values :: %{field() => String.t()}
  @type filters :: %{
          optional(:locale) => String.t() | nil,
          optional(:state) => String.t() | nil,
          optional(:issue) => String.t() | nil
        }

  @doc "The fields the bulk editor edits, as their attribute names (strings)."
  @spec fields() :: [field()]
  def fields, do: @fields

  @doc "The issue filters `list_page/4` understands."
  @spec issues() :: [String.t()]
  def issues, do: @issues

  @doc "The workflow states the status filter offers."
  @spec states() :: [String.t()]
  def states, do: @states

  @doc "Rows per page."
  @spec page_size() :: pos_integer()
  def page_size, do: @page_size

  @doc """
  One page of `descriptor`'s documents matching `filters`, read **as the
  actor** through the type's primary read (its policies decide what is
  listed), newest edit first.

  `page_opts` are keyset options (`after:` / `before:` a row's
  `__metadata__.keyset`); `opts` takes `:actor` and `:tenant`. Returns the
  `Ash.Page.Keyset`.
  """
  @spec list_page(map(), filters(), keyword(), keyword()) :: Ash.Page.Keyset.t()
  def list_page(descriptor, filters, page_opts, opts) do
    ContentTypes.list!(descriptor,
      actor: Keyword.fetch!(opts, :actor),
      tenant: Keyword.fetch!(opts, :tenant),
      query: query(filters),
      page: Keyword.merge([limit: @page_size], page_opts)
    )
  end

  # Every `:filter` entry is ANDed by `Ash.Query.build/2` (`ContentTypes`
  # prepends a dynamic type's own `type_definition_id` filter the same way).
  defp query(filters) do
    [sort: [updated_at: :desc, id: :desc]] ++
      Enum.map(
        locale_filter(filters) ++ state_filter(filters) ++ issue_filter(filters),
        &{:filter, &1}
      )
  end

  defp locale_filter(%{locale: locale}) when is_binary(locale) and locale != "",
    do: [expr(locale == ^locale)]

  defp locale_filter(_filters), do: []

  # Matched against the fixed list, never `String.to_atom/1` on client input.
  defp state_filter(%{state: state}) when state in @states do
    state = String.to_existing_atom(state)
    [expr(state == ^state)]
  end

  defp state_filter(_filters), do: []

  defp issue_filter(%{issue: issue}) when issue in @issues, do: [issue_expr(issue)]
  defp issue_filter(_filters), do: []

  defp issue_expr("title_missing"), do: expr(^length_expr(:seo_title) == 0)

  defp issue_expr("title_short"),
    do: expr(^length_expr(:seo_title) > 0 and ^length_expr(:seo_title) < ^Meta.title_min())

  defp issue_expr("title_long"),
    do: expr(^length_expr(:seo_title) > ^KilnCMS.Seo.title_max())

  defp issue_expr("description_missing"), do: expr(^length_expr(:seo_description) == 0)

  defp issue_expr("description_short") do
    expr(
      ^length_expr(:seo_description) > 0 and
        ^length_expr(:seo_description) < ^Meta.description_min()
    )
  end

  defp issue_expr("description_long"),
    do: expr(^length_expr(:seo_description) > ^KilnCMS.Seo.description_max())

  # The focus keyphrase is the first comma-separated entry
  # (`KilnCMS.Slug.focus_keyphrase/1`), which is what `Checks.Keyphrase`
  # judges: `", kiln glaze"` has none.
  defp issue_expr("keyphrase_missing"), do: expr(^length_expr(:focus_keyphrase) == 0)
  defp issue_expr("image_missing"), do: expr(^length_expr(:seo_image) == 0)

  # The trimmed length of the value the editor shows for `field` (trimmed of
  # all whitespace, as `Kiln.Advisory.Context` trims, not only spaces): the working
  # copy's when the row has one that holds the key (a key held as cleared is
  # JSON `null`, which `->>` reads as NULL and so as empty), the column
  # otherwise. `jsonb_exists/2` rather than the `?` operator, which `fragment`
  # would take for a placeholder. One clause per field because a fragment's SQL
  # must be a literal; the key names are this module's own, never input.
  defp length_expr(:seo_title) do
    expr(
      fragment(
        "char_length(regexp_replace(coalesce(CASE WHEN ? IS NOT NULL AND jsonb_exists(?, 'seo_title') THEN (? ->> 'seo_title') ELSE ? END, ''), '^\\s+|\\s+$', '', 'g'))",
        working_copy_at,
        working_fields,
        working_fields,
        seo_title
      )
    )
  end

  defp length_expr(:seo_description) do
    expr(
      fragment(
        "char_length(regexp_replace(coalesce(CASE WHEN ? IS NOT NULL AND jsonb_exists(?, 'seo_description') THEN (? ->> 'seo_description') ELSE ? END, ''), '^\\s+|\\s+$', '', 'g'))",
        working_copy_at,
        working_fields,
        working_fields,
        seo_description
      )
    )
  end

  defp length_expr(:focus_keyphrase) do
    expr(
      fragment(
        "char_length(regexp_replace(split_part(coalesce(CASE WHEN ? IS NOT NULL AND jsonb_exists(?, 'seo_keywords') THEN (? ->> 'seo_keywords') ELSE ? END, ''), ',', 1), '^\\s+|\\s+$', '', 'g'))",
        working_copy_at,
        working_fields,
        working_fields,
        seo_keywords
      )
    )
  end

  defp length_expr(:seo_image) do
    expr(
      fragment(
        "char_length(regexp_replace(coalesce(CASE WHEN ? IS NOT NULL AND jsonb_exists(?, 'seo_image') THEN (? ->> 'seo_image') ELSE ? END, ''), '^\\s+|\\s+$', '', 'g'))",
        working_copy_at,
        working_fields,
        working_fields,
        seo_image
      )
    )
  end

  @doc """
  The four fields as the editor shows them for `record` (its working copy's
  values on a live page with pending changes), as strings, `""` for unset.
  """
  @spec values(struct()) :: values()
  def values(record) do
    view = WorkingCopy.view(record)
    Map.new(@field_atoms, &{Atom.to_string(&1), string(Map.get(view, &1))})
  end

  @doc """
  The title the analysis compares the SEO title with: the editor's view of it.
  """
  @spec title(struct()) :: String.t()
  def title(record), do: record |> WorkingCopy.view() |> Map.get(:title) |> string()

  @doc """
  The SEO panel's findings on the four bulk fields for `values` (as
  `values/1` returns them), with `title` and `locale` for the checks that
  compare against them. `KilnCMS.Seo.Analyzer` over an empty body; findings on
  anything else (the slug, the body) are the editor's panel's to show.
  """
  @spec findings(values(), String.t(), String.t() | nil) :: [map()]
  def findings(values, title, locale) do
    fields =
      values
      |> Map.take(@fields)
      |> Map.new(fn {key, value} -> {String.to_existing_atom(key), value} end)
      |> Map.merge(%{title: title, locale: locale})

    fields
    |> Analyzer.analyze(%Body{})
    |> Map.get(:findings, [])
    |> Enum.filter(&(Map.get(&1, :field) in @field_atoms))
  end

  @doc """
  The bulk fields `record` holds read-only because it is a **translation** and
  its type shares them across locales (#1860): the source variant owns them,
  `Validations.SharedFieldsReadOnly` refuses a value the next sync would
  overwrite, and the editor shows them locked (`ContentEditor.Localization`).
  """
  @spec shared_fields(struct()) :: [field()]
  def shared_fields(record) do
    if FieldLocalization.source?(record) do
      []
    else
      shared = FieldLocalization.attributes(record).shared
      Enum.filter(@fields, &(String.to_existing_atom(&1) in shared))
    end
  end

  @doc """
  Which of the four fields `actor` may change on `descriptor`'s documents in
  `org`: all of them, unless the actor is an effective **editor** whose
  `field_grants` names the type — the rule `Changes.EnforceFieldGrants`
  applies on the write, which is what decides. Admins are exempt, as there.
  For what the screen offers, never instead of the write's own check.
  """
  @spec writable_fields(map() | nil, term(), map()) :: [field()]
  def writable_fields(actor, org, descriptor) do
    if Scoping.effective_tier(actor, org) == :editor do
      case Scoping.field_grant(actor, org, grant_type_name(descriptor)) do
        nil -> @fields
        allowed -> Enum.filter(@fields, &(&1 in allowed))
      end
    else
      @fields
    end
  end

  # The key `field_grants` uses for a type: a dynamic type's own name (every
  # dynamic type shares `Entry`, #927), a compiled type's content-type name.
  defp grant_type_name(%{source: :dynamic, type: name}), do: name
  defp grant_type_name(%{resource: resource}), do: ContentTypes.type_name(resource)

  @typedoc """
  What a row remembers of the document it shows: enough to find it again and
  to tell whether it moved on (`snapshot/1`). Not the record, which carries
  both block trees.
  """
  @type snapshot :: %{
          id: Ash.UUID.t(),
          lock_version: integer(),
          state: atom(),
          working_copy_at: DateTime.t() | nil
        }

  @doc "The `t:snapshot/0` of `record`."
  @spec snapshot(struct()) :: snapshot()
  def snapshot(record), do: Map.take(record, [:id, :lock_version, :state, :working_copy_at])

  @doc """
  Save `changes` (field name → new value, only the fields that changed) on the
  document `loaded` was taken from, as the content editor's Save would:
  `:update` for a document that is not live, the working copy for a published
  one.

  The document is read again as the actor first, and refused as stale unless
  its `lock_version`, `state` and working copy are still the ones `loaded`
  saw. The lock alone cannot say that: a workflow transition (`:publish`,
  `:unpublish`, …) keeps `lock_version`, so a draft published since the page
  loaded would otherwise be written live through `:update`, and a stale
  working copy would be restaged from values that were folded away. The
  `:update` is pinned to the same `{lock_version, state}` in its own
  transaction (`Changes.CheckExpectedVersion`), and both writes carry the
  optimistic lock against the row just read.

  Returns `{:ok, record, :saved | :held}` (`:held`: in the working copy,
  waiting for **Publish changes**), `{:error, :stale}`, `{:error, :forbidden}`
  when a policy refused the write or the read, `{:error, :gone}` when the
  document is no longer there for the actor, or `{:error, errors}` with the
  write's validation errors (exceptions; the caller words them). Keys outside
  `fields/0` are dropped, so a forged event cannot widen the write.
  """
  @spec save(map(), snapshot() | struct(), map(), keyword()) ::
          {:ok, struct(), :saved | :held}
          | {:error, :stale | :forbidden | :gone | [Exception.t()]}
  def save(descriptor, loaded, changes, opts) do
    changes = Map.take(changes, @fields)
    actor = Keyword.fetch!(opts, :actor)
    tenant = Keyword.fetch!(opts, :tenant)

    case reload(descriptor, loaded.id, actor: actor, tenant: tenant) do
      {:ok, current} ->
        if snapshot(current) == snapshot(loaded),
          do: write(descriptor, current, changes, actor),
          else: {:error, :stale}

      {:error, error} ->
        {:error, read_error(error)}
    end
  end

  defp write(descriptor, %{state: :published} = record, changes, actor) do
    descriptor
    |> ContentTypes.save_working_copy(record, %{fields: changes},
      actor: actor,
      tenant: record.org_id
    )
    |> result(:held)
  end

  defp write(descriptor, record, changes, actor) do
    descriptor
    |> ContentTypes.update(record, changes,
      actor: actor,
      tenant: record.org_id,
      context: %{kiln_if_match: [{record.lock_version, to_string(record.state)}]}
    )
    |> result(:saved)
  end

  defp result({:ok, record}, how), do: {:ok, record, how}
  defp result({:error, error}, _how), do: {:error, classify(error)}

  defp classify(error) do
    errors = flatten(error)

    cond do
      Enum.any?(errors, &stale?/1) -> :stale
      Enum.any?(errors, &match?(%Ash.Error.Forbidden.Policy{}, &1)) -> :forbidden
      match?(%Ash.Error.Forbidden{}, error) -> :forbidden
      true -> errors
    end
  end

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%KilnCMS.CMS.Errors.PreconditionFailed{}), do: true
  defp stale?(_error), do: false

  defp read_error(error) do
    errors = flatten(error)

    if Enum.any?(errors, &match?(%Ash.Error.Forbidden.Policy{}, &1)) or
         match?(%Ash.Error.Forbidden{}, error),
       do: :forbidden,
       else: :gone
  end

  defp flatten(%{errors: errors}) when is_list(errors), do: Enum.flat_map(errors, &flatten/1)
  defp flatten(error), do: [error]

  @doc """
  Re-read one document of `descriptor` by id as the actor — what a row is
  rebuilt from after a conflict, and what an AI suggestion is drafted from.
  """
  @spec reload(map(), Ash.UUID.t(), keyword()) :: {:ok, struct()} | {:error, term()}
  def reload(descriptor, id, opts) do
    ContentTypes.get_record(descriptor, id,
      actor: Keyword.fetch!(opts, :actor),
      tenant: Keyword.fetch!(opts, :tenant)
    )
  end

  defp string(value) when is_binary(value), do: value
  defp string(_value), do: ""
end
