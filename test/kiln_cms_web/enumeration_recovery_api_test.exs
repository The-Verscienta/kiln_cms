defmodule KilnCMSWeb.EnumerationRecoveryApiTest do
  @moduledoc """
  `POST /api/auth/recovery` (#2511) does not say whether an address has an
  account, whatever it asks for.

  For each `kind` — `password_reset`, `magic_link`, `sign_in_unlock` — an
  unknown address, a known one, a paused one, an erased one and one held after
  a restore are answered whole the same way, compared by
  `KilnCMS.EnumerationAssertions`, not by substring. The one difference, the
  mail, lands in the owner's inbox, and is pinned here so it stays the only
  one.

  `async: false`: it lowers `AccountThrottle`'s budget and the `:auth` limit,
  both node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  import KilnCMS.EnumerationAssertions
  import Swoosh.TestAssertions

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.User
  alias KilnCMS.RateLimitHelpers
  alias KilnCMS.Security

  @budget 3
  @kinds ~w(password_reset magic_link sign_in_unlock)

  setup do
    original = Application.get_env(:kiln_cms, AccountThrottle, [])
    Application.put_env(:kiln_cms, AccountThrottle, Keyword.put(original, :budget, @budget))
    on_exit(fn -> Application.put_env(:kiln_cms, AccountThrottle, original) end)

    # A pause and a mail budget spent before the request must still hold when
    # it is answered (#2937).
    KilnCMS.ChallengeFixtures.pin_windows!([:account, :mail])
  end

  defp address(tag), do: "#{tag}-#{System.unique_integer([:positive])}@example.com"

  defp seed_user(address, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: address,
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :editor
        },
        attrs
      )
    )
  end

  defp pause!(address), do: Enum.each(1..@budget, fn _ -> AccountThrottle.consume(address) end)

  defp ask(conn \\ build_conn(), address, kind),
    do: post(conn, ~p"/api/auth/recovery", %{"email" => address, "kind" => kind})

  # The kinds of address a caller might probe with. `paused` is the one every
  # kind may mail.
  defp addresses do
    paused = address("paused")
    seed_user(paused)
    pause!(paused)

    known = address("known")
    seed_user(known)

    erased = address("erased")
    seed_user(erased, %{anonymized_at: DateTime.utc_now()})
    pause!(erased)

    held = address("held")
    seed_user(held, %{hashed_password: RestoreHold.prefix() <> "20261201T000000Z"})
    pause!(held)

    %{paused: paused, others: [address("unknown"), known, erased, held]}
  end

  for kind <- @kinds do
    test "#{kind}: every kind of address gets the same 202" do
      %{paused: paused, others: others} = addresses()

      seen =
        for other <- others do
          assert_indistinguishable(
            fn -> ask(paused, unquote(kind)) end,
            fn -> ask(other, unquote(kind)) end,
            [paused, other]
          )
        end

      assert seen |> Enum.uniq() |> length() == 1
      assert %{status: 202, body: body} = hd(seen)
      assert Jason.decode!(body) == %{"status" => "accepted"}
    end
  end

  test "only the mail differs: each kind mails the account it applies to, and no other" do
    %{paused: paused, others: [unknown, known, erased, held]} = addresses()

    for address <- [paused, unknown, known, erased, held] do
      ask(address, "password_reset") |> json_response(202)
    end

    KilnCMS.DataCase.drain_oban()
    # A reset goes to any live, unheld account, paused or not.
    assert_email_sent(fn mail -> mail.to == [{"", paused}] and mail.subject =~ "Reset" end)
    assert_email_sent(fn mail -> mail.to == [{"", known}] and mail.subject =~ "Reset" end)
    refute_email_sent()

    ask(known, "magic_link") |> json_response(202)
    ask(held, "magic_link") |> json_response(202)
    ask(unknown, "magic_link") |> json_response(202)
    KilnCMS.DataCase.drain_oban()
    assert_email_sent(fn mail -> mail.to == [{"", known}] and mail.subject =~ "sign-in link" end)
    refute_email_sent()

    # An unlock link only for the account that is paused.
    for address <- [paused, unknown, known, erased, held] do
      ask(address, "sign_in_unlock") |> json_response(202)
    end

    KilnCMS.DataCase.drain_oban()

    assert_email_sent(fn mail ->
      mail.to == [{"", paused}] and mail.subject =~ "Lift the sign-in pause"
    end)

    refute_email_sent()
  end

  test "the mailed unlock link opens in the browser and lifts the pause; the event says api" do
    %{paused: paused} = addresses()

    ask(paused, "sign_in_unlock") |> json_response(202)
    KilnCMS.DataCase.drain_oban()

    assert_email_sent(fn mail ->
      send(self(), {:body, mail.html_body})
      mail.to == [{"", paused}]
    end)

    assert_received {:body, body}
    [_, path] = Regex.run(~r{https?://[^/]+(/auth/unlock/[A-Za-z0-9_.-]+)}, body)

    assert redirected_to(post(build_conn(), path)) == ~p"/sign-in"
    refute AccountThrottle.sign_in_paused?(paused)

    [requested] =
      [authorize?: false, tenant: Accounts.default_org_id(), page: [limit: 200]]
      |> Security.list_events!()
      |> then(fn
        %{results: results} -> results
        list -> list
      end)
      |> Enum.filter(&(&1.type == :sign_in_unlock_requested))

    assert requested.metadata == %{"surface" => "api"}
  end

  test "input that names no address or no kind is a 422 that says nothing about an account" do
    for params <- [
          %{"kind" => "password_reset"},
          %{"email" => "someone@example.com"},
          %{}
        ] do
      body = build_conn() |> post(~p"/api/auth/recovery", params) |> json_response(422)
      assert [%{"code" => "missing_parameters"}] = body["errors"]
    end

    for email <- ["", "   ", 42, ["a@example.com"], %{"a" => "b"}] do
      body =
        build_conn()
        |> post(~p"/api/auth/recovery", %{"email" => email, "kind" => "magic_link"})
        |> json_response(422)

      assert [%{"code" => "missing_parameters"}] = body["errors"]
    end

    for kind <- ["password", "unlock", "PASSWORD_RESET", 1, ["magic_link"]] do
      body =
        build_conn()
        |> post(~p"/api/auth/recovery", %{"email" => "someone@example.com", "kind" => kind})
        |> json_response(422)

      assert [%{"code" => "invalid_kind"}] = body["errors"]
    end

    KilnCMS.DataCase.drain_oban()
    refute_email_sent()
  end

  test "the response never echoes the address" do
    body = ask("echo-me@example.com", "password_reset") |> response(202)
    refute body =~ "echo-me"
  end

  test "is charged to the per-IP :auth bucket" do
    RateLimitHelpers.restore_limits_on_exit()
    # A window no test run straddles: `:auth` counts in epoch-aligned windows.
    RateLimitHelpers.put_limit(:auth, 2, :timer.hours(24 * 365 * 100))
    address = RateLimitHelpers.client_address()

    from_client = fn ->
      build_conn()
      |> Plug.Test.put_peer_data(%{address: address, port: 111, ssl_cert: nil})
      |> Map.put(:remote_ip, address)
    end

    assert from_client.() |> ask(address("a"), "password_reset") |> response(202)
    assert from_client.() |> ask(address("b"), "magic_link") |> response(202)
    assert from_client.() |> ask(address("c"), "sign_in_unlock") |> response(429)
  end
end
