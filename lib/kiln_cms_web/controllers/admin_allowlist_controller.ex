defmodule KilnCMSWeb.AdminAllowlistController do
  @moduledoc """
  `POST /editor/admin-allowlist/confirm` (#2494): applies the site's pending
  admin allowlist, from the Confirm button on `/editor/admin-allowlist`.

  A plain HTTP request on purpose, not a LiveView event: the address it is
  checked from is the one the HTTP gate sees on every later console request.
  It sits behind the `:admin_allowlist` pipeline, so the **active** list has
  already admitted it, and `:browser`, so it carries the CSRF token and the
  signed-in admin. `SiteAdminAllowlist`'s `:confirm_pending` then checks the
  same address (`conn.remote_ip`, as `KilnCMSWeb.Plugs.ClientIp` resolved it)
  against the **pending** list (`KilnCMS.CMS.Changes.ConfirmPendingAdminAllowlist`)
  and records `admin_allowlist_confirmed` with this admin as its actor. Any
  org admin may confirm.

  It answers with a redirect to the page and a flash, either way. Signed out,
  it redirects to sign-in and changes nothing.
  """
  use KilnCMSWeb, :controller

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Changes.ConfirmPendingAdminAllowlist
  alias KilnCMS.Security.Recorder
  alias KilnCMSWeb.Plugs.ClientIp

  @page "/editor/admin-allowlist"

  @doc "Confirm the pending list (`POST`)."
  def confirm(
        %Plug.Conn{assigns: %{current_user: %{} = user, current_org: %{} = org}} = conn,
        params
      ) do
    context =
      Map.merge(Recorder.context(conn), %{
        client_ip: conn.remote_ip,
        untrusted_forwarding?: ClientIp.untrusted_forwarding?(conn.req_headers)
      })

    result =
      case CMS.list_site_admin_allowlist(actor: user, tenant: org, authorize_with: :error) do
        {:ok, [row | _]} ->
          CMS.confirm_site_admin_allowlist(row, %{pending_at: shown(params)},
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
    [none, replaced, untrusted, unknown, excluded] = ConfirmPendingAdminAllowlist.messages()

    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.find_value(gettext("The admin allowlist could not be confirmed."), fn error ->
      vars = Map.new(Map.get(error, :vars) || [])

      case Map.get(error, :message) do
        ^none ->
          none_message()

        ^replaced ->
          gettext(
            "The pending list changed after you loaded the page. Review the new one, then confirm it."
          )

        ^untrusted ->
          gettext(
            "Kiln is seeing a proxy's address, not yours, so it can't tell whether the new list admits you. Fix the proxy setup, then save the list again."
          )

        ^unknown ->
          gettext(
            "Your address could not be determined, so the new list can't be checked against it."
          )

        ^excluded ->
          gettext(
            "The new list doesn't include your current address, %{ip}, so it can't be confirmed from here. Confirm it from a network on the list, or discard it.",
            ip: vars[:ip]
          )

        _other ->
          nil
      end
    end)
  end

  defp none_message,
    do:
      gettext(
        "There is no pending list to confirm. It may have lapsed after 10 minutes: save it again."
      )
end
