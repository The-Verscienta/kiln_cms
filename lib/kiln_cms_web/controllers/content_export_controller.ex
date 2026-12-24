defmodule KilnCMSWeb.ContentExportController do
  @moduledoc """
  The content list as a download (#2293) — `GET /editor/content/export.csv`
  and `…/export.json`.

  Takes the same params as `/editor` (`type`, `status`, `q`, `cf`, `sort`, …),
  checks them with the list's own `Filters.parse/2` against the types the
  actor can author (`ListScope`), and exports those rows. A selection is
  `ids=<uuid>,<uuid>` (at most 100): the filters are then ignored apart from
  `type`, so a selection that predates a filter change is not narrowed by it.
  Foreign or unreadable ids are simply absent, as in the list.

  Columns are the fixed `id,type,title,slug,status,locale,updated_at` plus the
  field columns the user saved for that type in the list (never the URL), up
  to the list's own cap. Private fields are left out unless `private=1`.

  Gated at **editor**, like the list, and every read runs as the actor in the
  site's tenant, so Ash policies decide each row. Other limits:

    * `:export` rate bucket, per actor (HEAD is neither charged nor streamed);
    * an exact bounded count first: over `ListScope.export_cap/0` rows the
      answer is 413 with a message, never a truncated file;
    * the same cap and a time limit again inside the stream
      (`ContentExport`), whose failure leaves the download visibly unfinished:
      the connection is dropped with the chunked body unterminated, so a CSV
      is cut off and a JSON array is never closed.

  With `type=all` the types are exported one after another, not merged into
  one order as the list does.

  Every export that starts streaming leaves a `content_exported` entry in the
  site's security log (#2377): who, from where, the type scope, format, rows
  written, column names, whether private fields were included and how it ended
  (`complete`, `disconnected`, `time_limit`, `row_limit` or `failed`) — never a
  value or the filter text. It is written when the stream ends, aborted ones
  included, best-effort: a failed audit write is logged and counted
  (`[:kiln_cms, :security, :event_failed]`), never turned into a failed
  download. A refusal before the first byte (403, 400, 413, 429) and a HEAD
  export nothing and record nothing. The same metadata goes to a Logger line
  and the `[:kiln_cms, :content_export, :stop]` telemetry event.
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMS.I18n
  alias KilnCMS.Security.Event
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.ContentExport
  alias KilnCMSWeb.CSV
  alias KilnCMSWeb.EditorLive.Filters
  alias KilnCMSWeb.EditorLive.ListScope
  alias KilnCMSWeb.Plugs.RateLimit, as: RateLimitPlug
  alias KilnCMSWeb.RateLimit

  def export_csv(conn, params), do: run(conn, params, :csv)
  def export_json(conn, params), do: run(conn, params, :json)

  defp run(conn, params, format) do
    with :ok <- require_editor(conn),
         :ok <- not_head(conn, format),
         :ok <- charge(conn),
         {:ok, plan, type} <- plan(conn, params),
         :ok <- within_cap(plan) do
      stream(conn, plan, format, type, params["private"] == "1")
    else
      {:head, conn} -> conn
      {:error, status, code} -> refuse(conn, params, status, code)
      {:deny, retry_after_ms} -> RateLimitPlug.deny(conn, retry_after_ms)
    end
  end

  defp require_editor(conn) do
    if KilnCMSWeb.LiveUserAuth.effective_tier(conn) in [:editor, :admin],
      do: :ok,
      else: {:error, :forbidden, "editor_required"}
  end

  # `Plug.Head` has turned a HEAD into a GET by now; the endpoint kept the fact.
  # Headers only: no charge to the budget, no reads, no stream.
  defp not_head(conn, format) do
    if conn.private[:kiln_head?] do
      {:head,
       conn
       |> put_download_headers(format, "content")
       |> send_resp(200, "")}
    else
      :ok
    end
  end

  defp charge(conn) do
    case RateLimit.check(:export, "actor:" <> conn.assigns.current_user.id) do
      :allow -> :ok
      {:deny, retry_after_ms} -> {:deny, retry_after_ms}
    end
  end

  defp plan(conn, params) do
    actor = conn.assigns.current_user
    org = KilnCMSWeb.Tenant.current_org(conn)
    types = ListScope.types(actor, org)
    ctx = ListScope.filter_ctx(types, I18n.locales(), actor, org)

    with :ok <- type_in_scope(params["type"], ctx.types),
         {:ok, ids} <- ids(params) do
      # A selection ignores every filter but the type it was made in.
      filters = Filters.parse(if(ids, do: Map.take(params, ["type"]), else: params), ctx)
      read_types = ListScope.filtered_types(types, filters["type"])
      column_type = ListScope.column_type(types, filters["type"])

      options =
        if column_type,
          do: ListScope.field_definitions(types, ListScope.type_value(column_type), actor, org),
          else: []

      columns = columns(actor, org, column_type, options, params["private"] == "1")

      plan = %{
        actor: actor,
        org: org,
        types: read_types,
        filters: filters,
        extra: if(ids, do: [filter: [id: [in: ids]]], else: []),
        columns: columns,
        options: options,
        selected: if(ids, do: length(ids))
      }

      {:ok, plan, filters["type"]}
    end
  end

  # The list falls back to "all" for a type it does not know; a download asked
  # for one the actor cannot author says no instead of exporting something else.
  defp type_in_scope(type, allowed) when is_binary(type) do
    if type in ["", "all" | allowed], do: :ok, else: {:error, :forbidden, "type_out_of_scope"}
  end

  defp type_in_scope(_type, _allowed), do: :ok

  defp ids(%{"ids" => raw}) when is_binary(raw) do
    parts = String.split(raw, ",", trim: true)
    uuids = Enum.map(parts, &Ecto.UUID.cast/1)

    cond do
      parts == [] or :error in uuids -> {:error, :bad_request, "invalid_ids"}
      length(parts) > ListScope.max_ids() -> {:error, :bad_request, "too_many_ids"}
      true -> {:ok, uuids |> Enum.map(fn {:ok, uuid} -> uuid end) |> Enum.uniq()}
    end
  end

  defp ids(%{"ids" => _other}), do: {:error, :bad_request, "invalid_ids"}
  defp ids(_params), do: {:ok, nil}

  # The user's saved columns for the type, re-read against what they may see.
  defp columns(_actor, _org, nil, _options, _private?), do: []

  defp columns(actor, org, column_type, options, private?) do
    readable = KilnCMS.CMS.ListFields.readable_fields(actor, org, options, private?)
    names = ListScope.column_names(actor, org, column_type, readable)
    KilnCMS.CMS.ListFields.resolve_columns(names, readable)
  end

  defp within_cap(plan) do
    %{types: types, filters: filters, actor: actor, org: org} = plan

    case ListScope.export_count(types, filters, actor, org, plan.options, plan.extra) do
      {:ok, _count} -> :ok
      :over_cap -> {:error, :request_entity_too_large, "too_many_rows"}
    end
  end

  # A refusal is JSON for a script. A person who clicked a link in the list
  # (the browser asks for HTML) goes back to the list with the reason as a
  # flash, instead of landing on a raw JSON body. A non-editor has no list to go
  # back to, so that refusal stays JSON.
  defp refuse(conn, params, status, code) do
    if code != "editor_required" and html?(conn) do
      conn
      |> put_flash(:error, message(code))
      |> redirect(to: back_to_list(params, code))
    else
      conn
      |> put_status(status)
      |> json(%{error: code, message: message(code)})
    end
  end

  defp html?(conn) do
    conn |> get_req_header("accept") |> Enum.any?(&String.contains?(&1, "text/html"))
  end

  # The list the person came from, minus whatever the refusal was about: a bad
  # selection drops `ids`, an unknown type drops `type`; an over-cap export keeps
  # the filters so they can be narrowed.
  defp back_to_list(params, code) do
    drop =
      case code do
        "type_out_of_scope" -> ["ids", "private", "type"]
        _other -> ["ids", "private"]
      end

    query = params |> Map.drop(drop) |> Map.filter(fn {_key, value} -> is_binary(value) end)

    if query == %{}, do: ~p"/editor", else: ~p"/editor?#{query}"
  end

  defp message("editor_required"), do: gettext("Exporting content needs an editor account.")

  defp message("type_out_of_scope"),
    do: gettext("You cannot export that content type.")

  defp message("invalid_ids"), do: gettext("The selection is not a list of content ids.")

  defp message("too_many_ids"),
    do: gettext("Select at most %{max} rows to export.", max: ListScope.max_ids())

  defp message("too_many_rows") do
    gettext("This export has more than %{max} rows. Narrow the list with a filter and try again.",
      max: ListScope.export_cap()
    )
  end

  # The body is a text/csv or application/json attachment, never a document
  # (and `put_secure_browser_headers` sets nosniff).
  #
  # The audit entry is written however the stream ends. Rows are counted in a
  # `:counters` ref rather than the reduce's accumulator, so an exception
  # mid-stream still knows how many left; it is then re-raised unchanged, which
  # leaves the download visibly unfinished as before.
  # sobelow_skip ["XSS.SendResp"]
  defp stream(conn, plan, format, type, private?) do
    conn = conn |> put_download_headers(format, type) |> send_chunked(200)
    rows = :counters.new(1, [])
    audit = %{conn: conn, plan: plan, format: format, type: type, private?: private?}

    result =
      try do
        case chunk(conn, opening(format, plan)) do
          {:ok, conn} -> write_pages(conn, plan, format, rows)
          {:error, _} -> {conn, :disconnected}
        end
      catch
        kind, reason -> {:raised, kind, reason, __STACKTRACE__}
      end

    case result do
      {:raised, kind, reason, stacktrace} ->
        record(audit, outcome(kind, reason), rows,
          kind: kind,
          reason: reason,
          stacktrace: stacktrace
        )

        :erlang.raise(kind, reason, stacktrace)

      {conn, outcome} ->
        record(audit, outcome, rows)
        conn
    end
  end

  @doc false
  # How a raise, throw or exit out of the stream reads in the audit entry.
  @spec outcome(:error | :throw | :exit, term()) :: :time_limit | :row_limit | :failed
  def outcome(:error, %ContentExport.AbortedError{reason: "time limit"}), do: :time_limit
  def outcome(:error, %ContentExport.AbortedError{reason: "row limit"}), do: :row_limit
  def outcome(_kind, _reason), do: :failed

  defp record(audit, outcome, rows, raised \\ []) do
    %{conn: conn, plan: plan, format: format, type: type, private?: private?} = audit
    rows = :counters.get(rows, 1)
    org_id = KilnCMS.Accounts.org_id(plan.org)
    names = Enum.map(plan.columns, & &1.name)
    # What left, not what was asked: `private=1` with no private field among
    # the columns (or `type=all`, which has no field columns) exported none.
    private_exported? = Enum.any?(plan.columns, &(Map.get(&1, :private) == true))

    metadata = [
      user_id: plan.actor.id,
      org_id: org_id,
      type: type_scope(type),
      format: format,
      rows: rows,
      columns: names,
      include_private: private?,
      outcome: outcome
    ]

    Logger.info("content export", metadata)

    # `:stop` for a download that ended (finished, or the client left);
    # `:exception` for one the stream aborted, with `kind`, `reason` and
    # `stacktrace` as a `:telemetry` span's would carry.
    event = if raised == [], do: :stop, else: :exception

    :telemetry.execute(
      [:kiln_cms, :content_export, event],
      %{rows: rows},
      Map.new(metadata ++ raised)
    )

    Recorder.record_after_commit(:content_exported,
      tenant: org_id,
      user: plan.actor,
      request: Recorder.request_context(conn),
      metadata: %{
        "type" => type_scope(type),
        "format" => format,
        "rows" => rows,
        "columns" => column_list(names),
        "column_count" => length(names),
        "include_private" => private_exported?,
        "outcome" => outcome,
        "selected" => plan.selected
      }
    )
  end

  defp type_scope(type) when type in [nil, ""], do: "all"
  defp type_scope(type), do: to_string(type)

  @doc false
  # The column names for the audit entry: comma-joined, as many whole names
  # as fit the metadata cap, so a long list is cut between names, never inside
  # one (`column_count` has the full count). `nil` for none.
  @spec column_list([String.t()]) :: String.t() | nil
  def column_list([]), do: nil

  def column_list(names) do
    max = Event.max_metadata_value()

    names
    |> Enum.reduce_while("", fn name, acc ->
      joined = if acc == "", do: name, else: acc <> "," <> name
      if String.length(joined) <= max, do: {:cont, joined}, else: {:halt, acc}
    end)
    |> case do
      "" -> nil
      joined -> joined
    end
  end

  defp opening(:csv, plan), do: CSV.bom() <> CSV.line(ContentExport.header(plan))
  defp opening(:json, _plan), do: "["

  defp write_pages(conn, plan, format, rows) do
    {conn, outcome, _first?} =
      plan
      |> ContentExport.stream()
      |> Enum.reduce_while({conn, :complete, true}, fn
        {_descriptor, [], _labels}, acc ->
          {:cont, acc}

        {descriptor, records, labels}, {conn, outcome, first?} ->
          body = page_body(plan, format, descriptor, records, labels, first?)

          case chunk(conn, body) do
            {:ok, conn} ->
              :counters.add(rows, 1, length(records))
              {:cont, {conn, outcome, false}}

            # The client went away mid-download; there is nobody to finish for.
            {:error, _} ->
              {:halt, {conn, :disconnected, first?}}
          end
      end)

    # Reached only when the whole stream was read: a failure raises out of the
    # reduce above, leaving the JSON array unclosed and the body unterminated.
    case {format, outcome} do
      {:json, :complete} -> close_json(conn)
      _other -> {conn, outcome}
    end
  end

  defp page_body(plan, :csv, descriptor, records, labels, _first?),
    do: plan |> ContentExport.csv_rows(descriptor, records, labels) |> IO.iodata_to_binary()

  defp page_body(plan, :json, descriptor, records, labels, first?) do
    json = plan |> ContentExport.json_rows(descriptor, records, labels) |> Enum.join(",")
    if first?, do: json, else: "," <> json
  end

  defp close_json(conn) do
    case chunk(conn, "]") do
      {:ok, conn} -> {conn, :complete}
      {:error, _} -> {conn, :disconnected}
    end
  end

  defp put_download_headers(conn, format, type) do
    conn
    |> put_content_type(format)
    |> put_resp_header(
      "content-disposition",
      ~s(attachment; filename="#{filename(type, format)}")
    )
    |> put_resp_header("cache-control", "no-store")
  end

  # One literal per format, so the type is never a computed string.
  defp put_content_type(conn, :csv), do: put_resp_content_type(conn, "text/csv")
  defp put_content_type(conn, :json), do: put_resp_content_type(conn, "application/json")

  # Whitelisted characters only: a dynamic type's name is an editor's text.
  defp filename(type, format) do
    safe = type |> to_string() |> String.replace(~r/[^A-Za-z0-9_-]/, "") |> String.slice(0, 40)
    "content-#{if safe == "", do: "export", else: safe}-#{Date.utc_today()}.#{format}"
  end
end
