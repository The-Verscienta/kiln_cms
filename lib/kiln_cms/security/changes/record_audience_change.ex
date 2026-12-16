defmodule KilnCMS.Security.Changes.RecordAudienceChange do
  @moduledoc """
  The `:audiences_changed` audit event (#3395) of a membership whose audiences
  changed: who granted or took away gated access on a site, and when. Built on
  `KilnCMS.Security.Changes.Record`, in the transaction, so the event commits
  or rolls back with the audiences.

  Declared on `OrgMembership`'s `:create`, `:update` and `:change_audiences`.
  Written only when the set really changed: an edit that leaves the audiences
  as they were (a role or type-scope edit, or a save of the same boxes) writes
  nothing, and neither does a create with no audiences. A create that an
  upsert turned into a read of the row already there (the billing recompute
  and the legacy carry insert with `upsert_fields: []`) changed nothing, so it
  writes nothing either: the returned row's id is not the one the insert
  generated.

  Erasure writes none: it clears a membership's audiences through
  `OrgMembership.:erase`, which does not declare this change.

  The target is the account (target type `user`); the event lands in the log
  of the membership's site, whichever site the acting admin is viewing. The
  person is the actor when it is a user; the billing recompute has none.

  Metadata (comma-joined, sorted audience names; an empty set is left out, and
  a list too long for one value ends in a count of the names left out, see
  `join/1`):

    * `added` / `removed` — what the write put in and took out;
    * `audiences` / `previous_audiences` — the whole set after and before;
    * `via` — which write it was: the Ash context's `kiln_audience_via` when
      the caller names it, else `"console"` (the audiences panel's save,
      `:change_audiences`, or its first membership for a membership-less
      account, which `KilnCMS.Accounts.SiteAudiences` marks), `"edit"` (a
      membership edit, `:update`), `"create"` (a new membership with audiences), `"billing"` (the
      entitlement recompute, Ash context `kiln_billing: true`) or
      `"legacy_carry"` (`KilnCMS.Accounts.LegacyAffiliation` copying a legacy
      account's audiences onto its first membership, context
      `kiln_legacy_carry: true`, which grants nothing it did not hold).
  """
  use Ash.Resource.Change

  alias KilnCMS.Security.Changes.Record
  alias KilnCMS.Security.Event

  @impl true
  def change(changeset, _opts, context) do
    Record.change(
      changeset,
      [
        type: &type/2,
        tenant: fn record, _changeset -> record.organization_id end,
        target: fn record, _changeset -> {"user", record.user_id} end,
        metadata: &metadata/2
      ],
      context
    )
  end

  defp type(record, changeset) do
    if inserted?(record, changeset) and previous(changeset) != current(record),
      do: :audiences_changed
  end

  # An upsert that met the row already there returns that row: nothing was
  # inserted, so nothing changed.
  defp inserted?(record, %{action: %{type: :create}} = changeset),
    do: Ash.Changeset.get_attribute(changeset, :id) == record.id

  defp inserted?(_record, _changeset), do: true

  defp metadata(record, changeset) do
    previous = previous(changeset)
    current = current(record)

    %{
      "added" => join(current -- previous),
      "removed" => join(previous -- current),
      "audiences" => join(current),
      "previous_audiences" => join(previous),
      "via" => via(changeset)
    }
  end

  defp via(changeset) do
    cond do
      is_binary(changeset.context[:kiln_audience_via]) -> changeset.context[:kiln_audience_via]
      changeset.context[:kiln_legacy_carry] == true -> "legacy_carry"
      changeset.context[:kiln_billing] == true -> "billing"
      changeset.action.name == :change_audiences -> "console"
      changeset.action.type == :create -> "create"
      true -> "edit"
    end
  end

  # A create has no set before it. An update's data is the row as it was
  # read (for `:change_audiences`, re-read under its lock).
  defp previous(%{action: %{type: :create}}), do: []
  defp previous(changeset), do: normalize(changeset.data.audiences)

  defp current(record), do: normalize(record.audiences)

  defp normalize(audiences) when is_list(audiences), do: audiences |> Enum.uniq() |> Enum.sort()
  defp normalize(_audiences), do: []

  @doc """
  `audiences` as one metadata value: names comma-joined, `nil` for none (the
  sanitizer drops it rather than store `""`).

  An event's metadata value is capped at 200 characters, and the sanitizer
  would cut a longer one mid-name. So a list
  that does not fit keeps as many whole names as fit beside a marker of how
  many were left out: `"a,b,…+3"`.
  """
  @spec join([atom() | String.t()]) :: String.t() | nil
  def join([]), do: nil

  def join(audiences) do
    names = Enum.map(audiences, &to_string/1)
    max = Event.max_metadata_value()
    whole = Enum.join(names, ",")

    if String.length(whole) <= max,
      do: whole,
      else: shortened(names, length(names) - 1, max)
  end

  defp shortened(names, kept, max) do
    marker = "…+#{length(names) - kept}"

    value =
      case Enum.take(names, kept) do
        [] -> marker
        taken -> Enum.join(taken, ",") <> "," <> marker
      end

    if kept == 0 or String.length(value) <= max,
      do: value,
      else: shortened(names, kept - 1, max)
  end
end
