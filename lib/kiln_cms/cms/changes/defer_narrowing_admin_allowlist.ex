defmodule KilnCMS.CMS.Changes.DeferNarrowingAdminAllowlist do
  @moduledoc """
  Holds back an admin allowlist save that would shut out anyone the active
  list admits (#2494), until someone confirms it from an address the new list
  admits (`SiteAdminAllowlist`'s `:confirm_pending`).

  The lock-out guard (`RefuseAdminLockout`, which runs first) checks the
  address the saver is at now. It cannot foresee a NAT or egress pool, a VPN
  or a proxy that sends the next request from another address. So a save that
  narrows the list (`KilnCMS.Security.AdminAllowlist.narrowing?/2`: turning it
  on, turning "Also restrict sign-in" on, or leaving out a network the active
  list admits) is stored as **pending**: the new list goes into the
  `pending_*` columns, and `cidrs` and `restrict_sign_in` keep the active
  values. The gates read only those, so a pending list is never enforced. It
  lapses 10 minutes after it was saved (`SiteAdminAllowlist.pending/2`, on
  read): nothing reverts, because nothing was applied.

  A save that does not narrow (turning the list off, widening it, or saving it
  unchanged) applies at once and clears any pending list. A narrowing save
  while one is pending replaces it and restarts the 10 minutes. A mixed save
  (one network added, another removed) is pending as a whole.

  The active row is re-read in the transaction, locked, so a save that
  commits first (or the operator's override) is what this one is compared
  with. Marks the changeset's context (`pending_context_key/0`) for the audit
  event (`RecordAdminAllowlistChange`).
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.AdminAllowlist

  @pending :admin_allowlist_pending?

  @doc "The changeset context key that says this save went pending."
  def pending_context_key, do: @pending

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, &defer/1)
  end

  defp defer(changeset) do
    case active(changeset) do
      {:ok, active} ->
        new = {
          Ash.Changeset.get_attribute(changeset, :cidrs) || [],
          Ash.Changeset.get_attribute(changeset, :restrict_sign_in) != false
        }

        if AdminAllowlist.narrowing?(active, new),
          do: hold(changeset, active, new),
          else: apply_now(changeset)

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp hold(changeset, {active_cidrs, active_restrict?}, {new_cidrs, new_restrict?}) do
    changeset
    |> Ash.Changeset.force_change_attributes(%{
      cidrs: active_cidrs,
      restrict_sign_in: active_restrict?,
      pending_cidrs: new_cidrs,
      pending_restrict_sign_in: new_restrict?,
      pending_at: DateTime.utc_now()
    })
    |> Ash.Changeset.set_context(%{@pending => true})
  end

  defp apply_now(changeset) do
    Ash.Changeset.force_change_attributes(changeset, %{
      pending_cidrs: nil,
      pending_restrict_sign_in: nil,
      pending_at: nil
    })
  end

  # The setting the gates enforce now, read in the transaction and locked. An
  # upsert `:save` lands on the row without loading it, so `changeset.data`
  # cannot say; no row is "off". A read that fails fails the save: holding a
  # narrowing save back must not be guessed.
  defp active(changeset) do
    case KilnCMS.CMS.list_site_admin_allowlist(
           tenant: changeset.tenant,
           actor: KilnCMS.SystemActor.new(:admin_allowlist),
           authorize_with: :error,
           query: [lock: "FOR UPDATE"]
         ) do
      {:ok, [row | _]} -> {:ok, {row.cidrs || [], row.restrict_sign_in != false}}
      {:ok, []} -> {:ok, {[], true}}
      {:error, error} -> {:error, error}
    end
  end
end
