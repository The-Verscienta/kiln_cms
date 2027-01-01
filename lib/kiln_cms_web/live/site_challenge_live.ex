defmodule KilnCMSWeb.SiteChallengeLive do
  @moduledoc """
  A site's own human verification for its public forms (#2505): whether its
  forms ask for a check, and with whose provider and keys, at
  `/editor/human-verification`.

  Before this, that was `CHALLENGE_*`: one provider account for the whole
  deployment, whose widget had to list every site's domain. The operator's
  configuration stays underneath for every site that has not set its own, and is
  the only one sign-in and registration ever use.

  Scoped to the request's org. Writes are policy-gated to org admins by
  `KilnCMS.CMS.SiteChallengeSettings`, and the `:admin_routes` live session
  gates on the same tier.

  ## What the page has to say

    * **Whose check this site's forms use now**, and on which hosts it may be
      completed. Only this site's own hosts are named. The operator may have
      listed more (`CHALLENGE_HOSTNAMES`); the page says so without naming them,
      because they can belong to other sites.
    * **When the saved keys cannot be used.** The row still looks fine after a
      `SECRET_KEY_BASE` rotation, while every submission is being held.
    * **What a test showed, and no more.** Google answers a wrong secret exactly
      as it answers a bad token, so for reCAPTCHA the page can only say that it
      was reached.

  The secret field is write-only. It is never filled in, so a blank field keeps
  the stored secret, unless the provider changes, which drops it
  (`Changes.StoreChallengeSecret`).
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.CMS

  @fields ~w(mode provider site_key secret_key)

  # A test holds one of the node's outbound slots, which sign-in's own checks
  # wait for too.
  @tests_per_minute 6

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("Human verification"))
     |> assign(:testing?, false)
     |> assign(:test_result, nil)
     |> assign(:secret_rev, 0)
     |> load()}
  end

  @impl true
  def handle_event("validate", %{"challenge" => params}, socket) when is_map(params) do
    {:noreply, assign_form(socket, params)}
  end

  def handle_event("save", %{"challenge" => params}, socket) when is_map(params) do
    case save(socket, attrs(params)) do
      :stale ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           gettext(
             "Not saved: these settings have changed since you opened this page. It now shows what is saved."
           )
         )
         |> load()}

      {:ok, _row} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Human verification saved."))
         |> assign(:test_result, nil)
         |> load()}

      {:error, error} ->
        {:noreply,
         socket
         |> assign_form(params)
         |> put_flash(:error, error_message(error))}
    end
  end

  # The row was read when the page loaded. Another admin may have removed or
  # changed it since, or this admin may no longer be one (#2764), so a refused or
  # stale removal reloads and says so rather than crashing.
  def handle_event("reset", _params, %{assigns: %{row: row}} = socket) when not is_nil(row) do
    case CMS.reset_site_challenge_settings(row, write_opts(socket)) do
      :ok ->
        {:noreply,
         socket
         |> put_flash(
           :info,
           gettext("Removed. This site's forms use the deployment's configuration again.")
         )
         |> assign(:test_result, nil)
         |> load()}

      {:error, _error} ->
        {:noreply,
         socket
         |> put_flash(
           :error,
           gettext("Couldn't remove these settings. The page now shows what is saved.")
         )
         |> load()}
    end
  end

  def handle_event("reset", _params, socket), do: {:noreply, socket}

  def handle_event("test", _params, socket) do
    %{row: row, current_user: user, current_org: org} = socket.assigns

    cond do
      socket.assigns.testing? or not SiteSettings.testable?(row) ->
        {:noreply, socket}

      # The test sends the site's secret out and checks nothing itself, so a
      # forged event on a socket that never passed the mount guard, or whose user
      # has since lost the role, stops here (#1166).
      not CMS.can_update_site_challenge_settings?(user, row, tenant: org) ->
        {:noreply, socket}

      not test_allowed?(org.id) ->
        {:noreply, assign(socket, :test_result, :too_many)}

      true ->
        org_id = org.id

        {:noreply,
         socket
         |> assign(:testing?, true)
         |> assign(:test_result, nil)
         |> start_async(:test, fn -> SiteSettings.test_keys(org_id) end)}
    end
  end

  @impl true
  def handle_async(:test, {:ok, result}, socket),
    do: {:noreply, socket |> assign(:testing?, false) |> assign(:test_result, result)}

  def handle_async(:test, {:exit, _reason}, socket),
    do: {:noreply, socket |> assign(:testing?, false) |> assign(:test_result, :unreachable)}

  # The form holds every field, so one drawn from an older row (or from a read
  # that failed) would clear keys this admin never saw, and the secret cannot be
  # got back. It is applied only to the row it was drawn from.
  defp save(%{assigns: %{loaded: loaded}} = socket, attrs) do
    case current_row(socket) do
      {:error, error} ->
        {:error, error}

      {:ok, row} ->
        cond do
          loaded != {:ok, version(row)} -> :stale
          is_nil(row) -> CMS.save_site_challenge_settings(attrs, write_opts(socket))
          true -> CMS.update_site_challenge_settings(row, attrs, write_opts(socket))
        end
    end
  end

  defp version(nil), do: nil
  defp version(row), do: {row.id, row.updated_at}

  defp test_allowed?(org_id) do
    match?(
      {:allow, _count},
      ThrottleStore.Local.hit(
        {:site_challenge_test, org_id},
        :timer.minutes(1),
        @tests_per_minute
      )
    )
  end

  defp write_opts(socket) do
    [
      actor: socket.assigns.current_user,
      tenant: socket.assigns.current_org,
      context: socket.assigns.security_context
    ]
  end

  defp attrs(params), do: Map.take(params, @fields)

  defp load(socket) do
    org = socket.assigns.current_org

    {loaded, row} =
      case current_row(socket) do
        {:ok, row} -> {{:ok, version(row)}, row}
        {:error, _error} -> {:error, nil}
      end

    {status, config} = SiteSettings.resolve(org.id)

    socket
    |> assign(:row, row)
    |> assign(:loaded, loaded)
    # A new id for the secret's field, which empties it.
    |> update(:secret_rev, &(&1 + 1))
    |> assign(:status, status)
    |> assign(:config, config)
    |> assign(:allowed?, Challenge.forms_allowed?())
    |> assign(:hosts, KilnCMSWeb.Tenant.org_hosts(org))
    |> assign(:secret_readable?, is_nil(row) or SiteSettings.secret_readable?(row))
    |> assign(:testable?, SiteSettings.testable?(row))
    |> assign_form(%{})
  end

  # Over what is saved, because a disabled field is not submitted. Never with the
  # secret: what was typed is not sent back to the page.
  defp assign_form(%{assigns: %{row: row}} = socket, params) do
    saved = %{
      "mode" => to_string((row && row.mode) || :inherit),
      "provider" => row && row.provider,
      "site_key" => row && row.site_key
    }

    params = saved |> Map.merge(params) |> Map.delete("secret_key")
    assign(socket, :form, to_form(params, as: :challenge))
  end

  defp current_row(socket) do
    case CMS.list_site_challenge_settings(
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org
         ) do
      {:ok, rows} -> {:ok, List.first(rows)}
      error -> error
    end
  end

  defp error_message(error) do
    ash_error_message(error,
      forbidden: gettext("You don't have permission to change this site's human verification."),
      fallback: gettext("Human verification could not be saved."),
      labels: %{
        mode: gettext("Checks on this site's forms"),
        provider: gettext("Provider"),
        site_key: gettext("Site key"),
        secret_key: gettext("Secret key")
      }
    )
  end

  defp mode_options do
    [
      {gettext("Forms that ask for a check get one"), "inherit"},
      {gettext("No form on this site asks for a check"), "off"}
    ]
  end

  # The saved provider stays listed when it is no longer offered, so the field
  # shows what is saved instead of quietly picking something else.
  defp provider_options(row) do
    offered = Challenge.site_providers()
    options = for {id, label} <- offered, do: {label, id}

    case row do
      %{provider: id} when is_binary(id) ->
        if List.keymember?(offered, id, 0),
          do: options,
          else: options ++ [{gettext("%{provider} (no longer available)", provider: id), id}]

      _none ->
        options
    end
  end

  defp status_text(:site, config),
    do: gettext("This site's own %{provider} keys", provider: config.descriptor.label)

  defp status_text(:operator, config),
    do: gettext("The deployment's %{provider} keys", provider: config.descriptor.label)

  defp status_text(:site_off, _config), do: gettext("Off for every form on this site")

  defp status_text(:not_allowed, _config),
    do: gettext("Off: the operator has turned it off for forms on this deployment")

  defp status_text(:none, _config),
    do: gettext("Not set up: the deployment has no provider, and this site has no keys")

  defp status_text(:held, %{held: :provider_gone}),
    do:
      gettext(
        "Can't be used: the provider this site chose is no longer available. Submissions to forms that ask for a check are held in Spam."
      )

  defp status_text(:held, _config),
    do:
      gettext(
        "Can't be read right now. Submissions to forms that ask for a check are held in Spam."
      )

  defp test_text(:accepted),
    do: gettext("The provider accepted the secret key. The site key isn't part of this test.")

  defp test_text(:reached),
    do:
      gettext(
        "Google answered, but it doesn't say whether a secret key is wrong. Send one of your forms to be sure."
      )

  defp test_text(:refused),
    do: gettext("The provider refused the secret key. Check it and enter it again.")

  defp test_text(:unreachable),
    do:
      gettext(
        "There was no usable answer from the provider, so this says nothing about the keys. Try again in a moment."
      )

  defp test_text(:unreadable),
    do: gettext("The saved secret key can't be read. Re-enter it.")

  defp test_text(:settings_unreadable),
    do: gettext("This site's settings couldn't be read just now. Try again in a moment.")

  defp test_text(:too_many), do: gettext("Too many tests. Wait a minute and try again.")
  defp test_text(_nothing_to_test), do: gettext("There are no saved keys to test.")

  defp test_class(:accepted), do: "text-success-ink"
  defp test_class(result) when result in [:refused, :unreadable], do: "text-error-ink"
  defp test_class(_inconclusive), do: "text-base-content/80"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :own_keys?, assigns.form[:provider].value not in [nil, ""])

    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:site_challenge}
    >
      <.header>
        {gettext("Human verification")}
        <:subtitle>
          {gettext(
            "The check this site's public forms ask visitors to complete, to keep scripts out of your inbox. Each form's General tab decides whether it asks. Sign-in and registration aren't affected."
          )}
        </:subtitle>
      </.header>

      <div id="site-challenge-status" class="mt-6 card card-pad text-sm">
        <dl class="grid gap-x-6 gap-y-2 sm:grid-cols-[auto_1fr]">
          <dt class="font-medium">{gettext("In use now")}</dt>
          <dd class="text-base-content/80">{status_text(@status, @config)}</dd>
          <%= if @status in [:site, :operator] do %>
            <dt class="font-medium">{gettext("Accepted hostnames")}</dt>
            <dd class="text-base-content/80">
              <ul id="site-challenge-hosts" class="space-y-0.5">
                <li :for={host <- @hosts} class="break-all font-mono text-xs">{host}</li>
              </ul>
              <p class="mt-1 text-base-content/70">
                {gettext(
                  "These are this site's own. The operator may have allowed others, which aren't shown here. If another website sends your forms, ask the operator to add its hostname."
                )}
              </p>
            </dd>
          <% end %>
        </dl>
        <p class="mt-3">
          <a
            id="site-challenge-docs"
            href={docs_url("human-verification.md#a-sites-own-keys")}
            target="_blank"
            rel="noopener"
            class="link inline-flex items-center gap-1 font-medium text-primary-ink"
          >
            {gettext("Learn more")}
            <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
            <span class="sr-only">{gettext("(opens in a new tab)")}</span>
          </a>
        </p>
      </div>

      <div
        :if={not @secret_readable?}
        id="site-challenge-secret-unreadable"
        role="alert"
        class="mt-4 rounded-lg border border-error/40 bg-error/10 p-4 text-sm text-error-ink"
      >
        <p class="font-medium">{gettext("The saved secret key can't be read. Re-enter it.")}</p>
        <p class="mt-1">
          {gettext(
            "Until you do, submissions to forms that ask for a check are held in Spam, even when the visitor completed it. Review them there before they are deleted."
          )}
        </p>
      </div>

      <p
        :if={not @allowed?}
        id="site-challenge-not-allowed"
        role="status"
        class="mt-4 rounded-lg border border-warning/40 bg-warning/10 p-4 text-sm"
      >
        {gettext(
          "The operator has turned human verification off for forms, so keys can't be added or changed here. You can still turn it off for this site, or remove saved keys."
        )}
      </p>

      <.form
        for={@form}
        id="site-challenge-form"
        phx-change="validate"
        phx-submit="save"
        class="mt-8 space-y-6"
      >
        <.input
          field={@form[:mode]}
          type="select"
          label={gettext("Checks on this site's forms")}
          options={mode_options()}
        />

        <.input
          field={@form[:provider]}
          type="select"
          label={gettext("Provider")}
          prompt={gettext("The deployment's provider and keys")}
          options={provider_options(@row)}
          disabled={not @allowed?}
          hint={
            gettext(
              "Choose one to use this site's own account. Its script then runs on your forms' pages."
            )
          }
        />

        <div :if={@own_keys?} class="grid gap-4 sm:grid-cols-2">
          <.input
            field={@form[:site_key]}
            type="text"
            label={gettext("Site key")}
            autocomplete="off"
            disabled={not @allowed?}
            hint={gettext("Public: it is part of every page with a form.")}
          />
          <%!-- The server never sends the secret back, so a patch after another
                field changes would empty a freshly typed one, and a blank secret
                means "keep the old one". Hence `ignore`, with an id that changes
                when the field should start empty: after a load, or for another
                provider. --%>
          <div
            id={"site-challenge-secret-#{@secret_rev}-#{@form[:provider].value}"}
            phx-update="ignore"
          >
            <.input
              field={@form[:secret_key]}
              type="password"
              label={gettext("Secret key")}
              value=""
              autocomplete="new-password"
              disabled={not @allowed?}
              placeholder={if @row && @row.provider, do: gettext("Saved. Leave blank to keep it.")}
              hint={
                gettext("Stored encrypted and never shown again. Changing the provider removes it.")
              }
            />
          </div>
        </div>

        <p :if={@own_keys?} class="text-sm text-base-content/70">
          {gettext(
            "Add the hostnames your forms are on to the key's settings at the provider. For Google, it must be a reCAPTCHA v2 checkbox key. After a change, pages visitors already have open keep the old check for a few minutes."
          )}
        </p>

        <div class="flex flex-wrap items-center gap-3">
          <.button phx-disable-with={gettext("Saving…")}>{gettext("Save")}</.button>
          <.button
            :if={@testable?}
            type="button"
            variant="ghost"
            id="site-challenge-test"
            phx-click="test"
            disabled={@testing?}
          >
            {if @testing?, do: gettext("Testing…"), else: gettext("Test the saved keys")}
          </.button>
          <.button
            :if={@row}
            type="button"
            variant="ghost"
            id="site-challenge-reset"
            phx-click="reset"
            data-confirm={
              gettext(
                "Remove this site's settings and keys? Its forms will use the deployment's configuration again."
              )
            }
            data-confirm-action={gettext("Remove settings")}
            data-confirm-danger
          >
            {gettext("Remove")}
          </.button>
        </div>
      </.form>

      <div id="site-challenge-test-result" role="status" class="mt-4 text-sm">
        <p :if={@test_result} class={test_class(@test_result)}>{test_text(@test_result)}</p>
      </div>
    </Layouts.console>
    """
  end
end
