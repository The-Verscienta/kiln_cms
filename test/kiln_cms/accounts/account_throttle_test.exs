defmodule KilnCMS.Accounts.AccountThrottleTest do
  @moduledoc """
  Per-account auth budgets (#478) — the axis the per-IP `:auth` bucket can't
  cover, because an attacker rotating addresses gets a fresh window per address
  against the same account.

  Not `async: true`: the budgets live in one node-wide ETS table and these tests
  tighten the app-wide limits, so a concurrent suite signing in would see them.
  ExUnit runs sync modules after every async one, so the tightening can't reach
  another file.
  """
  use KilnCMS.DataCase, async: false

  import Phoenix.ConnTest
  import Swoosh.TestAssertions

  @endpoint KilnCMSWeb.Endpoint

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Accounts.User

  @password "password123456"
  @budget 3
  @mail_budget 2
  @second_factor_budget 2

  setup do
    previous = Application.get_env(:kiln_cms, AccountThrottle, [])

    Application.put_env(
      :kiln_cms,
      AccountThrottle,
      Keyword.merge(previous,
        budget: @budget,
        window: :timer.minutes(15),
        mail_budget: @mail_budget,
        mail_window: :timer.hours(1),
        second_factor_budget: @second_factor_budget,
        second_factor_window: :timer.minutes(15)
      )
    )

    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, previous) end)

    # The alert tests claim a window and then expect the next claim refused,
    # which six hours turning between the two would admit (#3611).
    KilnCMS.ChallengeFixtures.pin_windows!([:alert])
  end

  defp email, do: "throttle-#{System.unique_integer([:positive])}@example.com"

  defp user!(address) do
    Ash.Seed.seed!(User, %{
      email: address,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })
  end

  defp sign_in(address, password) do
    strategy = AshAuthentication.Info.strategy!(User, :password)

    AshAuthentication.Strategy.action(
      strategy,
      :sign_in,
      %{
        "email" => address,
        "password" => password
      },
      []
    )
  end

  defp exhaust(address) do
    for _ <- 1..@budget, do: sign_in(address, "wrong-password")
    :ok
  end

  describe "the sign-in budget" do
    test "a run of wrong passwords bounds further guesses, correct password included" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      assert {:ok, _user} = sign_in(address, @password)

      exhaust(address)

      # The point of a per-account budget: the *right* password is refused too,
      # or an attacker's final successful guess would still land.
      assert {:error, _} = sign_in(address, @password)
    end

    test "a successful sign-in forgives the attempts that came before it" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      # One short of the budget, then the real password.
      for _ <- 1..(@budget - 1), do: assert({:error, _} = sign_in(address, "wrong-password"))
      assert {:ok, _user} = sign_in(address, @password)

      # If the counter had survived, this run would spend the budget.
      for _ <- 1..(@budget - 1), do: assert({:error, _} = sign_in(address, "wrong-password"))
      assert {:ok, _user} = sign_in(address, @password)
    end

    test "a near miss followed by success does not mail the owner an attack alert" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      for _ <- 1..(@budget - 1), do: sign_in(address, "wrong-password")
      assert {:ok, _user} = sign_in(address, @password)
      drain_oban()

      # Counting the attempt is not the same event as refusing one. A user who
      # mistypes and then gets it right must not be told they are under attack —
      # and must not burn the once-per-window alert budget doing it.
      assert_no_email_sent()
    end

    test "an address with no account is refused identically, so it is not an oracle" do
      unknown = email()
      known = email()
      user!(known)
      on_exit(fn -> Enum.each([unknown, known], &AccountThrottle.reset/1) end)

      exhaust(unknown)
      exhaust(known)

      {:error, unknown_error} = sign_in(unknown, "anything")
      {:error, known_error} = sign_in(known, @password)

      assert Exception.message(unknown_error) == Exception.message(known_error)
    end

    test "the refusal is the same error, with the same message, a wrong password gives" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      {:error, wrong_password} = sign_in(address, "wrong-password")
      exhaust(address)
      {:error, throttled} = sign_in(address, @password)

      assert wrong_password.__struct__ == throttled.__struct__
      assert Exception.message(wrong_password) == Exception.message(throttled)
    end

    test "the identifier is normalized, so case and whitespace share one budget" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      exhaust(String.upcase(address))

      assert {:deny, _retry_after} = AccountThrottle.consume(address)
      assert {:deny, _retry_after} = AccountThrottle.consume("  #{address}  ")
    end

    test "the budget is spent atomically, so a simultaneous burst can't all pass" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      # A window no run straddles (see `ThrottleStoreTest`): the fifteen-minute
      # one closes on the quarter hour, and a burst across it is two budgets.
      window = :timer.hours(24 * 365 * 100)
      config = Application.get_env(:kiln_cms, AccountThrottle)
      Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(config, :window, window))

      # Spend the node-local fallback's copy of this budget first. The burst
      # reaches the database through the test's one sandbox connection, and on
      # a loaded host its ownership proxy drops a waiter queued past
      # `queue_target * 2` with a `DBConnection.ConnectionError`. `ThrottleStore`
      # reads that as the store not answering and charges the fallback, which
      # admits its own budget: 6 allowed against 3, half of them never counted
      # in the shared table. The fallback is `ThrottleStoreFallbackTest`'s
      # subject; here only the shared statement may admit anyone.
      ThrottleStore.Local.hit(
        {"signin", ThrottleStore.key_hash(AccountThrottle.digest(address))},
        window,
        @budget,
        @budget
      )

      # A check followed by a separate increment would let every one of these
      # read "under budget" and proceed — the exact shape of a distributed
      # credential-stuffing burst. `consume/1` is one atomic operation.
      results =
        1..50
        |> Task.async_stream(fn _ -> AccountThrottle.consume(address) end, max_concurrency: 25)
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.count(results, &(&1 == :allow)) == @budget
    end

    test "the counter table holds an HMAC of the digest, never the address" do
      address = email()

      AccountThrottle.consume(address)

      %{rows: rows} = KilnCMS.Repo.query!("SELECT bucket, key_hash FROM throttle_counters")
      expected = ThrottleStore.key_hash(AccountThrottle.digest(address))

      assert ["signin", expected] in rows
      # A plain SHA-256 of the digest is reversible from a list of addresses (#3501).
      refute ["signin", :crypto.hash(:sha256, AccountThrottle.digest(address))] in rows

      refute Enum.any?(rows, fn [bucket, key_hash] ->
               String.contains?(bucket, address) or
                 :binary.match(key_hash, address) != :nomatch or
                 :binary.match(key_hash, AccountThrottle.digest(address)) != :nomatch
             end)
    end
  end

  describe "proving ownership another way releases the budget" do
    test "completing a password reset forgives it" do
      address = email()
      user = user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      exhaust(address)
      assert {:error, _} = sign_in(address, @password)

      {:ok, reset_token} = reset_token(user)

      assert {:ok, _user} =
               user
               |> Ash.Changeset.for_update(
                 :reset_password_with_token,
                 %{
                   reset_token: reset_token,
                   password: "brand-new-password",
                   password_confirmation: "brand-new-password"
                 },
                 authorize?: false
               )
               |> Ash.update()

      # The alert mail tells the owner to reset their password; if the reset
      # left them locked out, that advice would be a dead end.
      assert :allow = AccountThrottle.consume(address)
    end
  end

  describe "the breached-password refusal tally (#3437)" do
    test "reads the pause's cause and is cleared by reset/1 and forget_all/0" do
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)

      assert AccountThrottle.sign_in_pause_cause(address) == :none
      AccountThrottle.note_sign_in_block(address)
      assert AccountThrottle.sign_in_pause_cause(address) == :some_blocks
      for _ <- 2..@budget, do: AccountThrottle.note_sign_in_block(address)
      assert AccountThrottle.sign_in_pause_cause(address) == :blocks_only

      # Keyed like the sign-in counter: trimmed and case-folded.
      assert AccountThrottle.sign_in_pause_cause("  " <> String.upcase(address)) ==
               :blocks_only

      # A tally, never a charge against the sign-in budget.
      assert AccountThrottle.sign_in_attempts(address) == 0

      AccountThrottle.reset(address)
      assert AccountThrottle.sign_in_pause_cause(address) == :none

      AccountThrottle.note_sign_in_block(address)
      assert AccountThrottle.forget_all() == :ok
      assert AccountThrottle.sign_in_pause_cause(address) == :none
    end
  end

  describe "the owner alert" do
    test "one mail when an attempt is first refused, and not again in the window" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      exhaust(address)
      assert {:error, _} = sign_in(address, "wrong-password")
      drain_oban()

      assert_email_sent(fn mail ->
        assert {_name, ^address} = hd(mail.to)
        assert mail.subject =~ "Unusual sign-in activity"
      end)

      # A sustained attack must not become a mail amplifier: further refusals
      # in the same window send nothing.
      for _ <- 1..5, do: sign_in(address, "wrong-password")
      drain_oban()
      assert_no_email_sent()
    end

    test "an address with no account is never mailed" do
      unknown = email()
      on_exit(fn -> AccountThrottle.reset(unknown) end)

      exhaust(unknown)
      sign_in(unknown, "anything")
      drain_oban()

      assert_no_email_sent()
    end

    test "an address that gains an account later still gets its first alert" do
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)

      # Refused while nobody owns the address: the alert budget must survive,
      # or the real owner's first attack goes unreported.
      exhaust(address)
      sign_in(address, "anything")
      drain_oban()
      assert_no_email_sent()

      user!(address)
      sign_in(address, "anything")
      drain_oban()

      assert_email_sent(fn mail -> assert mail.subject =~ "Unusual sign-in activity" end)
    end
  end

  describe "the breached-pause alert window (#3470)" do
    test "allows one per window, independent of the usual alert's either way" do
      address = email()
      other = email()
      on_exit(fn -> Enum.each([address, other], &AccountThrottle.reset/1) end)

      assert AccountThrottle.breach_alert_allowed?(address)
      refute AccountThrottle.breach_alert_allowed?(address)
      # Keyed like the usual window: trimmed and case-folded.
      refute AccountThrottle.breach_alert_allowed?("  " <> String.upcase(address))
      # Spending it left the usual window alone...
      assert AccountThrottle.alert_allowed?(address)

      # ...and spending the usual one leaves it alone.
      assert AccountThrottle.alert_allowed?(other)
      refute AccountThrottle.alert_allowed?(other)
      assert AccountThrottle.breach_alert_allowed?(other)
    end

    test "is handed back by forget_breach_alert/1 alone" do
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)

      assert AccountThrottle.breach_alert_allowed?(address)
      assert AccountThrottle.alert_allowed?(address)

      assert AccountThrottle.forget_breach_alert(address) == :ok
      assert AccountThrottle.breach_alert_allowed?(address)
      refute AccountThrottle.alert_allowed?(address)

      assert AccountThrottle.forget_alert(address) == :ok
      assert AccountThrottle.alert_allowed?(address)
      refute AccountThrottle.breach_alert_allowed?(address)
    end

    test "is cleared by reset/1 and forget_all/0, never by forgive/1 or unlock/1" do
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)

      spent = fn ->
        ThrottleStore.spent("signin:breach-alert", AccountThrottle.digest(address))
      end

      assert AccountThrottle.breach_alert_allowed?(address)

      AccountThrottle.forgive(address)
      AccountThrottle.unlock(address)
      assert spent.() == 1

      AccountThrottle.reset(address)
      assert spent.() == 0

      assert AccountThrottle.breach_alert_allowed?(address)
      assert AccountThrottle.forget_all() == :ok
      assert spent.() == 0
    end
  end

  describe "mail-triggering requests" do
    test "each purpose gets its own per-address budget" do
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)

      for _ <- 1..@mail_budget, do: assert(AccountThrottle.allow_mail?(:password_reset, address))
      refute AccountThrottle.allow_mail?(:password_reset, address)

      # A reset flood must not silence magic links.
      assert AccountThrottle.allow_mail?(:magic_link, address)
    end

    # #2607: a new confirmation link from `/account` has its own, smaller share,
    # pinned by `confirmation_resend_mail_budget` rather than `mail_budget`.
    test "a confirmation resend has its own budget, which reset/1 clears" do
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)

      budget = AccountThrottle.defaults()[:confirmation_resend_mail_budget]
      assert budget == 3
      assert budget < AccountThrottle.defaults()[:mail_budget]

      for _ <- 1..budget,
          do: assert(AccountThrottle.allow_mail?(:confirmation_resend, address))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          refute AccountThrottle.allow_mail?(:confirmation_resend, address)
        end)

      assert log =~ "Suppressed a confirmation_resend mail"
      assert AccountThrottle.allow_mail?(:password_reset, address)

      AccountThrottle.reset(address)
      assert AccountThrottle.allow_mail?(:confirmation_resend, address)
      assert AccountThrottle.forget_all() == :ok
      assert AccountThrottle.allow_mail?(:confirmation_resend, address)
    end

    test "a reset flood stops mailing the address it targets" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      for _ <- 1..@mail_budget, do: request_reset(address)
      drain_oban()

      for _ <- 1..@mail_budget,
          do: assert_email_sent(fn mail -> assert mail.subject =~ "Reset" end)

      request_reset(address)
      drain_oban()
      assert_no_email_sent()
    end

    test "a magic-link flood stops mailing the address it targets" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      for _ <- 1..@mail_budget, do: request_magic_link(address)
      drain_oban()

      for _ <- 1..@mail_budget,
          do: assert_email_sent(fn mail -> assert mail.subject =~ "sign-in link" end)

      request_magic_link(address)
      drain_oban()
      assert_no_email_sent()
    end
  end

  describe "a site's invitations to an address" do
    # A share of 2 per site and a ceiling of 4 across sites: two sites fill it.
    setup do
      config = Application.get_env(:kiln_cms, AccountThrottle, [])

      Application.put_env(
        :kiln_cms,
        AccountThrottle,
        Keyword.merge(config, invitation_site_mail_budget: 2, invitation_tenant_ceiling: 4)
      )

      # A test fills a window and expects the next charge refused.
      KilnCMS.ChallengeFixtures.pin_windows!([:mail])
    end

    defp site_id, do: Ecto.UUID.generate()

    defp forget_sites(sites, address),
      do:
        on_exit(fn -> Enum.each(sites, &AccountThrottle.forget_site_invitation(&1, address)) end)

    test "ship with a share of the mail budget and a ceiling of four shares" do
      defaults = AccountThrottle.defaults()
      assert defaults[:invitation_site_mail_budget] == 5
      assert defaults[:invitation_tenant_ceiling] == 20
      assert defaults[:invitation_tenant_ceiling] == 4 * defaults[:mail_budget]
    end

    test "each site spends its own share, so one site's sends never refuse another's" do
      [a, b] = sites = [site_id(), site_id()]
      address = email()
      forget_sites(sites, address)

      assert AccountThrottle.allow_site_invitation?(a, address) == :allow
      assert AccountThrottle.allow_site_invitation?(a, address) == :allow
      assert AccountThrottle.allow_site_invitation?(a, address) == {:refused, :site_share}

      assert AccountThrottle.allow_site_invitation?(b, address) == :allow
      assert AccountThrottle.allow_site_invitation?(b, address) == :allow
    end

    test "case, whitespace and a +tag spend the plain address's share and ceiling" do
      [a, b, c] = sites = [site_id(), site_id(), site_id()]
      address = email()
      [local, domain] = String.split(address, "@")
      forget_sites(sites, address)

      assert AccountThrottle.allow_site_invitation?(a, address) == :allow

      assert AccountThrottle.allow_site_invitation?(a, " #{String.upcase(local)}+1@#{domain}. ") ==
               :allow

      assert AccountThrottle.allow_site_invitation?(a, "#{local}+2@#{domain}") ==
               {:refused, :site_share}

      # Sites b's two variants fill the ceiling the plain address shares.
      assert AccountThrottle.allow_site_invitation?(b, "#{local}+x@#{domain}") == :allow
      assert AccountThrottle.allow_site_invitation?(b, "#{local}+y@#{domain}") == :allow
      assert AccountThrottle.allow_site_invitation?(c, address) == :allow
      assert AccountThrottle.allow_site_invitation?(c, address) == {:refused, :ceiling}
    end

    test "Gmail's dots and googlemail.com spend the plain mailbox's share and ceiling" do
      [a, b, c] = sites = [site_id(), site_id(), site_id()]
      n = System.unique_integer([:positive])
      address = "throttle#{n}@gmail.com"
      forget_sites(sites, address)

      assert AccountThrottle.allow_site_invitation?(a, "thr.ottle#{n}@gmail.com") == :allow
      assert AccountThrottle.allow_site_invitation?(a, "T.hrottle#{n}@GoogleMail.com") == :allow

      assert AccountThrottle.allow_site_invitation?(a, address) == {:refused, :site_share}

      # Another domain's dots are another mailbox.
      assert AccountThrottle.allow_site_invitation?(a, "thr.ottle#{n}@example.com") == :allow

      assert AccountThrottle.allow_site_invitation?(b, "throt.tle#{n}@googlemail.com") == :allow
      assert AccountThrottle.allow_site_invitation?(b, address) == :allow
      assert AccountThrottle.allow_site_invitation?(c, address) == :allow

      assert AccountThrottle.allow_site_invitation?(c, "t.h.r.o.t.t.l.e#{n}@gmail.com") ==
               {:refused, :ceiling}
    end

    test "the ceiling refuses a site's second send once the sites together reach it" do
      [a, b, c] = sites = [site_id(), site_id(), site_id()]
      address = email()
      forget_sites(sites, address)

      for site <- [a, b],
          _ <- 1..2,
          do: assert(AccountThrottle.allow_site_invitation?(site, address) == :allow)

      # c's first in the window always goes, though the ceiling is full…
      assert AccountThrottle.allow_site_invitation?(c, address) == :allow

      # …and its second does not.
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert AccountThrottle.allow_site_invitation?(c, address) == {:refused, :ceiling}
        end)

      assert log =~ "cross-site per-address ceiling"
      assert log =~ c
      refute log =~ address
    end

    test "a send the ceiling refuses is handed back to the site's share" do
      [a, b, c] = sites = [site_id(), site_id(), site_id()]
      address = email()
      forget_sites(sites, address)

      for site <- [a, b],
          _ <- 1..2,
          do: assert(AccountThrottle.allow_site_invitation?(site, address) == :allow)

      assert AccountThrottle.allow_site_invitation?(c, address) == :allow

      # Every later attempt meets the ceiling, never c's own share: c has sent
      # one invitation, not its two.
      for _ <- 1..4,
          do: assert(AccountThrottle.allow_site_invitation?(c, address) == {:refused, :ceiling})

      # With the ceiling cleared, c's share still holds the one it sent.
      AccountThrottle.reset(address)
      assert AccountThrottle.allow_site_invitation?(c, address) == :allow
      assert AccountThrottle.allow_site_invitation?(c, address) == {:refused, :site_share}
    end

    test "every site's first send in a window goes, however full the ceiling" do
      sites = for _ <- 1..6, do: site_id()
      address = email()
      forget_sites(sites, address)

      for site <- sites,
          do: assert(AccountThrottle.allow_site_invitation?(site, address) == :allow)
    end

    test "a send the site's share refuses does not charge the ceiling" do
      [a, b] = sites = [site_id(), site_id()]
      address = email()
      forget_sites(sites, address)

      for _ <- 1..2, do: assert(AccountThrottle.allow_site_invitation?(a, address) == :allow)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          for _ <- 1..5,
              do:
                assert(
                  AccountThrottle.allow_site_invitation?(a, address) == {:refused, :site_share}
                )
        end)

      assert log =~ "the site's per-address budget"
      refute log =~ address

      # Had those five been charged, b's second would be over the ceiling.
      assert AccountThrottle.allow_site_invitation?(b, address) == :allow
      assert AccountThrottle.allow_site_invitation?(b, address) == :allow
    end

    test "the platform admins' share and the sites' buckets never spend each other" do
      [a, b] = sites = [site_id(), site_id()]
      address = email()
      forget_sites(sites, address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      for _ <- 1..@mail_budget, do: assert(AccountThrottle.allow_mail?(:invitation, address))
      refute AccountThrottle.allow_mail?(:invitation, address)
      assert AccountThrottle.allow_site_invitation?(a, address) == :allow

      # The other way: the sites spend their shares and the ceiling, and the
      # platform admins' share is untouched.
      AccountThrottle.reset(address)
      AccountThrottle.forget_site_invitation(a, address)

      for site <- [a, b],
          _ <- 1..2,
          do: assert(AccountThrottle.allow_site_invitation?(site, address) == :allow)

      assert AccountThrottle.allow_site_invitation?(a, address) == {:refused, :site_share}
      assert AccountThrottle.allow_mail?(:invitation, address)
    end

    test "forget_site_invitation/2, reset/1 and forget_all/0 clear what they cover" do
      [a, b, c, d] = sites = [site_id(), site_id(), site_id(), site_id()]
      address = email()
      forget_sites(sites, address)

      fill = fn ->
        for site <- [a, b], _ <- 1..2, do: AccountThrottle.allow_site_invitation?(site, address)
        assert AccountThrottle.allow_site_invitation?(c, address) == :allow
        assert AccountThrottle.allow_site_invitation?(c, address) == {:refused, :ceiling}
      end

      # This site's share and the ceiling.
      fill.()
      AccountThrottle.forget_site_invitation(c, address)
      assert AccountThrottle.allow_site_invitation?(c, address) == :allow
      assert AccountThrottle.allow_site_invitation?(c, address) == :allow
      assert AccountThrottle.allow_site_invitation?(a, address) == {:refused, :site_share}

      # reset/1: the ceiling only, as a share is keyed on the site as well.
      Enum.each(sites, &AccountThrottle.forget_site_invitation(&1, address))
      fill.()
      AccountThrottle.reset(address)
      assert AccountThrottle.allow_site_invitation?(d, address) == :allow
      assert AccountThrottle.allow_site_invitation?(d, address) == :allow
      assert AccountThrottle.allow_site_invitation?(a, address) == {:refused, :site_share}

      assert AccountThrottle.forget_all() == :ok
      assert AccountThrottle.allow_site_invitation?(a, address) == :allow
      assert AccountThrottle.allow_site_invitation?(a, address) == :allow
    end
  end

  describe "the second-factor budget (#714)" do
    test "is separate from the sign-in budget, so neither spends the other" do
      user_id = Ecto.UUID.generate()
      address = email()
      on_exit(fn -> AccountThrottle.reset(address) end)
      on_exit(fn -> AccountThrottle.forgive_second_factor(user_id) end)

      for _ <- 1..@second_factor_budget,
          do: assert(:allow = AccountThrottle.consume_second_factor(user_id))

      assert {:deny, _} = AccountThrottle.consume_second_factor(user_id)

      # The first factor is untouched: the two are different questions, and a
      # spent code budget must not also lock the password step (nor the reverse,
      # or every sign-in would eat into the codes an authenticator can be out of
      # sync by).
      assert :allow = AccountThrottle.consume(address)
    end

    test "is tighter than the sign-in budget, because six digits are guessable" do
      # Read through `defaults/0`, not from this file's own overrides: those are
      # numbers the *test* chose, so comparing them would assert `2 < 3` and
      # stay green if the shipped second-factor budget were raised to fifty.
      # This is the one assertion behind the claim the moduledoc and the threat
      # model both make, so it has to look at what actually ships.
      defaults = AccountThrottle.defaults()
      assert defaults[:second_factor_budget] < defaults[:budget]
    end

    test "a verified code clears it" do
      user_id = Ecto.UUID.generate()
      on_exit(fn -> AccountThrottle.forgive_second_factor(user_id) end)

      for _ <- 1..@second_factor_budget, do: AccountThrottle.consume_second_factor(user_id)
      assert {:deny, _} = AccountThrottle.consume_second_factor(user_id)

      AccountThrottle.forgive_second_factor(user_id)
      assert :allow = AccountThrottle.consume_second_factor(user_id)
    end
  end

  describe "the HTTP entry point" do
    test "the headless sign-in is throttled, not just the action" do
      address = email()
      user!(address)
      on_exit(fn -> AccountThrottle.reset(address) end)

      for _ <- 1..@budget, do: post_sign_in(address, "wrong-password")

      # The moduledoc claims the action-level hook covers every entry point;
      # asserting it only at the action layer would leave that claim untested.
      assert post_sign_in(address, @password).status == 401
    end
  end

  defp post_sign_in(address, password) do
    build_conn()
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> post("/api/auth/sign_in", %{"email" => address, "password" => password})
  end

  defp request_reset(address) do
    strategy = AshAuthentication.Info.strategy!(User, :password)
    AshAuthentication.Strategy.action(strategy, :reset_request, %{"email" => address}, [])
  end

  defp request_magic_link(address) do
    strategy = AshAuthentication.Info.strategy!(User, :magic_link)
    AshAuthentication.Strategy.action(strategy, :request, %{"email" => address}, [])
  end

  defp reset_token(user) do
    strategy = AshAuthentication.Info.strategy!(User, :password)
    AshAuthentication.Strategy.Password.reset_token_for(strategy, user)
  end
end
