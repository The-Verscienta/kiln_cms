defmodule KilnCMSWeb.OpenNowController do
  @moduledoc """
  `GET /api/content/:type/:slug/open-now`: whether each place whose opening hours
  a published document shows (`:business_hours` fields) is open at this moment.

  A page and a fired artifact are cached, so neither can say it; a front end asks
  here when it draws the page. Public and published-only, for anyone alike, and
  the document is found as its `/api/content/:type/:slug` sibling finds it: same
  locale fallback, and not for a locked document or one for an audience.

  The answer may be cached for a minute at most, and never past the moment a
  place opens or closes.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.FieldTypes.BusinessHours.OpenNow
  alias KilnCMS.Firing.Delivery
  alias KilnCMS.Firing.Places
  alias KilnCMS.I18n.FieldFallback
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.DeliveryLocale
  alias KilnCMSWeb.Plugs.PublicCache

  @max_age_seconds 60

  def show(conn, %{"type" => type, "slug" => slug} = params) do
    case DeliveryLocale.parse(params) do
      {:ok, request} -> show_open(conn, type, slug, request)
      error -> DeliveryLocale.send_error(conn, error)
    end
  end

  defp show_open(conn, type, slug, %{locale: locale, mode: mode}) do
    org_id = KilnCMSWeb.Tenant.current_org_id(conn)

    with ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
         {:ok, record} <- Delivery.published(org_id, ct.type, slug, locale, [], mode),
         {:ok, hours} <- hours(record) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)
      places = Enum.map(hours, &{&1, OpenNow.at(&1.value, now)})

      conn
      |> put_resp_header("cache-control", "public, max-age=#{max_age(places, now)}")
      # The CORS headers are there only for a request with an `Origin`, so a shared
      # cache must not hand a browser the answer a server got without them.
      |> PublicCache.put_vary(["origin"])
      |> DeliveryLocale.put_served(record.locale)
      |> json(%{
        type: type,
        slug: slug,
        locale: record.locale,
        as_of: now,
        places: Enum.map(places, &place/1)
      })
    else
      :unavailable ->
        conn
        |> put_resp_header("retry-after", "2")
        |> ApiError.send(
          :service_unavailable,
          "temporarily_unavailable",
          "Content is temporarily unavailable; retry shortly."
        )

      _ ->
        ApiError.send(conn, :not_found, "not_found", "Content not found.")
    end
  end

  # An empty `:fallback` field is filled first, as it is for the page and the
  # artifacts. Both steps read the database, which the record, from the cache, may
  # have outlived.
  defp hours(record) do
    {record, _inherited} = FieldFallback.fill(record)
    {:ok, Places.hours(record)}
  rescue
    error ->
      if Delivery.db_unavailable?(error), do: :unavailable, else: reraise(error, __STACKTRACE__)
  end

  defp place({%{path: path, name: name, value: value}, answer}) do
    {status, changes_at, reason} =
      case answer do
        {:unknown, reason} -> {:unknown, nil, reason}
        {status, changes_at} -> {status, changes_at, nil}
      end

    %{
      path: path,
      name: name,
      status: status,
      changes_at: changes_at,
      reason: reason,
      time_zone: if(reason == :unreadable, do: nil, else: value["time_zone"]),
      by_appointment: value["by_appointment"] == true
    }
  end

  defp max_age(places, now) do
    for(
      {_hours, {status, %DateTime{} = at}} when status != :unknown <- places,
      do: DateTime.diff(at, now)
    )
    |> Enum.min(fn -> @max_age_seconds end)
    |> min(@max_age_seconds)
    |> max(0)
  end
end
