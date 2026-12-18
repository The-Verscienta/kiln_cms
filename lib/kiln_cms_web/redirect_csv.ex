defmodule KilnCMSWeb.RedirectCSV do
  @moduledoc """
  CSV export and import of a site's redirects (part of #2260), behind
  `GET /editor/redirects/export.csv` (`KilnCMSWeb.RedirectExportController`)
  and the import panel on `/editor/redirects` (`KilnCMSWeb.RedirectLive`).

  ## Shape

      path,locale,target_type,target_slug
      /2019/05/old-post,en,post,new-post

  A redirect points at a **record**, not at a URL, so a row names its target
  the way the page's "Add a manual redirect" form does: the content type and
  the record's slug, looked up in the row's locale, in any workflow state. The
  record's id never appears, so a file written on one environment imports on
  another whose ids differ. The export lists every row, automatic slug-change
  redirects included; a row whose target is gone exports with an empty
  `target_slug`, which an import then reports instead of writing.

  ## Import

  Upsert only, keyed on `(path, locale)` like every other writer of the
  table: a row adds a redirect or repoints an existing one. Nothing is
  deleted, and redirects the file does not list are left alone.

  `plan/3` is the dry run: every row comes back as `:create`, `:update`,
  `:unchanged` or `:error` (with the reason), and nothing is written.
  `import/3` plans again against the site as it is now, then writes each row
  that would change through `CMS.create_redirect/2`, so
  `KilnCMS.CMS.Changes.CheckRedirect` and the resource's policies decide every
  write exactly as they do for the form and the APIs. Each row is its own
  write: a row that fails is reported and the rest still land.

  Every read and write runs as the actor in the site's tenant, so another
  site's redirects are never exported or overwritten. Cells are written under
  `KilnCMSWeb.CSV`'s formula guard, and `KilnCMSWeb.CSV.parse/1` undoes it on
  the way back in.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  require Ash.Query
  require Logger

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.Slugs
  alias KilnCMS.I18n
  alias KilnCMSWeb.CSV

  @header ~w(path locale target_type target_slug)

  # A file is planned and written inside one LiveView event, one upsert per
  # row; past this the event would hold the socket for too long. Split a
  # larger migration into several files.
  @max_rows 2_000

  # An export past this answers 413 rather than holding the whole table in
  # memory at once.
  @max_export 100_000

  # Target lookups by id or slug, in batches, so a large file or table never
  # builds one unbounded `IN` list.
  @batch 1_000

  @type row :: %{
          row: pos_integer(),
          path: String.t(),
          locale: String.t(),
          target_type: String.t(),
          target_slug: String.t(),
          target_id: Ash.UUID.t() | nil,
          status: :create | :update | :unchanged | :error,
          error: String.t() | nil
        }

  @typedoc "A parsed file: numbered rows of cells, and the header's column order."
  @type parsed :: {[{pos_integer(), [String.t()]}], [String.t()]}

  @doc "The CSV header, in column order."
  @spec header() :: [String.t()]
  def header, do: @header

  @doc "The most data rows one import file may hold."
  @spec max_rows() :: pos_integer()
  def max_rows, do: @max_rows

  @doc "The most redirects one export writes; past it the export is refused."
  @spec max_export() :: pos_integer()
  def max_export, do: @max_export

  # --- export ------------------------------------------------------------------

  @doc """
  The site's redirects as CSV lines (header first), sorted by path then
  locale so two exports of the same table diff cleanly.

  `{:error, :too_many}` when the site holds more than `max_export/0` rows,
  `{:error, :unavailable}` when a read fails (logged).
  """
  @spec export(term(), term()) ::
          {:ok, [String.t()]} | {:error, :too_many} | {:error, :unavailable}
  def export(actor, org) do
    do_export(actor: actor, tenant: org)
  rescue
    error in [
      Ash.Error.Invalid,
      Ash.Error.Unknown,
      Ash.Error.Framework,
      DBConnection.ConnectionError
    ] ->
      Logger.warning("redirect export failed: " <> Exception.message(error))
      {:error, :unavailable}
  end

  defp do_export(opts) do
    redirects =
      CMS.list_redirects!(
        Keyword.put(opts, :query,
          sort: [path: :asc, locale: :asc],
          limit: @max_export + 1
        )
      )

    if length(redirects) > @max_export do
      {:error, :too_many}
    else
      slugs = target_slugs(redirects, opts)

      lines =
        Enum.map(redirects, fn redirect ->
          CSV.line([
            redirect.path,
            redirect.locale,
            redirect.target_type,
            Map.get(slugs, {redirect.target_type, redirect.target_id})
          ])
        end)

      {:ok, [CSV.line(@header) | lines]}
    end
  end

  # `{type, id} => slug` for every target that still exists. Admin-read, so
  # drafts and trashed-but-present records keep their slug.
  defp target_slugs(redirects, opts) do
    redirects
    |> Enum.group_by(& &1.target_type, & &1.target_id)
    |> Enum.flat_map(fn {type, ids} ->
      case ContentTypes.get(type, opts[:tenant]) do
        nil ->
          []

        ct ->
          ids
          |> Enum.uniq()
          |> Enum.chunk_every(@batch)
          |> Enum.flat_map(&read_by_ids(ct, &1, opts))
          |> Enum.map(&{{type, &1.id}, &1.slug})
      end
    end)
    |> Map.new()
  end

  defp read_by_ids(ct, ids, opts) do
    ct
    |> storage_query()
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.select([:id, :slug])
    |> Ash.read!(opts)
  end

  # --- import ------------------------------------------------------------------

  @doc """
  Read an uploaded file into numbered rows of cells, keyed by column name.

  The header must name exactly the four columns, in any order. Row numbers
  count the header as row 1, as a spreadsheet does. Rows with every cell blank
  are skipped. Errors here are about the whole file and stop the import before
  any row is looked at.
  """
  @spec parse(String.t()) :: {:ok, parsed()} | {:error, String.t()}
  def parse(text) when is_binary(text) do
    with {:ok, rows} <- decode(text),
         [header | data] <- rows,
         {:ok, columns} <- check_header(header) do
      data =
        data
        |> Enum.with_index(2)
        |> Enum.reject(fn {cells, _row} -> Enum.all?(cells, &(String.trim(&1) == "")) end)
        |> Enum.map(fn {cells, row} -> {row, cells} end)

      cond do
        data == [] -> {:error, gettext("The file has a header but no redirects.")}
        length(data) > @max_rows -> {:error, too_many_rows()}
        true -> {:ok, {data, columns}}
      end
    else
      [] -> {:error, gettext("The file is empty.")}
      {:error, message} -> {:error, message}
    end
  end

  defp too_many_rows do
    gettext("The file has more than %{max} redirects. Split it into smaller files.",
      max: @max_rows
    )
  end

  defp decode(text) do
    if String.valid?(text) do
      {:ok, CSV.parse(text)}
    else
      {:error, gettext("The file is not UTF-8 text. Save it as CSV (UTF-8) and try again.")}
    end
  rescue
    ArgumentError ->
      {:error, gettext("The file is not valid CSV: a quoted cell is never closed.")}
  end

  defp check_header(header) do
    columns = Enum.map(header, &(&1 |> String.trim() |> String.downcase()))

    if Enum.sort(columns) == Enum.sort(@header) do
      {:ok, columns}
    else
      {:error,
       gettext("The first row must name the columns %{columns}.",
         columns: Enum.join(@header, ", ")
       )}
    end
  end

  @doc """
  The dry run: what importing `rows` (from `parse/1`) would do to the site
  now. Writes nothing.
  """
  @spec plan(parsed(), term(), term()) :: [row()]
  def plan({rows, columns}, actor, org) do
    opts = [actor: actor, tenant: org]

    rows
    |> Enum.map(&check_row(&1, columns, org))
    |> resolve_targets(opts)
    |> flag_duplicates()
    |> compare_existing(opts)
  end

  @doc """
  Plan `rows` again and write every row that would add or repoint a redirect.
  Returns the rows with their final status: a write the resource refused
  becomes `:error` with its reason.
  """
  @spec import(parsed(), term(), term()) :: [row()]
  def import(parsed, actor, org) do
    parsed
    |> plan(actor, org)
    |> Enum.map(&write(&1, actor, org))
  end

  @doc "How many rows have each status."
  @spec counts([row()]) :: %{atom() => non_neg_integer()}
  def counts(rows) do
    Map.merge(
      %{create: 0, update: 0, unchanged: 0, error: 0},
      Enum.frequencies_by(rows, & &1.status)
    )
  end

  defp write(%{status: status} = row, actor, org) when status in [:create, :update] do
    params = %{
      path: row.path,
      locale: row.locale,
      target_type: row.target_type,
      target_id: row.target_id
    }

    case CMS.create_redirect(params, actor: actor, tenant: org) do
      {:ok, _redirect} -> row
      {:error, error} -> error(row, write_error(error))
    end
  end

  defp write(row, _actor, _org), do: row

  defp write_error(error) do
    case Ash.Error.to_error_class(error) do
      %Ash.Error.Forbidden{} -> gettext("You don't have permission to add redirects.")
      class -> class.errors |> Enum.map_join("; ", &describe/1)
    end
  end

  defp describe(%{field: field} = error) when not is_nil(field),
    do: "#{field} #{message(error)}"

  defp describe(error), do: message(error)

  defp message(%{message: message, vars: vars}) when is_binary(message) do
    Enum.reduce(vars || [], message, fn {key, value}, acc ->
      String.replace(acc, "%{#{key}}", to_string(value))
    end)
  end

  defp message(error), do: Exception.message(error)

  # One row's cells, checked on their own: column count, path shape, locale,
  # target type. Target lookups are batched afterwards.
  defp check_row({row_number, cells}, columns, org) do
    row = %{
      row: row_number,
      path: "",
      locale: "",
      target_type: "",
      target_slug: "",
      target_id: nil,
      ct: nil,
      status: :create,
      error: nil
    }

    if length(cells) != length(columns) do
      error(
        row,
        gettext("Expected %{expected} cells, found %{found}.",
          expected: length(columns),
          found: length(cells)
        )
      )
    else
      values = columns |> Enum.zip(Enum.map(cells, &String.trim/1)) |> Map.new()
      locale = if values["locale"] == "", do: I18n.default_locale(), else: values["locale"]

      row
      |> Map.merge(%{
        path: normalize_path(values["path"]),
        locale: locale,
        target_type: values["target_type"],
        target_slug: values["target_slug"]
      })
      |> check_path()
      |> check_locale()
      |> check_type(org)
    end
  end

  # The same normalization `CheckRedirect` applies on write, so a row's status
  # (new or existing) is judged on the path that will actually be stored.
  defp normalize_path("/" <> _ = path) do
    case String.trim_trailing(path, "/") do
      "" -> "/"
      trimmed -> trimmed
    end
  end

  defp normalize_path(path), do: path

  defp check_path(%{path: ""} = row), do: error(row, gettext("The path is empty."))
  defp check_path(%{path: "/"} = row), do: error(row, gettext("The path can't be the site root."))

  defp check_path(%{path: "/" <> rest} = row) do
    cond do
      String.contains?(rest, ["?", "#"]) ->
        error(row, gettext("The path can't carry a query string or fragment."))

      String.length(row.path) > KilnCMS.Limits.url() ->
        error(row, gettext("The path is too long."))

      true ->
        row
    end
  end

  defp check_path(row), do: error(row, gettext("The path must start with /."))

  defp check_locale(%{status: :error} = row), do: row

  defp check_locale(row) do
    if I18n.supported?(row.locale),
      do: row,
      else: error(row, gettext("“%{locale}” is not a locale of this site.", locale: row.locale))
  end

  defp check_type(%{status: :error} = row, _org), do: row

  defp check_type(%{target_type: ""} = row, _org),
    do: error(row, gettext("The target type is empty."))

  defp check_type(%{target_slug: ""} = row, _org),
    do: error(row, gettext("The target slug is empty."))

  defp check_type(row, org) do
    case ContentTypes.get(row.target_type, org) do
      nil ->
        error(
          row,
          gettext("“%{type}” is not a content type of this site.", type: row.target_type)
        )

      ct ->
        %{row | ct: ct, target_type: to_string(ct.type)}
    end
  end

  # One read per content type (in batches) for every slug the file names,
  # then each row picks its record by slug and locale, as the form does.
  defp resolve_targets(rows, opts) do
    found =
      rows
      |> Enum.filter(&(&1.status != :error))
      |> Enum.group_by(& &1.ct, & &1.target_slug)
      |> Enum.flat_map(fn {ct, slugs} ->
        slugs
        |> Enum.uniq()
        |> Enum.chunk_every(@batch)
        |> Enum.flat_map(&read_by_slugs(ct, &1, opts))
        |> Enum.map(&{{to_string(ct.type), &1.slug, &1.locale}, {ct, &1}})
      end)
      |> Map.new()

    Enum.map(rows, &pick_target(&1, found))
  end

  defp pick_target(%{status: :error} = row, _found), do: row

  defp pick_target(row, found) do
    case Map.get(found, {row.target_type, row.target_slug, row.locale}) do
      nil ->
        error(
          row,
          gettext("No %{type} with the slug “%{slug}” in locale %{locale}.",
            type: row.target_type,
            slug: row.target_slug,
            locale: row.locale
          )
        )

      {ct, record} ->
        if Slugs.public_path_for(ct, record) == row.path,
          do: error(row, gettext("That path is already the target's own URL.")),
          else: %{row | target_id: record.id}
    end
  end

  # Any workflow state, like the form: a redirect at a draft starts resolving
  # once it publishes. Read as the admin, in the site's tenant.
  defp read_by_slugs(ct, slugs, opts) do
    ct
    |> storage_query()
    |> Ash.Query.filter(slug in ^slugs)
    |> Ash.Query.select([:id, :slug, :locale, :path_alias])
    |> Ash.read!(opts)
  end

  defp storage_query(ct) do
    query = Ash.Query.new(Slugs.storage_resource(ct))

    case ct do
      %{source: :dynamic, definition: definition} ->
        Ash.Query.filter(query, type_definition_id == ^definition.id)

      _compiled ->
        query
    end
  end

  # Two rows for one (path, locale) would both upsert the same redirect, the
  # later silently winning. The first stands; the rest say which row they clash
  # with.
  defp flag_duplicates(rows) do
    {rows, _seen} =
      Enum.map_reduce(rows, %{}, fn
        %{status: :error} = row, seen ->
          {row, seen}

        row, seen ->
          key = {row.path, row.locale}

          case seen do
            %{^key => first} ->
              {error(row, gettext("Same path and locale as row %{row}.", row: first)), seen}

            _ ->
              {row, Map.put(seen, key, row.row)}
          end
      end)

    rows
  end

  # New, repointed or already in place, against the site's own rows for the
  # paths the file names.
  defp compare_existing(rows, opts) do
    paths = for %{status: status, path: path} <- rows, status != :error, uniq: true, do: path

    existing =
      paths
      |> Enum.chunk_every(@batch)
      |> Enum.flat_map(fn chunk ->
        CMS.list_redirects!(Keyword.put(opts, :query, filter: [path: [in: chunk]]))
      end)
      |> Map.new(&{{&1.path, &1.locale}, {&1.target_type, &1.target_id}})

    Enum.map(rows, fn
      %{status: :error} = row ->
        Map.delete(row, :ct)

      row ->
        status =
          case Map.get(existing, {row.path, row.locale}) do
            nil -> :create
            {type, id} when type == row.target_type and id == row.target_id -> :unchanged
            _other -> :update
          end

        row |> Map.delete(:ct) |> Map.put(:status, status)
    end)
  end

  defp error(row, message), do: %{row | status: :error, error: message}
end
