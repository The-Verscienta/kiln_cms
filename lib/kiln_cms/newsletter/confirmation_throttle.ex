defmodule KilnCMS.Newsletter.ConfirmationThrottle do
  @moduledoc """
  The per-address budget on the newsletter's double-opt-in confirmation mail
  (#2500).

  `POST /newsletter/subscribe` is anonymous, and every sign-up for an address
  that is still `:pending` mails the confirmation link again — people lose the
  first one. Each address is mailed:

    * at most **one mail per ten minutes**, and
    * at most **three per day**,

  per address **per site**, and

    * at most **five per day** per address **across every site**
      (`instance_daily`, `KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY`),

  so a deployment of many sites cannot be made to mail one inbox three times
  a day from each of them.

  The key is the address in a canonical form (`key/2`, `instance_key/1`,
  `KilnCMS.Mail.canonical_mailbox/1`): trimmed, lower-cased, with any `+tag`
  dropped from the local part and any trailing dot from the domain, and for
  Gmail (`gmail.com`, `googlemail.com`) the dots dropped from the local part
  and the domain made `gmail.com`. So `victim+1@x.com` and `victim@x.com.`
  spend `victim@x.com`'s budget, and `v.ictim@googlemail.com` spends
  `victim@gmail.com`'s, though each is its own subscriber row. The cost: a
  variant's sign-up can withhold the plain address's own first mail, and the
  link the variant was mailed confirms the variant's row, not the plain one.
  On the rare mail system where `+` is an ordinary character, `a+b@` and `a@`
  are two people sharing one budget. Other providers' aliases (other domains
  pointing to the same mailbox) are not folded: each of those is a separate
  budget. `KilnCMS.Accounts.ThrottleStore` stores the key only as an HMAC, so
  the table never names an address.

  Past the per-address budget, the mail is charged to
  `KilnCMS.Mail.AnonymousCeiling`'s hourly ceilings per site and per instance
  (`KilnCMS.Newsletter.Changes.ThrottleConfirmation`). A mail a ceiling
  withholds hands its per-address units back (`refund/2`).

  ## Charged on every attempt

  `allow?/2` is charged on every `:subscribe`, whatever the row turns out to
  be, before the action's transaction opens
  (`KilnCMS.Newsletter.Changes.ThrottleConfirmation`). A charge is one atomic
  increment-and-compare, so a burst of simultaneous sign-ups cannot all read
  "under budget". A confirmed or unsubscribed address is never mailed anyway,
  so its charge withholds nothing.

  The daily window is charged only when the short one admits, and the day
  across sites only when both site windows admit: a sign-up a window refused
  sends nothing, so it must not use up one of the later windows' mails. A
  refusal by the day across sites hands the two site windows back.

  ## What a refusal does

  Nothing the visitor can see. The sign-up still succeeds, and the endpoint
  answers exactly as it does when it mails, so the cooldown is not an oracle
  for which addresses are pending. Only the mail is withheld. The refusal is
  logged without the address: at `:info` for the ten-minute window, which any
  repeat sign-up trips, and at `:warning` for the days' caps, which at most one
  sign-up per ten minutes per address per site can reach. So the cooldown
  cannot be turned into a stream of warnings. Every refusal also emits
  `[:kiln_cms, :anonymous_mail, :withheld]` with
  `%{purpose: :newsletter, scope: :address}`
  (`KilnCMS.Mail.AnonymousCeiling.withheld/2`).

  Spending the budget also withholds mail from the address's real owner, for
  at most a day. (Only on the anonymous endpoint: an admin's add at
  `/editor/newsletter` is not charged, see
  `KilnCMS.Newsletter.Changes.ThrottleConfirmation`.) That is bounded rather than free: whoever spent it caused a
  confirmation mail to reach the owner, and a repeat sign-up never rotates the
  token that mail carries, so its link still confirms. But an owner who
  deleted that unsolicited mail, or whose row was deleted since (an admin
  delete, an account erasure) so the old link is dead, gets the "check your
  inbox" page and no mail until the window passes.

  ## Fixed, epoch-aligned windows

  `ThrottleStore`'s windows close on the database clock's boundaries, not a
  fixed time after the first mail. Two mails can therefore go out seconds apart
  across a ten-minute boundary, and up to six across midnight UTC. That is the
  worst case: bounded, where before it was not.

  ## Configuration

      config :kiln_cms, KilnCMS.Newsletter.ConfirmationThrottle, instance_daily: 5

  The two per-site windows are fixed.
  """

  require Logger

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Mail.AnonymousCeiling

  @short_bucket "newsletter:confirm"
  @short_window :timer.minutes(10)
  @short_limit 1

  @day_bucket "newsletter:confirm:day"
  @day_window :timer.hours(24)
  @day_limit 3

  @instance_bucket "newsletter:confirm:instance"
  @instance_daily 5

  @doc """
  Charges one confirmation mail to `email` on site `org_id`. `true` when the
  mail may go out.

  Charges the ten-minute window, then the site's day, then the day across
  every site, each only once the one before it admits. A refusal by the day
  across sites hands back the two site windows it charged.

  Raises inside a transaction (`ThrottleStore.hit/5`): a rollback would refund
  the charge.
  """
  @spec allow?(String.t(), String.t() | Ash.CiString.t()) :: boolean()
  def allow?(org_id, email) do
    key = key(org_id, email)

    case ThrottleStore.hit(@short_bucket, key, @short_window, @short_limit) do
      {:allow, _count} ->
        day_allows?(key) and instance_allows?(org_id, email)

      {:deny, retry_after_ms} ->
        Logger.info(
          "Withheld a newsletter confirmation mail: one was sent to this address " <>
            "within ten minutes (#{div(retry_after_ms, 1000)}s left in the window)."
        )

        AnonymousCeiling.withheld(:newsletter, :address)
        false
    end
  end

  defp day_allows?(key) do
    case ThrottleStore.hit(@day_bucket, key, @day_window, @day_limit) do
      {:allow, _count} ->
        true

      {:deny, retry_after_ms} ->
        Logger.warning(
          "Withheld a newsletter confirmation mail: this address's daily budget " <>
            "is spent (#{div(retry_after_ms, 1000)}s remaining). Repeated sign-ups " <>
            "for one address may be someone mailing an inbox that never asked."
        )

        AnonymousCeiling.withheld(:newsletter, :address)
        false
    end
  end

  # Charged only once both site windows admit, and on a refusal hands them
  # back: they count only mail that went.
  defp instance_allows?(org_id, email) do
    case ThrottleStore.hit(
           @instance_bucket,
           instance_key(email),
           @day_window,
           instance_daily()
         ) do
      {:allow, _count} ->
        true

      {:deny, retry_after_ms} ->
        refund_site_windows(key(org_id, email))

        Logger.warning(
          "Withheld a newsletter confirmation mail: this address's daily budget " <>
            "across all sites is spent (#{div(retry_after_ms, 1000)}s remaining). " <>
            "Sign-ups for one address on several sites may be someone mailing an " <>
            "inbox that never asked."
        )

        AnonymousCeiling.withheld(:newsletter, :address)
        false
    end
  end

  @doc """
  Hands back the units a successful `allow?/2` charged to `email` on site
  `org_id`: the ten-minute window, the site's day and the day across sites.

  For a mail `allow?/2` admitted that was withheld after all, by
  `KilnCMS.Mail.AnonymousCeiling`: the address's owner is not short a mail for
  one that never went. Only the current windows; a window that has rolled
  since has nothing to give back.
  """
  @spec refund(String.t(), String.t() | Ash.CiString.t()) :: :ok
  def refund(org_id, email) do
    refund_site_windows(key(org_id, email))
    ThrottleStore.refund(@instance_bucket, instance_key(email), @day_window)
  end

  defp refund_site_windows(key) do
    ThrottleStore.refund(@short_bucket, key, @short_window)
    ThrottleStore.refund(@day_bucket, key, @day_window)
  end

  @doc false
  # The budget's key. Exported for tests, which pre-spend a window.
  @spec key(String.t(), String.t() | Ash.CiString.t()) :: String.t()
  def key(org_id, email) do
    "#{org_id}:#{KilnCMS.Mail.canonical_mailbox(email)}"
  end

  @doc false
  # The key of the day across every site. Exported for tests.
  @spec instance_key(String.t() | Ash.CiString.t()) :: String.t()
  def instance_key(email), do: "instance:" <> KilnCMS.Mail.canonical_mailbox(email)

  @doc false
  # Test seam: the buckets and their windows, so a test spends the same ones
  # this module charges.
  @spec buckets() :: %{
          short: {String.t(), pos_integer()},
          day: {String.t(), pos_integer()},
          instance: {String.t(), pos_integer()}
        }
  def buckets,
    do: %{
      short: {@short_bucket, @short_window},
      day: {@day_bucket, @day_window},
      instance: {@instance_bucket, @day_window}
    }

  @doc false
  # Test seam: lets the ten-minute window elapse without waiting for it. The
  # daily counts are kept, so a test can still reach the day's caps.
  @spec forget_cooldown(String.t(), String.t() | Ash.CiString.t()) :: :ok
  def forget_cooldown(org_id, email), do: ThrottleStore.forget(@short_bucket, key(org_id, email))

  defp instance_daily do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:instance_daily, @instance_daily)
  end
end
