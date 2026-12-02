defmodule KilnCMS.Accounts.TokenRowRuleTest do
  @moduledoc """
  A stored token is valid only while the store holds a row for it
  (`KilnCMS.Accounts.Token.Revoked`).

  Every token AshAuthentication mints is stored first (`store_all_tokens?`),
  so a JWT whose jti names no row was never issued by this database, or its
  row is gone. Either way the store cannot say it is unused, and the token is
  refused, for every token type that reaches `Jwt.verify/2`: sessions, bearer
  tokens, remember-me cookies, password-reset and magic links, and the
  sixty-second sign-in token. The healthy flows are pinned beside them, so a
  rule that refused too much fails here as well as one that refused too
  little.

  `async: false`: the concurrent cases share the sandbox with spawned
  processes.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias AshAuthentication.Jwt
  alias AshAuthentication.TokenResource.Actions, as: TokenActions
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo

  @moduletag :capture_log

  @password "password123456"
  @new_password "brand-new-password-789"

  defp account(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "rowrule-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        },
        attrs
      )
    )
  end

  defp password, do: AshAuthentication.Info.strategy!(User, :password)
  defp magic_link, do: AshAuthentication.Info.strategy!(User, :magic_link)
  defp confirmation, do: AshAuthentication.Info.strategy!(User, :confirm_new_user)

  defp jti(token) do
    {:ok, %{"jti" => jti}} = Jwt.peek(token)
    jti
  end

  defp purpose(token) do
    Repo.one(from(t in "tokens", where: t.jti == ^jti(token), select: t.purpose))
  end

  # A token with a valid signature and no row.
  defp drop_row!(token) do
    {1, _} = Repo.delete_all(from(t in "tokens", where: t.jti == ^jti(token)))
    :ok
  end

  defp set_purpose!(token, purpose) do
    {1, _} =
      Repo.update_all(from(t in "tokens", where: t.jti == ^jti(token)),
        set: [purpose: purpose]
      )

    :ok
  end

  defp session_token(user) do
    {:ok, token, _claims} = Jwt.token_for_user(user)
    token
  end

  defp reset(token) do
    AshAuthentication.Strategy.action(
      password(),
      :reset,
      %{
        "reset_token" => token,
        "password" => @new_password,
        "password_confirmation" => @new_password
      },
      []
    )
  end

  defp reset_token(user) do
    {:ok, token} = AshAuthentication.Strategy.Password.reset_token_for(password(), user)
    token
  end

  defp magic_token(user) do
    {:ok, token} = AshAuthentication.Strategy.MagicLink.request_token_for(magic_link(), user)
    token
  end

  defp magic_sign_in(token),
    do: AshAuthentication.Strategy.action(magic_link(), :sign_in, %{"token" => token}, [])

  # The sixty-second token the sign-in form hands to `:sign_in_with_token`.
  defp sign_in_token(user) do
    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        password(),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        context: %{token_type: :sign_in}
      )

    signed_in.__metadata__.token
  end

  defp token_sign_in(token),
    do:
      AshAuthentication.Strategy.action(password(), :sign_in_with_token, %{"token" => token}, [])

  defp confirmation_token(user) do
    {:ok, token} =
      AshAuthentication.AddOn.Confirmation.confirmation_token(
        confirmation(),
        Ash.Changeset.new(user),
        user
      )

    token
  end

  defp confirm(token) do
    AshAuthentication.Strategy.action(
      confirmation(),
      :confirm,
      %{"confirm" => token, "password" => @password},
      []
    )
  end

  defp signs_in_with_password?(user, pw) do
    match?(
      {:ok, _},
      AshAuthentication.Strategy.action(
        password(),
        :sign_in,
        %{"email" => to_string(user.email), "password" => pw},
        []
      )
    )
  end

  defp revoked?(token), do: TokenActions.token_revoked?(Token, token)

  # Two callers spending one link at once: exactly one may win.
  defp race(fun) do
    parent = self()

    1..2
    |> Enum.map(fn _ ->
      Task.async(fn ->
        Ecto.Adapters.SQL.Sandbox.allow(Repo, parent, self())
        fun.()
      end)
    end)
    |> Enum.map(&Task.await(&1, 15_000))
    |> Enum.count(&match?({:ok, _}, &1))
  end

  describe "the :revoked? action" do
    test "a token whose row is live, held or expired is not revoked" do
      token = session_token(account())
      refute revoked?(token)
      refute TokenActions.jti_revoked?(Token, jti(token))

      # Held for a second factor: the row exists, and the session checks
      # refuse it on its purpose, not here.
      set_purpose!(token, Token.second_factor_hold_purpose())
      refute revoked?(token)

      set_purpose!(token, Token.remember_me_purpose())
      refute revoked?(token)

      # The JWT's own `exp` is checked by Joken. A row may expire before its
      # JWT (a lapsed hold), and that is not a revocation.
      set_purpose!(token, "user")

      Repo.update_all(from(t in "tokens", where: t.jti == ^jti(token)),
        set: [expires_at: ~U[2000-01-01 00:00:00Z]]
      )

      refute revoked?(token)
    end

    test "a token with no row is revoked" do
      token = session_token(account())
      drop_row!(token)

      assert revoked?(token)
      assert TokenActions.jti_revoked?(Token, jti(token))
    end

    test "a revocation row, or only a pending sign-in record under the jti, is revoked" do
      token = session_token(account())
      set_purpose!(token, "revocation")
      assert revoked?(token)

      # A spent pending-sign-in blob is recorded under its own jti; it says
      # nothing about a JWT.
      set_purpose!(token, Token.pending_sign_in_purpose())
      assert revoked?(token)
    end

    test "an unknown jti is revoked" do
      assert TokenActions.jti_revoked?(Token, Ecto.UUID.generate())
    end

    test "blank or unreadable input is an error, which the library reads as revoked" do
      assert TokenActions.jti_revoked?(Token, "")
      assert revoked?("not a jwt")
      assert revoked?("stub.jwt.token")

      assert {:error, _} = run_revoked(%{"jti" => ""})
      assert {:error, _} = run_revoked(%{"token" => "stub.jwt.token"})
      assert {:error, _} = run_revoked(%{})
    end

    test "the jti wins when both arguments are given, as in the library" do
      live = session_token(account())
      gone = session_token(account())
      drop_row!(gone)

      assert {:ok, false} = run_revoked(%{"jti" => jti(live), "token" => gone})
      assert {:ok, true} = run_revoked(%{"jti" => jti(gone), "token" => live})
    end

    test "a read that fails is returned as an error, never as valid" do
      token = session_token(account())

      Repo.transaction(fn ->
        # Abort the transaction, so the lookup that follows cannot run.
        {:error, _} = Repo.query("SELECT 1/0")

        assert {:error, _} = run_revoked(%{"jti" => jti(token)})
        assert TokenActions.jti_revoked?(Token, jti(token))
        Repo.rollback(:done)
      end)

      refute revoked?(token)
    end

    test "is not callable without AshAuthentication's context" do
      token = session_token(account())

      assert {:error, %Ash.Error.Forbidden{}} =
               Token
               |> Ash.ActionInput.for_action(:revoked?, %{"jti" => jti(token)})
               |> Ash.run_action()
    end
  end

  describe "a session or bearer token" do
    test "verifies with its row, and not without it" do
      token = session_token(account())
      assert {:ok, _claims, User} = Jwt.verify(token, User)

      drop_row!(token)
      assert :error = Jwt.verify(token, User)
      assert KilnCMSWeb.BearerAuth.user_from_token(token) == :error
    end
  end

  describe "a password-reset link" do
    test "resets once with its row" do
      user = account()
      token = reset_token(user)

      assert {:ok, _} = reset(token)
      assert purpose(token) == "revocation"
      assert {:error, _} = reset(token)
      assert signs_in_with_password?(user, @new_password)
    end

    test "is refused with no row, and the password stays" do
      user = account()
      token = reset_token(user)
      drop_row!(token)

      assert {:error, _} = reset(token)
      # Refused before it is spent: no revocation row is written for it.
      assert purpose(token) == nil
      refute signs_in_with_password?(user, @new_password)
      assert signs_in_with_password?(user, @password)
    end

    test "two resets with one link at once: exactly one wins" do
      token = reset_token(account())
      assert race(fn -> reset(token) end) == 1
    end
  end

  describe "a magic link" do
    test "signs in once with its row" do
      token = magic_token(account())

      assert {:ok, %User{}} = magic_sign_in(token)
      assert {:error, _} = magic_sign_in(token)
    end

    test "is refused with no row" do
      token = magic_token(account())
      drop_row!(token)

      assert {:error, _} = magic_sign_in(token)
      assert purpose(token) == nil
    end

    test "two sign-ins with one link at once: exactly one wins" do
      token = magic_token(account())
      assert race(fn -> magic_sign_in(token) end) == 1
    end
  end

  describe "the sixty-second sign-in token" do
    test "signs in once with its row" do
      token = sign_in_token(account())

      assert {:ok, %User{}} = token_sign_in(token)
      assert {:error, _} = token_sign_in(token)
    end

    test "is refused with no row" do
      token = sign_in_token(account())
      drop_row!(token)

      assert {:error, _} = token_sign_in(token)
      assert purpose(token) == nil
    end

    test "two sign-ins with one token at once: exactly one wins" do
      token = sign_in_token(account())
      assert race(fn -> token_sign_in(token) end) == 1
    end
  end

  describe "a confirmation link" do
    test "confirms with its row, and not without it" do
      user = account(%{confirmed_at: nil})
      token = confirmation_token(user)
      drop_row!(token)
      assert {:error, _} = confirm(token)

      other = account(%{confirmed_at: nil})
      assert {:ok, %User{confirmed_at: %DateTime{}}} = confirm(confirmation_token(other))
    end

    test "two confirmations with one link at once: exactly one wins" do
      token = confirmation_token(account(%{confirmed_at: nil}))
      assert race(fn -> confirm(token) end) == 1
    end
  end

  describe "a remember-me token" do
    test "verifies with its row, and not without it" do
      user = account()

      {:ok, signed_in} =
        AshAuthentication.Strategy.action(
          password(),
          :sign_in,
          %{"email" => to_string(user.email), "password" => @password, "remember_me" => true},
          []
        )

      token = signed_in.__metadata__.remember_me.token
      assert purpose(token) == Token.remember_me_purpose()
      assert {:ok, _claims, User} = Jwt.verify(token, User)

      drop_row!(token)
      assert :error = Jwt.verify(token, User)
    end
  end

  defp run_revoked(args) do
    Token
    |> Ash.ActionInput.for_action(:revoked?, args)
    |> Ash.ActionInput.set_context(%{private: %{ash_authentication?: true}})
    |> Ash.run_action()
  end
end
