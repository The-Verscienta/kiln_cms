defmodule KilnCMS.Mail.AnonymousCeiling do
  @moduledoc """
  Hourly ceilings on the mail Kiln sends, at a visitor's request, to an
  address the visitor types: the newsletter's confirmation link and a form's
  autoresponder.

  Each of those also has a budget per address
  (`KilnCMS.Newsletter.ConfirmationThrottle`,
  `KilnCMS.Forms.AutoresponderThrottle`), which bounds how often one inbox is
  mailed. These ceilings bound how many such mails go out in an hour in
  total, per purpose. Each site, and the instance, sends at most this many an
  hour; past that the mail is withheld:

    * **per site**, `site_hourly` mails an hour (default 300,
      `KILN_ANONYMOUS_MAIL_SITE_HOURLY`);
    * **per instance**, across every site, `instance_hourly` mails an hour
      (default 10,000, `KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY`).

  The purposes (`:newsletter`, `:form_autoresponder`) are separate pools, so
  a busy contact form never withholds newsletter confirmations, or the other
  way round.

  ## Charged after the address's own budget

  `charge/2` runs only once the per-address budget has admitted the mail, so a
  repeat sign-up the address's cooldown already refused spends no unit here.
  The site is charged first, then the instance; a mail the instance refuses
  hands its site unit back, so the site's count is only mail that could go.

  Each charge reads the window first (`ThrottleStore.peek/3`) and skips the
  write once the window is full, so a burst past the ceiling stops writing to
  the counter row rather than piling up refused units on it. The read is not
  the gate: `ThrottleStore.hit/5` is, so a simultaneous burst cannot all slip
  under the ceiling.

  Raises inside a transaction, as `ThrottleStore.hit/5` does: a rollback would
  refund the charge. Callers charge from a `before_transaction` hook or after
  the write has committed.

  ## What a refusal does

  `{:withhold, :site | :instance}`. The caller withholds the mail and nothing
  else: the sign-up or the submission still succeeds and the visitor sees the
  same answer as when the mail goes, so a ceiling never says anything about an
  address. The caller also hands back the per-address units it charged, so the
  address's owner is not short a mail for one that never went.

  Each refusal emits `[:kiln_cms, :anonymous_mail, :withheld]` with
  `%{count: 1}` and `%{purpose: purpose, scope: :site | :instance}` (the
  per-address budgets emit the same event with `scope: :address`, see
  `withheld/2`). It is logged at `:warning`, with the site but never the
  address, at most once a minute per node for each purpose and scope.

  ## Limits of the ceilings

  A full ceiling withholds legitimate mail too, until its window turns. The
  instance pool is shared by every site, so each site's mail counts against
  the same instance-wide total. A refund (of a site unit here, or of the
  per-address units the caller charged) is taken from the window current
  when it is made, which after a window turns is not the window the unit was
  charged to.

  ## When the database cannot answer

  `ThrottleStore` counts on this node instead, so the ceilings still hold, per
  node.

  ## Configuration

      config :kiln_cms, KilnCMS.Mail.AnonymousCeiling,
        site_hourly: 300,
        instance_hourly: 10_000

  Two more keys are for the test suite, not for operators. `enabled: false`
  turns both ceilings off: the suite sets it, because every sign-up in a site
  would otherwise write to one shared counter row, and concurrent tests would
  queue on its lock; the ceilings' own tests turn it back on. `window` (ms,
  default one hour) lets those tests pin a window that cannot roll over
  mid-test.
  """
  use Hammer, backend: :ets

  require Logger

  alias KilnCMS.Accounts.ThrottleStore

  @type purpose :: :newsletter | :form_autoresponder
  @type scope :: :site | :instance

  @purposes [:newsletter, :form_autoresponder]
  @window :timer.hours(1)
  @site_hourly 300
  @instance_hourly 10_000
  @instance_key "instance"
  @log_every :timer.minutes(1)

  @doc """
  Charges one mail for `purpose` on site `org_id` against both ceilings.

  `:allow` when it may go out, else `{:withhold, scope}` naming the ceiling
  that is full. A refusal is logged and emits telemetry (see the moduledoc);
  the caller withholds the mail and refunds whatever it charged before this.
  """
  @spec charge(purpose(), String.t()) :: :allow | {:withhold, scope()}
  def charge(purpose, org_id) when purpose in @purposes and is_binary(org_id) do
    if enabled?(), do: charge_site(purpose, org_id), else: :allow
  end

  defp charge_site(purpose, org_id) do
    case charge_window(bucket(purpose, :site), org_id, site_hourly()) do
      :allow -> charge_instance(purpose, org_id)
      :full -> withhold(purpose, :site, org_id)
    end
  end

  defp charge_instance(purpose, org_id) do
    case charge_window(bucket(purpose, :instance), @instance_key, instance_hourly()) do
      :allow ->
        :allow

      :full ->
        ThrottleStore.refund(bucket(purpose, :site), org_id, window())
        withhold(purpose, :instance, org_id)
    end
  end

  # Read before writing: once the window is full, a refused mail writes nothing.
  defp charge_window(bucket, key, limit) do
    if ThrottleStore.peek(bucket, key, window()) >= limit do
      :full
    else
      case ThrottleStore.hit(bucket, key, window(), limit) do
        {:allow, _count} -> :allow
        {:deny, _retry_after_ms} -> :full
      end
    end
  end

  defp withhold(purpose, scope, org_id) do
    withheld(purpose, scope)

    if log_now?(purpose, scope) do
      Logger.warning(
        "Withheld #{describe(purpose)} mail from site #{org_id}: the " <>
          "#{describe(scope)} ceiling of #{limit(scope)} an hour is reached. " <>
          "Further mail of this kind is withheld until the hour turns; this is " <>
          "logged at most once a minute."
      )
    end

    {:withhold, scope}
  end

  @doc """
  Emits `[:kiln_cms, :anonymous_mail, :withheld]` for a mail of `purpose`
  withheld at `scope`: `:site` or `:instance` for these ceilings, `:address`
  for a per-address budget. Measurements `%{count: 1}`; metadata
  `%{purpose: purpose, scope: scope}`, never the address or the site.
  """
  @spec withheld(purpose(), scope() | :address) :: :ok
  def withheld(purpose, scope) when purpose in @purposes do
    :telemetry.execute([:kiln_cms, :anonymous_mail, :withheld], %{count: 1}, %{
      purpose: purpose,
      scope: scope
    })
  end

  defp log_now?(purpose, scope) do
    match?({:allow, _count}, hit("log:#{purpose}:#{scope}", @log_every, 1))
  end

  defp describe(:newsletter), do: "a newsletter confirmation"
  defp describe(:form_autoresponder), do: "a form autoresponder"
  defp describe(:site), do: "per-site"
  defp describe(:instance), do: "instance-wide"

  defp limit(:site), do: site_hourly()
  defp limit(:instance), do: instance_hourly()

  defp bucket(purpose, scope), do: "anonymous_mail:#{purpose}:#{scope}"

  @doc false
  # Test seam: the counter buckets and their window, so a test fills the same
  # ones `charge/2` reads.
  @spec buckets(purpose()) :: %{site: String.t(), instance: String.t(), window: pos_integer()}
  def buckets(purpose) when purpose in @purposes do
    %{site: bucket(purpose, :site), instance: bucket(purpose, :instance), window: window()}
  end

  @doc false
  # Test seam: the key the instance-wide window is counted under.
  @spec instance_key() :: String.t()
  def instance_key, do: @instance_key

  defp enabled?, do: config(:enabled, true)
  defp window, do: config(:window, @window)
  defp site_hourly, do: config(:site_hourly, @site_hourly)
  defp instance_hourly, do: config(:instance_hourly, @instance_hourly)

  defp config(key, default) do
    :kiln_cms
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, default)
  end
end
