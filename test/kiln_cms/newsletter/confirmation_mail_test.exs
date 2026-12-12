defmodule KilnCMS.Newsletter.ConfirmationMailTest do
  @moduledoc """
  Double opt-in actually opting in (issue #586).

  Before this, `:subscribe` minted a `confirm_token` that nothing ever sent, so
  no subscriber could reach `:confirmed` except by admin fiat — and a paying
  member linked as `:pending` by `TierSync` was stuck there forever.
  """
  use KilnCMS.DataCase, async: false

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Mail.DeliveryWorker
  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.ConfirmationThrottle

  defp email_for(name), do: "confirm-#{name}-#{System.unique_integer([:positive])}@example.com"

  defp subscribe(attrs), do: Newsletter.subscribe(attrs, authorize?: false)

  # Every queued mail job addressed to this recipient (the shared oban_jobs table
  # is why the unique address, not the count, is the scope).
  defp queued_mails(address) do
    Enum.filter(all_enqueued(worker: DeliveryWorker), &match?([_name, ^address], &1.args["to"]))
  end

  defp queued_mail(address), do: List.first(queued_mails(address))

  describe "the confirmation email" do
    test "a new subscriber is mailed a link carrying their confirm token" do
      address = email_for("new")

      assert {:ok, subscriber} = subscribe(%{email: address})
      assert subscriber.status == :pending

      job = queued_mail(address)
      assert job, "subscribing must queue a confirmation email"
      # The link travels sealed (#1843): never in the job's args in the clear.
      refute inspect(job.args) =~ subscriber.confirm_token
      email = KilnCMS.Mail.from_args(job.args)
      assert email.subject =~ "Confirm"
      assert email.html_body =~ "/newsletter/confirm/#{subscriber.confirm_token}"
    end

    test "the subject names the site from its own branding (#2823)" do
      # The branding read runs in `:subscribe`'s transaction. Its cache miss
      # used to go to the Cachex courier, which queued on the connection this
      # transaction holds until the sandbox dropped it, so the mail carried the
      # fallback name after a one-second stall. A fresh org keeps the read off
      # the default org's shared cache entry.
      site = KilnCMS.OrgFixtures.org("confirm-brand")
      site_name = "Brand #{System.unique_integer([:positive])}"
      admin = user(:admin)
      KilnCMS.CMS.save_site_branding!(%{site_name: site_name}, actor: admin, tenant: site)
      address = email_for("branded")

      assert {:ok, _subscriber} =
               Newsletter.subscribe(%{email: address}, authorize?: false, tenant: site.id)

      email = KilnCMS.Mail.from_args(queued_mail(address).args)
      assert email.subject == "Confirm your subscription to #{site_name}"
    end

    test "the mailed token is the PERSISTED one, so the link actually resolves" do
      # The regression this guards: `:subscribe` upserts with
      # `upsert_fields [:name]`, so the freshly generated token in the changeset
      # is discarded on conflict. Mailing that token instead of the stored one
      # would produce a confirmation link that always says "not recognized".
      address = email_for("upsert")
      {:ok, first} = subscribe(%{email: address, name: "First"})

      # A re-sign-up while still pending resends — people lose the first email
      # — once the per-address cooldown (#2500) has passed.
      :ok = ConfirmationThrottle.forget_cooldown(first.org_id, address)
      {:ok, second} = subscribe(%{email: address, name: "Second"})

      assert second.id == first.id
      assert second.confirm_token == first.confirm_token
      assert second.name == "Second"

      assert [_one, _two] = queued_mails(address)

      # And the token in every one of those mails resolves to a real row.
      assert %{id: id} =
               Newsletter.subscriber_by_confirm_token!(second.confirm_token, authorize?: false)

      assert id == first.id
    end

    test "an already-confirmed subscriber is not re-mailed" do
      # Otherwise the anonymous endpoint becomes a way to mail any address that
      # subscribes to this site, on demand.
      address = email_for("confirmed")
      {:ok, subscriber} = subscribe(%{email: address})
      {:ok, _} = Newsletter.confirm_subscriber(subscriber, authorize?: false)
      assert [_the_original] = queued_mails(address)

      assert {:ok, %{status: :confirmed}} = subscribe(%{email: address})

      assert [_the_original] = queued_mails(address)
    end

    test "an unsubscribed subscriber is neither resurrected nor mailed" do
      # An opt-out is honoured indefinitely; handing back a re-opt-in link on
      # someone else's form submission would undo that.
      address = email_for("unsubscribed")
      {:ok, subscriber} = subscribe(%{email: address})
      {:ok, _} = Newsletter.unsubscribe_subscriber(subscriber, authorize?: false)
      assert [_the_original] = queued_mails(address)

      assert {:ok, %{status: :unsubscribed}} = subscribe(%{email: address})

      assert [_the_original] = queued_mails(address)
    end

    test "linking a paying member does not mail an opt-in prompt" do
      # A purchase is not a request for marketing email. `/account` is where a
      # member turns the newsletter on.
      address = email_for("member")
      user_id = Ash.UUID.generate()

      assert {:ok, %{status: :pending}} =
               Newsletter.link_member_subscriber(user_id, %{email: address}, authorize?: false)

      assert queued_mails(address) == []
    end

    test "the mailed link ends at a route that confirms the subscriber" do
      # End to end through the token, so the URL shape can't drift from the route.
      address = email_for("roundtrip")
      {:ok, subscriber} = subscribe(%{email: address})

      "/newsletter/confirm/" <> token =
        Regex.run(
          ~r{/newsletter/confirm/[^"]+},
          KilnCMS.Mail.from_args(queued_mail(address).args).html_body
        )
        |> hd()

      {:ok, found} = Newsletter.subscriber_by_confirm_token(token, authorize?: false)
      {:ok, confirmed} = Newsletter.confirm_subscriber(found, authorize?: false)

      assert confirmed.id == subscriber.id
      assert confirmed.status == :confirmed
    end
  end

  describe "the confirmation email's language (#2597)" do
    # `:subscribe` runs in the sign-up's request, whose Gettext locale is the
    # page's. The mail is built there, so it is in that language.
    setup do
      on_exit(fn -> Gettext.put_locale(KilnCMSWeb.Gettext, "en") end)
    end

    defp mail_in(locale, name) do
      Gettext.put_locale(KilnCMSWeb.Gettext, locale)
      address = email_for(name)
      {:ok, subscriber} = subscribe(%{email: address})
      {subscriber, KilnCMS.Mail.from_args(queued_mail(address).args)}
    end

    test "a French sign-up is mailed in French, linking a French page" do
      {subscriber, email} = mail_in("fr", "fr")

      assert email.subject =~ "Confirmez votre abonnement à "
      assert email.html_body =~ ~s(lang="fr")
      assert email.html_body =~ "Confirmez cette adresse"
      refute email.html_body =~ "Confirm this address"
      assert email.html_body =~ "/fr/newsletter/confirm/#{subscriber.confirm_token}"
    end

    test "a Spanish sign-up is mailed in Spanish, linking a Spanish page" do
      {subscriber, email} = mail_in("es", "es")

      assert email.subject =~ "Confirma tu suscripción a "
      assert email.html_body =~ ~s(lang="es")
      assert email.html_body =~ "Confirma esta dirección"
      refute email.html_body =~ "Confirm this address"
      assert email.html_body =~ "/es/newsletter/confirm/#{subscriber.confirm_token}"
    end

    test "a locale the site does not serve is mailed in the default" do
      {subscriber, email} = mail_in("de", "de")

      assert email.subject =~ "Confirm your subscription to "
      assert email.html_body =~ ~s(lang="en")
      assert email.html_body =~ "/en/newsletter/confirm/#{subscriber.confirm_token}"
    end

    test "the site's name is escaped inside a translated sentence" do
      site = KilnCMS.OrgFixtures.org("confirm-escape")

      KilnCMS.CMS.save_site_branding!(%{site_name: "<b>Bold</b> & Co"},
        actor: user(:admin),
        tenant: site
      )

      Gettext.put_locale(KilnCMSWeb.Gettext, "fr")
      address = email_for("escape")

      assert {:ok, _} =
               Newsletter.subscribe(%{email: address}, authorize?: false, tenant: site.id)

      email = KilnCMS.Mail.from_args(queued_mail(address).args)
      assert email.html_body =~ "&lt;b&gt;Bold&lt;/b&gt; &amp; Co"
      refute email.html_body =~ "<b>Bold</b>"
    end
  end

  describe "self-service consent policy" do
    # `/account` calls `:for_user`, `:resubscribe` and `:unsubscribe` with the
    # member as actor. As plain policies those self-grants were AND-narrowed to
    # nothing by the blanket admin policy, so the card looked empty and every
    # button came back Forbidden. They are a bypass now — these tests pin both
    # halves of that: the member gets in, and nobody gets in on anyone else.
    defp user(role \\ :viewer) do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "consent-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: role
      })
    end

    defp linked(user) do
      Newsletter.link_member_subscriber!(user.id, %{email: to_string(user.email)},
        authorize?: false
      )
    end

    test "a member reads and updates their own row" do
      user = user()
      subscriber = linked(user)

      assert {:ok, [found]} = Newsletter.subscribers_for_user(user.id, actor: user)
      assert found.id == subscriber.id

      assert {:ok, %{status: :confirmed}} =
               Newsletter.resubscribe_subscriber(subscriber,
                 actor: user,
                 tenant: subscriber.org_id
               )

      assert {:ok, %{status: :unsubscribed}} =
               Newsletter.unsubscribe_subscriber(subscriber,
                 actor: user,
                 tenant: subscriber.org_id
               )
    end

    test "a member cannot touch another member's row" do
      stranger = linked(user())
      intruder = user()

      assert {:error, %Ash.Error.Forbidden{}} =
               Newsletter.resubscribe_subscriber(stranger,
                 actor: intruder,
                 tenant: stranger.org_id
               )

      assert {:ok, []} = Newsletter.subscribers_for_user(stranger.user_id, actor: intruder)
    end

    test "an UNLINKED row is not reachable by an actor-less caller" do
      # The bypass expression reduces to `user_id == nil` without its nil guard,
      # which would match every hand-added subscriber on the site.
      {:ok, orphan} = subscribe(%{email: email_for("orphan")})
      assert orphan.user_id == nil

      assert {:error, %Ash.Error.Forbidden{}} =
               Newsletter.unsubscribe_subscriber(orphan, actor: nil, tenant: orphan.org_id)
    end

    test "an admin still reaches the consent writes through the blanket policy" do
      # A failing bypass falls through to the remaining policies, so admin
      # management of anyone's subscription is unaffected.
      admin = user(:admin)
      subscriber = linked(user())

      assert {:ok, %{status: :unsubscribed}} =
               Newsletter.unsubscribe_subscriber(subscriber,
                 actor: admin,
                 tenant: subscriber.org_id
               )

      # ...but not the member's cross-org lookup (#2991): it ignores the
      # tenant, so the admin grant would reach every site's rows.
      assert {:ok, []} = Newsletter.subscribers_for_user(subscriber.user_id, actor: admin)
    end
  end

  describe "address validation" do
    test "a malformed address is a changeset error, not a raised ArgumentError" do
      # `Mail.enqueue!/1` raises on a bad recipient; without the validation that
      # raise escapes the anonymous POST as a 500.
      for bad <- ["no-at-sign", "@example.com", "someone@", "a b@example.com", ""] do
        assert {:error, %Ash.Error.Invalid{} = error} = subscribe(%{email: bad})

        assert Enum.any?(error.errors, &(Map.get(&1, :field) == :email)),
               "expected an :email error for #{inspect(bad)}, got #{inspect(error.errors)}"
      end
    end

    test "an ordinary address still passes" do
      assert {:ok, _} = subscribe(%{email: email_for("ok")})
    end
  end
end
