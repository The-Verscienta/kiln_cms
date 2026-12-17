defmodule KilnCMS.Accounts.KnownDeviceTest do
  @moduledoc """
  The known-device cookie's value (`KilnCMS.Accounts.KnownDevice`): what it
  vouches for, what makes it worthless, and that it costs the same for every
  address it does not name.
  """
  use KilnCMS.DataCase, async: true

  import Ecto.Query, only: [from: 2]
  import KilnCMS.EnumerationAssertions, only: [count_calls: 2]
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.KnownDevice
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo
  alias KilnCMS.TwoFactorFixtures

  @password "password123456"
  @secret String.duplicate("known-device-test-secret-", 4)
  @salt "kiln known device v1"

  defp user!(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "kd-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        },
        attrs
      )
    )
  end

  defp mint!(existing \\ nil, user, org_id) do
    {:ok, raw} = KnownDevice.mint(existing, user, org_id, @secret)
    raw
  end

  # An entry as `mint/4` builds it, for the cases `mint/4` will not produce.
  defp entry(user, org_id, opts \\ []) do
    {user.id, AccountThrottle.digest(to_string(user.email)), org_id,
     KnownDevice.stamp(KnownDevice.load_stamp(user.id), @secret),
     Keyword.get(opts, :iat, System.system_time(:second))}
  end

  defp encrypt(entries, opts \\ []) do
    Plug.Crypto.encrypt(
      Keyword.get(opts, :secret, @secret),
      Keyword.get(opts, :salt, @salt),
      entries,
      Keyword.take(opts, [:signed_at, :max_age])
    )
  end

  setup do
    %{org: Accounts.default_org_id()}
  end

  describe "mint/4 and vouches?/4" do
    test "a cookie vouches for the account it was minted for, on its site", %{org: org} do
      user = user!()
      raw = mint!(user, org)

      assert KnownDevice.vouches?(raw, user.email, org, @secret)
      assert KnownDevice.vouches?(raw, to_string(user.email), org, @secret)
    end

    test "the address is matched the way the sign-in limits key it", %{org: org} do
      user = user!(%{email: "bob-#{System.unique_integer([:positive])}@example.com"})
      raw = mint!(user, org)
      typed = "  " <> String.capitalize(to_string(user.email)) <> " "

      assert typed != to_string(user.email)
      assert KnownDevice.vouches?(raw, typed, org, @secret)
    end

    test "another account's address, a missing one and no address are not vouched for", %{
      org: org
    } do
      a = user!()
      b = user!()
      raw = mint!(a, org)

      refute KnownDevice.vouches?(raw, b.email, org, @secret)
      refute KnownDevice.vouches?(raw, "nobody-#{a.id}@example.com", org, @secret)
      refute KnownDevice.vouches?(raw, nil, org, @secret)
    end

    test "no cookie, an empty one and garbage vouch for nothing", %{org: org} do
      user = user!()

      for raw <- [nil, "", "not a cookie", 42] do
        refute KnownDevice.vouches?(raw, user.email, org, @secret)
        refute KnownDevice.entries?(raw, org, @secret)
      end
    end

    test "keeps three accounts, most recent first", %{org: org} do
      [a, b, c, d] = for _ <- 1..4, do: user!()

      raw = a |> mint!(org) |> mint!(b, org) |> mint!(c, org)
      assert Enum.all?([a, b, c], &KnownDevice.vouches?(raw, &1.email, org, @secret))

      # Signing in as `a` again moves it to the front, so `b` is now the
      # oldest, and the fourth account pushes `b` out.
      raw = raw |> mint!(a, org) |> mint!(d, org)

      assert Enum.all?([a, c, d], &KnownDevice.vouches?(raw, &1.email, org, @secret))
      refute KnownDevice.vouches?(raw, b.email, org, @secret)
    end

    test "signing in again replaces the account's entry rather than adding one", %{org: org} do
      [a, b, c] = for _ <- 1..3, do: user!()

      raw = a |> mint!(org) |> mint!(b, org) |> mint!(c, org) |> mint!(c, org) |> mint!(c, org)

      assert Enum.all?([a, b, c], &KnownDevice.vouches?(raw, &1.email, org, @secret))
    end

    test "an account that cannot be read mints nothing", %{org: org} do
      assert KnownDevice.mint(nil, %{id: Ecto.UUID.generate()}, org, @secret) == :error
    end
  end

  describe "a cookie is worthless when" do
    test "it was altered", %{org: org} do
      user = user!()
      raw = mint!(user, org)
      <<head::binary-size(20), byte, rest::binary>> = raw
      tampered = <<head::binary, Bitwise.bxor(byte, 1), rest::binary>>

      refute KnownDevice.vouches?(tampered, user.email, org, @secret)
      refute KnownDevice.vouches?(raw <> "x", user.email, org, @secret)
    end

    test "it was encrypted under another salt or another secret_key_base", %{org: org} do
      user = user!()
      entries = [entry(user, org)]

      assert KnownDevice.vouches?(encrypt(entries), user.email, org, @secret)
      refute KnownDevice.vouches?(encrypt(entries, salt: "other"), user.email, org, @secret)

      refute KnownDevice.vouches?(
               encrypt(entries, secret: String.reverse(@secret)),
               user.email,
               org,
               @secret
             )
    end

    test "the cookie, or the entry in it, is older than 90 days", %{org: org} do
      user = user!()
      old = System.system_time(:second) - KnownDevice.max_age() - 60

      assert KnownDevice.max_age() == 90 * 24 * 60 * 60

      refute KnownDevice.vouches?(
               encrypt([entry(user, org)], signed_at: old, max_age: KnownDevice.max_age()),
               user.email,
               org,
               @secret
             )

      refute KnownDevice.vouches?(
               encrypt([entry(user, org, iat: old)]),
               user.email,
               org,
               @secret
             )

      refute KnownDevice.entries?(encrypt([entry(user, org, iat: old)]), org, @secret)
    end

    test "it is checked on another site", %{org: main} do
      user = user!()
      site = org("kd-site")
      from_main = mint!(user, main)
      from_site = mint!(user, site.id)

      assert KnownDevice.vouches?(from_site, user.email, site.id, @secret)
      refute KnownDevice.vouches?(from_main, user.email, site.id, @secret)
      refute KnownDevice.vouches?(from_site, user.email, main, @secret)
      refute KnownDevice.vouches?(from_main, user.email, nil, @secret)
    end

    test "the password changed", %{org: org} do
      user = user!()
      raw = mint!(user, org)

      assert {:ok, _} =
               Accounts.change_password(
                 user,
                 %{
                   current_password: @password,
                   password: "a-new-password-4711",
                   password_confirmation: "a-new-password-4711"
                 },
                 actor: user
               )

      refute KnownDevice.vouches?(raw, user.email, org, @secret)
    end

    test "the password hash was replaced, as a reset does", %{org: org} do
      user = user!()
      raw = mint!(user, org)

      set!(user, hashed_password: Bcrypt.hash_pwd_salt("a-reset-password-4711"))

      refute KnownDevice.vouches?(raw, user.email, org, @secret)
    end

    test "the authenticator app was removed", %{org: org} do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      raw = mint!(user, org)
      assert KnownDevice.vouches?(raw, user.email, org, @secret)

      assert {:ok, _} =
               Accounts.disable_totp(user, %{code: TwoFactorFixtures.current_code(secret)},
                 actor: user
               )

      refute KnownDevice.vouches?(raw, user.email, org, @secret)
    end

    test "an authenticator app was enrolled", %{org: org} do
      user = user!()
      raw = mint!(user, org)

      {:ok, user} = Accounts.setup_totp(user, %{}, actor: user)

      {:ok, _} =
        Accounts.confirm_totp(user, %{code: TwoFactorFixtures.current_code(user)}, actor: user)

      refute KnownDevice.vouches?(raw, user.email, org, @secret)
    end

    test "the account was erased", %{org: org} do
      admin = user!(%{role: :admin})
      user = user!()
      raw = mint!(user, org)

      assert {:ok, _} = Accounts.anonymize_user(user, actor: admin)

      refute KnownDevice.vouches?(raw, user.email, org, @secret)
    end

    test "the account's address changed", %{org: org} do
      user = user!()
      raw = mint!(user, org)

      set!(user, email: "moved-#{System.unique_integer([:positive])}@example.com")

      refute KnownDevice.vouches?(raw, user.email, org, @secret)
    end

    test "an address that changed hands is not vouched for under the old account", %{org: org} do
      first = user!()
      raw = mint!(first, org)
      address = to_string(first.email)

      set!(first, email: "moved-#{System.unique_integer([:positive])}@example.com")
      _second = user!(%{email: address})

      refute KnownDevice.vouches?(raw, address, org, @secret)
    end

    test "the account is gone", %{org: org} do
      ghost = %{id: Ecto.UUID.generate(), email: "ghost@example.com"}

      entries = [
        {ghost.id, AccountThrottle.digest(ghost.email), org, :crypto.strong_rand_bytes(16),
         System.system_time(:second)}
      ]

      refute KnownDevice.vouches?(encrypt(entries), ghost.email, org, @secret)
    end
  end

  describe "entries?/3" do
    test "any current entry for the site, whatever its account", %{org: org} do
      raw = mint!(user!(), org)

      assert KnownDevice.entries?(raw, org, @secret)
      refute KnownDevice.entries?(raw, org("kd-other").id, @secret)
      refute KnownDevice.entries?(raw, nil, @secret)
    end
  end

  describe "the stamp read" do
    test "admits only the known-device system actor" do
      user = user!()

      assert {:ok, %User{id: id}} =
               Accounts.known_device_stamp(user.id,
                 actor: KilnCMS.SystemActor.new(:known_device)
               )

      assert id == user.id

      for actor <- [nil, user, KilnCMS.SystemActor.new(:accounts)] do
        refute match?(
                 {:ok, %User{}},
                 Accounts.known_device_stamp(user.id, actor: actor)
               ),
               "#{inspect(actor)} read the stamp columns"
      end
    end

    test "a missing account reads as nil" do
      assert {:ok, nil} =
               Accounts.known_device_stamp(Ecto.UUID.generate(),
                 actor: KilnCMS.SystemActor.new(:known_device)
               )
    end
  end

  describe "the same work for every address the cookie does not name" do
    @traced [{Plug.Crypto, :decrypt, 4}, {KnownDevice, :load_stamp, 1}]

    test "a cookie for one account, with another known or unknown address", %{org: org} do
      a = user!()
      b = user!()
      raw = mint!(a, org)
      unknown = "nobody-#{System.unique_integer([:positive])}@example.com"

      {known_answer, known_calls} =
        count_calls(fn -> KnownDevice.vouches?(raw, b.email, org, @secret) end, @traced)

      {unknown_answer, unknown_calls} =
        count_calls(fn -> KnownDevice.vouches?(raw, unknown, org, @secret) end, @traced)

      {none_answer, none_calls} =
        count_calls(fn -> KnownDevice.vouches?(nil, b.email, org, @secret) end, @traced)

      assert known_answer == unknown_answer
      assert known_answer == none_answer
      assert known_calls == unknown_calls
      assert known_calls == none_calls
      assert known_calls == %{{Plug.Crypto, :decrypt, 4} => 1, {KnownDevice, :load_stamp, 1} => 0}

      # The tracing sees the read when there is one to see.
      {true, own_calls} =
        count_calls(fn -> KnownDevice.vouches?(raw, a.email, org, @secret) end, @traced)

      assert own_calls == %{{Plug.Crypto, :decrypt, 4} => 1, {KnownDevice, :load_stamp, 1} => 1}
    end
  end

  defp set!(user, fields) do
    {1, _} =
      Repo.update_all(
        from(u in "users", where: u.id == type(^user.id, Ecto.UUID)),
        set: fields
      )

    :ok
  end
end
