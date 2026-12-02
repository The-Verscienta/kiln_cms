defmodule KilnCMSWeb.ConsoleOriginComponents do
  @moduledoc """
  What the platform-admin pages show while the console shares an origin with
  several organizations' sites (threat model, residual 16; ADR 0093).

  With `KILN_CONSOLE_HOST` unset and more than one organization, a person's
  platform-admin power authorizes no write but a short list of power-reducing
  ones, and no read of personal data (`KilnCMS.Accounts.ConsoleOrigin`). The
  policies enforce that on every channel. A policy refusal is a generic
  "forbidden", though, so each page asks `refusal/0` itself: at mount, to show
  `notice/1` and disable its write controls, and again in each write event, to
  answer a click (or a script's forged event) with `flash/0` instead.

  The pages still render and their reads still work, so the operator can see
  what is wrong and why the controls are off.
  """
  use KilnCMSWeb, :html

  @doc """
  Why platform-admin writes are refused on this node right now, or nil
  (`KilnCMSWeb.Tenant.console_origin_refusal/0`, fail-closed). Asked fresh on
  every call: a LiveView's mount-time answer can go stale when a second
  organization is created.
  """
  @spec refusal() :: :console_shares_origin | nil
  def refusal, do: KilnCMSWeb.Tenant.console_origin_refusal()

  @doc "Whether `refusal/0` is on."
  @spec refused?() :: boolean()
  def refused?, do: not is_nil(refusal())

  @doc """
  For a platform-admin page's `mount/3`: assigns `:origin_refusal`
  (`refusal/0` for a platform admin, `KilnCMS.Accounts.ConsoleOrigin.withholds?/1`,
  nil for anyone else; what the template disables its controls on) and attaches a
  `handle_event` hook that answers each of `events` with `flash/0`, asking
  `refusal/0` again, while it is on. The handler never runs, so a write that
  isn't an Ash action (a cache flush, a test send) is refused here too, and a
  forged event on a page that rendered no button is refused all the same.

  Every other event passes. `events` are the page's writes outside
  `KilnCMS.Accounts.ConsoleOrigin.power_reducing/0`.
  """
  @spec gate_events(Phoenix.LiveView.Socket.t(), [String.t()]) :: Phoenix.LiveView.Socket.t()
  def gate_events(socket, events) when is_list(events) do
    hook = fn event, _params, socket -> gate_event(event in events, socket) end

    socket
    |> Phoenix.Component.assign(:origin_refusal, refusal_for(socket))
    |> Phoenix.LiveView.attach_hook(:console_origin_refusal, :handle_event, hook)
  end

  defp gate_event(false, socket), do: {:cont, socket}

  # Only a platform admin is answered with the refusal: anyone else learns
  # nothing about the origin and gets the page's own "not allowed" answer.
  defp gate_event(true, socket) do
    if KilnCMS.Accounts.ConsoleOrigin.withholds?(socket.assigns[:current_user]) do
      {:halt,
       socket
       |> Phoenix.Component.assign(:origin_refusal, :console_shares_origin)
       |> Phoenix.LiveView.put_flash(:error, flash())}
    else
      {:cont, Phoenix.Component.assign(socket, :origin_refusal, nil)}
    end
  end

  defp refusal_for(socket) do
    if KilnCMS.Accounts.ConsoleOrigin.withholds?(socket.assigns[:current_user]),
      do: :console_shares_origin
  end

  @doc """
  The note a platform-admin page shows while `refusal/0` is on: what is off,
  why, and how to lift it. The inner block, when given, says what still works
  on that page.
  """
  attr :id, :string, required: true
  attr :class, :any, default: nil
  slot :inner_block

  def notice(assigns) do
    ~H"""
    <div
      id={@id}
      role="status"
      class={[
        "rounded-lg border border-warning/30 bg-warning/10 p-3 text-sm text-warning-ink",
        @class
      ]}
    >
      <p class="flex items-start gap-2">
        <.icon name="hero-lock-closed" class="mt-0.5 size-4 shrink-0" />
        <span>
          {gettext(
            "Platform changes are off: the console shares its address with your organizations' sites (KILN_CONSOLE_HOST is unset and there is more than one organization), so a site's injected code could make them with your session. Account details are hidden for the same reason. Set KILN_CONSOLE_HOST to turn them back on."
          )}
          <a
            href={docs_url("code-injection.md")}
            target="_blank"
            rel="noopener"
            class="link ml-1 inline-flex items-center gap-1"
          >
            {gettext("Learn more")}
            <.icon name="hero-arrow-top-right-on-square" class="size-3" />
            <span class="sr-only">{gettext("(opens in a new tab)")}</span>
          </a>
        </span>
      </p>
      <p :if={@inner_block != []} class="mt-1 pl-6">{render_slot(@inner_block)}</p>
    </div>
    """
  end

  @doc """
  The flash for a click `refusal/0` refused. One wording with the backup
  pages' (`KilnCMSWeb.BackupComponents.console_origin_flash/0`).
  """
  @spec flash() :: String.t()
  def flash,
    do:
      gettext(
        "That's off while the console shares its address with your organizations' sites. Set KILN_CONSOLE_HOST to turn it back on."
      )
end
