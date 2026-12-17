defmodule KilnCMS.Mail.AnonymousCeilingTest do
  @moduledoc """
  The hourly ceilings per site and per instance on mail a visitor with no
  account can make Kiln send (`KilnCMS.Mail.AnonymousCeiling`).

  Not `async: true`: the ceilings are switched on through application config
  (`config/test.exs` turns them off for the suite), and the instance-wide
  window is one counter row every test here writes.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  # Every refusal logs a warning; the one test that reads it captures its own.
  @moduletag :capture_log

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.AnonymousCeilingFixtures
  alias KilnCMS.Mail.AnonymousCeiling

  defp site, do: Ecto.UUID.generate()

  defp site_count(purpose, org_id) do
    %{site: bucket, window: window} = AnonymousCeiling.buckets(purpose)
    ThrottleStore.peek(bucket, org_id, window)
  end

  defp instance_count(purpose) do
    %{instance: bucket, window: window} = AnonymousCeiling.buckets(purpose)
    ThrottleStore.peek(bucket, AnonymousCeiling.instance_key(), window)
  end

  test "ships at 300 an hour per site and 10,000 an hour per instance" do
    AnonymousCeilingFixtures.enable!()
    org = site()

    # The 300th goes, the 301st does not.
    %{site: bucket, window: window} = AnonymousCeiling.buckets(:newsletter)
    {:allow, 299} = ThrottleStore.hit(bucket, org, window, 1_000, 299)

    assert AnonymousCeiling.charge(:newsletter, org) == :allow
    assert AnonymousCeiling.charge(:newsletter, org) == {:withhold, :site}

    %{instance: instance, window: window} = AnonymousCeiling.buckets(:form_autoresponder)
    key = AnonymousCeiling.instance_key()
    {:allow, 9_999} = ThrottleStore.hit(instance, key, window, 100_000, 9_999)

    assert AnonymousCeiling.charge(:form_autoresponder, site()) == :allow
    assert AnonymousCeiling.charge(:form_autoresponder, site()) == {:withhold, :instance}
  end

  test "a site's ceiling withholds past its limit and leaves other sites alone" do
    AnonymousCeilingFixtures.enable!(site_hourly: 3)
    [a, b] = [site(), site()]

    for _ <- 1..3, do: assert(AnonymousCeiling.charge(:newsletter, a) == :allow)
    assert AnonymousCeiling.charge(:newsletter, a) == {:withhold, :site}

    assert AnonymousCeiling.charge(:newsletter, b) == :allow
  end

  test "once a window is full, a refused charge writes nothing to it" do
    AnonymousCeilingFixtures.enable!(site_hourly: 2)
    org = site()

    for _ <- 1..2, do: assert(AnonymousCeiling.charge(:newsletter, org) == :allow)

    for _ <- 1..5,
        do: assert(AnonymousCeiling.charge(:newsletter, org) == {:withhold, :site})

    assert site_count(:newsletter, org) == 2
  end

  test "the instance ceiling counts every site together, and hands a refused site's unit back" do
    AnonymousCeilingFixtures.enable!(site_hourly: 10, instance_hourly: 3)
    [a, b] = [site(), site()]

    assert AnonymousCeiling.charge(:newsletter, a) == :allow
    assert AnonymousCeiling.charge(:newsletter, a) == :allow
    assert AnonymousCeiling.charge(:newsletter, b) == :allow
    assert AnonymousCeiling.charge(:newsletter, b) == {:withhold, :instance}
    assert AnonymousCeiling.charge(:newsletter, b) == {:withhold, :instance}

    # b's count is the one mail that could go.
    assert site_count(:newsletter, b) == 1
    assert site_count(:newsletter, a) == 2
    assert instance_count(:newsletter) == 3
  end

  test "each purpose is its own pool, per site and per instance" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1, instance_hourly: 1)
    org = site()

    assert AnonymousCeiling.charge(:newsletter, org) == :allow
    assert AnonymousCeiling.charge(:newsletter, org) == {:withhold, :site}
    assert AnonymousCeiling.charge(:newsletter, site()) == {:withhold, :instance}

    assert AnonymousCeiling.charge(:form_autoresponder, org) == :allow
  end

  test "switched off, nothing is charged or refused" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1, enabled: false)
    org = site()

    for _ <- 1..3, do: assert(AnonymousCeiling.charge(:newsletter, org) == :allow)
    assert site_count(:newsletter, org) == 0
  end

  test "raises inside a transaction, where a rollback would refund the charge" do
    AnonymousCeilingFixtures.enable!()

    assert_raise ArgumentError, ~r/inside a transaction/, fn ->
      KilnCMS.Repo.transaction(fn -> AnonymousCeiling.charge(:newsletter, site()) end)
    end
  end

  test "a refusal emits telemetry with the purpose and the scope, never the site" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1)
    org = site()
    ref = make_ref()
    parent = self()

    :telemetry.attach(
      "anonymous-ceiling-test-#{inspect(ref)}",
      [:kiln_cms, :anonymous_mail, :withheld],
      fn _event, measurements, metadata, _ -> send(parent, {ref, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("anonymous-ceiling-test-#{inspect(ref)}") end)

    assert AnonymousCeiling.charge(:form_autoresponder, org) == :allow
    refute_received {^ref, _, _}

    assert AnonymousCeiling.charge(:form_autoresponder, org) == {:withhold, :site}
    assert_received {^ref, %{count: 1}, metadata}
    assert metadata == %{purpose: :form_autoresponder, scope: :site}
  end

  test "a refusal is logged with the site, at most once a minute per purpose and scope" do
    AnonymousCeilingFixtures.enable!(site_hourly: 1)
    org = site()
    # Start from an unspent log cooldown, whatever another test logged.
    AnonymousCeiling.set("log:newsletter:site", :timer.minutes(1), 0)

    assert AnonymousCeiling.charge(:newsletter, org) == :allow

    log =
      capture_log(fn ->
        for _ <- 1..3,
            do: assert(AnonymousCeiling.charge(:newsletter, org) == {:withhold, :site})
      end)

    assert log =~ "Withheld a newsletter confirmation mail from site #{org}"
    assert log =~ "per-site ceiling of 1 an hour"
    assert length(String.split(log, "Withheld")) == 2
  end
end
