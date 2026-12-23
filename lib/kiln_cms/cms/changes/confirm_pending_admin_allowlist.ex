defmodule KilnCMS.CMS.Changes.ConfirmPendingAdminAllowlist do
  @moduledoc """
  The body of `SiteAdminAllowlist`'s `:confirm_pending` (#2494): apply a
  pending list, once someone shows they can still reach the console under it.

  Run by `KilnCMSWeb.AdminAllowlistController` for
  `POST /editor/admin-allowlist/confirm`. That request has passed the active
  list's gate; this checks it against the **pending** one. The caller hands in
  what the request knows about itself as the action's context, as
  `RefuseAdminLockout`'s callers do: `client_ip` (the HTTP request's address)
  and `untrusted_forwarding?`. Refused, on `:pending_cidrs`, with a fixed
  English message the console translates, when:

    * there is no pending list, or it has lapsed (10 minutes after the save,
      `SiteAdminAllowlist.pending/2`);
    * the pending list is not the one the confirmer was shown: the action's
      `pending_at` argument must equal the row's, so a save that replaced it
      in between is not applied unseen;
    * a forwarding header arrived that nothing trusts, so `client_ip` is a
      proxy's;
    * `client_ip` is unknown;
    * the pending list does not admit `client_ip`.

  Otherwise the pending list and its sign-in setting become the active ones,
  the pending columns are cleared, and `admin_allowlist_confirmed` is recorded
  in the transaction, with the confirming admin as its actor and counts only
  (`RecordAdminAllowlistChange.describe/4`). Any org admin may confirm: the
  action's policy is the settings write policy. The update busts the cached
  list on every node and tells open pages (`AdminAllowlistChanged`), as a
  save does.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.Changes.RecordAdminAllowlistChange
  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Security.AdminAllowlist
  alias KilnCMS.Security.Changes.Record

  @before :admin_allowlist_confirmed_from

  @doc "The messages this change refuses with, for a caller telling them apart."
  def messages,
    do: [
      none_message(),
      replaced_message(),
      untrusted_message(),
      unknown_message(),
      excluded_message()
    ]

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(&confirm/1)
    |> Record.change(
      [
        type: :admin_allowlist_confirmed,
        when: fn _record, changeset -> match?(%User{}, changeset.context[:private][:actor]) end,
        target: fn record, _changeset -> {"site_admin_allowlist", record.id} end,
        metadata: fn record, changeset ->
          RecordAdminAllowlistChange.describe(
            "on",
            changeset.context[@before] || [],
            record.cidrs || [],
            record.restrict_sign_in
          )
        end
      ],
      context
    )
  end

  # `changeset.data` is the row as `get_and_lock_for_update` re-read it.
  defp confirm(changeset) do
    row = changeset.data

    shown = Ash.Changeset.get_argument(changeset, :pending_at)

    case refusal(SiteAdminAllowlist.pending(row), shown, row.pending_at, changeset.context) do
      nil ->
        pending = SiteAdminAllowlist.pending(row)

        changeset
        |> Ash.Changeset.force_change_attributes(%{
          cidrs: pending.cidrs,
          restrict_sign_in: pending.restrict_sign_in,
          pending_cidrs: nil,
          pending_restrict_sign_in: nil,
          pending_at: nil
        })
        |> Ash.Changeset.set_context(%{@before => row.cidrs || []})

      error ->
        Ash.Changeset.add_error(
          changeset,
          Ash.Error.Changes.InvalidAttribute.exception([field: :pending_cidrs] ++ error)
        )
    end
  end

  defp refusal(nil, _shown, _stored, _context), do: [message: none_message()]

  defp refusal(pending, shown, stored, context) do
    client_ip = Map.get(context, :client_ip)

    cond do
      not same_instant?(shown, stored) ->
        [message: replaced_message()]

      Map.get(context, :untrusted_forwarding?) == true ->
        [message: untrusted_message()]

      is_nil(client_ip) ->
        [message: unknown_message()]

      not AdminAllowlist.would_admit?(pending.cidrs, client_ip) ->
        [message: excluded_message(), vars: [ip: client_ip |> :inet.ntoa() |> to_string()]]

      true ->
        nil
    end
  end

  defp same_instant?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_instant?(_a, _b), do: false

  defp replaced_message,
    do: "The pending list changed after this page loaded. Review the new one before confirming."

  defp none_message, do: "There is no pending list to confirm, or it has lapsed."

  defp untrusted_message,
    do:
      "Kiln is seeing a proxy's address, not yours, so it can't tell whether the new list " <>
        "admits you."

  defp unknown_message,
    do: "Your address could not be determined, so the new list can't be checked against it."

  defp excluded_message,
    do:
      "The new list doesn't include your current address, %{ip}, so it can't be confirmed from here."
end
