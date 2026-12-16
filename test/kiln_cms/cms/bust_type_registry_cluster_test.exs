defmodule KilnCMS.CMS.BustTypeRegistryClusterTest do
  @moduledoc """
  A field or type write busts the site's type registry on every node, not
  only the one that took it.

  `Cache.bust_type_registry/1` used to drop its keys through `FillGuard.bust/2`,
  which is this node's cache alone, so the other nodes of a cluster kept a
  site's type registry, including its private-field set, until the TTL.

  As in `KilnCMS.Cache.ClusterBustTest`, there is no second node here: the
  test listens on `ClusterBust`'s topic, which is what every other node's
  subscriber hears, and hands that message to the real subscriber for the
  receiving half.
  """
  # async: false — the shared, app-wide cache and the cluster topic.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Cache
  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.CMS

  defp uniq, do: System.unique_integer([:positive])

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "btrc-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    type = CMS.create_type_definition!(%{name: "btrc#{uniq()}", label: "Profile"}, actor: admin)

    field =
      CMS.create_field_definition!(
        %{type_definition_id: type.id, name: "motto", label: "Motto", field_type: :string},
        actor: admin
      )

    %{admin: admin, type: type, field: field}
  end

  defp listen, do: Phoenix.PubSub.subscribe(KilnCMS.PubSub, ClusterBust.topic())

  # Every key this process heard in a `{:bust_keys, _}` until `wanted` are all
  # in, or the time runs out. Other tests' busts can be on the topic too, so
  # this collects rather than matching the first message.
  defp heard(wanted, timeout \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    collect(MapSet.new(), MapSet.new(wanted), deadline)
  end

  defp collect(seen, wanted, deadline) do
    if MapSet.subset?(wanted, seen) do
      seen
    else
      remaining = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:bust_keys, keys} -> collect(MapSet.union(seen, MapSet.new(keys)), wanted, deadline)
      after
        remaining -> seen
      end
    end
  end

  defp registry_keys(org_id) do
    [
      Cache.private_fields_key(org_id),
      Cache.name_fields_key(org_id),
      Cache.type_registry_key(org_id),
      Cache.calendar_types_key(org_id),
      Cache.delivery_schema_key(org_id)
    ]
  end

  defp cached?(key) do
    case Cachex.get(Cache.cache_name(), key) do
      {:ok, nil} -> false
      {:ok, _value} -> true
      _error -> false
    end
  end

  test "making a field private tells the other nodes to forget the private-field set", ctx do
    listen()

    CMS.update_field_definition!(ctx.field, %{private: true}, actor: ctx.admin)

    wanted = registry_keys(ctx.type.org_id)
    seen = heard(wanted)

    assert MapSet.subset?(MapSet.new(wanted), seen),
           "not broadcast: #{inspect(wanted -- MapSet.to_list(seen))}"
  end

  test "a type write broadcasts the registry keys too", ctx do
    listen()

    CMS.update_type_definition!(ctx.type, %{label: "Renamed"}, actor: ctx.admin)

    wanted = registry_keys(ctx.type.org_id)
    assert MapSet.subset?(MapSet.new(wanted), heard(wanted))
  end

  test "the writing node forgets the set synchronously", ctx do
    key = Cache.private_fields_key(ctx.type.org_id)
    Cachex.put(Cache.cache_name(), key, %{})

    CMS.update_field_definition!(ctx.field, %{private: true}, actor: ctx.admin)

    refute cached?(key)
  end

  # The half that matters on the node that did NOT serve the write: the
  # message the broadcast carries, delivered to the real subscriber, empties a
  # stale set that still says the field is public.
  test "a receiving node drops its stale set on the broadcast", ctx do
    org_id = ctx.type.org_id
    key = Cache.private_fields_key(org_id)

    listen()
    CMS.update_field_definition!(ctx.field, %{private: true}, actor: ctx.admin)
    assert Cache.private_fields_key(org_id) in heard([key])

    # This node now stands in for one that cached the set before the write.
    Cachex.put(Cache.cache_name(), key, %{})
    assert cached?(key)

    send(ClusterBust, {:bust_keys, registry_keys(org_id)})
    _ = :sys.get_state(ClusterBust)

    refute cached?(key)
  end
end
