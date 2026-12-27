defmodule KilnCMS.CMS.HoldEntryTypeRaceTest do
  @moduledoc """
  A change of an entry's type interleaved with a move beneath it, or of it
  (#4028, `Changes.HoldEntryType`): whichever comes second waits, sees what the
  first did and is refused, so no parent and child of two types are left.

  Outside the sandbox (`KilnCMS.Test.FieldSyncRace`). Not `async`.
  """
  use ExUnit.Case, async: false

  import KilnCMS.Test.FieldSyncRace

  alias KilnCMS.CMS
  alias KilnCMS.Repo

  @moduletag :capture_log

  setup do
    opts = setup_org()

    [type, other] =
      for _ <- 1..2 do
        unboxed(fn ->
          CMS.create_type_definition!(%{name: unique("kind"), label: "Kind"}, opts)
        end)
      end

    [parent, child] = entries!(type, [%{}, %{}], opts)
    %{opts: opts, other: other, parent: parent, child: child}
  end

  defp retype(entry, ctx),
    do: CMS.update_entry(entry, %{type_definition_id: ctx.other.id}, ctx.opts)

  defp move(entry, parent, ctx), do: CMS.move_entry(entry, %{parent_id: parent.id}, ctx.opts)

  # `first` runs in a transaction held open until `second` waits for it.
  defp interleave(first, second) do
    opened = open(first)
    waiter = waiting(second)
    assert {:ok, {:ok, _entry}} = finish(opened)
    assert {:error, error} = Task.await(waiter, 10_000)
    Exception.message(error)
  end

  defp place(entry) do
    unboxed(fn ->
      %{rows: [row]} =
        Repo.query!(
          "SELECT type_definition_id::text, parent_id::text FROM entries WHERE id = $1",
          [
            Ecto.UUID.dump!(entry.id)
          ]
        )

      row
    end)
  end

  test "a move beneath it waits for the change of type, and is refused", ctx do
    message =
      interleave(fn -> retype(ctx.parent, ctx) end, fn -> move(ctx.child, ctx.parent, ctx) end)

    assert message =~ "in this site"
    assert [_type, nil] = place(ctx.child)
  end

  test "the change of type waits for a move beneath it, and is refused", ctx do
    message =
      interleave(fn -> move(ctx.child, ctx.parent, ctx) end, fn -> retype(ctx.parent, ctx) end)

    assert message =~ "has documents beneath it"
    assert [type, nil] = place(ctx.parent)
    assert type == ctx.parent.type_definition_id
  end

  test "a move of the entry waits for its change of type, and is refused", ctx do
    message =
      interleave(fn -> retype(ctx.child, ctx) end, fn -> move(ctx.child, ctx.parent, ctx) end)

    assert message =~ "this entry's type has just changed"
    assert [_type, nil] = place(ctx.child)
  end

  test "the change of type waits for a move of the entry, and is refused", ctx do
    message =
      interleave(fn -> move(ctx.child, ctx.parent, ctx) end, fn -> retype(ctx.child, ctx) end)

    assert message =~ "filed under another document"
    assert [type, _parent] = place(ctx.child)
    assert type == ctx.child.type_definition_id
  end
end
