defmodule KilnCMS.Accounts.ApiKeyUseTest do
  @moduledoc """
  An API key's `last_used_at` (#2523): written by `ApiKeyUse.note/1` at most
  once an hour per key, gated in memory per node and by the action's filter in
  the database, best-effort, and refused to every caller but the bookkeeping.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ApiKeyUse
  alias KilnCMS.Repo

  setup do
    admin =
      Ash.Seed.seed!(Accounts.User, %{
        email: "key-use-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    key =
      Accounts.mint_api_key!(admin.id, "reader", DateTime.add(DateTime.utc_now(), 30, :day),
        actor: admin
      )

    {:ok, actor} =
      Accounts.actor_from_api_key(Ash.Resource.get_metadata(key, :plaintext_api_key))

    on_exit(fn -> ApiKeyUse.forget(key.id) end)
    %{admin: admin, key: key, actor: actor}
  end

  defp last_used(key), do: Accounts.get_api_key!(key.id, authorize?: false).last_used_at

  # Another node, or the hour passing on this one: this node's gate forgotten,
  # the stored time moved back.
  defp backdate(key, seconds) do
    Repo.query!(
      "UPDATE api_keys SET last_used_at = now() - make_interval(secs => $1) WHERE id = $2",
      [seconds, Ecto.UUID.dump!(key.id)]
    )
  end

  test "a new key has never been used", %{key: key} do
    assert key.last_used_at == nil
    assert last_used(key) == nil
  end

  test "the first use is written, and not again within the hour", %{key: key, actor: actor} do
    assert :ok = ApiKeyUse.note(actor)
    first = last_used(key)
    assert %DateTime{} = first

    # This node's gate.
    assert :ok = ApiKeyUse.note(actor)
    assert last_used(key) == first

    # Another node (its gate empty): the database filter matches no row.
    ApiKeyUse.forget(key.id)
    assert :ok = ApiKeyUse.note(actor)
    assert last_used(key) == first
  end

  test "a use after the hour is written again", %{key: key, actor: actor} do
    :ok = ApiKeyUse.note(actor)
    backdate(key, ApiKeyUse.interval_seconds() + 60)
    stale = last_used(key)

    ApiKeyUse.forget(key.id)
    :ok = ApiKeyUse.note(actor)

    assert DateTime.after?(last_used(key), stale)
  end

  test "a revoked key is not touched", %{admin: admin, key: key, actor: actor} do
    Accounts.revoke_api_key!(key, actor: admin)

    :ok = ApiKeyUse.note(actor)
    assert last_used(key) == nil
  end

  test "an actor that did not sign in with a key is a no-op", %{admin: admin, key: key} do
    assert :ok = ApiKeyUse.note(admin)
    assert :ok = ApiKeyUse.note(nil)
    assert last_used(key) == nil
  end

  for {label, write} <- [
        {"returns an error", quote(do: fn _id -> {:error, %RuntimeError{message: "x"}} end)},
        {"raises", quote(do: fn id -> raise "write for #{id} failed" end)},
        {"exits", quote(do: fn _id -> exit(:timeout) end)}
      ] do
    test "a write that #{label} returns :ok and backs off a minute", %{actor: actor, key: key} do
      log = capture_log(fn -> assert :ok = ApiKeyUse.note(actor, unquote(write)) end)

      # Logger may drop the line under a loaded suite (its overload
      # protection), so the back-off is proven by the gate below; the line,
      # when kept, never names the key.
      assert log == "" or log =~ "API key last-use write failed"
      refute log =~ key.id

      # The gate is re-armed for a minute, not dropped: the next request
      # neither writes nor re-claims.
      assert [{_id, at}] = :ets.lookup(:kiln_cms_api_key_last_used, key.id)
      now = System.monotonic_time(:millisecond)
      assert now - at > (ApiKeyUse.interval_seconds() - 61) * 1000
      assert now - at < ApiKeyUse.interval_seconds() * 1000

      assert :ok = ApiKeyUse.note(actor)
      assert [{_id, ^at}] = :ets.lookup(:kiln_cms_api_key_last_used, key.id)
      assert last_used(key) == nil
    end
  end

  test "a call inside a transaction records nothing", %{actor: actor, key: key} do
    Repo.transaction(fn -> assert :ok = ApiKeyUse.note(actor) end)

    assert last_used(key) == nil
    assert :ets.lookup(:kiln_cms_api_key_last_used, key.id) == []
  end

  test "the action is refused to every caller, admins included", %{admin: admin, key: key} do
    assert_raise Ash.Error.Forbidden, fn ->
      Accounts.touch_api_key_last_used!(
        Ash.Query.filter(Accounts.ApiKey, id == ^key.id),
        %{},
        actor: admin,
        bulk_options: [strategy: :atomic, return_errors?: true]
      )
    end
  end
end

defmodule KilnCMS.Accounts.ApiKeyUseSweepTest do
  # The sweep reads the node's entire gate table.
  use ExUnit.Case, async: false

  alias KilnCMS.Accounts.ApiKeyUse

  test "the ten-minute sweep drops only entries older than the write interval" do
    table = :kiln_cms_api_key_last_used
    stale = Ecto.UUID.generate()
    recent = Ecto.UUID.generate()
    on_exit(fn -> Enum.each([stale, recent], &ApiKeyUse.forget/1) end)

    now = System.monotonic_time(:millisecond)
    :ets.insert(table, [{stale, now - ApiKeyUse.interval_seconds() * 1000 - 1}, {recent, now}])

    # Run the callback here so its next timer dies with this test and the
    # application's regular sweep schedule stays untouched.
    assert {:noreply, nil} = ApiKeyUse.handle_info(:sweep, nil)
    refute :ets.member(table, stale)
    assert [{^recent, ^now}] = :ets.lookup(table, recent)
  end
end
