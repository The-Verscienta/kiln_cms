defmodule KilnCMSWeb.RegistrationsLive do
  @moduledoc """
  The registration queue (`/editor/registrations`, #2251): who has signed up on
  this site and is waiting for an administrator, and the switch that makes them
  wait.

  With `KilnCMS.CMS.SiteRegistration` `approval_required` on, a self-registration
  on this site's host creates the account and a `:pending` membership here
  (`KilnCMS.Accounts.Changes.QueueRegistration`). The account can sign in but
  holds nothing until an admin approves it on this page; approving makes it a
  viewer here, rejecting keeps the account and marks the row rejected. A second
  switch, `approval_for_site_sso` (#2514), does the same for a new account this
  site's own single sign-on provisions; the two are independent.

  Applicants who have confirmed their address can be approved or rejected; the
  ones who have not can only be rejected, since anyone can register an address
  they do not own. The Rejected view lists those turned away. A row a platform
  admin gave audiences while it waited (#2783) says so ("Approving also
  grants: …"), and so does the approval's confirmation (#3396): approving
  makes them live.

  A third setting, `rejected_accounts` (#2514), erases an unconfirmed
  applicant's account when it is rejected, if nothing else hangs off it. The
  confirmation on such a row then says so, and only then does the click ask
  for the erasure (`erase: true`): an admin is never surprised by an erasure
  the dialog did not warn of.

  A fourth, `expire_unconfirmed_after_days` (#2515), turns away a
  registration still unconfirmed after that many days
  (`KilnCMS.Accounts.Registrations.ExpiryWorker`, daily). Only a standing admin
  may change it: for anyone else the field is disabled and a save keeps the
  stored value. When the job is off on this server
  (`ExpiryWorker.enabled?/0`) the page says so beside the field.

  Deciding takes a **standing** admin of this site (#2515): an admin by a
  temporary grant sees the queue without **Approve** or **Reject**, and a note
  saying why (`@can_decide?`, the reject policy's own answer). The actions
  refuse such an actor anyway; the page only stops offering what would fail.

  Each list pages on its own (`Registrations.page/2`, "Load more"): confirmed
  applicants first and apart, so a wave of unconfirmed sign-ups cannot push the
  ones an admin can approve off the page. The headings count from bounded
  reads (`Registrations.pending_count/2`), not from the rows loaded. A decision
  takes its row out of the list in place rather than reloading from the first
  page.

  **Invite someone** (#2451) is how a site admin brings people onto their own
  site: an address and a tier, *Editor* or *Viewer*, sent through
  `Invitation.:add_or_invite`, with this site's invitations listed beneath to
  resend or revoke. Shown to an actor the action would admit: a standing
  admin of this site (`KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg`) or
  a platform admin. A site admin's invite never adds an account or approves
  a registration and says nothing about whether the address has an account
  (`KilnCMS.Accounts.Invitations.AddOrInvite`); a platform admin's does what
  the Team page's "Add or invite" does, where admin-tier invitations and
  custom roles are sent. Resend and revoke show on the rows the actor may act
  on (`can_resend_invitation?/3`, `can_revoke_invitation?/3`): for a site
  admin, those below admin tier with no custom role.

  Scoped to the request's org, in the `:admin_routes` live session. Nothing here
  decides who may act: the queue read and both decisions are
  `OrgMembership` actions run as the signed-in user, whose policies admit an
  admin of the membership's own org, and the invitations are `Invitation`
  actions run as the signed-in user with the request's org as the tenant, so
  every event is re-authorized by the action it runs.
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.SendInvitation
  alias KilnCMS.Accounts.ConsoleOrigin
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Accounts.Registrations.Erasure
  alias KilnCMS.Accounts.Registrations.ExpiryWorker
  alias KilnCMS.Accounts.SiteSso
  alias KilnCMS.CMS
  alias KilnCMS.Notifications
  alias KilnCMSWeb.PromotionWarning
  alias KilnCMSWeb.RoleGrantForm

  import KilnCMSWeb.RoleDisplay, only: [invited_role_label: 1, role_label: 1]

  @impl true
  def mount(_params, _session, socket) do
    # Opening the queue reads its notice (#2251), and BEFORE the lists load
    # (`handle_params/3`), not after: an applicant who confirms in between
    # then leaves a fresh unread notice behind. Marked after, the notice for
    # someone this page never listed could be swept as read with them.
    # Connected only, so the static render does not mark it twice.
    if connected?(socket), do: mark_notice_read(socket)

    {:ok,
     socket
     |> assign(:page_title, gettext("Registrations"))
     |> assign(
       :registration_enabled?,
       Application.get_env(:kiln_cms, :registration_enabled, true)
     )
     |> assign(:status, :pending)
     |> assign(:lists, %{})
     |> assign(:counts, %{})
     |> assign(:invite_form, invite_form())
     |> assign(:invite_rejected?, false)
     |> assign(:selected, MapSet.new())
     |> assign(:bulk_running?, false)
     |> assign(:bulk_form, bulk_form())
     |> assign_can_decide()
     |> load_settings()
     |> load_invitations()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    status = if params["status"] == "rejected", do: :rejected, else: :pending
    {:noreply, socket |> assign(:status, status) |> load_queue()}
  end

  @impl true
  def handle_event("approve", %{"id" => id}, socket) when is_binary(id),
    do: decide(socket, id, :approve)

  # `erase` is what the confirmation showed; the action still decides, from
  # the site's setting, the actor and the account, whether anything is erased.
  def handle_event("reject", %{"id" => id} = params, socket) when is_binary(id),
    do: decide(socket, id, {:reject, params["erase"] == "true"})

  # The next page of one list, after the last entry shown. The read is the
  # actor's own, so it is authorized again like the first.
  def handle_event("load_more", %{"list" => list}, socket) when is_binary(list) do
    case Enum.find(Map.keys(socket.assigns.lists), &(Atom.to_string(&1) == list)) do
      nil -> {:noreply, socket}
      key -> {:noreply, load_page(socket, key)}
    end
  end

  # Bulk rejection (#2515): a row picked or unpicked. Only rows of the
  # Waiting lists this page loaded; the run re-reads them through the queue.
  def handle_event("toggle_select", %{"id" => id}, socket) when is_binary(id) do
    if socket.assigns.can_decide? and
         match?({key, _entry} when key != :rejected, find_entry(socket, id)) do
      selected = socket.assigns.selected

      selected =
        if MapSet.member?(selected, id),
          do: MapSet.delete(selected, id),
          else: MapSet.put(selected, id)

      {:noreply, assign(socket, :selected, selected)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("bulk_reject_selected", _params, socket) do
    case MapSet.to_list(socket.assigns.selected) do
      [] -> {:noreply, socket}
      ids -> {:noreply, start_bulk(socket, {:ids, ids})}
    end
  end

  def handle_event("bulk_reject_older", %{"bulk" => %{"days" => days}}, socket)
      when is_binary(days) do
    case Integer.parse(String.trim(days)) do
      {days, ""} when days >= 1 ->
        if days <= Registrations.bulk_max_days(),
          do: {:noreply, start_bulk(socket, {:unconfirmed_older_than, days})},
          else: {:noreply, bulk_days_refused(socket)}

      _not_a_count ->
        {:noreply, bulk_days_refused(socket)}
    end
  end

  # "This address was rejected here" (#2515), as the address is typed.
  def handle_event("validate_invite", %{"invite" => %{"email" => email} = params}, socket)
      when is_binary(email) do
    {:noreply,
     socket
     |> assign(:invite_form, to_form(Map.take(params, ["email", "role"]), as: :invite))
     |> assign(:invite_rejected?, rejected_here?(socket, email))}
  end

  def handle_event("save_settings", %{"registration" => params}, socket) when is_map(params) do
    case CMS.save_site_registration(
           %{
             registration_closed: params["registration_closed"] == "true",
             approval_required: params["approval_required"] == "true",
             approval_for_site_sso: site_sso_approval(socket, params),
             rejected_accounts: rejected_accounts(params["rejected_accounts"]),
             expire_unconfirmed_after_days: expiry_days(socket, params)
           },
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org,
           context: socket.assigns.security_context
         ) do
      {:ok, _row} ->
        erase_before? = socket.assigns.erase_unconfirmed?

        socket =
          socket |> put_flash(:info, gettext("Registration settings saved.")) |> load_settings()

        # The reject dialogs predict erasures only while the site erases, so
        # a switch of that setting re-reads the lists with (or without) them.
        if socket.assigns.erase_unconfirmed? == erase_before?,
          do: {:noreply, socket},
          else: {:noreply, load_queue(socket)}

      {:error, error} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           ash_error_message(error,
             forbidden: gettext("You don't have permission to change this site's registration."),
             fallback: gettext("The registration settings could not be saved."),
             labels: %{
               registration_closed: gettext("Close registration on this site"),
               approval_required:
                 gettext("New registrations wait for an administrator's approval"),
               approval_for_site_sso:
                 gettext(
                   "People who join through this site's single sign-on wait for approval too"
                 ),
               rejected_accounts: gettext("When you reject someone"),
               expire_unconfirmed_after_days:
                 gettext("Turn away unconfirmed registrations after (days)")
             }
           )
         )}
    end
  end

  # "Invite someone" (#2451). Viewer unless the form says Editor, the two it
  # offers: anything else a client sends is the least-privileged tier (the
  # action would refuse a site admin any other anyway).
  def handle_event("invite", %{"invite" => %{"email" => email} = params}, socket)
      when is_binary(email) do
    %{current_user: actor, current_org: org} = socket.assigns
    email = String.trim(email)
    # Asked before the send: an invitation that approves the registration
    # would no longer be listed as rejected.
    rejected? = rejected_here?(socket, email)

    result =
      Accounts.add_or_invite_member(
        %{organization_id: org.id, email: email, role: invite_tier(params["role"])},
        actor: actor,
        tenant: org,
        context: socket.assigns.security_context
      )

    {:noreply, socket |> invited(email, result, rejected?) |> assign(:invite_rejected?, false)}
  end

  # Looked up in the loaded `@invitations` (this org's rows only), so a
  # crafted id from another site matches nothing; the action re-authorizes.
  def handle_event("resend_invitation", %{"id" => id}, socket) when is_binary(id) do
    socket =
      with {:ok, invitation} <- get_invitation(socket, id),
           {:ok, _resent} <-
             Accounts.resend_invitation(invitation, %{}, invitation_opts(socket)) do
        socket
        |> load_invitations()
        |> put_flash(
          :info,
          gettext("Invitation sent again to %{email}.", email: invitation.email)
        )
      else
        {:error, :not_found} -> socket
        {:error, error} -> put_flash(socket, :error, invite_error_message(error, socket))
      end

    {:noreply, socket}
  end

  def handle_event("revoke_invitation", %{"id" => id}, socket) when is_binary(id) do
    socket =
      with {:ok, invitation} <- get_invitation(socket, id),
           :ok <- Accounts.revoke_invitation(invitation, invitation_opts(socket)) do
        socket |> load_invitations() |> put_flash(:info, gettext("Invitation revoked."))
      else
        {:error, :not_found} -> socket
        _error -> put_flash(socket, :error, gettext("Couldn't revoke that invitation."))
      end

    {:noreply, socket}
  end

  # A pushed payload is client-chosen; give the guarded heads above somewhere
  # to fall (#764).
  def handle_event(event, _params, socket)
      when event in ~w(approve reject save_settings load_more invite resend_invitation revoke_invitation
                       toggle_select bulk_reject_older validate_invite),
      do: {:noreply, socket}

  @impl true
  def handle_async(:bulk_reject, {:ok, {:ok, result}}, socket) do
    {:noreply,
     socket
     |> assign(:bulk_running?, false)
     |> assign(:selected, MapSet.new())
     |> put_flash(:info, bulk_message(result))
     |> load_queue()}
  end

  def handle_async(:bulk_reject, {:ok, {:error, error}}, socket) do
    {:noreply,
     socket
     |> assign(:bulk_running?, false)
     |> put_flash(:error, error_message(error))
     |> load_queue()}
  end

  def handle_async(:bulk_reject, {:exit, _reason}, socket) do
    {:noreply,
     socket
     |> assign(:bulk_running?, false)
     |> put_flash(
       :error,
       gettext(
         "The bulk rejection stopped before it finished. Rows already rejected stay rejected; the lists below are up to date."
       )
     )
     |> load_queue()}
  end

  # One run at a time, and only for an actor who may decide here; the run
  # checks both again (`Registrations.bulk_reject/3`), and so does each row.
  # In a task, so a run of up to `Registrations.bulk_cap/0` transactions does
  # not hold the page.
  defp start_bulk(%{assigns: %{bulk_running?: true}} = socket, _mode), do: socket
  defp start_bulk(%{assigns: %{can_decide?: false}} = socket, _mode), do: socket

  defp start_bulk(socket, mode) do
    %{current_user: actor, current_org: org, security_context: context} = socket.assigns
    opts = [actor: actor, context: context, erase?: socket.assigns.erase_unconfirmed?]

    # A selection's confirmation said which rows are erased (#2515), so only
    # those may be; the "older than" one names no rows, so it doesn't narrow.
    opts =
      case mode do
        {:ids, _ids} ->
          Keyword.put(opts, :erase_ids, erasing_selected(socket.assigns, opts[:erase?]))

        _older ->
          opts
      end

    socket
    |> assign(:bulk_running?, true)
    |> start_async(:bulk_reject, fn -> Registrations.bulk_reject(org, mode, opts) end)
  end

  # The selected rows predicted to be erased (`Registrations.page/2`'s
  # `erases?`), when the site erases at all.
  defp erasing_selected(_assigns, false), do: []

  defp erasing_selected(%{lists: lists, selected: selected}, true) do
    for %{erases?: true, membership: %{id: id}} <- entries(lists, :unconfirmed),
        MapSet.member?(selected, id),
        do: id
  end

  defp bulk_days_refused(socket),
    do:
      put_flash(
        socket,
        :error,
        gettext("Enter a number of days from 1 to %{max}.", max: Registrations.bulk_max_days())
      )

  defp bulk_message(result) do
    counts =
      if result.erased > 0,
        do:
          gettext(
            "%{rejected} rejected (%{erased} accounts erased, %{kept} kept), %{skipped} skipped.",
            rejected: result.rejected,
            erased: result.erased,
            kept: result.kept,
            skipped: result.skipped
          ),
        else:
          gettext("%{rejected} rejected, %{kept} kept, %{skipped} skipped.",
            rejected: result.rejected,
            kept: result.kept,
            skipped: result.skipped
          )

    [
      counts,
      result.erasure_refused > 0 &&
        ngettext(
          "%{count} couldn't be erased, so it's still waiting.",
          "%{count} couldn't be erased, so they're still waiting.",
          result.erasure_refused
        ),
      result.more? &&
        gettext("More are waiting: at most %{cap} are rejected at a time.",
          cap: Registrations.bulk_cap()
        )
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(" ")
  end

  # Whether this site rejected the address's registration (#2515), through
  # the actor's own queue read: nothing the Rejected list doesn't show them.
  defp rejected_here?(socket, email) do
    email = String.trim(email)

    String.contains?(email, "@") and
      MapSet.member?(
        Registrations.rejected_among(socket.assigns.current_org, [email],
          actor: socket.assigns.current_user
        ),
        String.downcase(email)
      )
  end

  # The site-SSO switch is offered only when the site has its own single
  # sign-on (#2515). Otherwise it is disabled, which posts only its hidden
  # "false": the stored value is kept rather than turned off by a save of the
  # other settings. Asked again here, not taken from the page.
  defp site_sso_approval(socket, params) do
    if SiteSso.configured?(socket.assigns.current_org),
      do: params["approval_for_site_sso"] == "true",
      else: (current_row(socket) || %{approval_for_site_sso: false}).approval_for_site_sso
  end

  # Always sent, so the `:save` upsert never resets a stored expiry (#2515).
  # From the form only for a standing admin of this site, asked again here;
  # for anyone else the field is disabled and posts nothing, so the stored
  # value is kept (the action refuses them a change anyway), as it is when
  # the field is missing from the post. Blank is "never"; anything else goes
  # to the action as typed, whose constraints decide.
  defp expiry_days(socket, params) do
    %{current_user: actor, current_org: org} = socket.assigns

    with days when is_binary(days) <- params["expire_unconfirmed_after_days"],
         true <- Registrations.standing_admin?(actor, org && org.id) do
      if String.trim(days) == "", do: nil, else: String.trim(days)
    else
      _absent_or_not_standing -> stored_expiry_days(socket)
    end
  end

  defp stored_expiry_days(socket), do: socket |> current_row() |> stored_days()

  defp invite_tier("editor"), do: :editor
  defp invite_tier(_viewer_or_anything_else), do: :viewer

  defp invitation_opts(socket),
    do: [
      actor: socket.assigns.current_user,
      tenant: socket.assigns.current_org,
      context: socket.assigns.security_context
    ]

  defp get_invitation(socket, id) do
    case Enum.find(socket.assigns.invitations, &(&1.invitation.id == id)) do
      nil -> {:error, :not_found}
      %{invitation: invitation} -> {:ok, invitation}
    end
  end

  # A platform admin's add may have approved a registration listed above, so
  # the queue is read again whenever someone became a member.
  defp invited(socket, email, {:ok, %{outcome: outcome}}, rejected?)
       when outcome in [:invited, :reinvited] do
    message =
      if rejected?,
        do:
          gettext(
            "Invitation sent to %{email}. Their registration here was rejected; if they accept, they join anyway.",
            email: email
          ),
        else: gettext("Invitation sent to %{email}.", email: email)

    socket
    |> assign(:invite_form, invite_form())
    |> load_invitations()
    |> put_flash(:info, message)
  end

  defp invited(socket, _email, {:ok, added}, _rejected?) do
    socket
    |> assign(:invite_form, invite_form())
    |> load_invitations()
    |> load_queue()
    |> put_flash(:info, added_message(added))
  end

  defp invited(socket, _email, {:error, error}, _rejected?),
    do: put_flash(socket, :error, invite_error_message(error, socket))

  defp added_message(%{outcome: :approved}),
    do: gettext("Their registration on this site is approved, and they are now a member.")

  # An account with no membership kept its higher legacy tier rather than take
  # the one picked (#3178); never a viewer.
  defp added_message(%{outcome: :kept_legacy_tier, membership: %{role: :admin}}),
    do:
      gettext(
        "They were already an admin here, above the tier you picked; nothing was lowered. Use Edit on Team to change it."
      )

  defp added_message(%{outcome: :kept_legacy_tier, membership: %{role: :editor}}),
    do:
      gettext(
        "They were already an editor here, above the tier you picked; nothing was lowered. Use Edit on Team to change it."
      )

  defp added_message(%{outcome: :approved_over_rejection}),
    do:
      gettext(
        "Their registration on this site had been rejected; it's now approved, and they are a member."
      )

  defp added_message(_added), do: gettext("Member added to this site.")

  # What the inviter is told when an address could not be invited. A site
  # admin never sees `:suppressed` or `:already_member`: the action answers
  # them `:undeliverable` and never looks the address up.
  #
  # `:mail_budget` is the per-address budget the inviter's own sends spend:
  # the operator's share for a platform admin, this site's share for anyone
  # else (`KilnCMS.Accounts.AccountThrottle.allow_site_invitation?/2`). A
  # refusal by the ceiling across sites is reported as the generic delivery
  # failure, `:undeliverable`.
  defp invite_error_message(error, socket) do
    case InvitationRefused.reason(error) do
      :already_member ->
        gettext("That person is already on this site.")

      :already_invited ->
        gettext("That address is already invited — resend it from Pending invitations.")

      :suppressed ->
        gettext(
          "That address is on the mail suppression list, so the invitation would not arrive. Clear it under Mail first."
        )

      :undeliverable ->
        gettext("Couldn't send an invitation to that address.")

      :mail_budget ->
        if SendInvitation.platform_send?(socket.assigns.current_user),
          do:
            gettext(
              "That address has been sent too many invitations in the last hour. Try again later."
            ),
          else: gettext("This site has sent that address too many invitations in the last hour.")

      :sender_budget ->
        gettext("You've sent too many invitations in the last hour. Try again later.")

      _other ->
        ash_error_message(error,
          forbidden: gettext("You don't have permission to invite people to this site."),
          fallback: gettext("Couldn't send that invitation."),
          labels: %{
            email: gettext("Email"),
            organization_id: gettext("Email"),
            role: gettext("Site tier")
          }
        )
    end
  end

  # Anything but the one value that erases keeps.
  defp rejected_accounts("erase_unconfirmed"), do: :erase_unconfirmed
  defp rejected_accounts(_keep), do: :keep

  # As the signed-in user, on their own unread notice for this site only —
  # `Notifications.mark_read_about/4` reads and marks as them. A failure costs
  # an unread badge, so it is not the page's business.
  defp mark_notice_read(%{assigns: %{current_user: user, current_org: %{id: org_id}}}) do
    Notifications.mark_read_about(user, org_id, Notifications.Registrations.event(), org_id)
  end

  defp mark_notice_read(_socket), do: :ok

  # Re-authorized by the action itself: approving and rejecting are
  # `OrgMembership` actions whose policy admits only an admin of the row's org,
  # and the row is re-read and locked inside them, so a stale page cannot
  # decide a registration another admin has already decided.
  defp decide(socket, id, outcome) do
    case find_entry(socket, id) do
      nil ->
        {:noreply, socket}

      {key, %{membership: membership, email: email}} ->
        opts = [actor: socket.assigns.current_user, context: socket.assigns.security_context]

        result =
          case outcome do
            :approve -> Accounts.approve_registration(membership, %{}, opts)
            {:reject, erase?} -> Accounts.reject_registration(membership, %{erase: erase?}, opts)
          end

        {:noreply,
         socket
         |> settle(key, membership.id, outcome, email, result)
         |> approval_warning(outcome, result)}
    end
  end

  # Decided — by this admin, or (refused as no longer pending) by another — so
  # it leaves the list; every other loaded row stays put. Any other refusal
  # leaves it where it was.
  defp settle(socket, key, id, outcome, email, {:ok, membership}) do
    socket
    |> put_flash(:info, decided_message(outcome, email, membership))
    |> drop_entry(key, id)
    |> load_counts()
  end

  defp settle(socket, key, id, _outcome, _email, {:error, error}) do
    socket = put_flash(socket, :error, error_message(error))

    if RegistrationRefused.reason(error) == :not_pending,
      do: socket |> drop_entry(key, id) |> load_counts(),
      else: socket
  end

  # An approval makes the applicant a viewer, and a registration may have
  # waited longer than the grace period of a site that requires two-step
  # sign-in of everyone: they are then held at their first page (#2247). Said
  # with the confirmation, never in its way.
  defp approval_warning(socket, :approve, {:ok, membership}) do
    applicant = Registrations.approved_applicant(membership)

    case PromotionWarning.message(applicant, membership.organization_id, membership.role) do
      nil ->
        socket

      warning ->
        confirmation = Phoenix.Flash.get(socket.assigns.flash, :info)
        put_flash(socket, :info, PromotionWarning.with_confirmation(confirmation, warning))
    end
  end

  defp approval_warning(socket, _outcome, _result), do: socket

  defp find_entry(socket, id) do
    Enum.find_value(socket.assigns.lists, fn {key, %{entries: entries}} ->
      case Enum.find(entries, &(&1.membership.id == id)) do
        nil -> nil
        entry -> {key, entry}
      end
    end)
  end

  defp drop_entry(socket, key, id) do
    list = Map.fetch!(socket.assigns.lists, key)
    entries = Enum.reject(list.entries, &(&1.membership.id == id))

    socket =
      socket
      |> assign(:lists, Map.put(socket.assigns.lists, key, %{list | entries: entries}))
      |> update(:selected, &MapSet.delete(&1, id))

    # Emptied a page that has more behind it: fetch the next, rather than
    # showing "nobody" over rows that are there.
    if entries == [] and list.more?, do: load_page(socket, key), else: socket
  end

  defp decided_message(:approve, email, membership) do
    case granted_audiences(membership) do
      [] ->
        gettext("Approved %{email}. They can now read this site as a viewer. We'll email them.",
          email: email
        )

      audiences ->
        gettext(
          "Approved %{email}. They can now read this site as a viewer, with these audiences: %{audiences}. We'll email them.",
          email: email,
          audiences: Enum.join(audiences, ", ")
        )
    end
  end

  defp decided_message({:reject, erase?}, email, membership) do
    case {erase?, membership.__metadata__[:registration_outcome]} do
      {_asked, :erased} ->
        gettext("Rejected %{email} and erased the account.", email: email)

      {true, _kept} ->
        gettext(
          "Rejected %{email}. The account was kept, because it's more than this registration or it can't be erased right now.",
          email: email
        )

      {false, _kept} ->
        gettext("Rejected %{email}.", email: email)
    end
  end

  @doc false
  # What a refused decision says. Public for the test of the erasure guard's
  # refusal, which the console cannot provoke without breaking the check the
  # guard repeats.
  @spec error_message(term()) :: String.t()
  def error_message(error) do
    if Registrations.erasure_refused?(error),
      do: erasure_refused_message(),
      else: refusal_message(error)
  end

  # The erasure guard refused (#2514, `GuardRegistrationErasure`), or a step of
  # the erasure failed (#4018). Either way the whole rejection rolled back, and
  # saying "you don't have permission" would send the admin looking for the
  # wrong cause. The step and its error are in the server log, for the
  # platform's admins: neither is a site admin's to see.
  defp erasure_refused_message,
    do:
      gettext(
        "The account couldn't be erased, so nothing was changed and the registration is still waiting. Try again, or set When you reject someone to Keep the account."
      )

  defp refusal_message(error) do
    case RegistrationRefused.reason(error) do
      :not_pending ->
        gettext("That registration has already been decided.")

      :unconfirmed ->
        gettext("That person hasn't confirmed their email address yet, so it can't be approved.")

      :erased ->
        gettext("That account was erased, so it can't be approved.")

      _other ->
        ash_error_message(error,
          forbidden: gettext("You don't have permission to decide registrations on this site."),
          fallback: gettext("The registration could not be updated."),
          labels: %{role: gettext("Site tier"), user_id: false, status: false}
        )
    end
  end

  # The lists a tab shows, each with its own `Registrations.page/2` filter.
  defp list_keys(:pending), do: [:confirmed, :unconfirmed]
  defp list_keys(:rejected), do: [:rejected]

  defp list_filter(:confirmed), do: [status: :pending, confirmed: true]
  defp list_filter(:unconfirmed), do: [status: :pending, confirmed: false]
  defp list_filter(:rejected), do: [status: :rejected]

  # Every list of the tab from its first page — on mount and on a tab switch.
  defp load_queue(socket) do
    keys = list_keys(socket.assigns.status)
    socket = assign(socket, :lists, Map.new(keys, &{&1, %{entries: [], more?: false}}))

    keys
    |> Enum.reduce(socket, &load_page(&2, &1))
    |> load_counts()
    |> prune_selected()
  end

  # Keep only picks still shown under Waiting, so the bar's count and the
  # bulk confirmation never count a row decided or gone since it was ticked.
  defp prune_selected(socket) do
    shown =
      for {key, %{entries: entries}} <- socket.assigns.lists,
          key != :rejected,
          entry <- entries,
          into: MapSet.new(),
          do: entry.membership.id

    update(socket, :selected, &MapSet.intersection(&1, shown))
  end

  # One more page of list `key`, appended (a keyset from its last entry).
  defp load_page(socket, key) do
    %{current_user: actor, current_org: org, lists: lists} = socket.assigns
    list = Map.get(lists, key, %{entries: [], more?: false})
    # The prediction behind the reject dialogs (#2515): only where a
    # rejection may erase, so only unconfirmed rows on a site that erases.
    predict? = key == :unconfirmed and socket.assigns.erase_unconfirmed?

    opts =
      [actor: actor, after: List.last(list.entries), predict_erasure: predict?] ++
        list_filter(key)

    list =
      case Registrations.page(org, opts) do
        {:ok, %{entries: page, more?: more?}} -> %{entries: list.entries ++ page, more?: more?}
        {:error, _refused} -> %{list | more?: false}
      end

    assign(socket, :lists, Map.put(lists, key, list))
  end

  # The headings' numbers: bounded reads, so they say how many are waiting
  # rather than how many are loaded.
  defp load_counts(socket) do
    %{current_user: actor, current_org: org} = socket.assigns

    counts =
      Map.new([:confirmed, :unconfirmed], fn key ->
        {key, Registrations.pending_count(org, actor: actor, confirmed: key == :confirmed)}
      end)

    assign(socket, :counts, counts)
  end

  defp count_label(count) do
    if count >= Registrations.count_cap(),
      do: gettext("%{count}+", count: count),
      else: Integer.to_string(count)
  end

  defp entries(lists, key), do: lists |> Map.get(key, %{entries: []}) |> Map.fetch!(:entries)
  defp more?(lists, key), do: lists |> Map.get(key, %{more?: false}) |> Map.fetch!(:more?)

  # Whether this actor may decide registrations here: the reject policy's own
  # answer (a standing admin of this site, #2515), asked of a placeholder row
  # of this org — the policy reads only the row's org. Approve asks the same.
  defp assign_can_decide(%{assigns: %{current_user: actor, current_org: %{id: org_id}}} = socket) do
    # The policy and the standing rule both: `can_*?` asks the policy, which a
    # temporary platform admin passes through the admin bypass, while the
    # action's `StandingAdminOnly` refuses them when it runs.
    can_decide? =
      Accounts.can_reject_registration?(
        actor,
        %OrgMembership{organization_id: org_id, status: :pending},
        %{}
      ) and Registrations.standing_admin?(actor, org_id)

    # A platform admin refused only because the console shares an origin is
    # told that, not that their role is temporary.
    socket
    |> assign(:can_decide?, can_decide?)
    |> assign(:origin_withheld?, not can_decide? and ConsoleOrigin.withholds?(actor))
  end

  defp assign_can_decide(socket),
    do: socket |> assign(:can_decide?, false) |> assign(:origin_withheld?, false)

  # The row's switches, or what a site with no row has.
  defp stored_switches(nil),
    do: %{
      registration_closed: false,
      approval_required: false,
      approval_for_site_sso: false,
      rejected_accounts: :keep
    }

  defp stored_switches(row),
    do:
      Map.take(row, [
        :registration_closed,
        :approval_required,
        :approval_for_site_sso,
        :rejected_accounts
      ])

  defp load_settings(socket) do
    row = current_row(socket)

    %{
      registration_closed: closed?,
      approval_required: required?,
      approval_for_site_sso: site_sso?,
      rejected_accounts: rejected_accounts
    } = stored_switches(row)

    expiry_days = stored_days(row)
    %{current_user: actor, current_org: org} = socket.assigns

    socket
    |> assign(:registration_closed?, closed?)
    |> assign(:approval_required?, required?)
    |> assign(:site_sso?, SiteSso.configured?(org))
    |> assign_expiry(expiry_days)
    # Whether a rejection here erases an unconfirmed account: the site's
    # setting, and a standing admin to do it (a temporary one only rejects).
    |> assign(
      :erase_unconfirmed?,
      rejected_accounts == :erase_unconfirmed and
        Erasure.standing_admin?(actor, org && org.id)
    )
    |> assign(
      :settings_form,
      to_form(
        %{
          "registration_closed" => to_string(closed?),
          "approval_required" => to_string(required?),
          "approval_for_site_sso" => to_string(site_sso?),
          "rejected_accounts" => to_string(rejected_accounts),
          "expire_unconfirmed_after_days" => expiry_days |> to_string() |> blank_to_nil()
        },
        as: :registration
      )
    )
  end

  # The expiry (#2515): its stored days, whether this server runs the job,
  # and whether this actor may change it (a standing admin only).
  defp assign_expiry(%{assigns: %{current_user: actor, current_org: org}} = socket, days) do
    socket
    |> assign(:expiry_days, days)
    |> assign(:expiry_job_enabled?, ExpiryWorker.enabled?())
    |> assign(:can_set_expiry?, Registrations.standing_admin?(actor, org && org.id))
  end

  defp stored_days(%{expire_unconfirmed_after_days: days}), do: days
  defp stored_days(_no_row), do: nil

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp current_row(socket) do
    case CMS.list_site_registration(
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org
         ) do
      {:ok, [row | _rest]} -> row
      _other -> nil
    end
  end

  defp format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  defp invite_form, do: to_form(%{"email" => "", "role" => "viewer"}, as: :invite)

  defp bulk_form, do: to_form(%{"days" => "7"}, as: :bulk)

  # Resending asks first (#2515): it mails a new link and restarts the clock,
  # and for an address whose registration here was rejected, accepting it
  # lets them in after all.
  defp resend_confirm(%{rejected_here?: true, invitation: invitation}),
    do:
      gettext(
        "Send the invitation to %{email} again? Their registration here was rejected; if they accept, they join anyway. The old link stops working.",
        email: invitation.email
      )

  defp resend_confirm(%{invitation: invitation}),
    do:
      gettext("Send the invitation to %{email} again? The old link stops working.",
        email: invitation.email
      )

  # On a site that erases, it says how many of the selected accounts are
  # erased and how many kept (#2515), from the rows' predictions.
  defp bulk_selected_confirm(selected, lists, erase?) do
    count = MapSet.size(selected)

    base =
      ngettext(
        "Reject the selected registration? If the applicant confirmed their address, they're emailed that it wasn't approved.",
        "Reject %{count} selected registrations? Those who confirmed their address are emailed that they weren't approved.",
        count
      )

    erased = length(erasing_selected(%{lists: lists, selected: selected}, erase?))

    cond do
      not erase? ->
        base

      erased == 0 ->
        base <> " " <> gettext("No account is erased; every one is kept.")

      true ->
        base <>
          " " <>
          ngettext(
            "%{count} account is erased and %{kept} kept. Erasing can't be undone.",
            "%{count} accounts are erased and %{kept} kept. Erasing can't be undone.",
            erased,
            kept: count - erased
          )
    end
  end

  defp bulk_older_confirm(erase?) do
    base =
      gettext(
        "Reject every registration older than the days you entered whose address was never confirmed? At most %{cap} are rejected at a time. Nobody who confirmed is rejected.",
        cap: Registrations.bulk_cap()
      )

    if erase?,
      do:
        base <>
          " " <>
          gettext(
            "An account whose address was never confirmed is erased if nothing else uses it; erasing can't be undone."
          ),
      else: base
  end

  # This site's invitations, when the actor may invite here. Whether they may
  # is the action's own decision, asked of a placeholder address (the
  # policies read the org, the tier and the custom role, never the address).
  # Each row carries whether the actor may resend or revoke it.
  defp load_invitations(socket) do
    %{current_user: actor, current_org: org} = socket.assigns
    can_opts = [tenant: org]

    can_invite? =
      Accounts.can_add_or_invite_member?(
        actor,
        %{organization_id: org.id, email: "invitee@example.com", role: :viewer},
        can_opts
      )

    invitations =
      with true <- can_invite?,
           {:ok, invitations} <-
             Accounts.list_invitations_for_org(org.id,
               actor: actor,
               tenant: org,
               load: [:invited_by]
             ) do
        # One read for every row (#2515): the addresses rejected here.
        rejected =
          Registrations.rejected_among(org, Enum.map(invitations, & &1.email), actor: actor)

        Enum.map(invitations, fn invitation ->
          %{
            invitation: invitation,
            rejected_here?:
              MapSet.member?(rejected, String.downcase(to_string(invitation.email))),
            resend?: Accounts.can_resend_invitation?(actor, invitation, %{}, can_opts),
            revoke?: Accounts.can_revoke_invitation?(actor, invitation, can_opts)
          }
        end)
      else
        _refused -> []
      end

    socket
    |> assign(:can_invite?, can_invite?)
    |> assign(:invitations, invitations)
  end

  defp invitation_status(invitation) do
    if Invitations.live?(invitation),
      do: gettext("Expires %{when}", when: RoleGrantForm.format(invitation.expires_at)),
      else: gettext("Expired")
  end

  # The inviter's account, when the actor may read it: a platform admin reads
  # every one, a site admin only their own.
  defp inviter(%{invited_by: %{} = user}), do: user.name || to_string(user.email)
  defp inviter(_invitation), do: nil

  attr :list, :atom, required: true

  defp load_more(assigns) do
    ~H"""
    <div class="mt-4">
      <.button
        id={"registrations-load-more-#{@list}"}
        type="button"
        variant="ghost"
        size="sm"
        phx-click="load_more"
        phx-value-list={@list}
      >
        {gettext("Load more")}
      </.button>
    </div>
    """
  end

  attr :entry, :map, required: true
  attr :status, :atom, required: true
  attr :approvable?, :boolean, default: true
  attr :can_decide?, :boolean, required: true, doc: "whether the actor may approve or reject"
  attr :erase?, :boolean, default: false, doc: "whether the site erases unconfirmed rejections"
  attr :selected, :any, default: nil, doc: "the ids picked for a bulk rejection; nil offers none"

  defp applicant(assigns) do
    ~H"""
    <li
      id={"registration-#{@entry.membership.id}"}
      class="flex flex-wrap items-center justify-between gap-4 py-3"
    >
      <div class="flex min-w-0 items-start gap-3">
        <input
          :if={@can_decide? and @selected != nil}
          id={"select-#{@entry.membership.id}"}
          type="checkbox"
          class="mt-1 size-4 shrink-0 cursor-pointer rounded border-base-300 accent-primary"
          checked={MapSet.member?(@selected, @entry.membership.id)}
          phx-click="toggle_select"
          phx-value-id={@entry.membership.id}
          aria-label={gettext("Select %{email}", email: @entry.email)}
        />
        <div class="min-w-0">
          <p class="truncate font-medium">{@entry.email}</p>
          <p :if={@entry.name} class="truncate text-sm text-base-content/70">{@entry.name}</p>
          <p
            :if={
              @can_decide? and @approvable? and not @entry.erased? and
                granted_audiences(@entry.membership) != []
            }
            id={"registration-audiences-#{@entry.membership.id}"}
            class="mt-1 text-sm text-base-content/70"
          >
            {gettext("Approving also grants: %{audiences}",
              audiences: Enum.join(granted_audiences(@entry.membership), ", ")
            )}
          </p>
          <p :if={@entry.erased?} id={"registration-erased-#{@entry.membership.id}"} class="mt-1">
            <.badge variant="warning">{gettext("Account erased")}</.badge>
          </p>
          <%!-- Rejected by the site's expiry, not by an admin (#2515): it goes
                back to waiting if the applicant confirms their address. --%>
          <p :if={@entry.expired?} id={"registration-expired-#{@entry.membership.id}"} class="mt-1">
            <.badge variant="neutral">{gettext("Turned away automatically")}</.badge>
          </p>
          <p class="mt-0.5 text-xs text-base-content/70">
            {gettext("Registered %{at}", at: format_time(@entry.registered_at))}
            <span :if={@entry.membership.decided_at}>
              · {gettext("Rejected %{at}", at: format_time(@entry.membership.decided_at))}
            </span>
          </p>
        </div>
      </div>
      <div class="flex items-center gap-2">
        <.button
          :if={@can_decide? and @approvable? and not @entry.erased?}
          id={"approve-#{@entry.membership.id}"}
          type="button"
          size="sm"
          phx-click="approve"
          phx-value-id={@entry.membership.id}
          phx-disable-with={gettext("Approving…")}
        >
          <.icon name="hero-check" class="size-4" /> {gettext("Approve")}
        </.button>
        <.button
          :if={@can_decide? and @status == :pending}
          id={"reject-#{@entry.membership.id}"}
          type="button"
          variant="ghost"
          size="sm"
          phx-click="reject"
          phx-value-id={@entry.membership.id}
          phx-value-erase={to_string(erases?(@entry, @erase?))}
          data-confirm={reject_confirm(@entry, erasure(@entry, @erase?))}
          data-confirm-action={gettext("Reject")}
          data-confirm-danger
        >
          <.icon name="hero-x-mark" class="size-4" /> {gettext("Reject")}
        </.button>
      </div>
    </li>
    """
  end

  # The audiences approving grants with the tier (#3396): what a platform
  # admin set on the waiting row (#2783), which approval makes live. `:public`
  # gates nothing, so it is not news.
  defp granted_audiences(%{audiences: audiences}) when is_list(audiences),
    do: audiences |> Enum.reject(&(&1 == :public)) |> Enum.map(&to_string/1)

  defp granted_audiences(_membership), do: []

  # Whether rejecting this entry asks for an erasure: the site erases
  # unconfirmed rejections (#2514), and the page predicted this account is
  # nothing but the registration (#2515). Predicted kept, the click does not
  # ask, so a confirmation that said "kept" never erases.
  defp erases?(%{erases?: true, confirmed?: false, erased?: false}, true), do: true
  defp erases?(_entry, _erase?), do: false

  # What the confirmation says of the account: erased, kept although the site
  # erases, or nothing about erasing (a site that keeps every account).
  defp erasure(entry, true), do: if(erases?(entry, true), do: :erases, else: :kept)
  defp erasure(_entry, false), do: :keeps

  # A confirmed applicant is mailed the rejection (#2251); an unconfirmed one is
  # not, since the address was never proven theirs, and nor is an erased one.
  # On a site that erases, the confirmation says which happens (#2515), from a
  # prediction: the rejection decides again under the lock, and the message
  # afterwards (`decided_message/3`) says what it did. It never says why an
  # account is kept, which may be a membership or content on another site.
  defp reject_confirm(%{email: email}, :erases),
    do:
      gettext(
        "Reject %{email}? The account is erased: its address was never confirmed and it's used for nothing besides this registration. Erasing can't be undone, and an erased address can register again.",
        email: email
      )

  defp reject_confirm(%{confirmed?: false, erased?: false, email: email}, :kept),
    do:
      gettext(
        "Reject %{email}? The account is kept, since it's used for more than this registration, but gets no access to this site, and they can't register here again with this address.",
        email: email
      )

  defp reject_confirm(entry, _no_erasure), do: reject_confirm(entry)

  defp reject_confirm(%{confirmed?: true, erased?: false, email: email}),
    do:
      gettext(
        "Reject %{email}? The account is kept but gets no access to this site, and they can't register here again with this address. They'll be emailed that it wasn't approved.",
        email: email
      )

  defp reject_confirm(%{email: email}),
    do:
      gettext(
        "Reject %{email}? The account is kept but gets no access to this site, and they can't register here again with this address.",
        email: email
      )

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:registrations}
    >
      <.header>
        {gettext("Registrations")}
        <:subtitle>
          {gettext(
            "People who signed up on this site and are waiting for an administrator. Until approved they can sign in, but read only what's public. Those who confirmed their address are emailed your decision."
          )}
        </:subtitle>
      </.header>

      <p id="registrations-notice-help" class="mt-2 max-w-2xl text-sm text-base-content/70">
        {gettext(
          "Standing admins of this site get a notice and an email when someone who confirmed their address is waiting. Opening this page marks yours read."
        )}
      </p>

      <p
        :if={@expiry_days && @expiry_job_enabled?}
        id="registrations-expiry-on"
        class="mt-2 max-w-2xl text-sm text-base-content/70"
      >
        {ngettext(
          "Registrations whose email address is still unconfirmed after %{count} day are turned away automatically. Their accounts are kept.",
          "Registrations whose email address is still unconfirmed after %{count} days are turned away automatically. Their accounts are kept.",
          @expiry_days
        )}
      </p>

      <KilnCMSWeb.ConsoleOriginComponents.notice
        :if={@origin_withheld?}
        id="console-origin-notice"
        class="mt-4 max-w-2xl"
      />

      <div
        :if={!@can_decide? and !@origin_withheld?}
        id="registrations-read-only"
        role="status"
        class="mt-4 flex max-w-2xl gap-3 rounded-lg border border-base-300 bg-base-200/60 p-4 text-sm"
      >
        <.icon name="hero-lock-closed" class="mt-0.5 size-5 shrink-0" />
        <p>
          {gettext(
            "You can see who is waiting, but only a standing admin of this site, or a standing platform admin, can approve or reject them. A temporary admin role doesn't include deciding registrations."
          )}
        </p>
      </div>

      <nav class="mt-6 flex gap-2" aria-label={gettext("Registrations")}>
        <.link
          patch={~p"/editor/registrations"}
          id="registrations-pending-tab"
          class={["btn btn-sm", if(@status == :pending, do: "btn-primary", else: "btn-ghost")]}
          aria-current={@status == :pending && "page"}
        >
          {gettext("Waiting")}
        </.link>
        <.link
          patch={~p"/editor/registrations?status=rejected"}
          id="registrations-rejected-tab"
          class={["btn btn-sm", if(@status == :rejected, do: "btn-primary", else: "btn-ghost")]}
          aria-current={@status == :rejected && "page"}
        >
          {gettext("Rejected")}
        </.link>
      </nav>

      <section :if={@status == :pending} class="mt-6 space-y-8">
        <div
          :if={@can_decide? and (MapSet.size(@selected) > 0 or @bulk_running?)}
          id="registrations-bulk-bar"
          role="status"
          class="sticky top-2 z-10 flex flex-wrap items-center justify-between gap-3 rounded-lg border border-base-300 bg-base-100/95 p-3 shadow-sm backdrop-blur transition"
        >
          <p class="text-sm">
            <span :if={!@bulk_running?}>
              {gettext("%{count} selected", count: MapSet.size(@selected))}
            </span>
            <span :if={@bulk_running?} id="registrations-bulk-running" class="flex items-center gap-2">
              <.icon name="hero-arrow-path" class="size-4 motion-safe:animate-spin" />
              {gettext("Rejecting…")}
            </span>
          </p>
          <.button
            id="registrations-bulk-reject"
            type="button"
            variant="ghost"
            size="sm"
            phx-click="bulk_reject_selected"
            disabled={@bulk_running?}
            data-confirm={bulk_selected_confirm(@selected, @lists, @erase_unconfirmed?)}
            data-confirm-action={gettext("Reject")}
            data-confirm-danger
          >
            <.icon name="hero-x-mark" class="size-4" />
            {gettext("Reject selected")}
          </.button>
        </div>

        <div>
          <h2 class="text-sm font-semibold">
            {gettext("Waiting for approval")} ({count_label(@counts[:confirmed] || 0)})
          </h2>
          <p
            :if={entries(@lists, :confirmed) == []}
            id="registrations-empty"
            class="mt-2 text-sm text-base-content/70"
          >
            {gettext("Nobody is waiting.")}
          </p>
          <ul
            :if={entries(@lists, :confirmed) != []}
            id="registrations-confirmed"
            class="mt-3 divide-y divide-base-300"
          >
            <.applicant
              :for={entry <- entries(@lists, :confirmed)}
              entry={entry}
              status={@status}
              can_decide?={@can_decide?}
              selected={@selected}
            />
          </ul>
          <.load_more :if={more?(@lists, :confirmed)} list={:confirmed} />
        </div>

        <div :if={entries(@lists, :unconfirmed) != []}>
          <h2 class="text-sm font-semibold">
            {gettext("Email not confirmed yet")} ({count_label(@counts[:unconfirmed] || 0)})
          </h2>
          <p class="mt-1 text-sm text-base-content/70">
            {gettext(
              "These can't be approved until they confirm their address, since anyone can sign up with an address they don't own. You can reject them now."
            )}
          </p>
          <ul id="registrations-unconfirmed" class="mt-3 divide-y divide-base-300">
            <.applicant
              :for={entry <- entries(@lists, :unconfirmed)}
              entry={entry}
              status={@status}
              can_decide?={@can_decide?}
              approvable?={false}
              erase?={@erase_unconfirmed?}
              selected={@selected}
            />
          </ul>
          <.load_more :if={more?(@lists, :unconfirmed)} list={:unconfirmed} />

          <.form
            :if={@can_decide?}
            for={@bulk_form}
            id="registrations-bulk-older-form"
            phx-submit="bulk_reject_older"
            class="mt-4 flex flex-wrap items-end gap-3 rounded-lg border border-dashed border-base-300 p-3"
          >
            <div class="w-28">
              <.input
                field={@bulk_form[:days]}
                type="number"
                min="1"
                max={Registrations.bulk_max_days()}
                label={gettext("Older than (days)")}
              />
            </div>
            <.button
              id="registrations-bulk-older"
              type="submit"
              data-confirm={bulk_older_confirm(@erase_unconfirmed?)}
              data-confirm-action={gettext("Reject")}
              data-confirm-danger
              variant="ghost"
              size="sm"
              disabled={@bulk_running?}
            >
              {gettext("Reject unconfirmed")}
            </.button>
            <p class="basis-full text-xs text-base-content/70">
              {gettext(
                "Rejects every applicant above who hasn't confirmed their address and registered more than that many days ago, up to %{cap} at a time. Nobody who confirmed is rejected this way.",
                cap: Registrations.bulk_cap()
              )}
            </p>
          </.form>
        </div>
      </section>

      <section :if={@status == :rejected} class="mt-6">
        <p
          :if={entries(@lists, :rejected) == []}
          id="registrations-empty"
          class="text-sm text-base-content/70"
        >
          {gettext("Nobody has been rejected.")}
        </p>
        <ul
          :if={entries(@lists, :rejected) != []}
          id="registrations-rejected"
          class="divide-y divide-base-300"
        >
          <%!-- A rejection can be reversed: approve, for a confirmed address. --%>
          <.applicant
            :for={entry <- entries(@lists, :rejected)}
            entry={entry}
            status={@status}
            can_decide?={@can_decide?}
            approvable?={entry.confirmed?}
          />
        </ul>
        <.load_more :if={more?(@lists, :rejected)} list={:rejected} />
      </section>

      <section
        :if={@can_invite?}
        id="registrations-invite"
        class="mt-12 border-t border-base-300 pt-8"
        aria-labelledby="registrations-invite-heading"
      >
        <h2 id="registrations-invite-heading" class="text-lg font-medium">
          {gettext("Invite someone")}
        </h2>
        <p class="mt-1 max-w-2xl text-sm text-base-content/70">
          {gettext(
            "Email someone a link to join this site as an editor or a viewer. The link works for %{days} days. To invite an admin or give a custom role, ask a platform admin.",
            days: Invitations.ttl_days()
          )}
        </p>

        <.form
          for={@invite_form}
          id="registrations-invite-form"
          phx-change="validate_invite"
          phx-submit="invite"
          class="mt-4 flex max-w-2xl flex-wrap items-end gap-3"
        >
          <div class="min-w-64 flex-1">
            <.input
              field={@invite_form[:email]}
              type="email"
              required
              label={gettext("Email")}
              placeholder="colleague@example.com"
              phx-debounce="400"
            />
          </div>
          <p
            :if={@invite_rejected?}
            id="registrations-invite-rejected"
            role="status"
            class="basis-full flex items-start gap-2 text-sm text-warning"
          >
            <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0" />
            {gettext(
              "This address's registration here was rejected. If they accept the invitation, they join anyway."
            )}
          </p>
          <div>
            <.input
              field={@invite_form[:role]}
              type="select"
              label={gettext("Site tier")}
              options={[{role_label(:viewer), "viewer"}, {role_label(:editor), "editor"}]}
            />
          </div>
          <.button variant="primary" phx-disable-with={gettext("Sending…")}>
            {gettext("Send invitation")}
          </.button>
        </.form>

        <h3 class="mt-8 text-sm font-semibold">
          {gettext("Pending invitations")} ({length(@invitations)})
        </h3>
        <p
          :if={@invitations == []}
          id="registrations-invitations-empty"
          class="mt-2 text-sm text-base-content/70"
        >
          {gettext("No pending invitations.")}
        </p>
        <ul
          :if={@invitations != []}
          id="registrations-invitations"
          class="mt-3 divide-y divide-base-300"
        >
          <li
            :for={%{invitation: invitation} = row <- @invitations}
            id={"registrations-invitation-#{invitation.id}"}
            class="flex flex-wrap items-center justify-between gap-4 py-3"
          >
            <div class="min-w-0">
              <p class="truncate font-medium">{invitation.email}</p>
              <p class="mt-0.5 flex flex-wrap items-center gap-1 text-xs text-base-content/70">
                <.badge variant="outline">{invited_role_label(invitation.role)}</.badge>
                <span
                  :if={row.rejected_here?}
                  id={"registrations-invitation-rejected-#{invitation.id}"}
                >
                  <.badge variant="warning">{gettext("Rejected here")}</.badge>
                </span>
                <span :if={inviter(invitation)}>
                  {gettext("Invited by %{name}.", name: inviter(invitation))}
                </span>
                <span class={!Invitations.live?(invitation) && "text-warning"}>
                  {invitation_status(invitation)}
                </span>
              </p>
            </div>
            <div class="flex shrink-0 items-center gap-1">
              <.button
                :if={row.resend?}
                id={"registrations-resend-#{invitation.id}"}
                type="button"
                size="sm"
                phx-click="resend_invitation"
                phx-value-id={invitation.id}
                data-confirm={resend_confirm(row)}
                data-confirm-action={gettext("Resend")}
                aria-label={gettext("Resend the invitation to %{email}", email: invitation.email)}
              >
                {gettext("Resend")}
              </.button>
              <.button
                :if={row.revoke?}
                id={"registrations-revoke-#{invitation.id}"}
                type="button"
                variant="ghost"
                size="sm"
                phx-click="revoke_invitation"
                phx-value-id={invitation.id}
                data-confirm={gettext("Revoke this invitation? Its link will stop working.")}
                data-confirm-action={gettext("Revoke invitation")}
                data-confirm-danger
                aria-label={gettext("Revoke the invitation to %{email}", email: invitation.email)}
              >
                <.icon name="hero-x-mark" class="size-4" />
              </.button>
            </div>
          </li>
        </ul>
      </section>

      <section class="mt-12 border-t border-base-300 pt-8">
        <h2 class="text-lg font-medium">{gettext("Settings")}</h2>

        <div
          :if={!@registration_enabled?}
          id="registrations-disabled"
          role="status"
          class="mt-4 flex gap-3 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm"
        >
          <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0" />
          <p>
            {gettext(
              "Open registration is switched off for this deployment, so nobody can sign up and this setting has no effect. People join through invitations."
            )}
          </p>
        </div>

        <.form
          for={@settings_form}
          id="registration-settings-form"
          phx-submit="save_settings"
          class="mt-4 max-w-2xl space-y-4"
        >
          <.input
            field={@settings_form[:registration_closed]}
            type="checkbox"
            label={gettext("Close registration on this site")}
          />
          <p id="registration-closed-hint" class="text-xs text-base-content/70">
            {gettext(
              "Nobody can sign up here, and this site's single sign-on lets in only people who already belong to it. Anyone who signed up earlier and hasn't confirmed their email address can no longer confirm it. Invitations still work, and people who already belong keep signing in."
            )}
          </p>
          <p
            :if={@registration_closed?}
            id="registration-closed-notice"
            role="status"
            class="flex items-start gap-2 text-xs text-base-content/70"
          >
            <.icon name="hero-lock-closed" class="mt-0.5 size-4 shrink-0" />
            <span>
              {gettext(
                "Registration is closed, so the two approval switches below have nothing to act on."
              )}
            </span>
          </p>
          <.input
            field={@settings_form[:approval_required]}
            type="checkbox"
            label={gettext("New registrations wait for an administrator's approval")}
          />
          <p class="text-xs text-base-content/70">
            {gettext(
              "Applies to people who sign up with a password on this site. Invitations and existing accounts are not affected, and this site's single sign-on has its own switch below. Turning it off doesn't approve anyone already waiting."
            )}
          </p>
          <.input
            field={@settings_form[:approval_for_site_sso]}
            type="checkbox"
            disabled={!@site_sso?}
            label={
              gettext("People who join through this site's single sign-on wait for approval too")
            }
          />
          <p class="text-xs text-base-content/70">
            {gettext(
              "Applies only if this site has its own single sign-on. Anyone who signs in that way and doesn't belong to this site yet waits here, whether or not they already have an account. People who already belong to this site are not affected."
            )}
          </p>
          <p
            :if={!@site_sso?}
            id="registration-site-sso-off"
            class="flex items-start gap-2 text-xs text-base-content/70"
          >
            <.icon name="hero-information-circle" class="mt-0.5 size-4 shrink-0" />
            <span>
              {gettext("This site has no single sign-on of its own, so this switch does nothing.")}
              <.link navigate={~p"/editor/site-sso"} class="link">
                {gettext("Set up single sign-on")}
              </.link>
            </span>
          </p>
          <.input
            field={@settings_form[:rejected_accounts]}
            type="select"
            label={gettext("When you reject someone")}
            options={[
              {gettext("Keep the account"), "keep"},
              {gettext("Erase the account if the email address was never confirmed"),
               "erase_unconfirmed"}
            ]}
          />
          <p id="registration-rejected-accounts-hint" class="text-xs text-base-content/70">
            {gettext(
              "Erasing can't be undone. Only accounts whose address was never confirmed and that are used for nothing besides this registration are erased; a rejected applicant who confirmed their address is always kept. An erased address can register again, while a kept one can't register here again."
            )}
          </p>
          <.input
            field={@settings_form[:expire_unconfirmed_after_days]}
            type="number"
            min="1"
            max={Registrations.bulk_max_days()}
            disabled={!@can_set_expiry?}
            label={gettext("Turn away unconfirmed registrations after (days)")}
            placeholder={gettext("Never")}
          />
          <p id="registration-expiry-hint" class="text-xs text-base-content/70">
            {gettext(
              "Leave blank to never turn anyone away automatically. Once a day, registrations whose email address is still unconfirmed after this many days are rejected. Their accounts are kept, whatever you chose above, and nobody is emailed. Turning this on also turns away everyone already waiting longer than that, at the next daily run. An applicant turned away who confirms their address later goes back on the waiting list."
            )}
          </p>
          <p
            :if={!@can_set_expiry?}
            id="registration-expiry-standing-only"
            class="flex items-start gap-2 text-xs text-base-content/70"
          >
            <.icon name="hero-lock-closed" class="mt-0.5 size-4 shrink-0" />
            <span>
              {gettext(
                "Only a standing admin of this site, or a standing platform admin, can change this. A temporary admin role doesn't include it."
              )}
            </span>
          </p>
          <p
            :if={!@expiry_job_enabled?}
            id="registration-expiry-job-off"
            class="flex items-start gap-2 text-xs text-warning-ink"
          >
            <.icon name="hero-exclamation-triangle" class="mt-0.5 size-4 shrink-0" />
            <span>
              {gettext(
                "The expiry job is turned off on this server, so nobody is turned away automatically until your host turns it back on."
              )}
            </span>
          </p>
          <.button phx-disable-with={gettext("Saving…")}>{gettext("Save")}</.button>
        </.form>
      </section>
    </Layouts.console>
    """
  end
end
