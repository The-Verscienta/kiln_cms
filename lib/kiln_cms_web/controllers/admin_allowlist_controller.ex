defmodule KilnCMSWeb.AdminAllowlistController do
  @moduledoc """
  `POST /editor/admin-allowlist/confirm` (#2494): applies the site's pending
  admin allowlist, from the Confirm button on `/editor/admin-allowlist`.

  A plain HTTP request on purpose, not a LiveView event: the address it is
  checked from is the one the HTTP gate sees on every later console request.
  It sits behind the `:admin_allowlist` pipeline, so the **active** list has
  already admitted it, and `:browser`, so it carries the CSRF token and the
  signed-in admin. `SiteAdminAllowlist`'s `:confirm_pending` then checks the
  same address (`KilnCMSWeb.Plugs.ClientIp.access_ip/1`)
  against the **pending** list (`KilnCMS.CMS.Changes.ConfirmPendingAdminAllowlist`),
  together with the address of the page's live connection, which the form
  carries in a signed token (`KilnCMSWeb.AdminAllowlistConfirmation`, #3941;
  without a valid one the confirm is refused), and records
  `admin_allowlist_confirmed` with this admin as its actor. Any org admin may
  confirm.

  It answers with a redirect to the page and a flash, either way. Signed out,
  it redirects to sign-in and changes nothing.

  `GET /editor/collaboration-refused` (#3941) is the page a content editor's tab
  settles on when its collaboration connection is refused by the allowlist again
  after a reload (`assets/js/collab_refusal.js`). It changes nothing and says
  nothing about the site or the person.

  `GET /editor/connection-refused` (#4093) is the same for a page whose live
  connection is refused (`KilnCMSWeb.AdminAllowlist`, "A refused join"). `reason`
  picks one of two texts and is never shown.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.ConfirmPendingAdminAllowlist
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.AdminAllowlistConfirmation
  alias KilnCMSWeb.Plugs.ClientIp

  @page "/editor/admin-allowlist"

  @doc "Confirm the pending list (`POST`)."
  def confirm(
        %Plug.Conn{assigns: %{current_user: %{} = user, current_org: %{} = org}} = conn,
        params
      ) do
    shown = shown(params)

    context =
      Recorder.context(conn)
      |> Map.merge(%{
        client_ip: ClientIp.access_ip(conn),
        untrusted_forwarding?: ClientIp.untrusted_forwarding?(conn)
      })
      |> Map.merge(live_address(params, user, org, shown))

    result =
      case CMS.list_site_admin_allowlist(actor: user, tenant: org, authorize_with: :error) do
        {:ok, [row | _]} ->
          CMS.confirm_site_admin_allowlist(row, %{pending_at: shown},
            actor: user,
            tenant: org,
            context: context
          )

        {:ok, []} ->
          {:error, :none}

        {:error, error} ->
          {:error, error}
      end

    case result do
      {:ok, _row} ->
        conn
        |> put_flash(:info, gettext("The new admin allowlist is confirmed and now applies."))
        |> redirect(to: @page)

      {:error, error} ->
        conn
        |> put_flash(:error, error_message(error))
        |> redirect(to: @page)
    end
  end

  def confirm(conn, _params), do: redirect(conn, to: ~p"/sign-in")

  @doc "Where a tab refused collaboration by the allowlist settles (`GET`)."
  def collaboration_refused(conn, _params),
    do: KilnCMSWeb.Plugs.AdminAllowlist.send_live_connection_refused(conn, :collaboration)

  @doc "Where a page whose live connection is refused by the allowlist settles (`GET`)."
  def connection_refused(conn, params) do
    page =
      if params["reason"] in ["unavailable", "stale"],
        do: :connection_unchecked,
        else: :connection

    KilnCMSWeb.Plugs.AdminAllowlist.send_live_connection_refused(conn, page)
  end

  # Left out when the token is missing, expired, forged or someone else's: the
  # action refuses a confirm that does not say (#3941).
  defp live_address(params, user, org, shown) do
    case AdminAllowlistConfirmation.verify(params["live_address"], user.id, org.id, shown) do
      {:ok, seen} -> %{socket_ip: seen}
      :error -> %{}
    end
  end

  # The `pending_at` of the list the page showed, as the form sent it. Anything
  # unreadable is "not the list here", which the action refuses.
  defp shown(%{"pending_at" => text}) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _invalid -> DateTime.from_unix!(0)
    end
  end

  defp shown(_params), do: DateTime.from_unix!(0)

  defp error_message(:none), do: none_message()

  defp error_message(%Ash.Error.Forbidden{}),
    do: gettext("You don't have permission to change this site's admin allowlist.")

  defp error_message(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.find_value(gettext("The admin allowlist could not be confirmed."), fn error ->
      if reason = reason(Map.get(error, :message)),
        do: refusal_message(reason, Map.new(Map.get(error, :vars) || [])[:ip])
    end)
  end

  # Which of the action's fixed messages this is; `nil` for any other error.
  defp reason(message) do
    [none, replaced, outdated, untrusted, unknown, no_socket, excluded, excluded_socket] =
      ConfirmPendingAdminAllowlist.messages()

    Map.get(
      %{
        none => :none,
        replaced => :replaced,
        outdated => :outdated,
        untrusted => :untrusted,
        unknown => :unknown,
        no_socket => :no_socket,
        excluded => :excluded,
        excluded_socket => :excluded_socket
      },
      message
    )
  end

  defp refusal_message(:none, _ip) do
    none_message()
  end

  defp refusal_message(:replaced, _ip) do
    gettext(
      "The pending list changed after you loaded the page. Review the new one, then confirm it."
    )
  end

  defp refusal_message(:outdated, _ip) do
    gettext(
      "The current list changed after the new one was saved, or Kiln was being upgraded at the time. Save the new list again, then confirm it."
    )
  end

  defp refusal_message(:untrusted, _ip) do
    gettext(
      "Kiln is seeing a proxy's address, not yours, so it can't tell whether the new list admits you. Fix the proxy setup, then save the list again."
    )
  end

  defp refusal_message(:unknown, _ip) do
    gettext("Your address could not be determined, so the new list can't be checked against it.")
  end

  defp refusal_message(:no_socket, _ip) do
    gettext(
      "Kiln couldn't check the address of this page's live connection. Reload the page, then confirm again."
    )
  end

  defp refusal_message(:excluded, ip) do
    gettext(
      "The new list doesn't include your current address, %{ip}, so it can't be confirmed from here. Confirm it from a network on the list, or discard it.",
      ip: ip
    )
  end

  defp refusal_message(:excluded_socket, ip) do
    gettext(
      "The new list doesn't include %{ip}, the address of this page's live connection, so confirming it would lock you out of the console. Discard it, then save a list with both of your addresses.",
      ip: ip
    )
  end

  defp none_message,
    do:
      gettext(
        "There is no pending list to confirm. It may have lapsed after 10 minutes: save it again."
      )
end
