defmodule KilnCMSWeb.ContentSigningLive do
  @moduledoc """
  Content signing (`/editor/content-signing`, #3829): the keys that sign
  provenance manifests, what state they are in, and rotating the ML-DSA-65 one.

    * **The RSA key**, by id, or what is wrong with it
      (`KilnCMS.Provenance.key_status/0`). It has no button: a mounted key
      replaces it.
    * **The ML-DSA-65 key**, from `KilnCMS.Provenance.MlDsaKey.state/0`: where it
      comes from, whether it signs, and whether what it signed verifies. The two
      are separate: a key can be unable to sign while its old signatures stay
      good.
    * **The retired ML-DSA-65 keys**, with *Forget* on a row no configured secret
      opens (`KilnCMS.Provenance.MlDsaKey.forgettable?/1`), and on no other.

  ## Who

  **Platform admins only.** The `:admin_routes` live session admits any admin of
  the site, so the page refuses everyone else itself at mount, and both events ask
  `KilnCMSWeb.LiveUserAuth.platform_admin?/1` again. The writes run as the
  signed-in user, so `KilnCMS.Provenance.SigningKey`'s policies decide in the
  end. While the console shares an origin with several organizations' sites both
  are refused (`KilnCMSWeb.ConsoleOriginComponents`). The page still shows the
  keys then: their ids and public halves are published anyway.

  ## What *Rotate* names

  The row of the key the page was showing, by its id: a row whose key id was
  altered can be replaced too. A page left open, a second click or a
  second admin names one that is no longer active, and is refused.

  ## What it never holds

  Private key material. The rows are read without the private half, and the
  sealed public half stays in the function that checks it: the assigns get ids,
  dates and public PEMs. A PEM comes from
  `KilnCMS.Provenance.KeyRegistry.additional/0`, which leaves out a row that
  fails its check, so the page never offers a planted key for someone to save.
  """
  use KilnCMSWeb, :live_view

  # Closes the page when a temporary platform role ends.
  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  alias KilnCMS.Firing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.Errors.SigningKeyRefused
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.StoredKeys
  alias KilnCMSWeb.ConsoleOriginComponents
  alias KilnCMSWeb.ContentSigningPhrases

  # All `StoredKeys.check/1` needs, and not the private half.
  @columns [:id, :alg, :key_id, :public_key_pem, :sealed_public_key, :status, :retired_at]

  @impl true
  def mount(_params, _session, socket) do
    if platform_admin?(socket) do
      {:ok,
       socket
       |> assign(:page_title, gettext("Content signing"))
       |> assign(:security_context, KilnCMS.Security.Recorder.context(socket))
       |> assign(:new_key, nil)
       |> ConsoleOriginComponents.gate_events(~w(rotate forget))
       |> load()}
    else
      # Not redundant: the live session admits any ADMIN of this site, and the
      # keys are the whole installation's.
      {:ok, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}
    end
  end

  @impl true
  def handle_event("rotate", %{"id" => id}, socket) when is_binary(id) do
    if platform_admin?(socket) do
      case MlDsaKey.rotate(id, opts(socket)) do
        {:ok, row} ->
          {:noreply,
           socket
           |> assign(:new_key, %{key_id: row.key_id, pem: row.public_key_pem})
           |> load()
           |> put_rotated_flash()}

        {:error, error} ->
          {:noreply,
           socket
           |> put_flash(:error, error_message(error, gettext("The key could not be rotated.")))
           |> load()}
      end
    else
      {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  def handle_event("forget", %{"id" => id}, socket) when is_binary(id) do
    if platform_admin?(socket) do
      {:noreply, socket |> forget(id) |> load()}
    else
      {:noreply, put_flash(socket, :error, forbidden_message())}
    end
  end

  def handle_event("copied", _params, socket),
    do: {:noreply, put_flash(socket, :info, gettext("Copied to clipboard."))}

  # A pushed payload is client-chosen; give the guards above somewhere to fall.
  def handle_event(event, _params, socket) when event in ~w(rotate forget),
    do: {:noreply, socket}

  # Without a usable RSA key the new key signs nothing either.
  defp put_rotated_flash(%{assigns: %{rsa: %{status: :available}}} = socket) do
    put_flash(socket, :info, gettext("Key rotated. New content is signed with the new key."))
  end

  defp put_rotated_flash(socket), do: put_flash(socket, :info, gettext("Key rotated."))

  # Looked up in a fresh read rather than by the id as sent, which may be
  # anything. The action reads the row again under a lock.
  defp forget(socket, id) do
    failed = gettext("The key could not be deleted.")

    with {:ok, rows} <- stored_rows(socket),
         %{} = row <- Enum.find(rows, &(&1.id == id)),
         :ok <- MlDsaKey.forget(row, opts(socket)) do
      put_flash(socket, :info, gettext("Retired key deleted."))
    else
      nil -> put_flash(socket, :error, gettext("That key is no longer there."))
      :error -> put_flash(socket, :error, ContentSigningPhrases.refusal(:unavailable))
      {:error, error} -> put_flash(socket, :error, error_message(error, failed))
    end
  end

  defp platform_admin?(socket), do: KilnCMSWeb.LiveUserAuth.platform_admin?(socket)

  defp opts(socket),
    do: [actor: socket.assigns.current_user, context: socket.assigns.security_context]

  defp error_message(error, fallback) do
    case {SigningKeyRefused.reason(error), error} do
      {nil, %Ash.Error.Forbidden{}} -> forbidden_message()
      {nil, _error} -> fallback
      {reason, _error} -> ContentSigningPhrases.refusal(reason)
    end
  end

  defp forbidden_message,
    do: gettext("Only platform administrators can change the signing keys.")

  # --- what the page shows --------------------------------------------------------

  defp load(socket) do
    user = socket.assigns.current_user
    state = MlDsaKey.state()

    # The id and public PEM of every key that verifies here. Revoked keys and
    # rows that fail their check are not among them.
    additional = KeyRegistry.additional()
    pem = Enum.find_value(additional, &if(&1.key_id == state.key_id, do: &1.pem))
    rows = stored_rows(socket)
    rsa = rsa()
    verifies = &MlDsaKey.verifies(&1, &2, additional, rsa.status)

    socket
    |> assign(:enabled?, Provenance.enabled?())
    |> assign(:both_required?, Provenance.require_both_signatures?())
    |> assign(:rsa, rsa)
    |> assign(:ml_dsa, state)
    |> assign(:ml_dsa_pem, pem)
    |> assign(:ml_dsa_verifies, verifies.(state.key_id, state.public_half))
    |> assign(
      :can_rotate?,
      is_nil(state.rotation_refusal) and is_binary(state.row_id) and
        Firing.can_rotate_provenance_signing_key?(user, state.row_id)
    )
    |> assign_stored(rows, state, verifies)
    |> assign(:registered, registered(rows, additional))
  end

  defp rsa do
    status = Provenance.key_status()

    key_id =
      case {status, KeyRegistry.current()} do
        {{:revoked, key_id}, _error} -> key_id
        {:available, {:ok, %{key_id: key_id}}} -> key_id
        _none -> nil
      end

    %{status: status, key_id: key_id}
  end

  defp assign_stored(socket, :error, _state, _verifies),
    do: assign(socket, stored_read?: false, retired: [], unused: nil)

  defp assign_stored(socket, {:ok, rows}, state, verifies) do
    {retired, active} =
      rows
      |> Enum.map(&stored_key(&1, socket.assigns.current_user, verifies))
      |> Enum.split_with(& &1.retired?)

    socket
    |> assign(:stored_read?, true)
    |> assign(:retired, retired)
    # The key Kiln generated, while a mounted one takes its place.
    |> assign(:unused, if(state.source == :mounted, do: List.first(active)))
  end

  # Retired keys that are only in KILN_PROVENANCE_RETIRED_KEY_FILES or
  # `:retired_keys`. Unknown while the rows can't be read.
  defp registered(:error, _additional), do: []

  defp registered({:ok, rows}, additional) do
    stored = MapSet.new(rows, & &1.key_id)

    for %{status: :retired, key_id: key_id} <- additional,
        not MapSet.member?(stored, key_id),
        do: key_id
  end

  # A row as the page holds it: nothing sealed.
  defp stored_key(row, user, verifies) do
    public_half =
      case StoredKeys.check(row) do
        {:ok, _public} -> :ok
        {:error, reason} -> reason
      end

    %{
      id: row.id,
      key_id: row.key_id,
      retired?: row.status == :retired,
      retired_at: row.retired_at,
      revoked?: KeyRegistry.check_revoked(row.key_id) != :ok,
      verifies: verifies.(row.key_id, public_half),
      forgettable?:
        MlDsaKey.forgettable?(row) and Firing.can_forget_provenance_signing_key?(user, row)
    }
  end

  defp stored_rows(socket) do
    case Firing.list_provenance_signing_keys(
           actor: socket.assigns.current_user,
           query: [select: @columns, sort: [retired_at: :desc, inserted_at: :desc]]
         ) do
      {:ok, rows} -> {:ok, rows}
      {:error, _reason} -> :error
    end
  rescue
    # No table yet (a release whose migration has not run), or no database: as
    # `KilnCMS.Provenance.StoredKeys.load/0` has it.
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> :error
  end

  # --- phrases --------------------------------------------------------------------

  defp rsa_text({:revoked, _key_id}, _enabled?),
    do:
      gettext(
        "Mount a new key and set KILN_PROVENANCE_KEY_FILE to its path. Then re-fire existing content to sign it with the new key."
      )

  defp rsa_text(:undecryptable, _enabled?),
    do:
      gettext(
        "SECRET_KEY_BASE has changed since the key was generated. Set PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt. If it is lost, mount a new key with KILN_PROVENANCE_KEY_FILE, then re-fire existing content to sign it with the new key."
      )

  defp rsa_text(:unverified, _enabled?), do: ContentSigningPhrases.rsa_unverified()

  defp rsa_text(:unconfirmed_mail_key, _enabled?),
    do: ContentSigningPhrases.mail_key_unconfirmed()

  # Generating is refused while signing is off, so it isn't offered then.
  defp rsa_text(:missing, true),
    do:
      gettext(
        "There is no usable RSA key, so published content is served unsigned. Mount one and set KILN_PROVENANCE_KEY_FILE to its path, or generate one from the Home page."
      )

  defp rsa_text(:missing, false),
    do:
      gettext(
        "There is no usable RSA key. Mount one and set KILN_PROVENANCE_KEY_FILE to its path, or generate one from the Home page once signing is on."
      )

  defp source_text(:mounted), do: gettext("Mounted on the server")
  defp source_text(:stored), do: gettext("Generated by Kiln and stored in the database")
  defp source_text(:none), do: gettext("No key yet")

  defp status_badge(%{enabled?: false} = assigns),
    do: ~H|<.badge>{gettext("Signing is off")}</.badge>|

  defp status_badge(%{revoked?: true} = assigns),
    do: ~H|<.badge variant="error">{gettext("Revoked")}</.badge>|

  defp status_badge(%{problem: nil} = assigns),
    do: ~H|<.badge variant="success">{gettext("Signs new content")}</.badge>|

  defp status_badge(assigns),
    do: ~H|<.badge variant="warning">{gettext("Not signing")}</.badge>|

  # A sound key beside no usable RSA one signs nothing either.
  defp ml_dsa_badge_problem(:available, problem), do: problem
  defp ml_dsa_badge_problem(rsa_status, _problem), do: rsa_status

  # What the ML-DSA-65 key's state means for what is published from now on. No
  # manifest is signed without an RSA key, whatever this one's state.
  defp new_content_text(rsa_status, _problem, _both?) when rsa_status != :available,
    do:
      gettext(
        "New content is not signed: this key signs beside the RSA one, and there is no usable RSA key."
      )

  defp new_content_text(_available, nil, _both?),
    do: gettext("New content gets a second signature with this key, beside the RSA one.")

  defp new_content_text(_available, _problem, true),
    do:
      gettext(
        "Newly published content can't be verified: two signatures are required, and there is no ML-DSA-65 key to make the second."
      )

  defp new_content_text(_available, _problem, false),
    do: gettext("New content is signed with the RSA key only.")

  defp old_content_text(:yes), do: gettext("What it signed can be verified.")

  defp old_content_text(:signatures_only),
    do:
      gettext(
        "The signatures it made can still be checked. Whether the content can be verified also depends on the RSA key, and there is no usable one."
      )

  defp old_content_text(:revoked),
    do:
      gettext(
        "What it signed can't be verified, because the key is revoked. Re-fire that content to sign it with a new key."
      )

  defp old_content_text(:undecryptable),
    do:
      gettext(
        "What it signed can't be verified, because no configured SECRET_KEY_BASE opens the key. Set the old secret and re-encrypt, or re-fire that content once there is a new key."
      )

  defp old_content_text(:mismatch),
    do:
      gettext(
        "What it signed can't be verified, because the key's row was changed outside Kiln. Re-fire that content once there is a new key."
      )

  defp old_content_text(:unsupported), do: gettext("This server can't check what it signed.")

  defp old_content_text(_unavailable),
    do: gettext("Whether what it signed can be verified could not be checked just now.")

  defp verifies_text(:yes), do: gettext("Yes")
  defp verifies_text(:signatures_only), do: gettext("Only its own signatures")
  defp verifies_text(:revoked), do: gettext("No: it is revoked")
  defp verifies_text(:undecryptable), do: gettext("No: no configured SECRET_KEY_BASE opens it")
  defp verifies_text(:mismatch), do: gettext("No: its row was changed outside Kiln")
  defp verifies_text(:unsupported), do: gettext("Not on this server: it can't use ML-DSA-65")
  defp verifies_text(_unavailable), do: gettext("Could not be checked")

  defp rotate_confirmation(verifies) do
    Enum.join(
      [
        gettext(
          "Rotate the ML-DSA-65 key? This can't be undone: the old key's private half is erased."
        ),
        rotated_content_text(verifies),
        if(verifies == :revoked,
          do: gettext("The old key stays revoked."),
          else:
            gettext(
              "This does not revoke the old key. If it leaked, also list its id in KILN_PROVENANCE_REVOKED_KEY_IDS and restart."
            )
        ),
        gettext(
          "Anyone who checks signatures outside Kiln may need up to five minutes to see the new key."
        )
      ],
      "\n\n"
    )
  end

  defp rotated_content_text(:yes), do: gettext("What the old key signed keeps verifying.")

  defp rotated_content_text(:signatures_only),
    do:
      gettext(
        "The signatures the old key made can still be checked afterwards. Whether the content can be verified also depends on the RSA key, and there is no usable one."
      )

  defp rotated_content_text(_not_verifying),
    do:
      gettext(
        "What the old key signed can't be verified now, and rotating doesn't change that. Re-fire that content afterwards to sign it with the new key."
      )

  # Only a row that no configured secret opens is offered. What that costs
  # depends on whether its key verifies by another way, or is revoked.
  defp forget_confirmation(%{key_id: key_id, verifies: verifies}) do
    gettext("Forget the retired key %{key_id}? This is final.", key_id: key_id) <>
      "\n\n" <> forgotten_text(verifies)
  end

  defp forgotten_text(verifies) when verifies in [:yes, :signatures_only],
    do:
      gettext(
        "The signatures it made can still be checked afterwards, because this server's configuration lists its public half. Keep it listed there."
      )

  defp forgotten_text(:revoked),
    do: gettext("The key is revoked, so what it signed can't be verified either way.")

  defp forgotten_text(:unsupported), do: gettext("This server can't check what it signed.")

  defp forgotten_text(_undecryptable),
    do:
      gettext(
        "Until you do, the old SECRET_KEY_BASE could still bring the key back, and with it what it signed. Afterwards nothing can."
      )

  defp format_time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")
  defp format_time(nil), do: "-"

  # --- render ---------------------------------------------------------------------

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:content_signing}
    >
      <div id="content-signing-page" class="space-y-8">
        <ConsoleOriginComponents.notice :if={@origin_refusal} id="console-origin-notice" />

        <.header>
          {gettext("Content signing")}
          <:subtitle>
            {gettext(
              "The keys this installation signs published content with, for every site on it. Private keys are never shown."
            )}
            <a
              href={docs_url("provenance.md#key-rotation")}
              target="_blank"
              rel="noopener"
              class="link"
            >
              {gettext("How provenance works")}
              <span class="sr-only">{gettext("(opens in a new tab)")}</span>
            </a>
          </:subtitle>
        </.header>

        <p
          :if={not @enabled?}
          id="content-signing-off"
          role="status"
          class="rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-warning-ink"
        >
          {gettext(
            "Content signing is off (KILN_PROVENANCE_ENABLED is false). New content is not signed, and the public verification addresses answer “not found”."
          )}
        </p>

        <section
          :if={@new_key}
          id="content-signing-new-key"
          role="status"
          class="card card-pad max-w-3xl space-y-3 border-success/40"
        >
          <h2 class="text-lg font-medium">{gettext("The new key")}</h2>
          <.key_id id="content-signing-new-key-id" value={@new_key.key_id} />
          <p class="text-sm">
            {gettext(
              "Save this public key outside the database. If you ever restore an older backup, it is what lets you go on verifying content signed with the new key."
            )}
          </p>
          <.public_key id="content-signing-new-key-pem" pem={@new_key.pem} />
        </section>

        <section id="content-signing-rsa" class="card card-pad max-w-3xl space-y-3">
          <div class="flex flex-wrap items-center gap-2">
            <h2 class="text-lg font-medium">{gettext("RSA key")}</h2>
            <.status_badge
              enabled?={@enabled?}
              revoked?={match?({:revoked, _key_id}, @rsa.status)}
              problem={if @rsa.status != :available, do: @rsa.status}
            />
          </div>
          <.key_id :if={@rsa.key_id} id="content-signing-rsa-id" value={@rsa.key_id} />
          <p
            :if={@rsa.status != :available}
            id="content-signing-rsa-problem"
            class="text-sm text-warning-ink"
          >
            {rsa_text(@rsa.status, @enabled?)}
          </p>
          <p class="text-sm text-base-content/70">
            {gettext(
              "This key can't be rotated here. A key you mount with KILN_PROVENANCE_KEY_FILE replaces it."
            )}
          </p>
        </section>

        <section id="content-signing-ml-dsa" class="card card-pad max-w-3xl space-y-3">
          <div class="flex flex-wrap items-center gap-2">
            <h2 class="text-lg font-medium">{gettext("ML-DSA-65 key")}</h2>
            <.status_badge
              enabled?={@enabled?}
              revoked?={@ml_dsa.revoked?}
              problem={ml_dsa_badge_problem(@rsa.status, @ml_dsa.problem)}
            />
          </div>
          <p class="text-sm text-base-content/70">
            {gettext("A second signature, made to withstand quantum computers.")}
          </p>

          <.key_id :if={@ml_dsa.key_id} id="content-signing-ml-dsa-id" value={@ml_dsa.key_id} />
          <p id="content-signing-ml-dsa-source" class="text-sm text-base-content/70">
            {source_text(@ml_dsa.source)}
          </p>

          <p
            :if={@enabled? and @ml_dsa.problem}
            id="content-signing-ml-dsa-problem"
            class="text-sm text-warning-ink"
          >
            {ContentSigningPhrases.ml_dsa_advice(
              @ml_dsa.problem,
              is_nil(@ml_dsa.rotation_refusal)
            )}
          </p>
          <ul class="list-disc space-y-1 pl-5 text-sm">
            <li :if={@enabled?} id="content-signing-new-content">
              {new_content_text(@rsa.status, @ml_dsa.problem, @both_required?)}
            </li>
            <li :if={@ml_dsa_verifies} id="content-signing-old-content">
              {old_content_text(@ml_dsa_verifies)}
            </li>
          </ul>

          <p :if={@unused} id="content-signing-unused" class="text-sm">
            {gettext("Kiln also stores a key it generated, which doesn't sign while one is mounted:")}
            <code class="break-all font-mono text-xs">{@unused.key_id}</code>
            {old_content_text(@unused.verifies)}
          </p>

          <details
            :if={@ml_dsa_pem && (is_nil(@new_key) or @new_key.key_id != @ml_dsa.key_id)}
            id="content-signing-public"
            phx-mounted={JS.ignore_attributes(["open"])}
          >
            <summary class="cursor-pointer text-sm font-medium">
              {gettext("Show the public key")}
            </summary>
            <div class="mt-2">
              <.public_key id="content-signing-public-pem" pem={@ml_dsa_pem} />
            </div>
          </details>

          <div
            :if={@ml_dsa.source != :none}
            id="content-signing-rotation"
            class="space-y-3 border-t border-base-content/10 pt-4"
          >
            <h3 class="text-sm font-medium">{gettext("Rotate the key")}</h3>
            <p class="text-sm text-base-content/70">
              {gettext(
                "Replaces the stored key with a new one and keeps the old one's public half, so what it signed can still be verified if it could before."
              )}
            </p>
            <%!-- A reason that is also the key's problem has been said above. --%>
            <p
              :if={@ml_dsa.rotation_refusal not in [nil, @ml_dsa.problem]}
              id="content-signing-rotate-refused"
              class="text-sm"
            >
              {ContentSigningPhrases.refusal(@ml_dsa.rotation_refusal)}
            </p>
            <.button
              :if={@can_rotate? and is_nil(@origin_refusal)}
              type="button"
              id="content-signing-rotate"
              phx-click="rotate"
              phx-value-id={@ml_dsa.row_id}
              phx-disable-with={gettext("Rotating…")}
              variant="danger"
              data-confirm={rotate_confirmation(@ml_dsa_verifies)}
              data-confirm-action={gettext("Rotate key")}
              data-confirm-danger
            >
              {gettext("Rotate key")}
            </.button>
          </div>
        </section>

        <section id="content-signing-retired" class="space-y-3">
          <h2 class="text-lg font-medium">{gettext("Retired ML-DSA-65 keys")}</h2>
          <p class="max-w-3xl text-sm text-base-content/70">
            {gettext(
              "Keys that were rotated out. They sign nothing, and stay to verify what they signed. You can forget one only when no configured SECRET_KEY_BASE opens it."
            )}
          </p>
          <p
            :if={not @stored_read?}
            id="content-signing-retired-unavailable"
            class="text-sm text-warning-ink"
          >
            {gettext("The stored keys could not be read from the database just now.")}
          </p>
          <p
            :if={@stored_read? and @retired == []}
            id="content-signing-retired-empty"
            class="text-sm"
          >
            {gettext("No key has been retired.")}
          </p>
          <%!-- `relative` keeps the last heading's `sr-only` text inside the scroller. --%>
          <div :if={@retired != []} class="relative overflow-x-auto">
            <table id="content-signing-retired-keys" class="w-full text-left text-sm">
              <thead>
                <tr class="border-b border-base-content/15 text-xs uppercase tracking-wide text-base-content/70">
                  <th scope="col" class="py-2 pr-3">{gettext("Key ID")}</th>
                  <th scope="col" class="py-2 pr-3">{gettext("Retired on")}</th>
                  <th scope="col" class="py-2 pr-3">{gettext("Is it revoked?")}</th>
                  <th scope="col" class="py-2 pr-3">{gettext("Does it still verify?")}</th>
                  <th scope="col" class="py-2">
                    <span class="sr-only">{gettext("Actions")}</span>
                  </th>
                </tr>
              </thead>
              <tbody class="divide-y divide-base-content/5">
                <tr :for={key <- @retired} id={"content-signing-key-#{key.id}"}>
                  <td class="min-w-48 break-all py-2 pr-3 font-mono text-xs">{key.key_id}</td>
                  <td class="whitespace-nowrap py-2 pr-3">{format_time(key.retired_at)}</td>
                  <td class="py-2 pr-3">
                    {if key.revoked?, do: gettext("Yes"), else: gettext("No")}
                  </td>
                  <td class="py-2 pr-3">{verifies_text(key.verifies)}</td>
                  <td class="py-2 text-right">
                    <.button
                      :if={key.forgettable? and is_nil(@origin_refusal)}
                      type="button"
                      id={"content-signing-forget-#{key.id}"}
                      phx-click="forget"
                      phx-value-id={key.id}
                      variant="danger"
                      size="sm"
                      aria-label={gettext("Forget the key %{key_id}", key_id: key.key_id)}
                      data-confirm={forget_confirmation(key)}
                      data-confirm-action={gettext("Forget key")}
                      data-confirm-danger
                    >
                      {gettext("Forget")}
                    </.button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
          <div :if={@registered != []} id="content-signing-registered" class="space-y-2">
            <p class="max-w-3xl text-sm text-base-content/70">
              {gettext(
                "Also trusted as retired, because this server's configuration lists their public halves:"
              )}
            </p>
            <ul class="space-y-1">
              <li :for={key_id <- @registered} class="break-all font-mono text-xs">{key_id}</li>
            </ul>
          </div>
        </section>
      </div>
    </Layouts.console>
    """
  end

  attr :id, :string, required: true
  attr :value, :string, required: true

  defp key_id(assigns) do
    ~H"""
    <code id={@id} class="block break-all rounded bg-base-200 px-3 py-2 font-mono text-xs">{@value}</code>
    """
  end

  attr :id, :string, required: true
  attr :pem, :string, required: true

  defp public_key(assigns) do
    ~H"""
    <div class="space-y-2">
      <pre
        id={@id}
        class="max-h-48 overflow-x-auto overflow-y-auto rounded bg-base-200 p-3 font-mono text-xs"
        tabindex="0"
        role="group"
        aria-label={gettext("Public key")}
      ><code>{@pem}</code></pre>
      <button
        type="button"
        id={"#{@id}-copy"}
        phx-hook="Clipboard"
        data-clipboard-text={@pem}
        data-clipboard-select={"##{@id}"}
        class="btn btn-default btn-sm"
      >
        <.icon name="hero-clipboard-document-mini" class="size-4" />
        {gettext("Copy the public key")}
      </button>
    </div>
    """
  end
end
