defmodule KilnCMS.Newsletter.ConfirmationThrottle do
  @moduledoc """
  The per-address budget on the newsletter's double-opt-in confirmation mail
  (#2500).

  `POST /newsletter/subscribe` is anonymous, and every sign-up for an address
  that is still `:pending` mails the confirmation link again — people lose the
  first one. Its only other bound is the per-IP `:form` bucket, so someone
  rotating client IPs could make a site mail a victim's inbox as often as they
  liked, and spend the site's sender reputation doing it. The abuse is per
  *address*, so the bound is too:

    * at most **one mail per ten minutes**, and
    * at most **three per day**,

  per address **per site**. The key is the site's id and the address in a
  canonical form (`key/2`): trimmed, lower-cased, with any `+tag` dropped from
  the local part and any trailing dot from the domain. So `victim+1@x.com` and
  `victim@x.com.` spend `victim@x.com`'s budget, though each is its own
  subscriber row. The cost: a variant's sign-up can withhold the plain
  address's own first mail, and the link the variant was mailed confirms the
  variant's row, not the plain one. On the rare mail system where `+` is an
  ordinary character, `a+b@` and `a@` are two people sharing one budget. Provider-specific aliases (Gmail's ignored dots, other
  domains pointing to the same mailbox) are not folded: each of those is a
  separate budget, and the residual in `docs/threat-model.md` says so.
  `KilnCMS.Accounts.ThrottleStore` stores the key only as an HMAC, so the table
  never names an address. One site's sign-ups never spend another's budget for
  the same person, so a deployment of N sites can mail one inbox 3·N times a
  day.

  ## Charged on every attempt

  `allow?/2` is charged on every `:subscribe`, whatever the row turns out to
  be, before the action's transaction opens
  (`KilnCMS.Newsletter.Changes.ThrottleConfirmation`). A charge is one atomic
  increment-and-compare, so a burst of simultaneous sign-ups cannot all read
  "under budget". A confirmed or unsubscribed address is never mailed anyway,
  so its charge withholds nothing.

  The daily window is charged only when the short one admits: a sign-up the
  ten-minute window refused sends nothing, so it must not use up one of the
  day's three mails.

  ## What a refusal does

  Nothing the visitor can see. The sign-up still succeeds, and the endpoint
  answers exactly as it does when it mails, so the cooldown is not an oracle
  for which addresses are pending. Only the mail is withheld. The refusal is
  logged without the address: at `:info` for the ten-minute window, which any
  repeat sign-up trips, and at `:warning` for the day's cap, which at most one
  sign-up per ten minutes per address can reach. So an attacker cannot turn
  the cooldown into a warning flood.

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
  """

  require Logger

  alias KilnCMS.Accounts.ThrottleStore

  @short_bucket "newsletter:confirm"
  @short_window :timer.minutes(10)
  @short_limit 1

  @day_bucket "newsletter:confirm:day"
  @day_window :timer.hours(24)
  @day_limit 3

  @doc """
  Charges one confirmation mail to `email` on site `org_id`. `true` when the
  mail may go out.

  Raises inside a transaction (`ThrottleStore.hit/5`): a rollback would refund
  the charge.
  """
  @spec allow?(String.t(), String.t() | Ash.CiString.t()) :: boolean()
  def allow?(org_id, email) do
    key = key(org_id, email)

    case ThrottleStore.hit(@short_bucket, key, @short_window, @short_limit) do
      {:allow, _count} ->
        day_allows?(key)

      {:deny, retry_after_ms} ->
        Logger.info(
          "Withheld a newsletter confirmation mail: one was sent to this address " <>
            "within ten minutes (#{div(retry_after_ms, 1000)}s left in the window)."
        )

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

        false
    end
  end

  @doc false
  # The budget's key. Exported for tests, which pre-spend a window.
  @spec key(String.t(), String.t() | Ash.CiString.t()) :: String.t()
  def key(org_id, email) do
    "#{org_id}:#{canonical(email)}"
  end

  # `victim+tag@Example.com.` -> `victim@example.com`. Only the forms every
  # mail system treats as one mailbox: subaddress tags and the root dot.
  defp canonical(email) do
    normalized = email |> to_string() |> String.trim() |> String.downcase()

    case String.split(normalized, "@") do
      [local, domain] ->
        [mailbox | _tag] = String.split(local, "+", parts: 2)
        mailbox = if mailbox == "", do: local, else: mailbox
        mailbox <> "@" <> String.trim_trailing(domain, ".")

      _other ->
        normalized
    end
  end

  @doc false
  # Test seam: the buckets and their windows, so a test spends the same ones
  # this module charges.
  @spec buckets() :: %{short: {String.t(), pos_integer()}, day: {String.t(), pos_integer()}}
  def buckets, do: %{short: {@short_bucket, @short_window}, day: {@day_bucket, @day_window}}

  @doc false
  # Test seam: lets the ten-minute window elapse without waiting for it. The
  # daily count is kept, so a test can still reach the day's cap.
  @spec forget_cooldown(String.t(), String.t() | Ash.CiString.t()) :: :ok
  def forget_cooldown(org_id, email), do: ThrottleStore.forget(@short_bucket, key(org_id, email))
end
