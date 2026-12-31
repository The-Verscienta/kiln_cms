defmodule KilnCMS.SessionFixtures do
  @moduledoc """
  A fresh confirmed user with a real stored session token for console tests.
  Use the password strategy itself in tests of sign-in and its side effects.
  """

  alias KilnCMS.Accounts.User
  alias KilnCMS.TwoFactorFixtures

  def authed_user(role, attrs \\ %{}) do
    user =
      Ash.Seed.seed!(
        User,
        Map.merge(
          %{
            email: "session-#{System.unique_integer([:positive])}@example.com",
            hashed_password: Bcrypt.hash_pwd_salt(TwoFactorFixtures.password()),
            confirmed_at: DateTime.utc_now(),
            role: role
          },
          attrs
        )
      )

    {user, _token} = TwoFactorFixtures.with_first_factor_token(user)
    user
  end
end
