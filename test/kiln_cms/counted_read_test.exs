defmodule KilnCMS.CountedReadTest do
  @moduledoc """
  A count-paginated read with `authorize_with: :error` keeps a refusal a
  refusal (#2934). The backup history (`Backups.run_history/1`, the `:history`
  read) is the subject: it is countable, and the `:backups` system actor reads
  runs but is refused that action, so it is refused by policy rather than by
  a missing role.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.Test.BackupSchedules

  alias KilnCMS.Backups
  alias KilnCMS.CountedRead

  defp run!(n) do
    Backups.start_run!(
      %{
        stamp: "202601#{String.pad_leading(Integer.to_string(n), 2, "0")}-030000",
        trigger: "schedule",
        schedule_ids: [],
        started_at: DateTime.add(~U[2026-01-01 00:00:00.000000Z], n, :hour)
      },
      actor: Backups.system()
    )
  end

  defp history(actor, count?) do
    Backups.run_history(actor: actor, authorize_with: :error, page: [limit: 1, count: count?])
  end

  # The upstream defect is fixed as of ash 3.39.1 (the bump that cleared
  # GHSA-82c8-2w33-xggc / CVE-2026-126333): Ash now accepts AshPostgres's
  # `{:error, :no_rollback, _}` from `run_aggregate_query/3`, so the count of a
  # refused read returns the refusal as `{:error, %Ash.Error.Forbidden{}}`
  # instead of raising `Ash.Error.Framework`. `KilnCMS.CountedRead` is now a
  # redundant safety wrapper and can be retired (follow-up). This guards the
  # fixed behavior.
  test "the count of a refused read is Forbidden upstream, not a raise" do
    assert {:error, %Ash.Error.Forbidden{}} = history(Backups.system(), true)
  end

  test "a refused count-paginated read is Forbidden, not a raise" do
    run!(1)

    for actor <- [Backups.system(), user(:editor), site_admin()] do
      assert {:error, %Ash.Error.Forbidden{}} = CountedRead.read(&history(actor, &1))
    end
  end

  test "an allowed read keeps its page and count" do
    for n <- 1..3, do: run!(n)

    assert {:ok, %Ash.Page.Offset{count: 3, results: [_]}} =
             CountedRead.read(&history(platform_admin(), &1))
  end

  # The module's fallback branch: a count that still fails with the pre-3.39
  # `run_aggregate_query` Framework error (synthesized here, since ash 3.39.1 no
  # longer produces it) while the uncounted read succeeds. The count has no
  # answer, so its own error comes back, as an error rather than a raise.
  test "the count's error is returned when the uncounted read succeeds" do
    count_error = %Ash.Error.Framework{
      errors: [
        %Ash.Error.Framework.InvalidReturnType{
          message: "Invalid value returned from AshPostgres.DataLayer.run_aggregate_query/3"
        }
      ]
    }

    read = fn
      true -> {:error, count_error}
      false -> {:ok, :uncounted_page}
    end

    assert {:error, %Ash.Error.Framework{}} = CountedRead.read(read)
  end

  test "other errors and raises pass through untouched" do
    assert CountedRead.read(fn _count? -> {:error, :elsewhere} end) == {:error, :elsewhere}

    assert_raise RuntimeError, "boom", fn ->
      CountedRead.read(fn _count? -> raise "boom" end)
    end
  end
end
