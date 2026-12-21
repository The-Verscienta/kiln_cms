defmodule KilnCMS.CMS.FieldRetypeRaceTest do
  @moduledoc """
  A content save interleaved with a change of a field's type that converts the
  stored values (#3881). No value of the old type may be committed after the
  change, and none a save got in before it may be lost.

  Outside the sandbox (`KilnCMS.Test.FieldSyncRace`). Not `async`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  alias Ash.Error.Changes.StaleRecord
  alias KilnCMS.CMS

  @moduletag :capture_log

  setup do
    opts = setup_org()
    %{opts: opts, count: field!(%{name: unique("count")}, opts)}
  end

  defp retype(ctx, attrs \\ %{}),
    do: CMS.update_field_definition(ctx.count, Map.put(attrs, :field_type, :integer), ctx.opts)

  defp save(post, value, ctx),
    do: CMS.update_post(post, %{custom_fields: %{ctx.count.name => value}}, ctx.opts)

  defp stale?({:error, %{errors: errors}}), do: Enum.any?(errors, &match?(%StaleRecord{}, &1))
  defp stale?(_result), do: false

  defp value(post, ctx), do: row(post).custom_fields[ctx.count.name]

  test "a first value built under the old type is refused, not stored", ctx do
    [low, high] = posts!([%{ctx.count.name => "5"}, %{}], ctx.opts)

    blocker = block(low)
    retyping = hold(blocker, fn -> retype(ctx) end)
    saving = waiting(fn -> save(high, "7", ctx) end)
    release(blocker)

    assert {:ok, %{field_type: :integer}} = Task.await(retyping, 10_000)
    assert stale?(Task.await(saving, 10_000))
    assert value(low, ctx) == 5
    assert value(high, ctx) == nil

    # Read again, it is stored as the new type.
    assert {:ok, _post} = unboxed(fn -> high.id |> CMS.get_post!(ctx.opts) |> save("7", ctx) end)
    assert value(high, ctx) == 7
  end

  test "a value saved while the change waits for its row is the one converted", ctx do
    [post] = posts!([%{ctx.count.name => "5"}], ctx.opts)

    saving = open(fn -> save(post, "8", ctx) end)
    retyping = waiting(fn -> retype(ctx) end)
    assert {:ok, {:ok, _saved}} = finish(saving)

    assert {:ok, _definition} = Task.await(retyping, 10_000)
    assert value(post, ctx) == 8
  end

  test "a save that waits behind the conversion is refused as stale", ctx do
    [low, high] = posts!([%{ctx.count.name => "5"}, %{ctx.count.name => "6"}], ctx.opts)

    blocker = block(high)
    retyping = hold(blocker, fn -> retype(ctx) end)
    saving = waiting(fn -> save(low, "9", ctx) end)
    release(blocker)

    assert {:ok, _definition} = Task.await(retyping, 10_000)
    assert stale?(Task.await(saving, 10_000))
    assert {value(low, ctx), value(high, ctx)} == {5, 6}
  end

  test "a save that waits behind a refused conversion goes through", ctx do
    [low, high] = posts!([%{ctx.count.name => "5"}, %{ctx.count.name => "six"}], ctx.opts)

    blocker = block(high)
    retyping = hold(blocker, fn -> retype(ctx) end)
    saving = waiting(fn -> save(low, "9", ctx) end)
    release(blocker)

    assert {:error, _would_be_lost} = Task.await(retyping, 10_000)
    assert {:ok, _post} = Task.await(saving, 10_000)
    assert {value(low, ctx), value(high, ctx)} == {"9", "six"}
  end
end
