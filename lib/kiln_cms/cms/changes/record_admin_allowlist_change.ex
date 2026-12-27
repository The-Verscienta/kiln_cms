defmodule KilnCMS.CMS.Changes.RecordAdminAllowlistChange do
  @moduledoc """
  The audit event of a person saving a site's admin allowlist (#2248):
  `admin_allowlist_changed`, in the transaction, attributed to the admin.

  It says how the list moved — `state` (`on` or `off` after the save, or
  `pending` for a narrowing save held for confirmation, #2494), `count`
  (entries after, or in the pending list), `added` and `removed` (how many,
  against the active list), and `sign_in` (`restricted` or `open` after the
  save, or in the pending list: "Also restrict sign-in", #2493) — and never
  which entries:
  an allowlist is often a list of the admins' own home and office addresses,
  and the log keeps what it records for its whole retention. The entries
  themselves are on the settings page.

  Declared through `KilnCMS.CMS.OrgSettings`' `audit:` option in place of the
  generic `org_setting_changed`, so a save is still exactly one event. A system
  write is not a person's decision and is not recorded here; the operator's
  override records its own event (`OperatorOverrideAdminAllowlist`).
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS.Changes.DeferNarrowingAdminAllowlist
  alias KilnCMS.Security.Changes.Record

  @previous :admin_allowlist_previous

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_action(&capture_previous/1)
    |> Record.change(
      [
        type: :admin_allowlist_changed,
        when: fn _record, changeset -> match?(%User{}, changeset.context[:private][:actor]) end,
        target: fn record, _changeset -> {"site_admin_allowlist", Map.get(record, :id)} end,
        metadata: &metadata/2
      ],
      context
    )
  end

  # The list before this write, read in the transaction. An upsert `:save` lands
  # on the existing row without loading it, so `changeset.data` cannot say.
  # A read that fails fails the save: the event must not guess.
  defp capture_previous(changeset) do
    case KilnCMS.CMS.list_site_admin_allowlist(
           tenant: changeset.tenant,
           actor: KilnCMS.SystemActor.new(:admin_allowlist),
           authorize_with: :error
         ) do
      {:ok, rows} ->
        previous = Enum.flat_map(rows, &(&1.cidrs || []))
        Ash.Changeset.set_context(changeset, %{@previous => previous})

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp metadata(record, changeset) do
    before = changeset.context[@previous] || []

    if changeset.context[DeferNarrowingAdminAllowlist.pending_context_key()] == true do
      describe("pending", before, record.pending_cidrs || [], record.pending_restrict_sign_in)
    else
      after_save = if changeset.action_type == :destroy, do: [], else: record.cidrs || []
      state = if after_save == [], do: "off", else: "on"
      describe(state, before, after_save, Map.get(record, :restrict_sign_in))
    end
  end

  @doc """
  The metadata of an allowlist event (#2494 shares it with
  `admin_allowlist_confirmed`, #3941 with a lapse): `state`, then the counts of the list `after`
  against `before`, and whether it gates sign-in. Counts only, never entries.
  """
  @spec describe(String.t(), [String.t()], [String.t()], boolean() | nil) :: map()
  def describe(state, before, after_save, restrict_sign_in) do
    %{
      "state" => state,
      "count" => length(after_save),
      "added" => length(after_save -- before),
      "removed" => length(before -- after_save),
      "sign_in" => if(restrict_sign_in == false, do: "open", else: "restricted")
    }
  end
end
