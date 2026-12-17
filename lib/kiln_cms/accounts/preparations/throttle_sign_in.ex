defmodule KilnCMS.Accounts.Preparations.ThrottleSignIn do
  @moduledoc """
  Applies the per-account sign-in budget to `:sign_in_with_password` (#478).

  Lives on the action rather than in a plug, so every entry point is covered by
  one hook: the browser sign-in page, the LiveView (which submits over `/live`
  and so never passes the router's `:auth` pipeline at all), the headless
  `POST /api/auth/sign_in`, and anything reached through
  `AshAuthentication.Strategy.action/4`. A plug per route is a list to forget to
  add to.

  ## An attempt is an execution, not a build

  Everything here is charged from a `before_action` hook, never from `prepare/3`
  directly, and that is load-bearing rather than stylistic. A preparation runs
  when the query is **built**, and `AshPhoenix.Form` builds one on every
  `validate/2` — the sign-in form is `phx-change="change"`, so a charge in
  `prepare/3` costs one unit *per keystroke*, plus one for each page load that
  builds the form at all. A user typing a twenty-character password would spend
  their own budget and be refused before they could submit it. `before_action`
  runs once, when the read actually executes, which is the only thing that is an
  attempt.

  ## Charge the attempt, forgive the *completed* sign-in

  `AccountThrottle.consume/1` is one atomic increment-and-compare, run before the
  read. A preparation can't observe *why* a read failed — `SignInPreparation`
  returns its `AuthenticationFailed` from an `after_action` hook, and a hook that
  errors ends the chain — so every attempt is charged and a completed sign-in
  refunds the whole counter.

  Two things are checked rather than assumed. The record must carry the sign-in
  token `SignInPreparation` mints once the password verifies — Ash appends
  `after_action` hooks only when `read_action_after_action_hooks_in_order?` is
  set (it is, in `config/config.exs`), so reading the token means the wrong
  order degrades to "forgives nothing" rather than to "forgives a failed
  attempt". And the account must not owe a **second factor** (#742): for a 2FA
  account the password succeeding is not the sign-in succeeding, and forgiving
  there handed an attacker who holds a stuffed password an unlimited supply of
  first-factor steps. `KilnCMS.Accounts.SecondFactor.check/2` forgives it at the
  step that actually completes.

  ## The refusal costs an attacker the same as a wrong guess

  Same `AuthenticationFailed` a wrong password produces, so the caller renders
  the same generic 401. And the same *time*: `SignInPreparation` calls
  `hash_provider.simulate/0` on a miss precisely so a missing account and a wrong
  password both cost a full bcrypt verify, and a refusal that skipped it would
  answer in a millisecond — telling an attacker "this address is throttled right
  now", which is both an enumeration oracle and a free poll for when the window
  rolls. So a refusal burns the same bcrypt.

  ## The owner is told once

  Crossing the budget is what triggers `KilnCMS.Accounts.SignInAlert` — not the
  attempt that reaches it. A user who mistypes their password nine times and then
  gets it right must not be mailed "someone is guessing at your password", and
  the alert's own once-per-window budget must not be spent on them.

  ## The other axis, for the one caller that has no plug (#715)

  The per-account budget bounds guesses at *one* account. It does not bound
  volume: one address can spend a thousand accounts' budgets, and every attempt
  costs a bcrypt verify and an ETS row. Every HTTP entry point already pays the
  router's per-IP `:auth` bucket for that, but the browser sign-in submits its
  credentials as a LiveView event over `/live`, which passes no pipeline at all.

  So when the action's context carries a `:kiln_client_ip` — which only
  `KilnCMSWeb.SignInLive` sets, from the socket's own handshake — this
  charges the same `:auth` bucket the plug would have. Deliberately the *same*
  bucket, so the socket and the HTTP form share one window per address rather
  than handing an attacker a second budget by switching transport. And
  deliberately keyed on the context rather than charged unconditionally: a path
  that already passed the plug would otherwise be charged twice, halving a limit
  the threat model states as one number.

  The IP is charged **before** the account budget, and a refusal spends no
  account budget. The other order would let a flood from one address burn a
  thousand victims' budgets on its way to being refused — turning the control
  that exists to protect accounts into the lever for locking them out.

  A success forgives the account counter and never the IP one. Volume is volume;
  an attacker holding one valid credential must not be able to reset their
  address's budget by spending it.

  The per-IP refusal is also the one refusal here that does *not* burn a
  simulated bcrypt — see `refuse_address/1` for why the timing argument that
  governs the account refusal does not apply to it, and why paying it anyway
  would forfeit most of what this control is for.

  ## Human verification sits between the two (#2249)

  After the per-IP charge and before the account budget,
  `KilnCMS.Challenge.Gate.sign_in/3` decides whether this attempt needs a
  challenge and whether its `challenge_token` passes. Its refusal
  (`KilnCMS.Accounts.Errors.ChallengeRequired`) spends nothing of the account's
  budget, and every credential failure is counted against the client address
  after the read, for the gate's address axis. The gate sets in the query's
  context whether this attempt reserved one of the address's free attempts,
  and a sign-in whose password is right hands back only a reserved one.

  ## The deployment-wide failed sign-in signal

  The same `after_transaction` hook feeds `KilnCMS.Accounts.SignInVelocity`
  with every credential failure, whether or not a provider is configured. The
  keys are the submitted address and the caller's network, never an account,
  so an address with no account is counted exactly as one with an account. A
  password that verifies resolves that address's failures. A network with
  many unresolved addresses is asked for the challenge where the gate applies
  (the browser sign-in, and the API sign-in with `api_sign_in` on); the
  installation crossing its thresholds raises the platform alert
  `sign_in_velocity` (`KilnCMS.Security.SignInVelocityAlert`) and asks the
  browser sign-in for it while it lasts. A browser that signed in to the
  address typed before is not asked for either
  (`KilnCMS.Accounts.KnownDevice`). The signal refuses nothing.
  """
  use Ash.Resource.Preparation

  alias Ash.Query
  alias AshAuthentication.Errors.AuthenticationFailed
  alias AshAuthentication.Info
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Errors.ChallengeRequired
  alias KilnCMS.Accounts.SignInAlert
  alias KilnCMS.Accounts.SignInVelocity
  alias KilnCMS.Accounts.TwoFactorRequirement
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Security.Recorder
  alias KilnCMS.Security.SignInVelocityAlert

  # Named here rather than at the caller so the two ends cannot drift into
  # writing and reading different keys — which would fail silently, as "no IP in
  # context" is a legitimate state meaning "a plug already charged this".
  @context_key :kiln_client_ip

  @doc """
  The action context that asks this preparation to charge the `:auth` bucket for
  `client_ip` as well.

  `KilnCMSWeb.SignInLive` merges this into the sign-in form's context; nothing
  that reaches the action through a plug should, because the plug charged it.
  """
  @spec client_ip_context(String.t()) :: map()
  def client_ip_context(client_ip) when is_binary(client_ip), do: %{@context_key => client_ip}

  @doc """
  The context key an address is written under.

  Exported so `KilnCMS.Accounts.ClientIpBudget` — which charges the same
  address for the *other* credential forms (#724) — reads the key this module
  writes, rather than a second spelling of it. Two spellings fail silently,
  because "no address in context" is a legitimate state meaning "a plug already
  charged this".
  """
  @spec context_key() :: atom()
  def context_key, do: @context_key

  @impl true
  def prepare(query, opts, context) do
    query
    |> Query.before_action(&charge(&1, opts, context))
    |> Query.after_transaction(&count_failure/2)
  end

  # Everything is charged from a `before_action` hook rather than from
  # `prepare/3` itself, because a preparation runs when the query is **built**
  # and a build is not an attempt. `AshPhoenix.Form.validate/2` builds one, and
  # the sign-in form is `phx-change="change"` — so charging in `prepare/3` spends
  # a budget per *keystroke*, and a user typing their password locks themselves
  # out before they can submit it. (It also charged once per page load, since
  # building the form builds a query too.) A `before_action` hook runs once, when
  # the read actually executes, which is the thing worth counting.
  defp charge(query, opts, context) do
    case charge_client_ip(query) do
      {:deny, _retry_after} -> refuse_address(query)
      :allow -> challenge(query, opts, context)
    end
  end

  # Human verification (#2249), between the per-IP charge and the account
  # budget. Decided by atomic "free attempt" buckets (never the account's own
  # budget), so a refusal here spends nothing of the
  # account's budget and burns no bcrypt — see `KilnCMS.Challenge.Gate`. No
  # simulated hash is needed for the timing argument either: whether a
  # challenge is required depends on counters keyed on the submitted address and
  # the caller's own, never on whether the address has an account.
  defp challenge(query, opts, context) do
    token = Query.get_argument(query, :challenge_token)

    {verdict, reservation} = Gate.sign_in_reserving(query.context, identifier(query), token)
    query = Query.set_context(query, reservation)

    case verdict do
      :ok -> throttle_account(query, opts, context)
      {:refuse, reason} -> Query.add_error(query, ChallengeRequired.exception(reason: reason))
    end
  end

  # Counts a credential failure against the client address for the challenge's
  # address axis, and hands a success's free attempt back (#2249). After the
  # transaction — `ThrottleStore.hit/5` must never run inside one — and only
  # for a wrong password or an unknown address: a challenge refusal or a
  # throttle is not a guess that reached the password. The same failure feeds
  # the deployment-wide signal, the same for an address with an account and
  # one without.
  defp count_failure(query, {:error, error} = result) do
    if credential_failure?(error) do
      Gate.record_sign_in_failure(query.context)

      query.context
      |> SignInVelocity.record_failure(identifier(query))
      |> SignInVelocityAlert.check()
    end

    result
  end

  # The password was right — a completed sign-in, or a first factor before the
  # second — so the address's free attempt is handed back: the address axis
  # counts failures, not people signing in. It resolves the address's failure
  # on the deployment-wide signal too.
  defp count_failure(query, {:ok, records} = result) do
    if Enum.any?(List.wrap(records), &signed_in?/1) do
      Gate.record_sign_in_success(query.context)
      SignInVelocity.release(identifier(query), SignInVelocity.client_ip(query.context))
    end

    result
  end

  defp count_failure(_query, result), do: result

  defp credential_failure?(error) do
    error
    |> flatten_errors()
    |> Enum.any?(fn
      %AuthenticationFailed{caused_by: %{module: __MODULE__}} -> false
      %AuthenticationFailed{} -> true
      _other -> false
    end)
  end

  defp flatten_errors(%{errors: errors}) when is_list(errors),
    do: Enum.flat_map(errors, &flatten_errors/1)

  defp flatten_errors(error), do: [error]

  defp throttle_account(query, opts, context) do
    case identifier(query) do
      nil ->
        query

      identifier ->
        case AccountThrottle.consume(identifier) do
          :allow -> forgive_on_success(query, identifier)
          {:deny, _retry_after} -> refuse(query, identifier, opts, context)
        end
    end
  end

  # `:allow` also covers "no IP in the context", which is every caller that
  # reached the action through a pipeline carrying `Plugs.RateLimit, :auth`.
  defp charge_client_ip(query) do
    case Map.get(query.context, @context_key) do
      ip when is_binary(ip) -> KilnCMSWeb.RateLimit.check(:auth, ip)
      _absent -> :allow
    end
  end

  defp forgive_on_success(query, identifier) do
    org_id = Map.get(query.context, Recorder.tenant_key())

    Query.after_action(query, fn _query, records ->
      if Enum.any?(records, &completed_sign_in?(&1, org_id)) do
        AccountThrottle.forgive(identifier)
        Gate.forgive_sign_in(query.context, identifier)
      end

      {:ok, records}
    end)
  end

  # A password that is not the whole sign-in does not clear the counter (#742).
  #
  # For a 2FA account the first factor succeeding proves nothing about whoever
  # sent it finishing — and forgiving there left this budget with no grip on the
  # one attacker it most needs it for. Someone holding a stuffed password for an
  # account they cannot pass could loop `POST /api/auth/sign_in`: the password
  # *succeeds*, so the counter reset every time, and the only remaining bound
  # was the per-IP `:auth` bucket — the axis #478 exists precisely because
  # attackers rotate. Each of those calls also mints and stores a token row
  # nobody will ever hold, because `store_all_tokens?` writes it before this
  # controller learns the account owes a code.
  #
  # So the counter is held, and `KilnCMS.Accounts.SecondFactor.check/2` forgives
  # it when the second factor actually lands. A user who abandons the code
  # prompt ten times in a window is refused for its tail, which is the same
  # bargain every other account here makes.
  #
  # "Owes a second factor" is `TwoFactorRequirement.step_up/3`'s answer, the
  # one the sign-in doors divert on (`KilnCMSWeb.SecondFactorStepUp`), on the
  # site the attempt resolved to (#2247): the authenticator app, or a passkey
  # once a site's requirement holds a passkey-only account. A password that
  # stops at the passkey prompt, or that a tenant host refuses because the
  # passkey cannot run there, is not a completed sign-in either;
  # `SecondFactor.check_passkey/3` forgives it at the step-up. An attempt
  # that carries no site (no caller here omits it) is judged with the policy
  # off, which still holds the counter for every authenticator-app account.
  defp completed_sign_in?(record, org_id) do
    signed_in?(record) and TwoFactorRequirement.step_up(record, org_id) == :none
  end

  # The per-IP refusal, which is deliberately *not* the per-account one.
  #
  # It mails nobody: the address being refused says nothing about whose account
  # was aimed at, and an attacker who has spent their budget must not also get
  # to pick whose inbox rings.
  #
  # And it does not burn a simulated bcrypt. The account refusal must (see
  # below) because a fast answer would tell an attacker *which addresses* are
  # currently throttled, which is an enumeration oracle. Here the only thing a
  # fast answer reveals is that the caller's own address is out of budget, which
  # the caller already knows — they sent the traffic. Paying bcrypt anyway would
  # give up the thing this control exists for: past the limit, a flood over
  # `/live` would still cost a full password hash per request, which is most of
  # the CPU an unthrottled flood costs in the first place.
  defp refuse_address(query) do
    Query.add_error(
      query,
      AuthenticationFailed.exception(
        query: query,
        caused_by: %{
          module: __MODULE__,
          action: :sign_in_with_password,
          message: "Too many sign-in attempts from this address"
        }
      )
    )
  end

  defp refuse(query, identifier, opts, context) do
    simulate_hashing(query, opts, context)
    # Read before the account lookup the alert makes, so the same one read
    # runs whether or not the address has an account (#3437).
    SignInAlert.account_locked(identifier, pause_cause(identifier))

    Query.add_error(
      query,
      AuthenticationFailed.exception(
        query: query,
        caused_by: %{
          module: __MODULE__,
          action: :sign_in_with_password,
          message: "Too many failed sign-in attempts for this account"
        }
      )
    )
  end

  # Which mail the pause gets. Best effort: a failed read is today's mail.
  defp pause_cause(identifier) do
    AccountThrottle.sign_in_pause_cause(identifier)
  rescue
    _error -> :none
  catch
    :exit, _reason -> :none
  end

  # Equalizes the refusal against the wrong-password path — see the moduledoc.
  # Best-effort: if the strategy can't be resolved there is nothing to simulate
  # with, and failing the sign-in over it would be worse than the timing signal.
  defp simulate_hashing(query, opts, context) do
    case Info.find_strategy(query, context, opts) do
      {:ok, strategy} -> strategy.hash_provider.simulate()
      _other -> :ok
    end
  rescue
    _error -> :ok
  end

  # `Ash.Resource.put_metadata(record, :token, …)` is the last thing
  # `SignInPreparation` does once the password verifies.
  defp signed_in?(record) do
    is_binary(Map.get(record.__metadata__ || %{}, :token))
  end

  defp identifier(query) do
    case Query.get_argument(query, :email) do
      nil -> nil
      email -> to_string(email)
    end
  end
end
