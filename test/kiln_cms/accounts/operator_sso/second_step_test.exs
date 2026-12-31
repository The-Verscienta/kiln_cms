defmodule KilnCMS.Accounts.OperatorSso.SecondStepTest do
  @moduledoc """
  `OIDC_MFA_MAX_AGE` and the claims behind it (ADR 0125): how the variable is
  read, and when `KilnCMS.Accounts.OperatorSso.second_step/3` lets the
  provider's second step stand in for Kiln's. The sign-ins themselves are in
  `KilnCMSWeb.OperatorSsoSecondStepTest`.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Accounts.OperatorSso

  @now ~U[2026-12-31 12:00:00Z]
  @on [enabled: true, mfa_max_age: 43_200]

  defp token(claims, header \\ %{"alg" => "RS256"}) do
    [header, claims]
    |> Enum.map(&(&1 |> Jason.encode!() |> Base.url_encode64(padding: false)))
    |> Enum.join(".")
    |> Kernel.<>(".c2lnbmF0dXJl")
  end

  defp at(seconds_ago), do: DateTime.to_unix(@now) - seconds_ago

  defp step(claims, config \\ @on),
    do: OperatorSso.second_step(%{"id_token" => token(claims)}, @now, config)

  describe "OIDC_MFA_MAX_AGE" do
    test "unset or blank is off" do
      assert OperatorSso.env_mfa_max_age!(nil) == nil
      assert OperatorSso.env_mfa_max_age!("") == nil
      assert OperatorSso.env_mfa_max_age!("   ") == nil
    end

    test "whole seconds from 1 to a day" do
      assert OperatorSso.env_mfa_max_age!("43200") == 43_200
      assert OperatorSso.env_mfa_max_age!(" 43200\n") == 43_200
      assert OperatorSso.env_mfa_max_age!("1") == 1
      assert OperatorSso.env_mfa_max_age!("86400") == 86_400
    end

    test "anything else stops the boot, naming the variable" do
      for value <- ~w(0 -60 86401 12h 43200s 1.5 1e4 0x10 twelve) do
        assert_raise ArgumentError, ~r/OIDC_MFA_MAX_AGE=.*whole seconds from 1 to 86400/, fn ->
          OperatorSso.env_mfa_max_age!(value)
        end
      end
    end

    test "a bad configured value stops the boot too, and is off meanwhile" do
      caps = KilnCMS.Crypto.Capabilities.report()

      for bad <- [0, 86_401, "43200", 1.5] do
        config = [enabled: true, mfa_max_age: bad]
        assert {:error, _message} = OperatorSso.mfa_max_age(config)
        refute OperatorSso.accept_mfa?(config)

        assert_raise ArgumentError, ~r/OIDC_MFA_MAX_AGE/, fn ->
          OperatorSso.check_boot!(caps, config)
        end
      end

      assert OperatorSso.check_boot!(caps, @on) == :ok
      assert OperatorSso.check_boot!(caps, enabled: true) == :ok
    end

    test "is on only with SSO compiled in" do
      assert OperatorSso.accept_mfa?(@on)
      refute OperatorSso.accept_mfa?(enabled: true)
      refute OperatorSso.accept_mfa?(enabled: false, mfa_max_age: 43_200)
      refute OperatorSso.accept_mfa?(mfa_max_age: 43_200)
    end
  end

  describe "second_step/3" do
    test "mfa in amr and a recent auth_time: accepted, at the provider's time" do
      assert {:ok, at} = step(%{"amr" => ["pwd", "mfa"], "auth_time" => at(60)})
      assert DateTime.to_unix(at) == at(60)
    end

    test "up to the limit, and a little ahead of this clock" do
      assert {:ok, _} = step(%{"amr" => ["mfa"], "auth_time" => at(43_200)})
      assert {:ok, _} = step(%{"amr" => ["mfa"], "auth_time" => at(-60)})
    end

    test "off: nothing is read" do
      claims = %{"amr" => ["mfa"], "auth_time" => at(60)}
      assert step(claims, enabled: true) == {:error, :off}
      assert step(claims, enabled: false, mfa_max_age: 43_200) == {:error, :off}
      assert step(claims, enabled: true, mfa_max_age: 0) == {:error, :off}
    end

    test "no mfa: refused" do
      for amr <- [nil, [], ["pwd"], ["pwd", "otp"], "mfa", ["MFA"], ["mfa", 1], %{"mfa" => true}] do
        claims = %{"auth_time" => at(60)}
        claims = if amr, do: Map.put(claims, "amr", amr), else: claims
        assert step(claims) == {:error, :no_mfa}, inspect(amr)
      end
    end

    test "no usable auth_time: refused" do
      for auth_time <- [nil, "1767182400", at(60) + 0.5, -99_999_999_999_999, true] do
        claims = %{"amr" => ["mfa"]}
        claims = if is_nil(auth_time), do: claims, else: Map.put(claims, "auth_time", auth_time)
        assert step(claims) == {:error, :no_auth_time}, inspect(auth_time)
      end
    end

    test "old, or in the future beyond the clock skew: refused" do
      assert step(%{"amr" => ["mfa"], "auth_time" => at(43_201)}) == {:error, :too_old}
      assert step(%{"amr" => ["mfa"], "auth_time" => at(864_000)}) == {:error, :too_old}
      assert step(%{"amr" => ["mfa"], "auth_time" => at(-61)}) == {:error, :future}
    end

    test "a fraction of a second past the limit is past it" do
      claims = %{"amr" => ["mfa"], "auth_time" => at(1)}
      later = DateTime.add(@now, 500_000, :microsecond)

      assert {:ok, _} =
               OperatorSso.second_step(%{"id_token" => token(claims)}, @now,
                 enabled: true,
                 mfa_max_age: 1
               )

      assert OperatorSso.second_step(%{"id_token" => token(claims)}, later,
               enabled: true,
               mfa_max_age: 1
             ) ==
               {:error, :too_old}
    end

    test "a shorter limit is the one applied" do
      claims = %{"amr" => ["mfa"], "auth_time" => at(3_601)}
      assert step(claims, enabled: true, mfa_max_age: 3_600) == {:error, :too_old}
      assert {:ok, _} = step(claims, enabled: true, mfa_max_age: 3_601)
    end

    test "no token, or one that is not a compact JWS with a JSON object payload" do
      assert OperatorSso.second_step(nil, @now, @on) == {:error, :no_id_token}
      assert OperatorSso.second_step(%{}, @now, @on) == {:error, :no_id_token}
      assert OperatorSso.second_step(%{"id_token" => ""}, @now, @on) == {:error, :no_id_token}
      assert OperatorSso.second_step(%{id_token: token(%{})}, @now, @on) == {:error, :no_id_token}

      for bad <- [
            "a.b",
            "a.b.c.d",
            "a.!!!.c",
            "a." <> Base.url_encode64("[1]", padding: false) <> ".c"
          ] do
        assert OperatorSso.second_step(%{"id_token" => bad}, @now, @on) == {:error, :malformed}
      end
    end
  end
end
