defmodule KilnCMSWeb.AccountsLive do
  @moduledoc """
  Registered accounts (`/editor/accounts`) — the instance-wide account register,
  and the operator levers for one account. Platform-admin only.

  ## Why this is not `/editor/team`

  `KilnCMSWeb.TeamLive` answers a question about *one site*: who may author what
  here, and through which custom role. It lists `OrgMembership` rows, adds people
  who already have an account, and invites anyone else by email (#2135); an
  invitee's account appears here once they accept.

  This page answers the question that was missing: who has signed up at all.
  It lists `KilnCMS.Accounts.User`, spans every site, and carries the levers that
  belong to the account rather than to a site — the platform role, a time-boxed
  elevation, a password-reset link, signing every session out, and removing the
  account along with a decision about what it wrote. The two are deliberately
  separate surfaces because they are separate objects; the account detail links
  out to each site's team page for the per-site tiers.

  ## Roles on this page

  `role` on every record here is the **standing** role, as stored; a live
  temporary one is `granted_role` beside it (`KilnCMS.Accounts.RoleGrant`). The
  page shows the role that applies now up front and explains a live grant under
  it (`KilnCMSWeb.RoleDisplay`, #2142), and writes only the standing one through
  `:manage_access`. Account status (email confirmation, 2FA, erasure) is a
  separate group, because none of it changes the role.

  ## Audiences are per site

  The audience checkboxes edit the account's `OrgMembership` on the site the
  page is served from — the value `KilnCMS.Accounts.Scoping.audiences/2` reads —
  and never the global `User.audiences` column, which no access decision reads
  since 1.0 removed the no-membership fallback (#1646, #1543). An account with no membership here gets
  one on the first save; `KilnCMS.Accounts.SiteAudiences` says with what role.

  The boxes show what is **stored** (`SiteAudiences.stored/3`), not what the
  account can read now (`SiteAudiences.for_site/3`, which only picks the note
  under the heading). The two differ for a registration that is waiting or was
  rejected: its row keeps the audiences a platform admin sets, it reads none of
  them until it is approved, and a save writes exactly the ticked boxes — so the
  boxes must start from the stored set, or saving the panel unchanged clears it
  (#2783).

  ## Erased accounts

  An erased account's page shows one note in place of the platform access,
  audiences and temporary role panels, because the actions refuse all three
  (`KilnCMS.Accounts.Errors.AccountErased`). A page loaded before the erasure
  still has them; the first refusal reloads it (#3023, #3034).

  ## Accounts held after a restore

  A database restore holds every staff account but the admin the operator
  kept (`KilnCMS.Accounts.RestoreHold`). The register says how many wait and
  filters to them ("Held after a restore"); each one's page explains the hold
  and carries the approval (`User.:approve_restore_hold`), which emails the
  account a link to set a new password. "Send password reset" is off while an
  account is held: the approval sends the link.

  ## Resetting someone's two-step sign-in

  "Reset two-step sign-in" (#2536, `User.:reset_second_factor`) is for a
  member who lost their authenticator app and every recovery code: it removes
  their authenticator app, recovery codes and passkeys, signs them out
  everywhere and emails them. A standing platform admin's alone, for a live
  member of this site, never their own account; the button is disabled with
  the reason beside it otherwise, and the action re-checks every one of
  those. The admin proves their own second factor: this session's sign-in
  mark when it is under 15 minutes old (`KilnCMSWeb.SignInMarker`), else a
  code from their authenticator app, which the page asks for when the action
  wants it.

  A platform admin's account (a standing one, or one with a live temporary
  platform grant) has no button at all (#3844): the panel says the reset is
  done on the server, with `KilnCMS.Release.reset_second_factor/2` through
  `bin/kiln_cms rpc`, which tells every platform admin. The action refuses it
  too, on the locked row, so an account granted platform admin after this
  page loaded is refused and the page reloads it.
  """
  use KilnCMSWeb, :live_view

  # Closes the page when a temporary platform role ends.
  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  require Ash.Expr

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountRemoval
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.AdminSignInUnlock
  alias KilnCMS.Accounts.Changes.ResetSecondFactor
  alias KilnCMS.Accounts.Errors.AccountErased
  alias KilnCMS.Accounts.Errors.ErasureFailed
  alias KilnCMS.Accounts.Errors.NothingToReset
  alias KilnCMS.Accounts.Errors.PlatformAdminTarget
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Accounts.SignOutEveryone
  alias KilnCMS.Accounts.SiteAudiences
  alias KilnCMS.CMS.Changes.SaverVerifiedSecondFactor
  alias KilnCMS.ErrorSummary
  alias KilnCMSWeb.ConsoleOriginComponents
  alias KilnCMSWeb.Params
  alias KilnCMSWeb.PromotionWarning
  alias KilnCMSWeb.RoleDisplay
  alias KilnCMSWeb.RoleGrantForm

  import KilnCMSWeb.RoleDisplay, only: [role_label: 1, role_summary: 1]

  # One page of the register. The read action carries no `pagination`, so paging
  # is `limit`/`offset` with one extra row fetched to know whether "Next" exists
  # — the same trick `KilnCMSWeb.TrashLive` uses, and cheaper than teaching the
  # authentication resource's primary read to count.
  @per_page 25

  @statuses ~w(all unconfirmed temporary erased held)

  # The events that act on the account being viewed. On the register
  # (`live_action: :index`) there is no account, and a client can push any event
  # name — so these get one early no-op clause instead of dereferencing `nil`.
  @account_events ~w(save_access save_audiences grant_role revoke_grant send_password_reset
                     sign_out_everywhere confirm_removal cancel_removal remove_account
                     approve_restore_hold lift_sign_in_pause reset_second_factor
                     cancel_reset_second_factor)

  # The writes refused while the console shares an origin (ADR 0093,
  # `ConsoleOriginComponents.gate_events/2`). `revoke_grant` is not one: ending a
  # grant only takes power away (`KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`).
  # `approve_restore_hold` lets an account back in, so it is one of them.
  # `lift_sign_in_pause` gives the account its sign-in attempts back, so it is
  # one too (#2511). `reset_second_factor` (#2536) opens the account to whoever
  # next proves its password, so it is one as well.
  @origin_gated_events ~w(save_access save_audiences grant_role send_password_reset
                          sign_out_everywhere confirm_removal remove_account
                          approve_restore_hold lift_sign_in_pause reset_second_factor)

  @impl true
  def mount(_params, session, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket) do
      {:ok,
       socket
       |> assign(:actor, socket.assigns.current_user)
       |> assign(:page_title, gettext("Accounts"))
       |> assign(:removing, nil)
       # When this session last verified a second factor, for the step-up on
       # a second-factor reset (#2536); the action decides whether it is fresh.
       |> assign(:second_factor_at, second_factor_at(session))
       |> assign(:admin_totp?, Accounts.totp_enabled?(socket.assigns.current_user))
       # `%{reason: :not_verified | :wrong_code}` while a reset waits for a code.
       |> assign(:resetting_second_factor, nil)
       |> ConsoleOriginComponents.gate_events(@origin_gated_events)}
    else
      # Not redundant: the `:live_admin_required` hook admits any ADMIN of this
      # site, and this page needs a PLATFORM admin (#419), so it refuses the rest
      # itself, to the same access-denied page (#2143).
      {:ok,
       socket
       |> push_navigate(to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, apply_action(socket, socket.assigns.live_action, params)}
  end

  defp apply_action(socket, :index, params) do
    socket
    |> assign(:account, nil)
    # Every parameter goes through `KilnCMSWeb.Params` (#751): `?page[]=1` decodes
    # to a LIST, which `Integer.parse/1` has no clause for, and `?q[a]=1` to a map.
    # A malformed parameter reads as absent — the same page the omitted one gives.
    |> assign(:search, Params.string(params, "q", ""))
    |> assign(:role_filter, role_filter(Params.string(params, "role")))
    |> assign(:status, status(Params.string(params, "status")))
    |> assign(:page, Params.integer(params, "page", 1, 1..100_000))
    |> load_accounts()
    |> assign_held_count()
  end

  defp apply_action(socket, :show, %{"id" => id}) do
    case fetch_account(socket, id) do
      {:ok, user} ->
        socket
        |> assign(:page_title, to_string(user.email))
        |> assign(:account, user)
        |> assign(:removing, nil)
        |> assign(:resetting_second_factor, nil)
        |> assign_can_approve(user)
        |> assign(
          :can_sign_out_everyone?,
          Accounts.can_sign_out_everyone_on_every_site?(socket.assigns.actor, %{
            confirmation: SignOutEveryone.phrase()
          })
        )
        |> load_detail(user)

      :error ->
        socket
        |> put_flash(:error, gettext("That account couldn't be found."))
        |> push_navigate(to: ~p"/editor/accounts")
    end
  end

  # --- the register ----------------------------------------------------------

  @impl true
  def handle_event(event, _params, %{assigns: %{account: nil}} = socket)
      when event in @account_events,
      do: {:noreply, socket}

  def handle_event("filter", %{"q" => q} = params, socket) when is_binary(q) do
    {:noreply,
     push_patch(socket,
       to:
         ~p"/editor/accounts?#{%{q: String.trim(q), role: params["role"] || "all", status: params["status"] || "all"}}"
     )}
  end

  # A pushed payload is client-chosen; the guarded heads above and below each get
  # somewhere to fall, so a mangled one is a no-op rather than a crash (#764).
  def handle_event("filter", _params, socket), do: {:noreply, socket}

  def handle_event("page", %{"to" => to}, socket) when is_binary(to) do
    %{search: q, role_filter: role, status: status} = socket.assigns

    {:noreply,
     push_patch(socket,
       to: ~p"/editor/accounts?#{%{q: q, role: to_string(role), status: status, page: to}}"
     )}
  end

  def handle_event("page", _params, socket), do: {:noreply, socket}

  # --- one account -----------------------------------------------------------

  # The standing platform role. Only the role: `:manage_access` also accepts
  # `audiences`, but that is the global column no access decision reads since
  # 1.0 removed the no-membership fallback, so the console no longer writes it
  # (#1646, #1543).
  def handle_event("save_access", %{"access" => params}, socket) when is_map(params) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.manage_user_access(account, %{role: params["role"]},
           actor: actor,
           context: socket.assigns.security_context
         ) do
      {:ok, user} ->
        {:noreply,
         reload_account(
           socket,
           PromotionWarning.with_confirmation(
             gettext("Access updated."),
             PromotionWarning.platform_message(account, user)
           )
         )}

      {:error, error} ->
        {:noreply, write_refused(socket, error)}
    end
  end

  def handle_event("save_access", _params, socket), do: {:noreply, socket}

  # The consumer audiences on THIS site, written to the account's membership here
  # (created on the first save) — see `KilnCMS.Accounts.SiteAudiences`. Only the
  # boxes the admin changed are written (#3394): the form carries what each box
  # showed, so a write committed since the page rendered is kept. A payload
  # without that (a page from before this release) is refused, not guessed at.
  def handle_event("save_audiences", %{"audiences" => params}, socket) when is_map(params) do
    %{actor: actor, account: account, current_org: org} = socket.assigns

    result =
      with {:ok, shown} <- shown_audiences(params) do
        SiteAudiences.change(account, org.id, shown, checked_audiences(params),
          actor: actor,
          context: socket.assigns.security_context
        )
      end

    case result do
      {:ok, :unchanged} ->
        {:noreply, reload_account(socket, gettext("No audiences changed."))}

      {:error, :out_of_date} ->
        {:noreply,
         reload_account(
           socket,
           gettext(
             "This page was out of date, so nothing was saved. It now shows the stored audiences: make your change again."
           ),
           :error
         )}

      {:ok, :updated} ->
        {:noreply, reload_account(socket, gettext("Audiences updated."))}

      {:ok, :created} ->
        {:noreply,
         reload_account(
           socket,
           gettext("Audiences updated. This account is now a member of %{site}.", site: org.name)
         )}

      {:error, error} ->
        {:noreply, write_refused(socket, error)}
    end
  end

  def handle_event("save_audiences", _params, socket), do: {:noreply, socket}

  def handle_event(
        "grant_role",
        %{"grant" => %{"role" => role, "hours" => hours} = grant},
        socket
      )
      when is_binary(role) and is_binary(hours) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.grant_user_temporary_role(
           account,
           %{granted_role: role, granted_role_expires_at: RoleGrantForm.expiry(grant)},
           actor: actor,
           context: socket.assigns.security_context
         ) do
      {:ok, user} ->
        {:noreply,
         reload_account(
           socket,
           PromotionWarning.with_confirmation(
             gettext("%{role} until %{when}.",
               role: role_label(user.granted_role),
               when: format_datetime(user.granted_role_expires_at)
             ),
             PromotionWarning.platform_message(account, user)
           )
         )}

      {:error, error} ->
        {:noreply, write_refused(socket, error)}
    end
  end

  def handle_event("grant_role", _params, socket), do: {:noreply, socket}

  def handle_event("revoke_grant", _params, socket) do
    %{actor: actor, account: account} = socket.assigns

    # Its own action, not `grant_user_temporary_role` with both fields blank:
    # only this one is allowed while the console shares an origin
    # (`KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`).
    case Accounts.revoke_user_temporary_role(
           account,
           actor: actor,
           context: socket.assigns.security_context
         ) do
      {:ok, _user} ->
        {:noreply, reload_account(socket, gettext("Temporary role ended."))}

      {:error, error} ->
        {:noreply, write_refused(socket, error)}
    end
  end

  def handle_event("send_password_reset", _params, socket) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.send_user_password_reset(account.id, actor: actor) do
      {:ok, :sent} ->
        {:noreply,
         put_flash(socket, :info, gettext("Sent a reset link to %{email}.", email: account.email))}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  # Lets an account a restore held back in, and emails it a link to set a new
  # password. The action re-checks everything on the row (standing platform
  # admin, held, not erased); a mail that could not go out leaves the approval
  # standing, and the flash says so.
  def handle_event("approve_restore_hold", _params, socket) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.approve_restore_hold(account,
           actor: actor,
           context: socket.assigns.security_context
         ) do
      {:ok, user} ->
        {:noreply, reload_account(socket, approved_message(user))}

      {:error, error} ->
        {:noreply, write_refused(socket, error)}
    end
  end

  # The emailed unlock link's remedy, from the console (#2511): clears the
  # account's sign-in counter, and records it in this site's security log. The
  # action re-checks everything (standing platform admin, a live member of this
  # site); the button only explains in advance what it would refuse.
  def handle_event("lift_sign_in_pause", _params, socket) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.lift_user_sign_in_pause(account.id,
           actor: actor,
           context: socket.assigns.security_context
         ) do
      {:ok, :lifted} ->
        {:noreply, reload_account(socket, gettext("Sign-in pause lifted."))}

      {:ok, :not_paused} ->
        {:noreply,
         reload_account(
           socket,
           gettext(
             "This account's sign-in wasn't paused. Its sign-in attempts were reset anyway."
           )
         )}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  # Resets the account's two-step sign-in (#2536): authenticator app, recovery
  # codes and passkeys removed, every session ended, the owner emailed. The
  # action re-checks everything (standing platform admin, not their own
  # account, a live member of this site, something to reset) and asks for the
  # admin's own second factor; when this session's is not fresh, the panel
  # asks for a code and the form sends it here again.
  def handle_event("reset_second_factor", params, socket) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.reset_second_factor(account, reset_params(params),
           actor: actor,
           context: reset_context(socket)
         ) do
      {:ok, _user} ->
        {:noreply,
         reload_account(
           socket,
           gettext(
             "Two-step sign-in reset for %{email}. They were signed out everywhere and emailed.",
             email: account.email
           )
         )}

      {:error, error} ->
        {:noreply, reset_refused(socket, error)}
    end
  end

  def handle_event("cancel_reset_second_factor", _params, socket),
    do: {:noreply, assign(socket, :resetting_second_factor, nil)}

  # Revoking the stored tokens ends every browser session on the account's next
  # request; the eviction drops the sockets that are connected right now. Both,
  # because either alone leaves the account signed in somewhere — see the
  # `:log_out_everywhere` code interface.
  def handle_event("sign_out_everywhere", _params, socket) do
    %{actor: actor, account: account} = socket.assigns

    case Accounts.log_out_user_everywhere(account, actor: actor) do
      :ok ->
        SessionEviction.evict(account.id, :signed_out_by_admin)
        {:noreply, reload_account(socket, gettext("Signed out of every session."))}

      {:error, error} ->
        {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  # Deletion is two decisions, so it is two steps: this one opens the
  # confirmation with the authored-content counts on it, because "archive
  # everything they wrote" means something different when it is 4 pages than when
  # it is 400 posts.
  def handle_event("confirm_removal", _params, socket) do
    {:noreply, assign(socket, :removing, AccountRemoval.authored_counts(socket.assigns.account))}
  end

  def handle_event("cancel_removal", _params, socket),
    do: {:noreply, assign(socket, :removing, nil)}

  def handle_event("remove_account", %{"disposition" => disposition}, socket)
      when disposition in ~w(keep archive trash) do
    %{actor: actor, account: account} = socket.assigns

    case AccountRemoval.remove(account, String.to_existing_atom(disposition), actor: actor) do
      {:ok, result} ->
        {:noreply,
         socket
         |> put_flash(:info, removal_message(result))
         |> push_navigate(to: ~p"/editor/accounts")}

      {:error, error} ->
        {:noreply,
         socket
         |> assign(:removing, nil)
         |> put_flash(:error, removal_error(error, disposition))}
    end
  end

  # A pushed payload is client-chosen; give the guard above somewhere to fall.
  def handle_event("remove_account", _params, socket), do: {:noreply, socket}

  # The code goes to the action only when one was typed (the button's click
  # carries none).
  defp reset_params(%{"code" => code}) when is_binary(code) do
    case String.trim(code) do
      "" -> %{}
      code -> %{code: code}
    end
  end

  defp reset_params(_params), do: %{}

  defp reset_context(socket) do
    case socket.assigns.second_factor_at do
      %DateTime{} = at ->
        Map.put(socket.assigns.security_context, :second_factor_verified_at, at)

      nil ->
        socket.assigns.security_context
    end
  end

  defp reset_refused(socket, error) do
    reason = step_up_refusal(error)

    cond do
      nothing_to_reset?(error) ->
        reload_account(socket, gettext("This account has no second factor to reset."))

      # Granted platform admin after this page loaded: reloaded, the panel
      # hides the button and says where the reset is done.
      platform_admin_refusal?(error) ->
        reload_account(
          socket,
          gettext(
            "This account is a platform admin. Its two-step sign-in is reset on the server, not here."
          ),
          :error
        )

      reason in [:not_verified, :wrong_code] ->
        assign(socket, :resetting_second_factor, %{reason: reason})

      reason == :not_enrolled ->
        socket
        |> assign(:resetting_second_factor, nil)
        |> put_flash(:error, gettext("Set up two-step sign-in on your own account first."))

      true ->
        socket
        |> assign(:resetting_second_factor, nil)
        |> write_refused(error)
    end
  end

  # A refusal about the account itself (`:id`, `:user_id`, `:status`) is a whole
  # sentence, so it gets no subject; a refused field gets its label (#3865).
  defp error_message(error) do
    ash_error_message(error,
      labels: %{
        id: false,
        user_id: false,
        status: false,
        role: gettext("Platform role"),
        granted_role: gettext("Grant role"),
        granted_role_expires_at: gettext("Expires"),
        audiences: gettext("Audiences"),
        code: gettext("Code from your authenticator app")
      }
    )
  end

  # Why an account was not deleted. A failure that is no refusal is named by its
  # kind only: its message can quote the account's row.
  @doc false
  # Public for the test of the last kind, which no step reports any more.
  @spec removal_error(term(), String.t()) :: String.t()
  def removal_error(error, disposition) do
    failed = ErasureFailed.find(error)

    cond do
      failed ->
        gettext(
          "The account wasn't erased: step %{step} failed (%{error}). The server log shows where. You can run the deletion again.",
          step: failed.step,
          error: failed.error
        ) <> content_stays(disposition)

      ErrorSummary.foreign?(error) ->
        gettext("The account wasn't erased (%{error}). You can run the deletion again.",
          error: ErrorSummary.describe(error)
        ) <> content_stays(disposition)

      true ->
        error_message(error)
    end
  end

  # The content goes first (`AccountRemoval`), and a failed erasure does not
  # bring it back.
  defp content_stays("keep"), do: ""

  defp content_stays("archive"),
    do: " " <> gettext("Any of its content already archived stays archived.")

  defp content_stays("trash"),
    do: " " <> gettext("Any of its content already moved to the trash stays there.")

  # Erased after this page loaded: reloaded, the panels that could only be
  # refused again give way to the note that says why (#3023, #3034).
  defp write_refused(socket, error) do
    if account_erased?(error) do
      reload_account(
        socket,
        gettext("This account was erased after this page loaded, so nothing was changed."),
        :error
      )
    else
      put_flash(socket, :error, error_message(error))
    end
  end

  defp account_erased?(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.any?(&match?(%AccountErased{}, &1))
  end

  defp platform_admin_refusal?(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.any?(&match?(%PlatformAdminTarget{}, &1))
  end

  defp nothing_to_reset?(error) do
    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.any?(&match?(%NothingToReset{}, &1))
  end

  # The step-up's refusals, by its own messages, as
  # `KilnCMSWeb.TotpEnrolment` reads them for a passkey's removal.
  defp step_up_refusal(error) do
    reasons =
      Map.new(SaverVerifiedSecondFactor.messages(), fn {reason, text} -> {text, reason} end)

    error
    |> Ash.Error.to_error_class()
    |> Map.get(:errors, [])
    |> Enum.find_value(fn
      %{field: :code, message: message} -> Map.get(reasons, message)
      _other -> nil
    end)
  end

  defp second_factor_at(session) do
    case KilnCMSWeb.SignInMarker.read(session) do
      %{second_factor_at: %DateTime{} = at} -> at
      _none -> nil
    end
  end

  # --- data ------------------------------------------------------------------

  defp load_accounts(socket) do
    %{actor: actor, page: page} = socket.assigns
    offset = (page - 1) * @per_page

    rows =
      Accounts.list_users!(
        actor: actor,
        query: [
          filter: register_filter(socket.assigns),
          sort: [email: :asc],
          limit: @per_page + 1,
          offset: offset
        ]
      )

    socket
    |> assign(:accounts, Enum.take(rows, @per_page))
    |> assign(:more?, length(rows) > @per_page)
  end

  # Filters compose as one expression rather than a keyword list so the search
  # term can be an `or` across two columns.
  defp register_filter(assigns) do
    [
      search_filter(assigns.search),
      role_filter_expr(assigns.role_filter),
      status_filter(assigns.status)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.reduce(nil, fn clause, acc ->
      if acc, do: Ash.Expr.expr(^acc and ^clause), else: clause
    end)
  end

  defp search_filter(""), do: nil

  defp search_filter(term) do
    # `contains/2` is case-insensitive on a `ci_string` email; `name` is a plain
    # string, so it gets `ilike`. A nil name simply doesn't match.
    like = "%#{term}%"
    Ash.Expr.expr(contains(email, ^term) or ilike(name, ^like))
  end

  defp role_filter_expr(:all), do: nil
  # The STANDING role, not the effective one: this column is what an admin set,
  # and a "Role: editor" filter that hid someone because they are an admin until
  # Friday would hide them from the page that would end the grant.
  defp role_filter_expr(role), do: Ash.Expr.expr(role == ^role)

  defp status_filter("all"), do: nil
  defp status_filter("unconfirmed"), do: Ash.Expr.expr(is_nil(confirmed_at))
  defp status_filter("erased"), do: Ash.Expr.expr(not is_nil(anonymized_at))

  defp status_filter("temporary"),
    do: Ash.Expr.expr(not is_nil(granted_role) and granted_role_expires_at > now())

  defp status_filter("held"), do: Ash.Expr.expr(restore_held? and is_nil(anonymized_at))

  # How many accounts wait for approval after a restore, for the notice above
  # the register. One counted page of the held read, as the actor.
  defp assign_held_count(socket) do
    count =
      case Accounts.list_restore_held_accounts(
             actor: socket.assigns.actor,
             page: [limit: 1, count: true]
           ) do
        {:ok, %{count: count}} when is_integer(count) -> count
        _unreadable -> 0
      end

    assign(socket, :held_count, count)
  end

  # `can_approve_restore_hold?/2` asks the policies only; the action's
  # `StandingAdminOnly` validation also refuses a temporary admin, whose
  # standing `role` is not `:admin`, so the button is hidden from one too.
  defp assign_can_approve(socket, user) do
    actor = socket.assigns.actor

    assign(
      socket,
      :can_approve_restore_hold?,
      RestoreHold.held?(user) and is_nil(user.anonymized_at) and actor.role == :admin and
        Accounts.can_approve_restore_hold?(actor, user)
    )
  end

  defp fetch_account(socket, id) do
    case Accounts.get_user(id, actor: socket.assigns.actor) do
      {:ok, %{} = user} -> {:ok, user}
      _ -> :error
    end
  rescue
    # A malformed id in the URL is a 404, not a crash.
    _ -> :error
  end

  defp load_detail(socket, user) do
    actor = socket.assigns.actor

    memberships = memberships(user, actor)

    socket
    |> assign(:memberships, memberships)
    |> assign(:default_site_access, default_site_access(user, memberships))
    # The account's tier on each of its sites, through the same decision the
    # policies make — a platform admin is admin there whatever the membership
    # says — but from the rows just read, never the policy checks' memo, so a
    # reload after a write shows what the write left.
    |> assign(
      :site_access,
      Map.new(
        memberships,
        &{&1.id, RoleDisplay.site_access_for_membership(user, &1.organization_id, &1)}
      )
    )
    # What it reads now picks the note; what is stored is what the boxes show,
    # since a save writes exactly the ticked boxes (#2783).
    |> assign(
      :site_audiences,
      SiteAudiences.for_site(user, memberships, socket.assigns.current_org.id)
    )
    |> assign(
      :stored_audiences,
      SiteAudiences.stored(user, memberships, socket.assigns.current_org.id)
    )
    # Shown to a platform admin only (#2511): the pause stays undisclosed to
    # everyone else (ADR 0023).
    |> assign(:sign_in_paused?, AccountThrottle.sign_in_paused?(to_string(user.email)))
    # A temporary admin's lift is refused by the action (#2511); say so first.
    |> assign(:standing_admin?, Map.get(actor, :role) == :admin)
    |> assign(
      :can_lift_pause_here?,
      AdminSignInUnlock.liftable_here?(user, socket.assigns.current_org.id)
    )
    |> assign(:passkey_count, length(Accounts.list_passkeys!(user.id, actor: actor)))
    # What a second-factor reset would remove (#2536), for its button.
    |> assign(:account_totp?, Accounts.totp_enabled?(user))
    |> assign(:recovery_code_count, length(user.totp_recovery_hashes || []))
    |> assign(:api_key_count, length(Accounts.list_api_keys!(user.id, actor: actor)))
  end

  # Only read when the account has no membership: the default-site tier it
  # falls back to, from the same decision with no row (#2364).
  defp default_site_access(user, []),
    do: RoleDisplay.site_access_for_membership(user, Accounts.default_org_id(), nil)

  defp default_site_access(_user, _memberships), do: nil

  defp memberships(user, actor) do
    Accounts.list_memberships_for_user!(user.id,
      actor: actor,
      load: [:organization, :custom_role]
    )
  end

  defp reload_account(socket, message, kind \\ :info) do
    case fetch_account(socket, socket.assigns.account.id) do
      {:ok, user} ->
        socket
        |> assign(:account, user)
        |> assign(:removing, nil)
        |> assign(:resetting_second_factor, nil)
        |> assign_can_approve(user)
        |> load_detail(user)
        |> put_flash(kind, message)

      :error ->
        socket |> put_flash(kind, message) |> push_navigate(to: ~p"/editor/accounts")
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp role_filter(nil), do: :all
  defp role_filter("all"), do: :all

  defp role_filter(role) when role in ~w(admin editor viewer),
    do: String.to_existing_atom(role)

  defp role_filter(_other), do: :all

  defp status(status) when status in @statuses, do: status
  defp status(_other), do: "all"

  defp approved_message(user) do
    case Ash.Resource.get_metadata(user, :mail) do
      :sent ->
        gettext("Approved. %{email} was emailed a link to set a new password.",
          email: user.email
        )

      :over_budget ->
        gettext(
          "Approved, but %{email} has been sent too many password links in the last hour. Send a password reset later.",
          email: user.email
        )

      _failed ->
        gettext(
          "Approved, but the password link could not be emailed. Send a password reset once the mail settings work."
        )
    end
  end

  # The audience checkboxes arrive as `%{"audience_member" => "true", ...}` —
  # only the checked ones are submitted, so the absent ones are the removals.
  defp checked_audiences(params) do
    for audience <- KilnCMS.CMS.Audiences.all(),
        params["audience_#{audience}"] == "true",
        do: audience
  end

  # What each box showed when the page rendered, from its hidden
  # `shown_<audience>` twin (#3394). Every configured audience must have one:
  # without it a cleared box cannot be told from a box the page never showed.
  defp shown_audiences(params) do
    KilnCMS.CMS.Audiences.all()
    |> Enum.reduce_while({:ok, []}, fn audience, {:ok, shown} ->
      case params["shown_#{audience}"] do
        "true" -> {:cont, {:ok, [audience | shown]}}
        "false" -> {:cont, {:ok, shown}}
        _missing -> {:halt, {:error, :out_of_date}}
      end
    end)
  end

  # A type the sweep could not read is named, never folded into a success count:
  # "N documents archived" beside a type that was skipped is the false report the
  # sweep used to give.
  defp removal_message(%{unreadable: [_ | _] = unreadable} = result) do
    removal_message(%{result | unreadable: []}) <>
      " " <>
      gettext("Some content could not be read and was not handled: %{types}.",
        types: Enum.join(unreadable, ", ")
      )
  end

  defp removal_message(%{disposition: :keep}),
    do: gettext("Account erased. Its content was left as it was.")

  defp removal_message(%{disposition: :archive, affected: affected, failed: 0}) do
    ngettext(
      "Account erased and %{count} document archived.",
      "Account erased and %{count} documents archived.",
      affected,
      count: affected
    )
  end

  defp removal_message(%{disposition: :trash, affected: affected, failed: 0}) do
    ngettext(
      "Account erased and %{count} document moved to trash.",
      "Account erased and %{count} documents moved to trash.",
      affected,
      count: affected
    )
  end

  defp removal_message(%{affected: affected, failed: failed}) do
    ngettext(
      "Account erased. %{count} document handled, %{failed} could not be — check the trash and the content list.",
      "Account erased. %{count} documents handled, %{failed} could not be — check the trash and the content list.",
      affected,
      count: affected,
      failed: failed
    )
  end

  defp role_options, do: RoleDisplay.role_options()

  # Only tiers ABOVE the standing one can be granted (`RoleGrant.elevation?/2`),
  # so offering the others would be offering a refusal.
  defp grantable_roles(user) do
    Enum.filter(role_options(), fn {_label, role} ->
      RoleGrant.elevation?(role, user.role)
    end)
  end

  # The lowest tier that is still an elevation, so the select opens on the
  # smallest grant rather than on whatever the browser picks for an unmatched
  # value.
  defp default_grant_role(user) do
    case grantable_roles(user) do
      [{_label, role} | _] -> to_string(role)
      [] -> ""
    end
  end

  defp live_grant?(user), do: RoleGrant.live?(user)

  defp format_datetime(at), do: RoleGrantForm.format(at)

  defp status_options do
    [
      {gettext("Any status"), "all"},
      {gettext("Email not confirmed"), "unconfirmed"},
      {gettext("Temporary role"), "temporary"},
      {gettext("Erased"), "erased"},
      {gettext("Held after a restore"), "held"}
    ]
  end

  defp role_filter_options,
    do:
      [{gettext("Any standing role"), "all"}] ++
        Enum.map(role_options(), fn {l, r} -> {l, to_string(r)} end)

  # --- render ----------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:accounts}
    >
      <ConsoleOriginComponents.notice :if={@origin_refusal} id="console-origin-notice" class="mb-6">
        {gettext(
          "You see your own account only, so other accounts' roles can't be changed or ended here."
        )}
      </ConsoleOriginComponents.notice>
      <.register :if={@account == nil} {assigns} />
      <.detail :if={@account != nil} {assigns} />
    </Layouts.console>
    """
  end

  defp register(assigns) do
    ~H"""
    <div class="space-y-6">
      <div>
        <Layouts.console_crumb
          current_user={@current_user}
          current_org={@current_org}
          active={:accounts}
        />
        <h1 class="mt-1 text-2xl font-semibold">{gettext("Accounts")}</h1>
        <p class="text-sm text-base-content/70">
          {gettext(
            "Everyone registered on this instance. Roles here are the platform role; per-site tiers live on each site's team page."
          )}
        </p>
      </div>

      <div
        :if={@held_count > 0 and @status != "held"}
        id="restore-held-notice"
        class="flex flex-wrap items-center justify-between gap-3 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm text-warning-ink"
      >
        <p class="flex items-start gap-2">
          <.icon name="hero-shield-exclamation" class="mt-0.5 size-5 shrink-0" />
          <span>
            {ngettext(
              "1 account is held after a database restore and can't sign in until you approve it.",
              "%{count} accounts are held after a database restore and can't sign in until you approve them.",
              @held_count
            )}
          </span>
        </p>
        <.link
          patch={~p"/editor/accounts?#{%{status: "held"}}"}
          class="btn btn-sm btn-default shrink-0"
        >
          {gettext("Review them")}
        </.link>
      </div>

      <form phx-change="filter" phx-submit="filter" id="account-filters" class="card card-pad">
        <div class="grid gap-4 sm:grid-cols-3">
          <.input
            name="q"
            value={@search}
            type="search"
            label={gettext("Search")}
            placeholder={gettext("Email or name")}
            phx-debounce="300"
          />
          <.input
            id="account-filters-role"
            name="role"
            value={to_string(@role_filter)}
            type="select"
            label={gettext("Standing role")}
            options={role_filter_options()}
            hint={gettext("Matches the stored role; a temporary grant doesn't count.")}
          />
          <.input
            name="status"
            value={@status}
            type="select"
            label={gettext("Status")}
            options={status_options()}
          />
        </div>
      </form>

      <p :if={@accounts == []} class="text-sm text-base-content/70">
        {gettext("No accounts match that.")}
      </p>

      <ul :if={@accounts != []} class="card divide-y divide-base-content/10 overflow-hidden">
        <li :for={user <- @accounts} id={"account-#{user.id}"} class="p-4">
          <div class="flex items-start justify-between gap-4">
            <div class="min-w-0 space-y-1">
              <.link navigate={~p"/editor/accounts/#{user.id}"} class="font-medium hover:underline">
                {user.email}
              </.link>
              <p :if={user.name} class="text-sm text-base-content/70">{user.name}</p>
              <.role_summary
                id={"account-#{user.id}-role"}
                label={gettext("Platform:")}
                access={RoleDisplay.platform_access(user)}
              />
              <.account_status user={user} id={"account-#{user.id}-status"} />
            </div>
            <.link
              navigate={~p"/editor/accounts/#{user.id}"}
              aria-label={gettext("Manage %{email}", email: user.email)}
              class="btn btn-sm btn-default shrink-0"
            >
              {gettext("Manage")}
            </.link>
          </div>
        </li>
      </ul>

      <div :if={@page > 1 || @more?} class="flex items-center justify-between">
        <button
          type="button"
          phx-click="page"
          phx-value-to={@page - 1}
          disabled={@page == 1}
          class="btn btn-sm btn-default disabled:opacity-40"
        >
          {gettext("Previous")}
        </button>
        <span class="text-sm text-base-content/70">{gettext("Page %{page}", page: @page)}</span>
        <button
          type="button"
          phx-click="page"
          phx-value-to={@page + 1}
          disabled={not @more?}
          class="btn btn-sm btn-default disabled:opacity-40"
        >
          {gettext("Next")}
        </button>
      </div>
    </div>
    """
  end

  defp detail(assigns) do
    ~H"""
    <div class="space-y-8">
      <div>
        <.link navigate={~p"/editor/accounts"} class="text-sm text-base-content/70 hover:underline">
          &larr; {gettext("All accounts")}
        </.link>
        <h1 class="mt-1 text-2xl font-semibold break-all">{@account.email}</h1>
        <.role_summary
          id="account-role"
          label={gettext("Platform:")}
          access={RoleDisplay.platform_access(@account)}
        />
        <.account_status
          user={@account}
          id="account-status"
          totp?={KilnCMS.Accounts.totp_enabled?(@account)}
          you?={own_account?(assigns)}
          paused?={@sign_in_paused?}
          explain
        />
        <p :if={own_account?(assigns)} class="mt-1 text-sm text-base-content/70">
          {gettext(
            "Changes here apply to the session you are reading this in: a demotion or a sign-out takes effect immediately."
          )}
        </p>
      </div>

      <section class="card card-pad space-y-2">
        <h2 class="text-lg font-medium">{gettext("Account")}</h2>
        <dl class="grid gap-x-6 gap-y-2 text-sm sm:grid-cols-2">
          <.fact label={gettext("Name")} value={@account.name || gettext("—")} />
          <.fact label={gettext("Confirmed")} value={confirmed_text(@account)} />
          <.fact label={gettext("Passkeys")} value={@passkey_count} />
          <.fact label={gettext("API keys")} value={@api_key_count} />
        </dl>
      </section>

      <.restore_hold_panel :if={restore_held?(@account)} {assigns} />
      <%= if @account.anonymized_at do %>
        <.erased_note />
      <% else %>
        <.access_panel {assigns} />
        <.audiences_panel {assigns} />
        <.temporary_role_panel {assigns} />
      <% end %>
      <.sites_panel {assigns} />
      <.danger_panel {assigns} />
    </div>
    """
  end

  attr :label, :string, required: true
  attr :value, :any, required: true

  defp fact(assigns) do
    ~H"""
    <div>
      <dt class="text-base-content/70">{@label}</dt>
      <dd>{@value}</dd>
    </div>
    """
  end

  # A database restore held this account (`KilnCMS.Accounts.RestoreHold`).
  # What the hold took, what approving gives back, and the levers to narrow
  # the account first, which are the panels below.
  defp restore_hold_panel(assigns) do
    assigns = assign(assigns, :held_since, RestoreHold.held_since(assigns.account))

    ~H"""
    <section
      id="restore-hold"
      class="card card-pad space-y-4 border border-warning/40 bg-warning/5"
      aria-labelledby="restore-hold-heading"
    >
      <div class="space-y-1">
        <h2 id="restore-hold-heading" class="flex items-center gap-2 text-lg font-medium">
          <.icon name="hero-shield-exclamation" class="size-5 text-warning-ink" />
          {gettext("Held after a restore")}
        </h2>
        <p :if={@held_since} class="text-sm text-base-content/70">
          {gettext("Held since %{when}.", when: format_datetime(@held_since))}
        </p>
      </div>
      <p class="text-sm">
        {gettext(
          "The site was restored from a backup, so this account's password and passkeys were removed and it can't sign in. Its role, sites and two-step verification are as the backup had them."
        )}
      </p>
      <p class="text-sm text-base-content/70">
        {gettext(
          "If it should no longer have this access, change its role, remove it from sites or delete it below first. Approving lets it sign in again: it is emailed a link to set a new password, and its authenticator app still works."
        )}
      </p>
      <button
        :if={@can_approve_restore_hold?}
        type="button"
        id="approve-restore-hold"
        phx-click="approve_restore_hold"
        data-confirm={
          gettext("Let %{email} sign in again and email a link to set a new password?",
            email: @account.email
          )
        }
        data-confirm-action={gettext("Approve and email")}
        disabled={@origin_refusal != nil}
        class="btn btn-sm btn-primary disabled:opacity-40"
      >
        {gettext("Approve and email a password link")}
      </button>
      <p :if={not @can_approve_restore_hold?} class="text-xs text-base-content/70">
        {gettext("Only a standing platform admin can approve a held account.")}
      </p>
    </section>
    """
  end

  # In place of the platform access, audiences and temporary role panels: every
  # write they offer is refused for an erased account (`Errors.AccountErased`),
  # ending a leftover grant included (#3023, #3034).
  defp erased_note(assigns) do
    ~H"""
    <section id="account-erased" class="card card-pad">
      <p class="text-sm text-base-content/70">
        {gettext(
          "This account was erased. It can't be given a platform role, a temporary role or audiences."
        )}
      </p>
    </section>
    """
  end

  defp access_panel(assigns) do
    ~H"""
    <section class="card card-pad space-y-4">
      <div>
        <h2 class="text-lg font-medium">{gettext("Platform access")}</h2>
        <p class="text-sm text-base-content/70">
          {gettext(
            "The standing role, which applies instance-wide. A per-site tier overrides it on that site."
          )}
        </p>
        <p :if={@memberships != []} class="mt-2 text-sm text-warning-ink" id="access-has-memberships">
          {gettext(
            "This account belongs to a site, so only Admin changes what it can do here. To make it an editor or a viewer, change its tier on that site's Team page."
          )}
        </p>
      </div>

      <form phx-submit="save_access" id="access-form" class="space-y-4">
        <.input
          name="access[role]"
          value={to_string(@account.role)}
          type="select"
          label={gettext("Platform role")}
          options={RoleDisplay.role_options(@account.role)}
        />
        <.button type="submit" variant="primary" disabled={@origin_refusal != nil}>
          {gettext("Save access")}
        </.button>
      </form>
    </section>
    """
  end

  # The audiences on the site this page is served from — per site, because that
  # is how `Scoping.audiences/2` reads them. The note under the heading says which
  # branch they come from, since saving moves an account without a membership
  # here onto one. The boxes are the stored set (`@stored_audiences`), which for a
  # waiting or rejected registration is not what it reads now.
  defp audiences_panel(assigns) do
    source = elem(assigns.site_audiences, 0)

    assigns =
      assigns
      |> assign(:source, source)
      |> assign(:unknown_status, unknown_status(source))

    ~H"""
    <section class="card card-pad space-y-4" id="site-audiences">
      <div>
        <h2 class="text-lg font-medium">
          {gettext("Audiences on %{site}", site: @current_org.name)}
        </h2>
        <p class="text-sm text-base-content/70">
          {gettext(
            "The gated content set for this account on this site. Each site keeps its own; switch site to edit another."
          )}
        </p>
        <p :if={@source == :legacy} class="mt-2 text-sm text-warning-ink" id="audiences-source">
          {gettext(
            "This account belongs to no site yet. These are its account-wide audiences, which no longer grant anything on their own: the next deploy moves them onto a membership on the default site, and saving gives it one here that carries them now."
          )}
        </p>
        <p :if={@source == :none} class="mt-2 text-sm text-base-content/70" id="audiences-source">
          {gettext(
            "This account belongs to other sites but not this one, so it reads nothing gated here. Saving adds it to this site as a viewer."
          )}
        </p>
        <p :if={@source == :pending} class="mt-2 text-sm text-base-content/70" id="audiences-source">
          {gettext(
            "This account's registration on this site has not been approved, so it reads nothing gated here yet. The ticked audiences are saved on its registration and apply once it is approved."
          )}
        </p>
        <p :if={@source == :rejected} class="mt-2 text-sm text-base-content/70" id="audiences-source">
          {gettext(
            "This account's registration on this site was rejected, so it reads nothing gated here. The ticked audiences are saved on its registration and apply if it is approved later."
          )}
        </p>
        <p :if={@unknown_status} class="mt-2 text-sm text-warning-ink" id="audiences-source">
          {gettext(
            "This account's membership on this site is in a status this release of Kiln does not know (%{status}), so it reads nothing gated here. The ticked audiences are saved on its membership.",
            status: @unknown_status
          )}
        </p>
      </div>

      <form phx-submit="save_audiences" id="audiences-form" class="space-y-4">
        <fieldset>
          <legend class="sr-only">{gettext("Audiences")}</legend>
          <%!-- An empty value keeps the form non-empty when every box is clear,
                so "untick the last one" still submits the `audiences` map. --%>
          <input type="hidden" name="audiences[_submitted]" value="true" />
          <div class="flex flex-wrap gap-4">
            <label
              :for={audience <- KilnCMS.CMS.Audiences.all()}
              class="flex items-center gap-2 text-sm"
            >
              <%!-- What the box shows now, so a save writes only the boxes
                    changed and keeps a write made since this render (#3394). --%>
              <input
                type="hidden"
                name={"audiences[shown_#{audience}]"}
                value={to_string(audience in @stored_audiences)}
              />
              <input
                type="checkbox"
                name={"audiences[audience_#{audience}]"}
                value="true"
                checked={audience in @stored_audiences}
                class="rounded border-base-content/30"
              />
              {audience}
            </label>
          </div>
        </fieldset>
        <.button type="submit" variant="primary" disabled={@origin_refusal != nil}>
          {gettext("Save audiences")}
        </.button>
      </form>
    </section>
    """
  end

  defp unknown_status({:unknown_status, status}), do: status
  defp unknown_status(_source), do: nil

  defp temporary_role_panel(assigns) do
    ~H"""
    <section class="card card-pad space-y-4" id="temporary-role">
      <div>
        <h2 class="text-lg font-medium">{gettext("Temporary role")}</h2>
        <p class="text-sm text-base-content/70">
          {gettext(
            "A higher role that expires on its own. The standing role above is untouched, so nothing has to run on time for the elevation to end."
          )}
        </p>
        <p
          :if={@memberships != []}
          class="mt-2 text-sm text-warning-ink"
          id="temporary-role-has-memberships"
        >
          {gettext(
            "This account belongs to a site, so only a temporary Admin role changes what it can do here. For a temporary editor, use that site's Team page."
          )}
        </p>
      </div>

      <%!-- The header's "Platform:" line already says the role, until when
            and what follows (#2142), so this panel manages the grant instead
            of restating it (#2364). It restates only when the header has no
            line to point at: a grant of the role the account already
            stands at changes nothing, so the header shows none. --%>
      <div :if={live_grant?(@account)} id="temporary-role-live" class="space-y-3">
        <p :if={RoleDisplay.temporary?(RoleDisplay.platform_access(@account))} class="text-sm">
          {gettext(
            "The temporary role under the platform role above ends on its own. To extend it or change the role, end it now and grant a new one."
          )}
        </p>
        <p :if={not RoleDisplay.temporary?(RoleDisplay.platform_access(@account))} class="text-sm">
          {gettext(
            "%{role} until %{when} (%{left}): the same as the standing role, so it changes nothing.",
            role: role_label(@account.granted_role),
            when: format_datetime(@account.granted_role_expires_at),
            left: time_left(@account.granted_role_expires_at)
          )}
        </p>
        <button
          type="button"
          phx-click="revoke_grant"
          data-confirm={gettext("End this temporary role now?")}
          data-confirm-action={gettext("End it now")}
          data-confirm-danger
          class="btn btn-sm btn-default"
        >
          {gettext("End it now")}
        </button>
      </div>

      <p
        :if={not live_grant?(@account) and grantable_roles(@account) == []}
        id="temporary-role-nothing-to-grant"
        class="text-sm text-base-content/70"
      >
        <%= if RoleGrant.tier(@account.role) do %>
          {gettext(
            "This account already holds the highest role — there is nothing to grant above it."
          )}
        <% else %>
          {gettext(
            "This account's role is one this release of Kiln does not know, so it gives no access. Choose a role for it before granting a temporary one."
          )}
        <% end %>
      </p>

      <form
        :if={not live_grant?(@account) and grantable_roles(@account) != []}
        phx-submit="grant_role"
        id="grant-form"
        class="space-y-4"
      >
        <div class="grid gap-4 sm:grid-cols-2">
          <.input
            name="grant[role]"
            value={default_grant_role(@account)}
            type="select"
            label={gettext("Grant role")}
            options={grantable_roles(@account)}
          />
          <.input
            name="grant[hours]"
            value="24"
            type="select"
            label={gettext("For")}
            options={RoleGrantForm.durations()}
          />
        </div>
        <div>
          <.input
            name="grant[until]"
            value=""
            type="datetime-local"
            label={gettext("Or until (UTC)")}
          />
          <p class="mt-1 text-xs text-base-content/70">
            {gettext("Leave blank to use the duration above.")}
          </p>
        </div>
        <.button type="submit" variant="primary" disabled={@origin_refusal != nil}>
          {gettext("Grant")}
        </.button>
      </form>
    </section>
    """
  end

  defp sites_panel(assigns) do
    ~H"""
    <section class="card card-pad space-y-3">
      <div>
        <h2 class="text-lg font-medium">{gettext("Sites")} ({length(@memberships)})</h2>
        <p class="text-sm text-base-content/70">
          {gettext("Per-site tiers are edited on each site's own team page.")}
        </p>
      </div>

      <%!-- A membership-less account (what `/setup` and pre-#336 accounts
            are) still holds a tier on the default site: its platform role,
            through the legacy branch of `Scoping.tier_source/2`. Rendered
            from that decision with no membership, so the line says what the
            policies decide (#2364). --%>
      <div :if={@memberships == []} id="sites-none" class="space-y-1">
        <.role_summary
          id="site-default-role"
          label={gettext("On the default site:")}
          access={@default_site_access}
        />
        <p class="text-xs text-base-content/70">
          <%= if @account.anonymized_at do %>
            {gettext("No memberships. This account was erased, so it has no access to any site.")}
          <% else %>
            {gettext("No memberships: on the default site this account uses its platform role.")}
          <% end %>
        </p>
      </div>

      <ul :if={@memberships != []} class="divide-y divide-base-content/10">
        <li :for={membership <- @memberships} class="flex items-center justify-between gap-4 py-2">
          <div class="min-w-0 space-y-1">
            <span class="text-sm font-medium">{membership.organization.name}</span>
            <.role_summary
              id={"site-#{membership.id}-role"}
              label={gettext("On this site:")}
              access={@site_access[membership.id]}
            >
              <:note :if={@site_access[membership.id].source == :platform}>
                {gettext("Site tier %{tier}, overridden by the platform admin role.",
                  tier: RoleDisplay.membership_label(membership)
                )}
              </:note>
            </.role_summary>
            <p :if={membership.custom_role} class="text-xs text-base-content/70">
              {gettext("Custom role:")}
              <.badge variant="outline">{membership.custom_role.name}</.badge>
            </p>
          </div>
        </li>
      </ul>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :user, :map, required: true
  attr :totp?, :boolean, default: false
  attr :you?, :boolean, default: false
  attr :explain, :boolean, default: false
  # Only the detail page reads the throttle (#2511); the register does not.
  attr :paused?, :boolean, default: false

  # The account's status, kept apart from its role: none of it changes what the
  # role allows. "Email not confirmed" in particular is not a sign-in block —
  # password sign-in, magic links and the instance's own SSO all work
  # unconfirmed; what waits on confirmation is a site's own single sign-on
  # (`KilnCMS.Accounts.SiteSso.Admission`, rule 4) admitting into it.
  defp account_status(assigns) do
    assigns = assign(assigns, :held?, restore_held?(assigns.user))

    ~H"""
    <div
      :if={
        is_nil(@user.confirmed_at) or not is_nil(@user.anonymized_at) or @totp? or @you? or @held? or
          @paused?
      }
      id={@id}
      class="space-y-0.5"
    >
      <p class="flex flex-wrap items-center gap-1" aria-label={gettext("Account status")}>
        <.badge :if={@held?} variant="warning">{gettext("Held after restore")}</.badge>
        <.badge :if={@paused?} variant="warning">{gettext("Sign-in paused")}</.badge>
        <.badge :if={is_nil(@user.confirmed_at)} variant="outline">
          {gettext("Email not confirmed")}
        </.badge>
        <.badge :if={@totp?} variant="success">{gettext("2FA on")}</.badge>
        <.badge :if={@user.anonymized_at} variant="error">{gettext("erased")}</.badge>
        <.badge :if={@you?} variant="info">{gettext("this is you")}</.badge>
      </p>
      <p :if={@explain and is_nil(@user.confirmed_at)} class="text-xs text-base-content/70">
        {gettext(
          "Email not confirmed doesn't affect the role or password sign-in. A site's own single sign-on won't sign in to this account until the email is confirmed."
        )}
      </p>
    </div>
    """
  end

  defp danger_panel(assigns) do
    ~H"""
    <section class="card card-pad space-y-4 border-error/30">
      <h2 class="text-lg font-medium">{gettext("Credentials and removal")}</h2>

      <div class="flex flex-wrap gap-2">
        <button
          type="button"
          phx-click="send_password_reset"
          disabled={
            not is_nil(@account.anonymized_at) or restore_held?(@account) or @origin_refusal != nil
          }
          class="btn btn-sm btn-default disabled:opacity-40"
        >
          {gettext("Send password reset")}
        </button>
        <button
          type="button"
          id="lift-sign-in-pause"
          phx-click="lift_sign_in_pause"
          data-confirm={
            gettext(
              "Lift the sign-in pause on %{email}? Anyone who knows the password can then try it again right away.",
              email: @account.email
            )
          }
          data-confirm-action={gettext("Lift sign-in pause")}
          data-confirm-danger
          disabled={not @can_lift_pause_here? or not @standing_admin? or @origin_refusal != nil}
          aria-describedby="lift-sign-in-pause-hint"
          class="btn btn-sm btn-default disabled:opacity-40"
        >
          {gettext("Lift sign-in pause")}
        </button>
        <button
          :if={not platform_admin_target?(assigns)}
          type="button"
          id="reset-second-factor"
          phx-click="reset_second_factor"
          data-confirm={
            gettext(
              "Reset two-step sign-in for %{email}? Their authenticator app, recovery codes and passkeys are removed and every session ends. Until they set up a new factor, their password alone signs in wherever no site requires one.",
              email: @account.email
            )
          }
          data-confirm-action={gettext("Reset two-step sign-in")}
          data-confirm-danger
          disabled={reset_blocked(assigns) != nil or @origin_refusal != nil}
          aria-describedby="reset-second-factor-hint"
          class="btn btn-sm btn-default disabled:opacity-40"
        >
          {gettext("Reset two-step sign-in")}
        </button>
        <button
          type="button"
          phx-click="sign_out_everywhere"
          data-confirm={gettext("Sign this account out of every browser and session?")}
          data-confirm-action={gettext("Sign out everywhere")}
          data-confirm-danger
          disabled={@origin_refusal != nil}
          class="btn btn-sm btn-default disabled:opacity-40"
        >
          {gettext("Sign out everywhere")}
        </button>
        <button
          :if={is_nil(@account.anonymized_at)}
          type="button"
          phx-click="confirm_removal"
          disabled={@origin_refusal != nil}
          class="btn btn-sm btn-danger disabled:opacity-40"
        >
          {gettext("Delete account…")}
        </button>
      </div>
      <p id="lift-sign-in-pause-hint" class="text-xs text-base-content/70">
        <%= cond do %>
          <% @account.anonymized_at -> %>
            {gettext("This account has been erased, so it has no sign-in pause to lift.")}
          <% not @standing_admin? -> %>
            {gettext("Only a standing platform admin can lift a sign-in pause.")}
          <% not @can_lift_pause_here? -> %>
            {gettext(
              "This account isn't a member of this site. Lift its sign-in pause from the console of a site it belongs to, where it is recorded in that site's security log."
            )}
          <% @sign_in_paused? -> %>
            {gettext(
              "Sign-in is paused after too many attempts. Lifting it does what the emailed unlock link does: it resets the attempts and nothing else, and is recorded in this site's security log."
            )}
          <% true -> %>
            {gettext(
              "Sign-in isn't paused. It pauses for a while after too many attempts; the owner can lift it with an emailed link from the sign-in page, or you can lift it here."
            )}
        <% end %>
      </p>
      <p id="reset-second-factor-hint" class="text-xs text-base-content/70">
        {reset_blocked(assigns) ||
          gettext(
            "For someone who lost their authenticator app and every recovery code. Removes their authenticator app, recovery codes and passkeys, signs them out everywhere and emails them; recorded in this site's security log. You confirm with your own second factor."
          )}
      </p>
      <.reset_second_factor_confirm
        :if={@resetting_second_factor}
        reason={@resetting_second_factor.reason}
        totp?={@admin_totp?}
      />
      <p id="sign-out-everywhere-hint" class="text-xs text-base-content/70">
        {gettext(
          "“Sign out everywhere” also closes the collaborative-editing rooms this account has open on any device."
        )}
      </p>
      <p
        :if={@can_sign_out_everyone?}
        id="sign-out-everyone-on-every-site-hint"
        class="text-xs text-base-content/70"
      >
        {gettext(
          "If more than this account may be compromised, you can sign out everyone on every site from the Sessions page."
        )}
        <.link
          id="sign-out-everyone-on-every-site-link"
          navigate={~p"/editor/sessions#session-sign-out-everyone"}
          class="link"
        >
          {gettext("Open Sessions")}
        </.link>
      </p>

      <p :if={@account.anonymized_at} class="text-sm text-base-content/70">
        {gettext("This account was erased on %{when}. Nothing personal remains on it.",
          when: format_datetime(@account.anonymized_at)
        )}
      </p>

      <.removal_form :if={@removing} {assigns} />
    </section>
    """
  end

  # Why the reset button is off, or nil when it is on. The action refuses each
  # of these itself; this only says so before the click.
  defp reset_blocked(assigns) do
    cond do
      assigns.account.anonymized_at ->
        gettext("This account has been erased, so it has no second factor to reset.")

      own_account?(assigns) ->
        gettext(
          "This is your own account. Reset your own two-step sign-in in Settings, where turning it off asks for a code."
        )

      platform_admin_target?(assigns) ->
        gettext(
          "This account is a platform admin, so its two-step sign-in isn't reset here. Whoever runs the server resets it with the release command KilnCMS.Release.reset_second_factor, and every platform admin is told."
        )

      not assigns.standing_admin? ->
        gettext("Only a standing platform admin can reset someone's two-step sign-in.")

      true ->
        reset_blocked_here(assigns)
    end
  end

  # The account's side: a member of this site, with something to reset.
  defp reset_blocked_here(assigns) do
    cond do
      not assigns.can_lift_pause_here? ->
        gettext(
          "This account isn't a member of this site. Reset its two-step sign-in from the console of a site it belongs to, where it is recorded in that site's security log."
        )

      not assigns.account_totp? and assigns.passkey_count == 0 and
          assigns.recovery_code_count == 0 ->
        gettext("This account has no second factor to reset.")

      true ->
        nil
    end
  end

  attr :reason, :atom, required: true
  attr :totp?, :boolean, required: true, doc: "whether the admin has an authenticator app"

  # The admin's own second factor, when this session's is not fresh: a code
  # from their authenticator app, or, with none, signing in again with a
  # passkey, as removing a passkey asks (`KilnCMSWeb.TotpEnrolment`).
  defp reset_second_factor_confirm(assigns) do
    ~H"""
    <form
      id="reset-second-factor-confirm"
      phx-submit="reset_second_factor"
      class="space-y-2 rounded-lg border border-base-content/10 p-3"
    >
      <p class="text-sm font-medium">
        {gettext("Confirm it's you to reset this account's two-step sign-in")}
      </p>
      <%= if @totp? do %>
        <.input
          name="code"
          id="reset-second-factor-code"
          value=""
          type="text"
          inputmode="numeric"
          autocomplete="one-time-code"
          label={gettext("Code from your authenticator app")}
        />
        <p :if={@reason == :wrong_code} id="reset-second-factor-error" class="text-sm text-error">
          {gettext("That code isn't valid. Check your authenticator app.")}
        </p>
      <% else %>
        <p id="reset-second-factor-sign-in-again" class="text-sm text-base-content/70">
          {gettext(
            "Sign out, then sign in again with a passkey. For 15 minutes after that, you can reset without a code."
          )}
        </p>
      <% end %>
      <div class="flex gap-2">
        <.button :if={@totp?} phx-disable-with={gettext("Resetting…")}>
          {gettext("Reset two-step sign-in")}
        </.button>
        <button type="button" phx-click="cancel_reset_second_factor" class="btn btn-sm btn-ghost">
          {gettext("Cancel")}
        </button>
      </div>
    </form>
    """
  end

  defp removal_form(assigns) do
    ~H"""
    <div class="space-y-4 rounded-lg border border-error/40 p-4" id="removal-confirm">
      <div class="space-y-1">
        <p class="font-medium">{gettext("Delete %{email}?", email: @account.email)}</p>
        <p class="text-sm text-base-content/70">
          {gettext(
            "The account is erased: the email is replaced with a tombstone, the password destroyed, passkeys and sign-in links deleted, every session revoked. The row itself stays, because the audit trail and every byline reference it — nothing personal is left on it."
          )}
        </p>
      </div>

      <div :if={@removing.counts != []} class="text-sm">
        <p class="text-base-content/70">{gettext("This account authored:")}</p>
        <ul class="mt-1 list-inside list-disc">
          <li :for={{label, count} <- @removing.counts}>{label}: {count}</li>
        </ul>
      </div>
      <p :if={@removing.unreadable != []} class="text-sm text-warning-ink" role="alert">
        {gettext(
          "Some content could not be counted (%{types}), so the numbers above may be low.",
          types: Enum.join(@removing.unreadable, ", ")
        )}
      </p>
      <p
        :if={@removing.counts == [] and @removing.unreadable == []}
        class="text-sm text-base-content/70"
      >
        {gettext("This account has authored nothing.")}
      </p>

      <div class="flex flex-wrap gap-2">
        <button
          type="button"
          phx-click="remove_account"
          phx-value-disposition="keep"
          data-confirm={gettext("Erase the account and leave its content where it is?")}
          data-confirm-action={gettext("Delete, keep content")}
          data-confirm-danger
          class="btn btn-sm btn-danger"
        >
          {gettext("Delete, keep content")}
        </button>
        <button
          type="button"
          phx-click="remove_account"
          phx-value-disposition="archive"
          data-confirm={gettext("Erase the account and archive everything it wrote?")}
          data-confirm-action={gettext("Delete, archive content")}
          data-confirm-danger
          class="btn btn-sm btn-danger"
        >
          {gettext("Delete, archive content")}
        </button>
        <button
          type="button"
          phx-click="remove_account"
          phx-value-disposition="trash"
          data-confirm={gettext("Erase the account and move everything it wrote to the trash?")}
          data-confirm-action={gettext("Delete, trash content")}
          data-confirm-danger
          class="btn btn-sm btn-danger"
        >
          {gettext("Delete, trash content")}
        </button>
        <button type="button" phx-click="cancel_removal" class="btn btn-sm btn-ghost">
          {gettext("Cancel")}
        </button>
      </div>
      <p class="text-xs text-base-content/70">
        {gettext(
          "Archived content can be sent back to draft by an editor; trashed content can be restored from the trash. Neither is a permanent delete."
        )}
      </p>
    </div>
    """
  end

  # Editing your own account from this page is legitimate — an admin may hand over
  # or erase themselves — but it is also where the surprises live, so say so. The
  # last-admin guard (`KilnCMS.Accounts.Validations.NotLastAdmin`) is what stops
  # the one version of this that has no way back.
  # Held after a restore and not erased: an erased account is never approved.
  defp restore_held?(user), do: RestoreHold.held?(user) and is_nil(user.anonymized_at)

  defp own_account?(%{account: %{id: id}, current_user: %{id: id}}), do: true
  defp own_account?(_assigns), do: false

  # Another platform admin's account (#3844): no Reset button, and the hint
  # says where it is done. Your own keeps its disabled button and the
  # pointer to Settings.
  defp platform_admin_target?(%{account: account} = assigns),
    do: not own_account?(assigns) and ResetSecondFactor.platform_admin?(account)

  defp confirmed_text(%{confirmed_at: nil}), do: gettext("No")
  defp confirmed_text(%{confirmed_at: at}), do: format_datetime(at)
end
