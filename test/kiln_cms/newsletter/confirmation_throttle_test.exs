defmodule KilnCMS.Newsletter.ConfirmationThrottleTest do
  @moduledoc """
  The per-address cooldown on the newsletter confirmation mail (#2500).

  `:subscribe` re-mails the confirmation link to an address that is still
  `:pending`, and the endpoint is anonymous. Bounded only per IP, anyone
  rotating addresses could mail a victim's inbox without limit. The response
  side (the same page whether or not the mail went) is
  `KilnCMSWeb.EnumerationNewsletterTest`.
  """
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Mail.DeliveryWorker
  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.ConfirmationThrottle

  defp email_for(name),
    do: "cooldown-#{name}-#{System.unique_integer([:positive])}@example.com"

  defp subscribe(attrs, opts \\ []),
    do: Newsletter.subscribe(attrs, Keyword.put(opts, :authorize?, false))

  defp queued_mails(address) do
    Enum.filter(all_enqueued(worker: DeliveryWorker), &match?([_name, ^address], &1.args["to"]))
  end

  test "repeated sign-ups for a pending address inside the cooldown send one mail" do
    address = email_for("repeat")

    for _attempt <- 1..4, do: assert({:ok, %{status: :pending}} = subscribe(%{email: address}))

    assert [_one] = queued_mails(address)
  end

  test "the address is matched however it is cased or padded" do
    address = email_for("case")

    {:ok, _} = subscribe(%{email: address})
    {:ok, _} = subscribe(%{email: String.upcase(address)})

    assert [_one] = queued_mails(address)
    assert [] = queued_mails(String.upcase(address))
  end

  test "a +tag or trailing-dot variant spends the same mailbox's budget" do
    n = System.unique_integer([:positive])
    address = "cooldown-tag-#{n}@example.com"
    tagged = "cooldown-tag-#{n}+again@example.com"
    dotted = "cooldown-tag-#{n}@example.com."

    {:ok, first} = subscribe(%{email: address})
    {:ok, second} = subscribe(%{email: tagged})
    {:ok, _} = subscribe(%{email: dotted})

    # Separate rows, one mail.
    refute first.id == second.id
    assert [_one] = queued_mails(address)
    assert [] = queued_mails(tagged)
    assert [] = queued_mails(dotted)
  end

  test "the canonical key folds tags, the root dot and Gmail's dots, nothing else" do
    org = Ash.UUID.generate()

    assert ConfirmationThrottle.key(org, " Name+News@Example.COM. ") ==
             ConfirmationThrottle.key(org, "name@example.com")

    # Another domain's dots are part of the mailbox.
    refute ConfirmationThrottle.key(org, "n.ame@example.com") ==
             ConfirmationThrottle.key(org, "name@example.com")

    # Gmail ignores them, and answers to googlemail.com too.
    for variant <- ["n.a.me@gmail.com", "N.ame+x@GoogleMail.com.", "name@googlemail.com"] do
      assert ConfirmationThrottle.key(org, variant) == "#{org}:name@gmail.com"
      assert ConfirmationThrottle.instance_key(variant) == "instance:name@gmail.com"
    end

    # A local part that is all tag keeps it, rather than becoming "@domain".
    assert ConfirmationThrottle.key(org, "+x@example.com") == "#{org}:+x@example.com"
  end

  test "an admin adding the address is neither charged nor refused" do
    address = email_for("admin")

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "cooldown-admin-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    {:ok, row} = subscribe(%{email: address})
    # Inside the anonymous sign-up's cooldown, the admin's add still mails...
    {:ok, _} = Newsletter.subscribe(%{email: address}, actor: admin)
    assert [_, _] = queued_mails(address)

    # ...and took none of the day's three: two more anonymous resends go out.
    for _resend <- 1..2 do
      :ok = ConfirmationThrottle.forget_cooldown(row.org_id, address)
      {:ok, _} = subscribe(%{email: address})
    end

    assert [_, _, _, _] = queued_mails(address)
  end

  test "another address is unaffected" do
    first = email_for("first")
    second = email_for("second")

    {:ok, _} = subscribe(%{email: first})
    {:ok, _} = subscribe(%{email: first})
    {:ok, _} = subscribe(%{email: second})

    assert [_one] = queued_mails(first)
    assert [_one] = queued_mails(second)
  end

  test "the same address on another site has its own budget" do
    address = email_for("cross-site")
    here = KilnCMS.OrgFixtures.org("cooldown-here")
    there = KilnCMS.OrgFixtures.org("cooldown-there")

    {:ok, a} = subscribe(%{email: address}, tenant: here.id)
    {:ok, _} = subscribe(%{email: address}, tenant: here.id)
    {:ok, b} = subscribe(%{email: address}, tenant: there.id)

    assert a.org_id == here.id
    assert b.org_id == there.id
    assert [_here, _there] = queued_mails(address)
  end

  test "once the ten minutes pass the link is mailed again, up to three a day" do
    address = email_for("daily")
    {:ok, row} = subscribe(%{email: address})

    for _resend <- 1..3 do
      :ok = ConfirmationThrottle.forget_cooldown(row.org_id, address)
      {:ok, _} = subscribe(%{email: address})
    end

    # The first, two resends, then the day's cap withheld the third.
    assert [_, _, _] = queued_mails(address)
  end

  test "a spent day's budget withholds the mail even with the ten-minute window fresh" do
    address = email_for("day-spent")
    org_id = KilnCMS.Accounts.default_org_id()
    %{day: {bucket, window}} = ConfirmationThrottle.buckets()
    key = ConfirmationThrottle.key(org_id, address)
    for _ <- 1..3, do: ThrottleStore.hit(bucket, key, window, 3)

    assert {:ok, %{status: :pending}} = subscribe(%{email: address})
    assert [] = queued_mails(address)
  end

  test "Gmail dot and googlemail.com variants spend one mailbox's budget" do
    n = System.unique_integer([:positive])
    address = "cooldown.gmail.#{n}@gmail.com"
    variants = ["cooldowngmail#{n}@gmail.com", "Cool.Down.Gmail.#{n}@googlemail.com"]

    {:ok, _} = subscribe(%{email: address})
    for variant <- variants, do: {:ok, _} = subscribe(%{email: variant})

    assert [_one] = queued_mails(address)
    for variant <- variants, do: assert([] = queued_mails(variant))
  end

  describe "the day across every site" do
    defp sites(n), do: for(i <- 1..n, do: KilnCMS.OrgFixtures.org("cooldown-site-#{i}"))

    # Every sign-up for `address` on `site` the site's own windows allow in a day.
    defp spend_site_day(site, address) do
      for _ <- 1..3 do
        :ok = ConfirmationThrottle.forget_cooldown(site.id, address)
        {:ok, _} = subscribe(%{email: address}, tenant: site.id)
      end
    end

    test "one address gets at most five confirmation mails a day from all sites" do
      address = email_for("instance")

      for site <- sites(3), do: spend_site_day(site, address)

      # Three from the first site, two from the second, none from the third.
      assert length(queued_mails(address)) == 5
    end

    test "a sign-up the day across sites refuses hands back the site's own windows" do
      address = email_for("instance-refund")
      [a, b, c] = sites(3)
      spend_site_day(a, address)
      :ok = ConfirmationThrottle.forget_cooldown(b.id, address)
      {:ok, _} = subscribe(%{email: address}, tenant: b.id)
      :ok = ConfirmationThrottle.forget_cooldown(b.id, address)
      {:ok, _} = subscribe(%{email: address}, tenant: b.id)
      assert length(queued_mails(address)) == 5

      {:ok, %{status: :pending}} = subscribe(%{email: address}, tenant: c.id)
      assert length(queued_mails(address)) == 5

      %{short: {short, short_window}, day: {day, day_window}} = ConfirmationThrottle.buckets()
      key = ConfirmationThrottle.key(c.id, address)
      assert ThrottleStore.peek(short, key, short_window) == 0
      assert ThrottleStore.peek(day, key, day_window) == 0
    end

    test "tags, case, the root dot and Gmail's dots share it" do
      n = System.unique_integer([:positive])
      [a, b] = sites(2)

      spend_site_day(a, "in.stance#{n}@gmail.com")
      spend_site_day(b, "IN.STANCE#{n}+b@googlemail.com.")

      mails =
        Enum.flat_map(
          ["in.stance#{n}@gmail.com", "IN.STANCE#{n}+b@googlemail.com."],
          &queued_mails/1
        )

      assert length(mails) == 5
    end

    test "is set by instance_daily" do
      config = Application.get_env(:kiln_cms, ConfirmationThrottle, [])
      Application.put_env(:kiln_cms, ConfirmationThrottle, instance_daily: 1)
      on_exit(fn -> Application.put_env(:kiln_cms, ConfirmationThrottle, config) end)

      address = email_for("instance-config")
      [a, b] = sites(2)

      {:ok, _} = subscribe(%{email: address}, tenant: a.id)
      {:ok, _} = subscribe(%{email: address}, tenant: b.id)

      assert [_one] = queued_mails(address)
    end

    test "is not spent by an admin's add" do
      address = email_for("instance-admin")
      [a, b] = sites(2)

      admin =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "cooldown-admin-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      for _ <- 1..5, do: {:ok, _} = Newsletter.subscribe(%{email: address}, actor: admin)
      spend_site_day(a, address)
      spend_site_day(b, address)

      # Five from the admin, then the anonymous five.
      assert length(queued_mails(address)) == 10
    end
  end

  test "a refused short window does not spend the day's budget" do
    address = email_for("no-double-charge")
    {:ok, row} = subscribe(%{email: address})
    # Withheld by the ten-minute window: must not count toward the day.
    for _ <- 1..5, do: subscribe(%{email: address})

    :ok = ConfirmationThrottle.forget_cooldown(row.org_id, address)
    {:ok, _} = subscribe(%{email: address})

    assert [_, _] = queued_mails(address)
  end
end
