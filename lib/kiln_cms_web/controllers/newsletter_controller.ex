defmodule KilnCMSWeb.NewsletterController do
  @moduledoc """
  Public newsletter endpoints: sign-up, double-opt-in confirmation, unsubscribe.

  Confirm and unsubscribe are authorized by an opaque per-subscriber token (not
  a session), so the actions run `authorize?: false` behind token lookup —
  mirroring the preview/form public surfaces. `subscribe/2` is anonymous by
  nature and gets no authorization at all; what makes it safe is that it can
  only ever create a `:pending` row, which receives nothing until the address
  owner clicks the link mailed to them.

  Confirm and unsubscribe are both split by verb so a *GET never mutates
  state* — an email link scanner/prefetcher following a link must not silently
  unsubscribe the reader, nor complete a double opt-in nobody clicked (#1664).
  Each GET renders a one-button page; the POST performs the change.
  Unsubscribe's POST is also where the RFC 8058 `List-Unsubscribe-Post`
  one-click lands, which is why it sits on the CSRF-free `:public_form`
  pipeline; confirm has no such caller, so it runs under `:browser` (session,
  CSRF, the site's `Layouts.public` chrome).
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMS.Forms
  alias KilnCMS.I18n
  alias KilnCMS.Newsletter
  alias KilnCMSWeb.Params
  alias KilnCMSWeb.Plugs.PublicJsBundle
  alias KilnCMSWeb.Tenant

  # Every page here is a dead render in `Layouts.public` with one plain form
  # at most, so it loads `public.js`, not app.js (#2402). See
  # `KilnCMSWeb.Plugs.PublicJsBundle`.
  plug PublicJsBundle

  @doc """
  `POST /newsletter/subscribe` — anonymous sign-up (issue #586).

  Form-encoded `email` (required) and `name`; the on-site form is expected to
  carry the shared honeypot input (`KilnCMS.Forms.honeypot_field/0`), whose
  presence discards the submission with a *fake success*, exactly as public form
  submissions do.

  **Every outcome renders the same page.** Whether the address was new, already
  confirmed, previously unsubscribed, or honeypotted, the response is "check
  your email" — otherwise this endpoint becomes an oracle for whether a given
  address subscribes to this site. Only a syntactically invalid address gets a
  distinct response, since that leaks nothing about anyone.

  Rate limiting is the `:form` bucket on the `:public_form` pipeline, per
  client address. The confirmation mail also has a per-address, per-site
  cooldown (#2500, `KilnCMS.Newsletter.ConfirmationThrottle`: one per
  clock-aligned ten-minute window, three per day), which bounds how often anyone
  can make us mail an address they don't own, from however many client
  addresses. A sign-up inside it still gets the same page.
  """
  def subscribe(conn, params) do
    email = params |> Params.string("email", "") |> String.trim()

    cond do
      email == "" ->
        invalid(conn)

      # Honeypot tripped: report success, store nothing, mail nothing. The same
      # predicate as public forms (#1657), so a whitespace-only or non-string
      # value trips it here too.
      Forms.honeypot_tripped?(params) ->
        submitted(conn)

      true ->
        do_subscribe(conn, email, Params.string(params, "name"))
    end
  end

  defp do_subscribe(conn, email, name) do
    # authorize?: false — anonymous caller, so no actor; the write runs
    # behind the tenant, like the confirm/unsubscribe writes below. The site
    # is the request's own org (epic #336) — a subscriber belongs to one site.
    case Newsletter.subscribe(%{email: email, name: name},
           authorize?: false,
           tenant: Tenant.current_org_id(conn)
         ) do
      {:ok, _subscriber} ->
        submitted(conn)

      {:error, %Ash.Error.Invalid{errors: errors}} ->
        # A rejected address shape is the one failure worth telling the visitor
        # about; anything else is ours, not theirs.
        if Enum.any?(errors, &match?(%Ash.Error.Changes.InvalidAttribute{field: :email}, &1)) do
          invalid(conn)
        else
          failed(conn, errors)
        end

      {:error, error} ->
        failed(conn, List.wrap(error))
    end
  end

  # Logs the error *classes* only. `inspect/1` on an Ash error carries the
  # changeset, and with it the address someone just typed into a public form —
  # which has no business in the log aggregator (see the privacy note on
  # `KilnCMS.Mail`'s own reason redaction).
  defp failed(conn, errors) do
    classes = errors |> Enum.map(&error_class/1) |> Enum.uniq() |> Enum.join(", ")
    Logger.warning("newsletter subscribe failed: #{classes}")

    page(
      conn,
      gettext("Something went wrong"),
      gettext("We couldn't sign you up just now. Please try again shortly.")
    )
  end

  defp error_class(%struct{}), do: inspect(struct)
  defp error_class(other) when is_atom(other), do: inspect(other)
  defp error_class(_other), do: "unknown"

  defp invalid(conn),
    do:
      page(
        conn,
        gettext("Check that address"),
        gettext("That doesn't look like an email address. Please go back and try again.")
      )

  defp submitted(conn),
    do:
      page(
        conn,
        gettext("Almost there"),
        gettext(
          "Check your inbox for a confirmation link. You won't receive anything until you click it."
        )
      )

  # GET /newsletter/unsubscribe/:token — a confirmation page only (no state
  # change). The button POSTs to `unsubscribe/2` below.
  def unsubscribe_form(conn, %{"token" => token}) do
    case lookup(token) do
      nil ->
        page(conn, gettext("Link not recognized"), gettext("This unsubscribe link is invalid."))

      subscriber ->
        confirm_form(conn, subscriber, token)
    end
  end

  # POST /newsletter/unsubscribe/:token — the actual unsubscribe. Reached by the
  # confirmation button and by the RFC 8058 one-click.
  def unsubscribe(conn, %{"token" => token}) do
    case lookup(token) do
      nil ->
        page(conn, gettext("Link not recognized"), gettext("This unsubscribe link is invalid."))

      subscriber ->
        # authorize?: false — there is no actor (`:unsubscribe`'s policy needs
        # the owning member or an admin), and the grant is the token `lookup/1`
        # verified. The token lookup spans orgs (the token is the secret); the
        # update runs under the found subscriber's own site (epic #336).
        {:ok, _} =
          Newsletter.unsubscribe_subscriber(subscriber,
            authorize?: false,
            tenant: subscriber.org_id
          )

        page(
          conn,
          gettext("You've been unsubscribed"),
          gettext("You won't receive further newsletters at %{email}.",
            email: to_string(subscriber.email)
          )
        )
    end
  end

  # authorize?: false — and no tenant: `:by_unsubscribe_token` is a
  # `multitenancy :bypass` read whose filter is the opaque per-subscriber token
  # itself, so it can only ever return the one row that token was minted for.
  # An anonymous link click has no actor for the admin-only read policy.
  defp lookup(token),
    do:
      Newsletter.subscriber_by_unsubscribe_token!(token,
        authorize?: false,
        not_found_error?: false
      )

  @doc """
  `GET /newsletter/confirm/:token` — the link in the confirmation email. Renders
  a one-button page and **changes nothing** (#1664).

  It used to confirm on the GET, so a mail scanner or link prefetcher that
  followed the link completed the double opt-in with no human involved — the
  one thing double opt-in exists to prove. Now the human's click on the page's
  button is the POST below. Links already sitting in inboxes still work: they
  land here, one click from done.

  An already-confirmed subscriber gets the confirmed page straight away rather
  than a button that would do nothing. Any other non-pending subscriber — one
  who has since unsubscribed — gets a neutral "this link is no longer valid"
  page with no button (#1690).
  """
  def confirm_form(conn, %{"token" => token}) do
    case confirm_lookup(token) do
      nil -> render_confirm(conn, :invalid, nil, token)
      %{status: :confirmed} = subscriber -> render_confirm(conn, :confirmed, subscriber, token)
      %{status: :pending} = subscriber -> render_confirm(conn, :form, subscriber, token)
      _no_longer_pending -> render_confirm(conn, :stale, nil, token)
    end
  end

  @doc """
  `POST /newsletter/confirm/:token` — performs the confirmation. Reached from
  the page `confirm_form/2` renders, under the `:browser` pipeline's CSRF
  protection (unlike unsubscribe, there is no mail-client one-click to admit).
  """
  def confirm(conn, %{"token" => token}) do
    case confirm_lookup(token) do
      nil ->
        render_confirm(conn, :invalid, nil, token)

      # Idempotent: a second click (or a resubmitted form) changes nothing —
      # not even `confirmed_at`.
      %{status: :confirmed} = subscriber ->
        render_confirm(conn, :confirmed, subscriber, token)

      %{status: :pending} = subscriber ->
        do_confirm(conn, subscriber, token)

      # Only `pending → confirmed` (#1690). An old link must not re-subscribe
      # a reader who has since unsubscribed.
      _no_longer_pending ->
        render_confirm(conn, :stale, nil, token)
    end
  end

  defp do_confirm(conn, subscriber, token) do
    # authorize?: false — no actor (`:confirm` is admin-only by policy); the
    # verified token is the grant, so the write runs under the
    # found row's own site. `:confirm` itself refuses a row that is no longer
    # `:pending`, so an unsubscribe landing between the lookup and this write
    # still wins.
    case Newsletter.confirm_subscriber(subscriber, authorize?: false, tenant: subscriber.org_id) do
      {:ok, _} -> render_confirm(conn, :confirmed, subscriber, token)
      {:error, %Ash.Error.Invalid{}} -> render_confirm(conn, :stale, nil, token)
    end
  end

  # authorize?: false — as in `lookup/1`: `:by_confirm_token` filters on the
  # secret token across orgs, so it returns only the one row it was minted
  # for, and an anonymous link click has no actor.
  defp confirm_lookup(token),
    do:
      Newsletter.subscriber_by_confirm_token!(token,
        authorize?: false,
        not_found_error?: false
      )

  defp render_confirm(conn, state, subscriber, token) do
    conn
    |> put_view(html: KilnCMSWeb.NewsletterHTML)
    |> assign(:page_title, confirm_title(state))
    |> render(:confirm,
      state: state,
      token: token,
      # The confirmation mail links under the sign-up's language prefix
      # (#2597); the button posts back under the same one, so the confirmed
      # page is in that language too. nil (no prefix) is the bare path.
      action: I18n.pinned_path(conn.assigns[:path_locale], ~p"/newsletter/confirm/#{token}"),
      email: subscriber && to_string(subscriber.email)
    )
  end

  defp confirm_title(:form), do: gettext("Confirm your subscription")
  defp confirm_title(:confirmed), do: gettext("Subscription confirmed")
  defp confirm_title(:invalid), do: gettext("Link not recognized")
  defp confirm_title(:stale), do: gettext("This link is no longer valid")

  # The one-button "confirm unsubscribe" page the GET link renders. No CSRF token
  # is needed (the :public_form pipeline is CSRF-free and the per-subscriber token
  # is the secret).
  defp confirm_form(conn, subscriber, token) do
    page(
      conn,
      gettext("Unsubscribe"),
      gettext("Stop sending newsletters to %{email}?", email: to_string(subscriber.email)),
      token
    )
  end

  # Every other public newsletter page, in the site's own chrome — the same
  # root layout and `Layouts.public` as the confirmation page, which `:browser`
  # gives it and `:public_form` does not, so it is set here (as
  # `KilnCMSWeb.FormController` does for a refused submission).
  defp page(conn, heading, body, unsubscribe_token \\ nil) do
    conn
    |> put_root_layout(html: {KilnCMSWeb.Layouts, :root})
    |> put_layout(false)
    |> put_view(html: KilnCMSWeb.NewsletterHTML)
    |> render(:message,
      page_title: heading,
      heading: heading,
      body: body,
      unsubscribe_token: unsubscribe_token,
      current_org: conn.assigns[:current_org],
      locale: Gettext.get_locale(KilnCMSWeb.Gettext)
    )
  end
end
