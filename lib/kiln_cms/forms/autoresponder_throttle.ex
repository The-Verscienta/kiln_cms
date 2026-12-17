defmodule KilnCMS.Forms.AutoresponderThrottle do
  @moduledoc """
  The per-address budget on a form's autoresponder (`KilnCMS.Forms.Autoresponder`).

  A public form with its autoresponder on mails the address the visitor types
  into its email field. Each address gets, per site:

    * at most **one autoresponder per ten minutes**, and
    * at most **five per day**.

  The key is the site's id and the address in canonical form (`key/2`,
  `KilnCMS.Mail.canonical_mailbox/1`), so `+tag`, case, a trailing dot and
  Gmail's dots or `googlemail.com` all spend one mailbox's budget. Every form
  on the site shares it. `KilnCMS.Accounts.ThrottleStore` stores the key only
  as an HMAC.

  Past this budget the mail is charged to `KilnCMS.Mail.AnonymousCeiling`'s
  hourly ceilings (purpose `:form_autoresponder`). `KilnCMS.Forms` charges
  both after the submission is stored, outside its transaction, and only for
  a submission that would be autoresponded at all: one scored or held as spam
  charges nothing.

  ## What a refusal does

  Only the autoresponder is skipped. The submission is stored, the site's
  notification mail, the webhook and an experiment's conversion go ahead, and
  the visitor sees the same answer, so the budget says nothing about which
  addresses were used before. The refusal is logged without the address, at
  `:info` for the ten-minute window and `:warning` for the day's cap, and
  emits `[:kiln_cms, :anonymous_mail, :withheld]` with
  `%{purpose: :form_autoresponder, scope: :address}`.

  The windows are `ThrottleStore`'s fixed, epoch-aligned ones, so two mails
  can go out seconds apart across a boundary.
  """

  require Logger

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Mail.AnonymousCeiling

  @short_bucket "forms:autoresponder"
  @short_window :timer.minutes(10)
  @short_limit 1

  @day_bucket "forms:autoresponder:day"
  @day_window :timer.hours(24)
  @day_limit 5

  @doc """
  Charges one autoresponder to `email` on site `org_id`. `true` when it may go
  out. The day's window is charged only once the ten-minute one admits.

  Raises inside a transaction (`ThrottleStore.hit/5`).
  """
  @spec allow?(String.t(), String.t()) :: boolean()
  def allow?(org_id, email) do
    key = key(org_id, email)

    case ThrottleStore.hit(@short_bucket, key, @short_window, @short_limit) do
      {:allow, _count} ->
        day_allows?(key)

      {:deny, retry_after_ms} ->
        Logger.info(
          "Withheld a form autoresponder: one was sent to this address within " <>
            "ten minutes (#{div(retry_after_ms, 1000)}s left in the window)."
        )

        AnonymousCeiling.withheld(:form_autoresponder, :address)
        false
    end
  end

  defp day_allows?(key) do
    case ThrottleStore.hit(@day_bucket, key, @day_window, @day_limit) do
      {:allow, _count} ->
        true

      {:deny, retry_after_ms} ->
        Logger.warning(
          "Withheld a form autoresponder: this address's daily budget is spent " <>
            "(#{div(retry_after_ms, 1000)}s remaining). Repeated submissions with " <>
            "one address may be someone mailing an inbox that never asked."
        )

        AnonymousCeiling.withheld(:form_autoresponder, :address)
        false
    end
  end

  @doc """
  Hands back the units a successful `allow?/2` charged to `email` on site
  `org_id`, for an autoresponder a ceiling withheld after all. Only the
  current windows.
  """
  @spec refund(String.t(), String.t()) :: :ok
  def refund(org_id, email) do
    key = key(org_id, email)
    ThrottleStore.refund(@short_bucket, key, @short_window)
    ThrottleStore.refund(@day_bucket, key, @day_window)
  end

  @doc false
  # The budget's key. Exported for tests, which pre-spend a window.
  @spec key(String.t(), String.t()) :: String.t()
  def key(org_id, email), do: "#{org_id}:#{KilnCMS.Mail.canonical_mailbox(email)}"

  @doc false
  # Test seam: the buckets and their windows.
  @spec buckets() :: %{short: {String.t(), pos_integer()}, day: {String.t(), pos_integer()}}
  def buckets, do: %{short: {@short_bucket, @short_window}, day: {@day_bucket, @day_window}}

  @doc false
  # Test seam: lets the ten-minute window elapse without waiting for it.
  @spec forget_cooldown(String.t(), String.t()) :: :ok
  def forget_cooldown(org_id, email), do: ThrottleStore.forget(@short_bucket, key(org_id, email))
end
