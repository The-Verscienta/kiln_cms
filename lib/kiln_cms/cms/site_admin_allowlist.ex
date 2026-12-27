defmodule KilnCMS.CMS.SiteAdminAllowlist do
  @moduledoc """
  The networks a site's console and sign-in may be reached from (#2248): IPv4
  and IPv6 addresses and ranges, such as an office or a VPN. An empty list (the
  default, and a site with no row) means off: every network is admitted.

  `restrict_sign_in` (#2493, on by default) says whether the list also gates
  sign-in: `/sign-in` and the rest of the sign-in family, and the headless
  `POST /api/auth/sign_in`. Turned off, members sign in from anywhere while the
  console, `/setup` and their live sessions stay behind the list. It has no
  effect while the list is empty.

  `KilnCMS.Security.AdminAllowlist` reads it for the gates; see that module for
  what is covered, what it costs and why it fails closed. The site decides:
  there is no operator ceiling (ADR 0018 constrains a site against one only
  where a looser value costs the deployment, and a looser list costs only the
  site). The operator's levers are a way back in, never a ceiling:
  `operator_override` below, run by `KilnCMS.Release.admin_allowlist/1`, and
  the `KILN_ADMIN_ALLOWLIST_DISABLED` switch.

  ## Writing it

  `:save` (and `:update`) normalise every entry (`Cidr.allowable/1`: masked,
  compressed, no loopback, nothing wider than `/8` or `/16`), drop duplicates
  and refuse more than 100. Then `KilnCMS.CMS.Changes.RefuseAdminLockout`
  refuses a non-empty list that does not admit the address of the person
  saving it, or that it cannot check that against. There is no "confirm
  anyway": a list that excludes you is an immediate, total lock-out.

  Every person's save records `admin_allowlist_changed` (counts and on/off,
  never the entries). Turning it off is saving `[]`, so off has one path and
  one audit trail; `:destroy` is refused to everyone.

  ## The operator's override

  `operator_override` only widens an active list (`add:`) or empties it
  (`clear: true`), so it can never lock anyone out, and records
  `admin_allowlist_overridden` in its transaction. Adding to a list that is
  off is refused: that would turn the list on from a shell, and lock out
  every admin. Only the `:operator` system actor may run it; an admin is
  refused.

  Not an API surface: absent from JSON:API, GraphQL and MCP.
  """
  use KilnCMS.CMS.OrgSettings,
    table: "site_admin_allowlist",
    accept: [:cidrs, :restrict_sign_in],
    # The pending columns are never input, but a conflicting `:save` must
    # overwrite them: `DeferNarrowingAdminAllowlist` sets them on every save,
    # to the new list (narrowing) or to nil (applied at once).
    upsert_fields: [
      :cidrs,
      :restrict_sign_in,
      :pending_cidrs,
      :pending_restrict_sign_in,
      :pending_at,
      :pending_active_hash
    ],
    save_changes: [
      KilnCMS.CMS.Changes.NormalizeAdminAllowlist,
      KilnCMS.CMS.Changes.RefuseAdminLockout,
      KilnCMS.CMS.Changes.DeferNarrowingAdminAllowlist
    ],
    read: :admin,
    audit: {:change, KilnCMS.CMS.Changes.RecordAdminAllowlistChange},
    admin_columns: [:cidrs, :restrict_sign_in, :updated_at],
    system_actions: [
      read: [:admin_allowlist, :operator],
      lapsed_pending: :admin_allowlist,
      lapse_pending: :admin_allowlist,
      operator_override: :operator
    ]

  @max_entries 100
  @pending_window_seconds 600

  @doc "The most entries a list may hold."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max_entries

  @doc "How long a pending list waits for a confirmation, in seconds (#2494): 10 minutes, fixed."
  @spec pending_window_seconds() :: pos_integer()
  def pending_window_seconds, do: @pending_window_seconds

  @doc """
  The row's pending list (#2494) while it can still be confirmed at `now`:
  `%{cidrs: [...], restrict_sign_in: boolean, expires_at: DateTime}`, or `nil`
  when there is none or it has lapsed. Lapsing is decided here, on read: no
  job reverts anything, because nothing was ever applied. (The lapse sweep,
  #3941, only records it and clears the columns.)
  """
  @spec pending(struct() | nil, DateTime.t()) ::
          %{cidrs: [String.t()], restrict_sign_in: boolean(), expires_at: DateTime.t()} | nil
  def pending(row, now \\ DateTime.utc_now())

  def pending(%{pending_at: %DateTime{} = at, pending_cidrs: cidrs} = row, now)
      when is_list(cidrs) do
    expires_at = DateTime.add(at, @pending_window_seconds, :second)

    if DateTime.compare(now, expires_at) == :lt do
      %{
        cidrs: cidrs,
        restrict_sign_in: Map.get(row, :pending_restrict_sign_in) != false,
        expires_at: expires_at
      }
    end
  end

  def pending(_row, _now), do: nil

  @doc """
  The row's pending list once its time has run out at `now` (#3941), as
  `%{cidrs: [...], restrict_sign_in: boolean}`: one nobody confirmed or
  discarded, whose columns are still to be cleared. `nil` when there is none
  or it can still be confirmed.
  """
  @spec lapsed(struct() | nil, DateTime.t()) ::
          %{cidrs: [String.t()], restrict_sign_in: boolean()} | nil
  def lapsed(row, now \\ DateTime.utc_now())

  def lapsed(%{pending_at: %DateTime{}, pending_cidrs: cidrs} = row, now) when is_list(cidrs) do
    if is_nil(pending(row, now)),
      do: %{cidrs: cidrs, restrict_sign_in: Map.get(row, :pending_restrict_sign_in) != false}
  end

  def lapsed(_row, _now), do: nil

  @doc "Every pending column set to nil: what a write that ends a pending list stores."
  @spec no_pending() :: %{atom() => nil}
  def no_pending do
    %{
      pending_cidrs: nil,
      pending_restrict_sign_in: nil,
      pending_at: nil,
      pending_active_hash: nil
    }
  end

  @doc """
  The fingerprint of the active setting a pending list was judged against
  (#3941): the active entries in any order, whether they gate sign-in, and the
  pending list's own `pending_at`.

  `pending_at` ties the hash to one pending list. A node still running a
  release without the column replaces the pending list and leaves the hash of
  the one before it in the row; that hash must not vouch for the new list.
  """
  @spec active_hash([String.t()] | nil, boolean() | nil, DateTime.t()) :: String.t()
  def active_hash(cidrs, restrict_sign_in, %DateTime{} = pending_at) do
    fields = [
      "admin-allowlist-active-v1",
      if(restrict_sign_in == false, do: "open", else: "restricted"),
      pending_at |> DateTime.to_unix(:microsecond) |> Integer.to_string()
      | cidrs |> List.wrap() |> Enum.uniq() |> Enum.sort()
    ]

    :sha256 |> :crypto.hash(Enum.join(fields, "\n")) |> Base.encode16(case: :lower)
  end

  @doc """
  Is the active setting still the one the row's pending list was judged
  against? `false` when the row holds no hash: a pending list saved by a
  release that did not store one is never taken as a match.
  """
  @spec judged_against_active?(struct()) :: boolean()
  def judged_against_active?(%{pending_active_hash: hash, pending_at: %DateTime{} = at} = row)
      when is_binary(hash),
      do: Plug.Crypto.secure_compare(hash, active_hash(row.cidrs, row.restrict_sign_in, at))

  def judged_against_active?(_row), do: false

  # Set on the record a `:save` returns, for the page's flash (#3941).
  @dropped_key :admin_allowlist_dropped_pending?

  @doc false
  def put_dropped_pending(record), do: Ash.Resource.put_metadata(record, @dropped_key, true)

  @doc """
  Did the `:save` that returned this record end a pending list that could
  still have been confirmed, by applying at once or by replacing it (#3941)?
  """
  @spec dropped_pending?(struct()) :: boolean()
  def dropped_pending?(record), do: Ash.Resource.get_metadata(record, @dropped_key) == true

  actions do
    # #3941: every site's pending list whose time ran out, for the lapse sweep
    # (`KilnCMS.Security.AdminAllowlistLapseWorker`). Cross-site by nature, so
    # a sanctioned `multitenancy :bypass` read, the system's alone (policies).
    read :lapsed_pending do
      description "Pending lists saved at or before a time, on every site (the lapse sweep)."
      multitenancy :bypass
      argument :saved_by, :utc_datetime_usec, allow_nil?: false
      filter expr(not is_nil(pending_cidrs) and pending_at <= ^arg(:saved_by))
      prepare build(sort: [pending_at: :asc])
    end

    # #3941: clear a pending list whose time ran out and record that it lapsed.
    # Locked, so whichever write ends the list first is the one that records it.
    update :lapse_pending do
      description "Clear a pending list nobody confirmed in time, and record the lapse."
      accept []
      require_atomic? false

      change get_and_lock_for_update()
      change KilnCMS.CMS.Changes.LapsePendingAdminAllowlist
    end

    update :operator_override do
      description "Widen or empty the list from the server (KilnCMS.Release.admin_allowlist/1)."
      accept []
      require_atomic? false

      argument :add, :string
      argument :clear, :boolean, default: false

      # Re-read and lock the row in the transaction: the list is widened from
      # what is stored now, so a console save that committed after the caller
      # read the row is not overwritten.
      change get_and_lock_for_update()
      change KilnCMS.CMS.Changes.OperatorOverrideAdminAllowlist
    end

    # #2494: apply the pending list. A controller action
    # (`POST /editor/admin-allowlist/confirm`), so the address checked is the
    # HTTP request's, which has already passed the active list's gate.
    update :confirm_pending do
      description "Apply the pending list, from an address it admits, before it lapses."
      accept []
      require_atomic? false

      # The `pending_at` of the list the confirmer was shown. Another save in
      # between replaces the pending list; confirming must not apply one
      # nobody here looked at.
      argument :pending_at, :utc_datetime_usec, allow_nil?: false

      # Locked, so a save, a discard or the operator's override that commits
      # first is what this confirms (or finds nothing to confirm).
      change get_and_lock_for_update()
      change KilnCMS.CMS.Changes.ConfirmPendingAdminAllowlist
    end

    # #2494: drop the pending list; the active one stays.
    update :discard_pending do
      description "Drop the pending list and keep the active one."
      accept []
      require_atomic? false

      change get_and_lock_for_update()
      change KilnCMS.CMS.Changes.DiscardPendingAdminAllowlist
    end
  end

  changes do
    # Bust the compiled list on every node and tell the site's open console and
    # sign-in pages, once the write commits.
    change KilnCMS.CMS.Changes.AdminAllowlistChanged, on: [:create, :update]
  end

  policies do
    # The way back in from the server, and nothing else. ANDed with the
    # OrgSettings write policy, which admits an org admin for any update: this
    # one refuses everyone but the operator.
    policy action(:operator_override) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: [:operator], action: [:operator_override]}
    end

    # The lapse sweep's two actions (#3941), refused to every person: the read
    # crosses sites, and a lapse is nobody's decision. ANDed like the one above.
    policy action([:lapsed_pending, :lapse_pending]) do
      authorize_if {KilnCMS.Checks.SystemActor,
                    subsystem: [:admin_allowlist], action: [:lapsed_pending, :lapse_pending]}
    end

    # Off is `save(cidrs: [])`: one path, one audit trail.
    policy action(:destroy) do
      forbid_if always()
    end
  end

  attributes do
    attribute :cidrs, {:array, :string} do
      allow_nil? false
      default []
      public? true
      # The cap users see is enforced (after de-duplication, with its own
      # message) by `NormalizeAdminAllowlist`; this is only a backstop, set
      # well above it so Ash's generic message never pre-empts that one.
      constraints max_length: @max_entries * 10, items: [max_length: 64]
    end

    # Does the list gate sign-in too (#2493)? On by default, so a site that
    # had a list before this setting existed keeps what it had. `:save` is an
    # upsert, and a defaulted column is always carried on its create side: a
    # save that leaves this out resets it to `true`. Every writer passes both.
    attribute :restrict_sign_in, :boolean do
      allow_nil? false
      default true
      public? true
    end

    # A narrowing save waiting for its confirmation (#2494): the list and the
    # sign-in setting it would apply, and when it was saved. The gates never
    # read these; `pending/2` says whether they are still live (10 minutes).
    # Written only by the changes: `DeferNarrowingAdminAllowlist` on a save,
    # cleared by a confirm, a discard, an applied save, the operator's override
    # or the lapse sweep (#3941). A release that does not know them enforces the
    # active list, which is what this one enforces too.
    attribute :pending_cidrs, {:array, :string} do
      public? true
      writable? false
      constraints max_length: @max_entries * 10, items: [max_length: 64]
    end

    attribute :pending_restrict_sign_in, :boolean do
      public? true
      writable? false
    end

    attribute :pending_at, :utc_datetime_usec do
      public? true
      writable? false
    end

    # What the active list was when the pending one was saved (`active_hash/3`,
    # #3941). A confirm is refused unless it still matches, and when it is nil:
    # a pending list saved by a release without this column.
    attribute :pending_active_hash, :string do
      public? false
      writable? false
      constraints max_length: 64
    end
  end
end
