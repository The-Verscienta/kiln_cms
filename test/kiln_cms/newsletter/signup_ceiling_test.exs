defmodule KilnCMS.Newsletter.SignupCeilingTest do
  @moduledoc """
  The hourly ceilings on newsletter confirmation mail
  (`KilnCMS.Mail.AnonymousCeiling`, purpose `:newsletter`), as `:subscribe`
  charges them (`KilnCMS.Newsletter.Changes.ThrottleConfirmation`).

  The per-address budget is `KilnCMS.Newsletter.ConfirmationThrottleTest`; the
  pages a visitor sees in every ceiling state are
  `KilnCMSWeb.EnumerationNewsletterCeilingTest`.

  Not `async: true`: the ceilings are switched on through application config,
  and the instance-wide window is one counter row.
  """
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.AnonymousCeilingFixtures
  alias KilnCMS.Mail.AnonymousCeiling
  alias KilnCMS.Mail.DeliveryWorker
  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.ConfirmationThrottle

  # Each withheld mail logs (at most once a minute); not what is asserted here.
  @moduletag :capture_log

  defp email_for(name), do: "ceiling-#{name}-#{System.unique_integer([:positive])}@example.com"

  defp subscribe(attrs, opts \\ []),
    do: Newsletter.subscribe(attrs, Keyword.put(opts, :authorize?, false))

  defp queued_mails(address) do
    Enum.filter(all_enqueued(worker: DeliveryWorker), &match?([_name, ^address], &1.args["to"]))
  end

  defp site_count(org_id) do
    %{site: bucket, window: window} = AnonymousCeiling.buckets(:newsletter)
    ThrottleStore.peek(bucket, org_id, window)
  end

  defp clear_site_ceiling(org_id) do
    %{site: bucket} = AnonymousCeiling.buckets(:newsletter)
    ThrottleStore.forget(bucket, org_id)
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ceiling-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  test "past the site's ceiling, sign-ups succeed and their mail is withheld" do
    AnonymousCeilingFixtures.enable!(site_hourly: 3)
    addresses = for i <- 1..5, do: email_for("site-#{i}")

    for address <- addresses do
      assert {:ok, %{status: :pending}} = subscribe(%{email: address})
    end

    mailed = Enum.filter(addresses, &(queued_mails(&1) != []))
    assert mailed == Enum.take(addresses, 3)
  end

  test "one site's full ceiling leaves another site's sign-ups alone" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1)
    other = KilnCMS.OrgFixtures.org("ceiling-other")
    [first, second, third] = for i <- 1..3, do: email_for("other-#{i}")

    {:ok, _} = subscribe(%{email: first})
    {:ok, _} = subscribe(%{email: second})
    {:ok, _} = subscribe(%{email: third}, tenant: other.id)

    assert [_] = queued_mails(first)
    assert [] = queued_mails(second)
    assert [_] = queued_mails(third)
  end

  test "the instance ceiling caps every site together, and hands the refused site's unit back" do
    AnonymousCeilingFixtures.enable!(site_hourly: 10, instance_hourly: 3)
    default = KilnCMS.Accounts.default_org_id()
    other = KilnCMS.OrgFixtures.org("ceiling-instance")
    addresses = for i <- 1..4, do: email_for("instance-#{i}")

    {here, there} = Enum.split(addresses, 2)
    for address <- here, do: {:ok, _} = subscribe(%{email: address})
    for address <- there, do: {:ok, _} = subscribe(%{email: address}, tenant: other.id)

    assert Enum.count(addresses, &(queued_mails(&1) != [])) == 3
    assert site_count(default) == 2
    assert site_count(other.id) == 1
  end

  test "repeat sign-ups for one address are one mail, and spend the ceiling once" do
    AnonymousCeilingFixtures.enable!()
    address = email_for("repeat")

    for _ <- 1..50, do: {:ok, _} = subscribe(%{email: address})

    assert [_one] = queued_mails(address)
    assert site_count(KilnCMS.Accounts.default_org_id()) == 1
  end

  test "a withheld sign-up's address budget is handed back, and the owner's later sign-up mails the same link" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1)
    org_id = KilnCMS.Accounts.default_org_id()
    {:ok, _} = subscribe(%{email: email_for("filler")})

    address = email_for("owner")
    {:ok, withheld} = subscribe(%{email: address})
    assert [] = queued_mails(address)

    %{short: {short, short_window}, day: {day, day_window}, instance: {instance, instance_window}} =
      ConfirmationThrottle.buckets()

    key = ConfirmationThrottle.key(org_id, address)
    assert ThrottleStore.peek(short, key, short_window) == 0
    assert ThrottleStore.peek(day, key, day_window) == 0

    assert ThrottleStore.peek(
             instance,
             ConfirmationThrottle.instance_key(address),
             instance_window
           ) == 0

    # The hour turns; the owner signs up again, inside what would have been
    # the address's ten-minute cooldown.
    :ok = clear_site_ceiling(org_id)
    {:ok, again} = subscribe(%{email: address})

    assert again.id == withheld.id
    assert [job] = queued_mails(address)
    email = KilnCMS.Mail.from_args(job.args)
    assert email.html_body =~ "/newsletter/confirm/#{withheld.confirm_token}"

    subscriber =
      Newsletter.subscriber_by_confirm_token!(withheld.confirm_token, authorize?: false)

    assert {:ok, %{status: :confirmed}} =
             Newsletter.confirm_subscriber(subscriber, authorize?: false, tenant: org_id)
  end

  test "an admin's add is neither charged nor withheld" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1)
    org_id = KilnCMS.Accounts.default_org_id()
    {:ok, _} = subscribe(%{email: email_for("filler")})

    address = email_for("admin")
    {:ok, _} = Newsletter.subscribe(%{email: address}, actor: admin())

    assert [_] = queued_mails(address)
    assert site_count(org_id) == 1
  end

  test "a confirmed or unsubscribed address costs a unit like any other" do
    # Charged before the row is read, and never refunded by what it turns out
    # to be, so the charge says nothing about the address.
    AnonymousCeilingFixtures.enable!()
    org_id = KilnCMS.Accounts.default_org_id()

    confirmed = email_for("confirmed")
    unsubscribed = email_for("unsubscribed")
    {:ok, c} = subscribe(%{email: confirmed})
    {:ok, u} = subscribe(%{email: unsubscribed})
    {:ok, _} = Newsletter.confirm_subscriber(c, authorize?: false)
    {:ok, _} = Newsletter.unsubscribe_subscriber(u, authorize?: false)
    :ok = clear_site_ceiling(org_id)

    for address <- [confirmed, unsubscribed] do
      :ok = ConfirmationThrottle.forget_cooldown(org_id, address)
      {:ok, _} = subscribe(%{email: address})
    end

    assert site_count(org_id) == 2
    # Neither was mailed again.
    assert [_] = queued_mails(confirmed)
    assert [_] = queued_mails(unsubscribed)
  end

  test "an invalid address is refused before anything is charged" do
    AnonymousCeilingFixtures.enable!()

    assert {:error, _} = subscribe(%{email: "not-an-address"})
    assert site_count(KilnCMS.Accounts.default_org_id()) == 0
  end

  test "the editor form's keystroke validation charges nothing" do
    AnonymousCeilingFixtures.enable!()

    for _ <- 1..3 do
      KilnCMS.Newsletter.Subscriber
      |> AshPhoenix.Form.for_create(:subscribe,
        domain: Newsletter,
        authorize?: false,
        tenant: KilnCMS.Accounts.default_org_id()
      )
      |> AshPhoenix.Form.validate(%{"email" => email_for("keystroke")})
    end

    assert site_count(KilnCMS.Accounts.default_org_id()) == 0
  end
end
