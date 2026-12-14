defmodule KilnCMS.ApplicationTest do
  @moduledoc """
  Smoke test that the supervision tree boots with the DoS-hardening config — the
  bounded `KilnCMS.Cache` child and the self-cleaning `KilnCMSWeb.RateLimit`
  child. A malformed child spec or option here would fail application start, so
  the suite booting at all already exercises these; the explicit assertions
  document the contract.
  """
  # async: false — the cache round-trip below races concurrent media-write
  # tests, whose BustMediaCache change clears the entire shared content cache
  # (Cache.bust_published/0) between this test's put and get.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias KilnCMS.Application, as: App
  alias KilnCMS.Cache

  test "the top-level supervisor is running" do
    assert is_pid(Process.whereis(KilnCMS.Supervisor))
  end

  test "the bounded content cache is started and operational" do
    # The cache is supervised via `KilnCMS.Cache.child_spec/1`, which adds the
    # LRW size-limit hook. If that spec failed to start, the named process would
    # be absent and this round-trip would raise.
    assert is_pid(Process.whereis(Cache.cache_name()))

    key = "boot-smoke-#{System.unique_integer([:positive])}"
    assert {:ok, true} = Cachex.put(Cache.cache_name(), key, :ok)
    assert {:ok, :ok} = Cachex.get(Cache.cache_name(), key)
  end

  test "the self-cleaning rate limiter is started and operational" do
    # Started with `clean_period`/`key_older_than` opts; a bad option would crash
    # the child on boot. The Hammer ETS backend names its bucket *table* (the
    # owning GenServer is anonymous), so assert the table exists and a check
    # returning `:allow` proves the backend is up.
    assert :ets.whereis(KilnCMSWeb.RateLimit) != :undefined
    assert :allow = KilnCMSWeb.RateLimit.check(:api, "203.0.113.#{:rand.uniform(254)}")
  end

  # #2790: the cron off-spellings were matched in lower case only, so
  # `KILN_*_CRON=FALSE` warned "not a valid cron expression" where every
  # boolean variable reads it as off.
  describe "cron_setting/1" do
    test "every off-spelling is off in any case, padded or not" do
      for off <-
            ~w(false FALSE False off OFF Off no NO No 0) ++
              [" Off ", "\tFALSE\n", "  no", "", "   ", false, nil] do
        assert App.cron_setting(off) == :off, "expected #{inspect(off)} to be off"
      end
    end

    test "a valid expression or macro is returned as trimmed, never lower-cased" do
      assert App.cron_setting(" */5 * * * * ") == {:ok, "*/5 * * * *"}
      assert App.cron_setting("0 9 * * MON-FRI") == {:ok, "0 9 * * MON-FRI"}
      assert App.cron_setting("@daily") == {:ok, "@daily"}
    end

    test "an on-spelling or other unparseable value stays invalid" do
      for bad <- ~w(true TRUE on yes 1 nope) do
        assert App.cron_setting(bad) == {:invalid, bad}
      end

      assert App.cron_setting(" offf ") == {:invalid, "offf"}
    end
  end

  describe "the crontab at boot" do
    setup do
      previous = Application.fetch_env(:kiln_cms, :link_check_cron)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:kiln_cms, :link_check_cron, value)
          :error -> Application.delete_env(:kiln_cms, :link_check_cron)
        end
      end)
    end

    test "an off-spelling in any case drops the entry without a warning" do
      for off <- ["FALSE", " Off ", "No"] do
        Application.put_env(:kiln_cms, :link_check_cron, off)

        stderr = capture_io(:stderr, fn -> refute link_sweep_scheduled?() end)

        refute stderr =~ "KILN_LINK_CHECK_CRON", "#{inspect(off)} warned: #{stderr}"
      end
    end

    test "an invalid value still warns on stderr and drops the entry" do
      Application.put_env(:kiln_cms, :link_check_cron, "true")

      stderr = capture_io(:stderr, fn -> refute link_sweep_scheduled?() end)

      assert stderr =~ ~s(KILN_LINK_CHECK_CRON="true" is not a valid cron expression)
    end
  end

  defp link_sweep_scheduled? do
    plugins = Keyword.fetch!(App.oban_config(), :plugins)

    case List.keyfind(plugins, Oban.Plugins.Cron, 0) do
      {Oban.Plugins.Cron, opts} ->
        List.keymember?(opts[:crontab] || [], KilnCMS.Links.SweepWorker, 1)

      nil ->
        false
    end
  end
end
