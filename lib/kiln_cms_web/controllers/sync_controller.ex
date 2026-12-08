defmodule KilnCMSWeb.SyncController do
  @moduledoc """
  `GET /api/sync` — the delta API over a site's public content
  (`KilnCMS.Firing.Sync`).

      GET /api/sync?initial=true[&type=post][&surface=json][&limit=100]
      GET /api/sync?cursor=…

  Every response is

      {"items": [...], "cursor": "…", "has_more": true | false,
       "pending": [{"type", "id", "slug", "locale"}, ...]}

  Follow `cursor` straight away while `has_more` is true; once it is false,
  store the cursor and poll with it later. Items are

      {"op": "upsert", "type", "id", "slug", "locale", "published_at",
       "updated_at", "latest_edit_severity", "latest_edit_at", "artifact": {…}}
      {"op": "delete", "type", "id"}

  where `artifact` is the fired surface `GET /api/content/:type/:slug` serves.
  `latest_edit_severity` (`"critical" | "notable" | "routine"`) and
  `latest_edit_at` say how much the document's latest safety edit mattered and
  when it was made (`KilnCMS.CMS.LatestEdit`); both are `null` when the site
  lists no safety field the document has touched. They sit beside the artifact,
  not in it.

  `pending` names the public documents this response could not serve yet
  because they have no fired artifact (published a moment ago, or never
  fired): a fire is queued for each, and the cursor carries them, so a later
  request with it — the next page, or the next poll — serves each one as an
  ordinary upsert once it has fired. A client that ignores `pending` misses
  nothing; one that wants them sooner can poll again after a few seconds.
  It is `[]` when nothing is owed.

  The cursor is signed and opaque, and carries its own scope: the org it was
  issued for, the type (if any) and the surface, so `type` and `surface` on a
  cursor request are ignored (`limit` is not). A cursor that fails verification
  — tampered with, from another site, or signed with a `SECRET_KEY_BASE` that
  has since been rotated — is a `400 invalid_cursor`; the client starts over
  with `initial=true`.

  Anonymous visibility whoever calls, so the response is never a function of
  the caller; it is `no-store` all the same, because a delta for the same
  cursor changes as time passes.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.Firing.Sync
  alias KilnCMS.Firing.SyncCursor
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.Params

  @surfaces KilnCMS.Firing.Surfaces.name_map()
  @retry_after_seconds 2

  def index(conn, params) do
    org_id = KilnCMSWeb.Tenant.current_org_id(conn)
    limit = Params.integer(params, "limit", 100, 1..500)
    conn = put_resp_header(conn, "cache-control", "no-store")

    with {:ok, scope, position, pending} <- request(params, org_id),
         result <-
           Sync.page(org_id, scope.type, position,
             limit: limit,
             surface: scope.surface,
             pending: pending
           ) do
      respond(conn, scope, result)
    else
      {:error, status, code, detail} -> ApiError.send(conn, status, code, detail)
    end
  end

  # Exactly one of `initial=true` and `cursor=`.
  defp request(params, org_id) do
    case {Params.string(params, "initial"), Params.string(params, "cursor")} do
      {"true", nil} ->
        start(params)

      {nil, cursor} when is_binary(cursor) ->
        resume(cursor, org_id)

      {nil, nil} ->
        error(:bad_request, "missing_cursor", "Pass `initial=true` or `cursor`.")

      _both ->
        error(:bad_request, "invalid_request", "Pass `initial=true` or `cursor`, not both.")
    end
  end

  defp start(params) do
    case Map.fetch(@surfaces, Params.string(params, "surface", "json")) do
      {:ok, surface} ->
        {:ok, %{type: Params.string(params, "type"), surface: surface}, Sync.start(), []}

      :error ->
        error(:bad_request, "invalid_surface", "Unknown `surface`.")
    end
  end

  defp resume(cursor, org_id) do
    case SyncCursor.verify(cursor, org_id) do
      {:ok, %{type: type, surface: surface, position: position, pending: pending}} ->
        {:ok, %{type: type, surface: surface}, position, pending}

      :error ->
        error(
          :bad_request,
          "invalid_cursor",
          "This cursor is not valid for this site. Start a new sync with `initial=true`."
        )
    end
  end

  defp respond(conn, scope, {:ok, items, next, more?, pending}) do
    json(conn, %{
      items: items,
      cursor: sign(conn, scope, next, Enum.map(pending, &elem(&1, 0))),
      has_more: more?,
      pending: Enum.map(pending, &elem(&1, 1))
    })
  end

  defp respond(conn, _scope, {:error, :unknown_type}),
    do: ApiError.send(conn, :not_found, "not_found", "Unknown content type.")

  defp respond(conn, _scope, :backfilling) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(@retry_after_seconds))
    |> ApiError.send(
      :service_unavailable,
      "artifact_compiling",
      "Too many documents on this page are compiling; retry the same request shortly."
    )
  end

  defp respond(conn, _scope, :unavailable) do
    conn
    |> put_resp_header("retry-after", Integer.to_string(@retry_after_seconds))
    |> ApiError.send(
      :service_unavailable,
      "temporarily_unavailable",
      "Sync is temporarily unavailable; retry shortly."
    )
  end

  defp error(status, code, detail), do: {:error, status, code, detail}

  # The cursor is `KilnCMS.Firing.SyncCursor`'s, shared with the change feed's
  # SSE ids (`GET /api/feed`).
  defp sign(conn, scope, position, pending) do
    SyncCursor.sign(
      KilnCMSWeb.Tenant.current_org_id(conn),
      scope.type,
      scope.surface,
      position,
      pending
    )
  end
end
