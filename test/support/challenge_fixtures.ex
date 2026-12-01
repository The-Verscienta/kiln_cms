defmodule KilnCMS.ChallengeFixtures do
  @moduledoc """
  Test scaffolding for human verification (#2249).

  No provider is configured in `config/test.exs`, so nothing is ever required.
  `enable!/1` turns it on for one test with `KilnCMS.ChallengeFake`, sets a
  secret, and restores everything on exit. Tests that use it are
  `async: false`: the configuration lives in application env and the secret in
  the OS environment, both node-wide.
  """

  alias KilnCMS.Test.BudgetWindow

  @secret_var "KILN_TEST_CHALLENGE_SECRET"

  # The `ThrottleStore` window behind each axis of `KilnCMS.Challenge.Gate`:
  # the application env module and key that set its length.
  @windows %{
    account: {KilnCMS.Accounts.AccountThrottle, :window},
    ip: {KilnCMS.Challenge, :ip_window},
    registration: {KilnCMS.Challenge, :registration_window}
  }

  @doc """
  Turn challenges on for this test. `opts` are merged into
  `KilnCMS.Challenge`'s config over these defaults: provider `"fake"`, a site
  key, `sign_in: :adaptive`, `registration: :adaptive`, `api_sign_in: false`.
  Verification calls are reported to the calling process (`KilnCMS.ChallengeFake`).
  """
  @spec enable!(keyword()) :: :ok
  def enable!(opts \\ []) do
    original = Application.get_env(:kiln_cms, KilnCMS.Challenge, [])
    original_fake = Application.get_env(:kiln_cms, KilnCMS.ChallengeFake, [])
    original_secret = System.get_env(@secret_var)

    System.put_env(@secret_var, "test-secret")

    # The outage flag is node-wide too: start each test without one. So is
    # the memoised provider.
    KilnCMS.Challenge.clear_outage()
    KilnCMS.Challenge.reset_cache()

    Application.put_env(
      :kiln_cms,
      KilnCMS.Challenge,
      original
      |> Keyword.merge(
        provider: "fake",
        site_key: "test-site-key",
        secret_key: {:env, %{"var" => @secret_var}},
        sign_in: :adaptive,
        registration: :adaptive,
        api_sign_in: false
      )
      |> Keyword.merge(opts)
    )

    Application.put_env(:kiln_cms, KilnCMS.ChallengeFake, notify: self())

    ExUnit.Callbacks.on_exit(fn ->
      KilnCMS.Challenge.clear_outage()
      KilnCMS.Challenge.reset_cache()
      Application.put_env(:kiln_cms, KilnCMS.Challenge, original)
      Application.put_env(:kiln_cms, KilnCMS.ChallengeFake, original_fake)

      if original_secret,
        do: System.put_env(@secret_var, original_secret),
        else: System.delete_env(@secret_var)
    end)

    :ok
  end

  @doc """
  Pin the `ThrottleStore` window behind each of `axes` so that none of them
  ends inside this test, and restore the configuration on exit. Without it, a
  test that spends an axis's free attempts and then expects a challenge fails
  when a new window starts in between: the next attempt is free again.

  It merges into whatever is configured, so it may run before or after
  `enable!/1`.
  """
  @spec pin_windows!([:account | :ip | :registration]) :: :ok
  def pin_windows!(axes) when is_list(axes) and axes != [] do
    window = BudgetWindow.fresh_window_ms(0, db_now_ms())

    axes
    |> Enum.map(&Map.fetch!(@windows, &1))
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.each(fn {module, keys} ->
      original = Application.get_env(:kiln_cms, module, [])
      pinned = Enum.reduce(keys, original, &Keyword.put(&2, &1, window))
      Application.put_env(:kiln_cms, module, pinned)
      ExUnit.Callbacks.on_exit(fn -> Application.put_env(:kiln_cms, module, original) end)
    end)
  end

  # Now, in milliseconds, by the clock `ThrottleStore` computes window indexes
  # with. `clock_timestamp()`, not `now()`: the sandbox holds a transaction
  # open, and `now()` is that transaction's start. `floor`, as there: a cast
  # alone rounds, and a window that starts up to half a millisecond from now
  # leaves the first attempt in the one before it.
  defp db_now_ms do
    %{rows: [[now]]} =
      KilnCMS.Repo.query!("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")

    now
  end

  @doc "The OS variable `enable!/1` keeps the secret in."
  @spec secret_var() :: String.t()
  def secret_var, do: @secret_var
end
