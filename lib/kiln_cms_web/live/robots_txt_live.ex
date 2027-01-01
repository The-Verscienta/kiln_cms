defmodule KilnCMSWeb.RobotsTxtLive do
  @moduledoc """
  The site's `/robots.txt` rules (#2469): the two AI presets, and the admin's
  own `Allow`/`Disallow` groups per crawler.

  Scoped to the request's org like `/editor/security-txt` — each site has its
  own host and its own robots.txt. Writes are policy-gated to org admins by
  `KilnCMS.CMS.SiteRobots`, and this LiveView sits in the `:admin_routes` live
  session whose tier gate agrees.

  Every save sends all three columns: `:save` is an upsert, and a column left
  out of an upsert's input takes its default on the insert side, so a save of
  one switch alone would wipe the rules (the #857 lesson).

  The paths are typed one per line; splitting on line breaks here is what
  keeps a line break from ever reaching a single value, and the resource's
  validation refuses anything else that could end a line or start a comment.
  The page shows the file exactly as `/robots.txt` serves it
  (`KilnCMSWeb.SitemapController.robots_txt/1`).
  """
  use KilnCMSWeb, :live_view

  alias KilnCMS.BotClass
  alias KilnCMS.CMS
  alias KilnCMS.RobotsTxt

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(:page_title, gettext("robots.txt"))
     |> assign(
       :robots_url,
       KilnCMSWeb.Tenant.base_url(socket.assigns.current_org) <> "/robots.txt"
     )
     |> assign(:training_tokens, BotClass.ai_training_tokens())
     |> assign(:agent_tokens, BotClass.ai_agent_tokens())
     |> assign(:max_rules, RobotsTxt.max_rules())
     |> load_settings()}
  end

  @impl true
  def handle_event("validate", %{"robots" => params}, socket) when is_map(params) do
    {:noreply, assign_form(socket, params)}
  end

  def handle_event("validate", _params, socket), do: {:noreply, socket}

  def handle_event("add_rule", _params, socket) do
    rules = socket.assigns.rules

    if length(rules) >= RobotsTxt.max_rules() do
      {:noreply, socket}
    else
      {:noreply, assign(socket, :rules, rules ++ [blank_rule()])}
    end
  end

  def handle_event("remove_rule", %{"index" => index}, socket) when is_binary(index) do
    case Integer.parse(index) do
      {i, ""} when i >= 0 ->
        {:noreply, assign(socket, :rules, List.delete_at(socket.assigns.rules, i))}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("remove_rule", _params, socket), do: {:noreply, socket}

  def handle_event("save", _params, %{assigns: %{read_failed?: true}} = socket) do
    {:noreply, put_flash(socket, :error, read_failed_message())}
  end

  def handle_event("save", %{"robots" => params}, socket) when is_map(params) do
    socket = assign_form(socket, params)

    case CMS.save_site_robots(attrs(socket.assigns),
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org,
           context: socket.assigns.security_context
         ) do
      {:ok, _row} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("robots.txt saved."))
         |> load_settings()}

      {:error, error} ->
        # Keep what the admin typed: the refusal names the one value to fix.
        {:noreply, put_flash(socket, :error, error_message(error))}
    end
  end

  def handle_event("save", _params, socket), do: {:noreply, socket}

  def handle_event("reset", _params, socket) do
    # Re-read rather than destroying the struct assigned at mount: a second tab
    # may already have dropped it (the `FeedSettingsLive` reasoning).
    case current_row(socket) do
      nil ->
        {:noreply, load_settings(socket)}

      row ->
        case CMS.reset_site_robots(row,
               actor: socket.assigns.current_user,
               tenant: socket.assigns.current_org,
               context: socket.assigns.security_context
             ) do
          {:error, error} ->
            {:noreply, socket |> put_flash(:error, error_message(error)) |> load_settings()}

          _destroyed ->
            {:noreply,
             socket
             |> put_flash(:info, gettext("robots.txt reset. Every crawler is allowed again."))
             |> load_settings()}
        end
    end
  end

  # Form params (client-controlled; any value may be a bare binary, a map or
  # absent) into the page's own state: the switches and the rule rows as typed.
  defp assign_form(socket, params) do
    agents? = checked?(params["block_ai_agents"])

    socket
    |> assign(:block_ai_agents, agents?)
    # "Also block" implies the first switch, as `RobotsTxt.preset_tokens/1` does.
    |> assign(:block_ai_training, agents? or checked?(params["block_ai_training"]))
    |> assign(:rules, rules_from_params(params["rules"]))
  end

  defp checked?(value), do: value in ["true", "on"]

  # `rules` arrives as `%{"0" => %{...}, "1" => %{...}}`, in index order.
  defp rules_from_params(rules) when is_map(rules) do
    rules
    |> Enum.flat_map(fn {key, rule} ->
      case Integer.parse(to_string(key)) do
        {i, ""} when is_map(rule) -> [{i, rule}]
        _other -> []
      end
    end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.take(RobotsTxt.max_rules())
    |> Enum.map(fn {_i, rule} ->
      %{
        "user_agent" => text(rule, "user_agent"),
        "allow" => text(rule, "allow"),
        "disallow" => text(rule, "disallow")
      }
    end)
  end

  defp rules_from_params(_rules), do: []

  defp text(params, key) do
    case Map.get(params, key) do
      value when is_binary(value) -> value
      _other -> ""
    end
  end

  # The page's state to the resource's attributes. A row with nothing in it
  # is dropped (an "Add rule" never filled in); the rest go to the validation
  # as typed, so a bad token or path is refused rather than repaired.
  defp attrs(assigns) do
    %{
      block_ai_training: assigns.block_ai_training,
      block_ai_agents: assigns.block_ai_agents,
      rules:
        assigns.rules
        |> Enum.map(fn rule ->
          %{
            user_agent: String.trim(rule["user_agent"]),
            allow: lines(rule["allow"]),
            disallow: lines(rule["disallow"])
          }
        end)
        |> Enum.reject(&(&1.user_agent == "" and &1.allow == [] and &1.disallow == []))
    }
  end

  defp lines(value),
    do: value |> String.split(~r/\R/u) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp blank_rule, do: %{"user_agent" => "", "allow" => "", "disallow" => ""}

  defp load_settings(socket) do
    {row, read_failed?} =
      case read_row(socket) do
        {:ok, row} -> {row, false}
        :error -> {nil, true}
      end

    {preview, _status} = KilnCMSWeb.SitemapController.robots_txt(socket.assigns.current_org)

    socket
    |> assign(:row, row)
    |> assign(:read_failed?, read_failed?)
    |> assign(:block_ai_training, (row && row.block_ai_training) || false)
    |> assign(:block_ai_agents, (row && row.block_ai_agents) || false)
    |> assign(:rules, rule_params(row))
    |> assign(:preview, preview)
  end

  defp rule_params(nil), do: []

  defp rule_params(row) do
    Enum.map(row.rules || [], fn rule ->
      %{
        "user_agent" => rule.user_agent,
        "allow" => Enum.join(rule.allow || [], "\n"),
        "disallow" => Enum.join(rule.disallow || [], "\n")
      }
    end)
  end

  defp current_row(socket) do
    case read_row(socket) do
      {:ok, row} -> row
      :error -> nil
    end
  end

  # A failed read is not "no rules": showing an empty form then would let a
  # save (which writes all three columns) replace the stored rules with none.
  defp read_row(socket) do
    case CMS.list_site_robots(
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_org
         ) do
      {:ok, [row | _rest]} -> {:ok, row}
      {:ok, []} -> {:ok, nil}
      _error -> :error
    end
  end

  defp read_failed_message,
    do: gettext("This site's robots.txt rules could not be read. Reload the page and try again.")

  defp error_message(error) do
    ash_error_message(error,
      forbidden: gettext("You don't have permission to change this site's robots.txt."),
      fallback: gettext("robots.txt could not be saved."),
      # Which box a refusal is about (#3859).
      labels: %{
        rules: gettext("Your rules"),
        user_agent: gettext("User agent"),
        allow: gettext("Allow"),
        disallow: gettext("Disallow")
      }
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.console
      flash={@flash}
      current_user={@current_user}
      current_org={@current_org}
      page_title={@page_title}
      active={:robots_txt}
    >
      <.header>
        {gettext("robots.txt")}
        <:subtitle>
          {gettext(
            "Which crawlers may fetch which pages of this site. Crawlers that follow robots.txt obey it; it does not stop one that ignores it."
          )}
        </:subtitle>
      </.header>

      <div
        :if={@read_failed?}
        id="robots-txt-read-failed"
        role="alert"
        class="mt-6 flex gap-3 rounded-lg border border-error/40 bg-error/10 p-4 text-sm"
      >
        <.icon name="hero-exclamation-triangle" class="mt-0.5 size-5 shrink-0" />
        <p>{read_failed_message()}</p>
      </div>

      <.form
        for={%{}}
        as={:robots}
        id="robots-txt-form"
        phx-change="validate"
        phx-submit="save"
        class="mt-8 max-w-3xl space-y-8"
      >
        <fieldset class="space-y-4">
          <legend class="text-sm font-medium">{gettext("AI crawlers")}</legend>

          <label class="flex items-start gap-3">
            <%!-- A disabled box submits nothing, so while "Also block" holds it on,
                 the hidden value carries it: unticking "Also block" then leaves
                 the training block on instead of clearing it unseen. --%>
            <input
              type="hidden"
              name="robots[block_ai_training]"
              value={to_string(@block_ai_agents or @block_ai_training)}
            />
            <input
              type="checkbox"
              id="robots-block-ai-training"
              name="robots[block_ai_training]"
              value="true"
              checked={@block_ai_training}
              disabled={@block_ai_agents}
              class="field-checkbox mt-1 size-4"
            />
            <span>
              <span class="block font-medium">{gettext("Block AI training")}</span>
              <span class="block text-xs text-base-content/70">
                {gettext("Disallow the crawlers that collect pages to train AI models:")}
                <span class="font-mono">{Enum.join(@training_tokens, ", ")}</span>
              </span>
            </span>
          </label>

          <label class="flex items-start gap-3">
            <input type="hidden" name="robots[block_ai_agents]" value="false" />
            <input
              type="checkbox"
              id="robots-block-ai-agents"
              name="robots[block_ai_agents]"
              value="true"
              checked={@block_ai_agents}
              class="field-checkbox mt-1 size-4"
            />
            <span>
              <span class="block font-medium">{gettext("Also block AI search and assistants")}</span>
              <span class="block text-xs text-base-content/70">
                {gettext(
                  "Takes the site out of AI search answers too, and asks the fetchers an assistant sends for a person to stay away. Some of them say they may not follow robots.txt:"
                )}
                <span class="font-mono">{Enum.join(@agent_tokens, ", ")}</span>
              </span>
            </span>
          </label>
        </fieldset>

        <fieldset class="space-y-4">
          <legend class="text-sm font-medium">{gettext("Your rules")}</legend>
          <p class="text-xs text-base-content/70">
            {gettext(
              "One rule per crawler, by its robots.txt name, or * for every crawler not named. A crawler that has a rule of its own ignores the * rule, so repeat anything it must also obey. Paths start with /, one per line; * matches any characters and a final $ the end of the address. The longest matching path wins."
            )}
          </p>

          <div
            :for={{rule, i} <- Enum.with_index(@rules)}
            id={"robots-rule-#{i}"}
            class="rounded-lg border border-base-300 p-4 space-y-3"
          >
            <div class="flex items-end gap-3">
              <div class="grow">
                <label for={"robots-rule-#{i}-agent"} class="field-label">
                  {gettext("User agent")}
                </label>
                <input
                  type="text"
                  id={"robots-rule-#{i}-agent"}
                  name={"robots[rules][#{i}][user_agent]"}
                  value={rule["user_agent"]}
                  placeholder="Googlebot"
                  autocomplete="off"
                  class="field-input font-mono"
                />
              </div>
              <button
                type="button"
                phx-click="remove_rule"
                phx-value-index={i}
                class="btn btn-ghost btn-sm"
                aria-label={gettext("Remove this rule")}
              >
                <.icon name="hero-trash" class="size-4" />
              </button>
            </div>
            <div class="grid gap-3 sm:grid-cols-2">
              <div>
                <label for={"robots-rule-#{i}-allow"} class="field-label">
                  {gettext("Allow (one path per line)")}
                </label>
                <textarea
                  id={"robots-rule-#{i}-allow"}
                  name={"robots[rules][#{i}][allow]"}
                  rows="3"
                  class="field-input font-mono text-xs"
                >{rule["allow"]}</textarea>
              </div>
              <div>
                <label for={"robots-rule-#{i}-disallow"} class="field-label">
                  {gettext("Disallow (one path per line)")}
                </label>
                <textarea
                  id={"robots-rule-#{i}-disallow"}
                  name={"robots[rules][#{i}][disallow]"}
                  rows="3"
                  placeholder="/private/"
                  class="field-input font-mono text-xs"
                >{rule["disallow"]}</textarea>
              </div>
            </div>
          </div>

          <button
            :if={length(@rules) < @max_rules}
            type="button"
            id="robots-add-rule"
            phx-click="add_rule"
            class="btn btn-ghost btn-sm"
          >
            <.icon name="hero-plus" class="size-4" /> {gettext("Add rule")}
          </button>
        </fieldset>

        <div class="flex flex-wrap items-center gap-3">
          <.button phx-disable-with={gettext("Saving…")}>{gettext("Save")}</.button>
          <button
            :if={@row}
            type="button"
            phx-click="reset"
            data-confirm={gettext("Remove every rule and preset? Every crawler will be allowed.")}
            data-confirm-action={gettext("Reset robots.txt")}
            data-confirm-danger
            class="btn btn-ghost btn-sm"
          >
            {gettext("Reset robots.txt")}
          </button>
        </div>
      </.form>

      <section class="mt-10 max-w-3xl">
        <h2 class="text-sm font-medium">{gettext("As served")}</h2>
        <p class="mt-1 text-xs text-base-content/70">
          <a href={@robots_url} target="_blank" rel="noopener" class="link">{@robots_url}</a>
        </p>
        <pre
          id="robots-txt-preview"
          tabindex="0"
          role="group"
          aria-label={gettext("robots.txt as served")}
          class="mt-3 overflow-x-auto rounded-lg bg-base-200 p-4 font-mono text-xs"
        >{@preview}</pre>
      </section>
    </Layouts.console>
    """
  end
end
