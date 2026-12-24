defmodule KilnCMS.Push.PayloadTest do
  @moduledoc """
  What a push says on the wire (#3825). The worker tests decrypt the body that
  was really posted, as the browser would, rather than trusting the module.

  Not async: the mode is application config.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Crypto.TLS
  alias KilnCMS.Push
  alias KilnCMS.Push.Payload
  alias KilnCMS.Push.Vapid
  alias KilnCMS.Push.Worker

  setup do
    push = Application.get_env(:kiln_cms, Push, [])
    tls = Application.get_env(:kiln_cms, TLS, [])
    {public, private} = Vapid.generate()

    put_push(
      vapid_public_key: public,
      vapid_private_key: private,
      vapid_subject: "mailto:ops@example.com"
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, Push, push)
      Application.put_env(:kiln_cms, TLS, tls)
    end)

    {browser_public, browser_private} = :crypto.generate_key(:ecdh, :prime256v1)
    auth = :crypto.strong_rand_bytes(16)
    user = user(:admin)

    {:ok, subscription} =
      Push.subscribe(
        %{
          "endpoint" => "https://push.example.com/x/#{System.unique_integer([:positive])}",
          "p256dh" => Base.url_encode64(browser_public, padding: false),
          "auth" => Base.url_encode64(auth, padding: false)
        },
        user,
        nil
      )

    test_pid = self()

    Req.Test.stub(Push, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:body, body})
      Plug.Conn.send_resp(conn, 201, "")
    end)

    browser = %{public: browser_public, private: browser_private, auth: auth}
    %{browser: browser, subscription: subscription}
  end

  defp put_push(opts) do
    config = Application.get_env(:kiln_cms, Push, [])
    Application.put_env(:kiln_cms, Push, Keyword.merge(config, opts))
  end

  defp put_profile(profile), do: Application.put_env(:kiln_cms, TLS, profile: profile)

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "payload-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # Sends one push and returns `{wire body, what the browser reads}`.
  defp send_push(%{browser: browser, subscription: subscription}, payload) do
    args = %{"subscription_id" => subscription.id, "payload" => payload}
    assert :ok = Worker.perform(%Oban.Job{args: args})
    assert_received {:body, body}
    {body, body |> decrypt(browser) |> Jason.decode!()}
  end

  # RFC 8291 from the browser's side.
  defp decrypt(body, browser) do
    <<salt::binary-16, _size::32, 65, sender::binary-65, sealed::binary>> = body
    length = byte_size(sealed) - 16
    <<ciphertext::binary-size(^length), tag::binary-16>> = sealed

    shared = :crypto.compute_key(:ecdh, sender, browser.private, :prime256v1)
    info = <<"WebPush: info", 0, browser.public::binary, sender::binary>>
    secret = hkdf(browser.auth, shared, info, 32)
    key = hkdf(salt, secret, <<"Content-Encoding: aes128gcm", 0>>, 16)
    nonce = hkdf(salt, secret, <<"Content-Encoding: nonce", 0>>, 12)

    padded = :crypto.crypto_one_time_aead(:aes_128_gcm, key, nonce, ciphertext, "", tag, false)
    binary_part(padded, 0, byte_size(padded) - 1)
  end

  defp hkdf(salt, input, info, length) do
    prk = :crypto.mac(:hmac, :sha256, salt, input)
    :hmac |> :crypto.mac(:sha256, prk, <<info::binary, 1>>) |> binary_part(0, length)
  end

  @review %{
    "title" => "Review requested",
    "body" => "Waiting for review: one hiv_intake.",
    "tag" => "kiln-review",
    "url" => "/editor?status=in_review",
    "icon" => "/uploads/clinic.png"
  }
  @published %{
    "title" => "Published",
    "body" => "Your page is now live.",
    "tag" => "kiln-published",
    "url" => "/editor"
  }

  describe "mode/1" do
    test "unset, the crypto profile decides" do
      assert Payload.mode(:pq_preferred) == :full
      assert Payload.mode(:pq_required) == :minimal

      put_profile(:pq_required)
      assert Payload.mode() == :minimal
    end

    test "a setting wins over the profile, either way" do
      put_push(payload: :full)
      assert Payload.mode(:pq_required) == :full

      put_push(payload: :minimal)
      assert Payload.mode(:pq_preferred) == :minimal
    end

    test "a configured value that is no mode is minimal" do
      put_push(payload: "full")
      assert Payload.mode(:pq_preferred) == :minimal
    end
  end

  describe "a push on the wire" do
    test "full: the payload as it was queued", context do
      assert {_body, @review} = send_push(context, @review)
    end

    test "minimal: the same payload and the same length for every event", context do
      put_push(payload: :minimal)

      {review, review_read} = send_push(context, @review)
      {published, published_read} = send_push(context, @published)

      assert review_read == published_read
      assert byte_size(review) == byte_size(published)

      assert review_read == %{
               "title" => "New notification",
               "body" => "Open Kiln to see it.",
               "tag" => "kiln",
               "renotify" => true,
               "url" => "/editor/inbox"
             }
    end

    test "a push queued before the change follows it", context do
      args = %{"subscription_id" => context.subscription.id, "payload" => @review}
      job = Oban.insert!(Worker.new(args))

      put_profile(:pq_required)
      assert :ok = Worker.perform(job)

      assert_received {:body, body}
      assert body |> decrypt(context.browser) |> Jason.decode!() == Payload.minimal()
    end

    test "a real review request says nothing about itself", context do
      put_push(payload: :minimal)
      author = user(:editor)
      slug = "payload-#{System.unique_integer([:positive])}"
      page = CMS.create_page!(%{title: "Unpublished headline", slug: slug}, actor: author)
      CMS.submit_page_for_review!(page, %{}, actor: author)

      [job] =
        Oban.Job
        |> KilnCMS.Repo.all()
        |> Enum.filter(&(&1.args["subscription_id"] == context.subscription.id))

      assert :ok = Worker.perform(job)
      assert_received {:body, body}
      assert body |> decrypt(context.browser) |> Jason.decode!() == Payload.minimal()
    end

    test "minimal text is in the installation's language, not the sender's" do
      english = Payload.minimal()

      Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
        assert Payload.minimal() == english
        # The process's own language is left as it was.
        assert Gettext.get_locale(KilnCMSWeb.Gettext) == "fr"
      end)
    end
  end
end
