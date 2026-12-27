defmodule KilnCMS.Push.Payload do
  @moduledoc """
  What a push says when it leaves this server (#3825).

  Browsers fix a push's encryption at P-256 (RFC 8291), so a push recorded
  today could be read by a future quantum computer. The protection Kiln has is
  to send nothing worth reading. `mode/1` picks one of:

    * `:full` — the payload `KilnCMS.Notifications` built: what happened, the
      content type's name, a link to a filtered list, and the site's icon. A
      type name alone can say a lot ("HIV intake").
    * `:minimal` — one constant for every event and every site: a generic
      line and a link to the notifications inbox, where the detail is read
      over TLS.

  `KILN_PUSH_PAYLOAD` sets it. Unset, it is `:minimal` under
  `KILN_CRYPTO_PROFILE=pq_required` and `:full` otherwise.

  `KilnCMS.Push.Worker` asks when it sends, so a change also covers pushes that
  are queued or retrying.

  ## Why a constant

  A push service sees a payload's length without decrypting it, so anything
  that varies says something. The text is therefore in the installation's
  default language, not the language of whoever caused the push. The site and
  the timing still show outside the payload: the VAPID header names the
  sender, and the push service knows the device.

  ## What was ruled out

    * **An id the device looks up.** `:full` holds no id, so one would disclose
      more, and the lookup would put the detail back on the lock screen.
    * **No payload at all.** The service worker's fallback text is English
      only, links to the content list, and doesn't alert again.
  """
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Crypto.TLS

  @modes %{"full" => :full, "minimal" => :minimal}

  @type mode :: :full | :minimal

  @doc "The mode in force. A configured value that isn't a mode is `:minimal`."
  @spec mode(TLS.profile()) :: mode()
  def mode(profile \\ TLS.profile()) do
    case :kiln_cms |> Application.get_env(KilnCMS.Push, []) |> Keyword.get(:payload) do
      nil -> if profile == :pq_required, do: :minimal, else: :full
      :full -> :full
      _minimal_or_unknown -> :minimal
    end
  end

  @doc """
  `KILN_PUSH_PAYLOAD` as a mode, or `nil` where it is unset or blank. Any other
  value raises: a typo of `minimal` must not go on sending full payloads.
  """
  @spec env_mode!(String.t() | nil) :: mode() | nil
  def env_mode!(value \\ System.get_env("KILN_PUSH_PAYLOAD")) do
    case (value || "") |> String.trim() |> String.downcase() do
      "" ->
        nil

      name ->
        case Map.fetch(@modes, name) do
          {:ok, mode} ->
            mode

          :error ->
            raise ArgumentError,
                  "KILN_PUSH_PAYLOAD=#{inspect(value)} is not a payload: use full or minimal, " <>
                    "or leave it unset. See docs/environment-variables.md."
        end
    end
  end

  @doc "The payload to encrypt and send, for the one a job carries."
  @spec for_sending(map(), mode()) :: map()
  def for_sending(payload, mode \\ mode())
  def for_sending(payload, :full), do: payload
  def for_sending(_payload, :minimal), do: minimal()

  @doc "The `:minimal` payload."
  @spec minimal() :: map()
  def minimal do
    Gettext.with_locale(KilnCMSWeb.Gettext, KilnCMS.I18n.default_locale(), fn ->
      %{
        "title" => gettext("New notification"),
        "body" => gettext("Open Kiln to see it."),
        "tag" => "kiln",
        # Every minimal push reads the same, so the service worker has to alert
        # again when one replaces another: nothing on screen changes.
        "renotify" => true,
        "url" => "/editor/inbox"
      }
    end)
  end
end
