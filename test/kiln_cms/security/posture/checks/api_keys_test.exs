defmodule KilnCMS.Security.Posture.Checks.ApiKeysTest do
  @moduledoc """
  `core.api_keys` (#2252) against real keys: a narrow, short-lived key passes,
  and each change below turns it. The unused rule is exercised by moving the
  report's `now`, and by setting `last_used_at` directly.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.PostureFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.Security.Posture.Checks.ApiKeys

  setup do
    %{operator: user(:admin)}
  end

  defp mint!(owner, operator, attrs \\ %{}) do
    expires = Map.get(attrs, :expires_at, DateTime.add(DateTime.utc_now(), 30, :day))

    {:ok, key} =
      Accounts.mint_api_key(
        owner.id,
        Map.get(attrs, :name, "key-#{System.unique_integer([:positive])}"),
        expires,
        Map.take(attrs, [:access, :live_writes]),
        actor: operator
      )

    key
  end

  defp run(opts \\ []), do: ApiKeys.run(context(nil, opts))

  test "no valid key is not applicable" do
    assert %{status: :n_a, facts: %{valid_keys: 0}} = run()
  end

  test "an editor's read key passes", %{operator: operator} do
    mint!(user(:editor), operator)
    assert %{status: :pass, facts: %{valid_keys: 1}} = run()
  end

  test "an editor's read-write key passes: it writes only as an editor", %{operator: operator} do
    mint!(user(:editor), operator, %{access: :read_write})
    assert %{status: :pass} = run()
  end

  test "an erased account's unrevoked key does not count: it no longer signs in",
       %{operator: operator} do
    owner = user(:admin)
    mint!(owner, operator, %{access: :read_write})
    Ash.Seed.update!(owner, %{anonymized_at: DateTime.utc_now()})

    assert %{status: :n_a, facts: %{valid_keys: 0}} = run()
  end

  test "a platform admin's read-write key fails, named with its owner", %{operator: operator} do
    mint!(user(:editor), operator)
    mint!(operator, operator, %{access: :read_write, name: "robot"})

    result = run()
    assert result.status == :fail
    assert result.details == ["robot (#{operator.email})"]
    assert result.facts.admin_read_write == 1
  end

  @tag :console_host_declared
  test "a site admin's read-write key fails: an admin tier anywhere counts", %{operator: operator} do
    owner = user(:viewer) |> member!(org("pfkeys"), :admin)
    mint!(owner, operator, %{access: :read_write})

    assert %{status: :fail} = run()
  end

  @tag :console_host_declared
  test "a pending admin membership does not make the owner an admin", %{operator: operator} do
    owner = user(:viewer) |> member!(org("pfkeys"), :admin, status: :pending)
    mint!(owner, operator, %{access: :read_write})

    assert %{status: :pass} = run()
  end

  test "an editor's live-writes key passes, named and counted", %{operator: operator} do
    owner = user(:editor)
    mint!(owner, operator, %{access: :read_write, live_writes: true, name: "assistant"})
    mint!(user(:editor), operator, %{access: :read_write})

    result = run()
    assert result.status == :pass
    assert result.facts.live_writes_keys == 1
    assert result.facts.admin_live_writes == 0
    assert result.summary =~ "live writes over MCP"
    assert result.details == ["assistant (#{owner.email})"]
  end

  test "a warning names the live-writes keys too", %{operator: operator} do
    owner = user(:editor)
    mint!(owner, operator, %{access: :read_write, live_writes: true, name: "assistant"})

    mint!(user(:editor), operator, %{
      name: "long",
      expires_at: DateTime.add(DateTime.utc_now(), 400, :day)
    })

    result = run()
    assert result.status == :warn
    assert result.facts.live_writes_keys == 1
    assert result.summary =~ "expire more than a year"
    assert result.summary =~ "live writes over MCP"
    assert "assistant (#{owner.email})" in result.details
    assert length(result.details) == 2
  end

  test "an administrator's live-writes key fails, and is counted", %{operator: operator} do
    mint!(operator, operator, %{access: :read_write, live_writes: true, name: "robot"})

    result = run()
    assert result.status == :fail
    assert result.facts.admin_live_writes == 1
    assert result.details == ["robot (#{operator.email})"]
  end

  test "a revoked key is not counted", %{operator: operator} do
    key = mint!(operator, operator, %{access: :read_write})
    {:ok, _} = Accounts.revoke_api_key(key, actor: operator)

    assert %{status: :n_a} = run()
  end

  # #2523: unused means `coalesce(last_used_at, created_at)` over 90 days ago.
  test "a key never used for 90 days warns", %{operator: operator} do
    key =
      mint!(user(:editor), operator, %{expires_at: DateTime.add(DateTime.utc_now(), 300, :day)})

    assert %{status: :pass, facts: %{unused_for_90_days: 0}} = run()

    result = run(now: DateTime.add(DateTime.utc_now(), 100, :day))
    assert result.status == :warn
    assert result.facts.unused_for_90_days == 1
    # Additive: the age count is still reported, and the key is under 180 days.
    assert result.facts.older_than_180_days == 0
    assert result.summary =~ "not been used for 90 days"
    assert [detail] = result.details
    assert detail =~ key.name
  end

  test "a recent use keeps an old key passing; its age alone no longer warns",
       %{operator: operator} do
    key =
      mint!(user(:editor), operator, %{expires_at: DateTime.add(DateTime.utc_now(), 300, :day)})

    now = DateTime.add(DateTime.utc_now(), 200, :day)
    used_at(key, DateTime.add(now, -30, :day))

    result = run(now: now)
    assert result.status == :pass
    assert result.facts.older_than_180_days == 1
    assert result.facts.unused_for_90_days == 0

    used_at(key, DateTime.add(now, -91, :day))
    assert %{status: :warn, facts: %{unused_for_90_days: 1}} = run(now: now)
  end

  defp used_at(key, at) do
    KilnCMS.Repo.query!("UPDATE api_keys SET last_used_at = $1 WHERE id = $2", [
      at,
      Ecto.UUID.dump!(key.id)
    ])
  end

  test "a key expiring more than a year out warns", %{operator: operator} do
    mint!(user(:editor), operator, %{expires_at: DateTime.add(DateTime.utc_now(), 400, :day)})

    assert %{status: :warn, facts: %{expiring_after_365_days: 1}} = run()
  end

  test "a key past its expiry at the report's now is not counted", %{operator: operator} do
    mint!(operator, operator, %{access: :read_write})
    assert %{status: :n_a} = run(now: DateTime.add(DateTime.utc_now(), 31, :day))
  end

  # A key a newer release minted with a scope this one does not know (#2604).
  describe "a scope this release does not know" do
    alias KilnCMS.NewerReleaseRows

    test "warns, counted apart from the keys that sign in here", %{operator: operator} do
      mint!(user(:editor), operator)
      key = mint!(user(:editor), operator, %{name: "newer"})
      NewerReleaseRows.api_key_scope!(key.id)

      result = run()
      assert result.status == :warn
      assert result.facts.valid_keys == 1
      assert result.facts.unrecognized_scope_keys == 1
      assert result.summary =~ "scope this release does not know"
      assert [detail] = result.details
      assert detail =~ "newer"
    end

    test "alone, it still warns rather than being not applicable", %{operator: operator} do
      key = mint!(operator, operator, %{access: :read_write})
      NewerReleaseRows.api_key_scope!(key.id)

      assert %{status: :warn, facts: %{valid_keys: 0, unrecognized_scope_keys: 1}} = run()
    end

    test "an administrator's read-write key still fails", %{operator: operator} do
      mint!(operator, operator, %{access: :read_write, name: "robot"})
      key = mint!(user(:editor), operator)
      NewerReleaseRows.api_key_scope!(key.id)

      result = run()
      assert result.status == :fail
      assert result.facts.unrecognized_scope_keys == 1
      # Named alongside the admin key, not only once that one is fixed.
      assert length(result.details) == 2
      assert Enum.any?(result.details, &(&1 =~ key.name))
    end

    test "is named alongside an old key", %{operator: operator} do
      mint!(user(:editor), operator, %{expires_at: DateTime.add(DateTime.utc_now(), 400, :day)})
      key = mint!(user(:editor), operator)
      NewerReleaseRows.api_key_scope!(key.id)

      result = run()
      assert result.status == :warn
      assert result.summary =~ "scope this release does not know"
      assert result.summary =~ "more than a year"
      assert length(result.details) == 2
    end

    test "a revoked or expired one is ignored", %{operator: operator} do
      revoked = mint!(user(:editor), operator)
      NewerReleaseRows.api_key_scope!(revoked.id)
      {:ok, _} = Accounts.revoke_api_key(revoked, actor: operator)

      assert %{status: :n_a, facts: %{unrecognized_scope_keys: 0}} = run()

      expiring = mint!(user(:editor), operator)
      NewerReleaseRows.api_key_scope!(expiring.id)

      assert %{status: :n_a, facts: %{unrecognized_scope_keys: 0}} =
               run(now: DateTime.add(DateTime.utc_now(), 31, :day))
    end
  end
end
