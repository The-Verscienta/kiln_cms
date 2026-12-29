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
  alias KilnCMS.CMS.FieldSync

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

  test "a first value built as plain text is refused once the field is formatted", ctx do
    note = field!(%{name: unique("note"), field_type: :text, format: :plain}, ctx.opts)
    typed = "<p>Hi<script>x</script></p>"
    [low, high] = posts!([%{note.name => typed}, %{}], ctx.opts)

    blocker = block(low)

    formatting =
      hold(blocker, fn ->
        CMS.update_field_definition(note, %{format: :rich, rewrite_at_most: 1}, ctx.opts)
      end)

    saving =
      waiting(fn -> CMS.update_post(high, %{custom_fields: %{note.name => typed}}, ctx.opts) end)

    release(blocker)

    assert {:ok, %{format: :rich}} = Task.await(formatting, 10_000)
    assert stale?(Task.await(saving, 10_000))
    refute row(low).custom_fields[note.name] =~ "script"
    refute Map.has_key?(row(high).custom_fields, note.name)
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

  test "a second change of the type waits for the first and is refused as stale", ctx do
    [post] = posts!([%{ctx.count.name => "5"}], ctx.opts)

    blocker = block(post)
    first = hold(blocker, fn -> retype(ctx) end)

    again =
      waiting(fn -> CMS.update_field_definition(ctx.count, %{field_type: :url}, ctx.opts) end)

    release(blocker)

    assert {:ok, _definition} = Task.await(first, 10_000)
    assert stale?(Task.await(again, 10_000))
    assert value(post, ctx) == 5
  end

  test "an import, or its preview, says that the field is being changed", ctx do
    [post] = posts!([%{ctx.count.name => "5"}], ctx.opts)
    {:ok, doc} = unboxed(fn -> FieldSync.export(ctx.opts) end)
    doc = put_in(doc, ["owners", Access.all(), "fields", Access.all(), "field_type"], "integer")

    blocker = block(post)
    retyping = hold(blocker, fn -> retype(ctx) end)

    for apply? <- [false, true] do
      opts = ctx.opts ++ [apply?: apply?, lock_timeout: 200]

      assert {:error, %{errors: [%{messages: [message]}]}} =
               unboxed(fn -> FieldSync.import_doc(doc, opts) end)

      assert message =~ "another field change is running. Nothing was changed"
    end

    release(blocker)
    assert {:ok, _definition} = Task.await(retyping, 10_000)
  end

  test "a first nested value built under the old type is refused too", ctx do
    box = field!(%{name: unique("box"), field_type: :group}, ctx.opts)
    size = field!(%{content_type: nil, group_of_id: box.id, name: "size"}, ctx.opts)
    field!(%{content_type: nil, group_of_id: box.id, name: "unit"}, ctx.opts)
    fields = [%{box.name => %{"size" => "5"}}, %{box.name => %{"unit" => "m"}}]
    [low, high] = posts!(fields, ctx.opts)

    blocker = block(low)

    retyping =
      hold(blocker, fn -> CMS.update_field_definition(size, %{field_type: :integer}, ctx.opts) end)

    late = %{custom_fields: %{box.name => %{"size" => "7", "unit" => "m"}}}
    saving = waiting(fn -> CMS.update_post(high, late, ctx.opts) end)
    release(blocker)

    assert {:ok, _size} = Task.await(retyping, 10_000)
    assert stale?(Task.await(saving, 10_000))
    assert row(low).custom_fields == %{box.name => %{"size" => 5}}
    assert row(high).custom_fields == %{box.name => %{"unit" => "m"}}
  end

  test "a nested field whose parent is renamed meanwhile is refused, not skipped", ctx do
    box = field!(%{name: unique("box"), field_type: :group}, ctx.opts)
    size = field!(%{content_type: nil, group_of_id: box.id, name: "size"}, ctx.opts)
    [post] = posts!([%{box.name => %{"size" => "5"}}], ctx.opts)
    renamed = unique("crate")

    blocker = block(post)

    renaming =
      hold(blocker, fn -> CMS.update_field_definition(box, %{name: renamed}, ctx.opts) end)

    retyping =
      waiting(fn -> CMS.update_field_definition(size, %{field_type: :integer}, ctx.opts) end)

    release(blocker)

    assert {:ok, _box} = Task.await(renaming, 10_000)
    assert stale?(Task.await(retyping, 10_000))
    assert row(post).custom_fields == %{renamed => %{"size" => "5"}}

    # Asked again, it finds the values where they are now.
    assert {:ok, _size} =
             unboxed(fn ->
               CMS.update_field_definition(size, %{field_type: :integer}, ctx.opts)
             end)

    assert row(post).custom_fields == %{renamed => %{"size" => 5}}
  end
end
