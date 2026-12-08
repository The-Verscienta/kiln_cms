defmodule KilnCMS.Events.SweepUnwritableRowsTest do
  @moduledoc """
  The occurrence sweep reaches the stale rows BEHIND rows it cannot advance
  (#3352).

  It used to drain one query and stop as soon as a pass wrote nothing, so a full
  batch of unwritable rows at the front of the order halted every run there and
  the rows behind them kept a stale sort key forever.

  A row is made unwritable by a trigger on `entries` that refuses an UPDATE of
  any row titled `sweep-refused`. Nothing in the data alone makes
  `:set_next_occurrence` fail: it takes no validation, and a trashed row is not
  read in the first place.

  Tagged `:table_lock` and **excluded from the normal run**: `CREATE TRIGGER`
  locks `entries` until the sandbox transaction rolls back, and every other
  connection's write to it queues behind (see `test/test_helper.exs`). CI runs
  it in its own pass (`mix test --only table_lock`). The trigger rolls back with
  the sandbox.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.CMS
  alias KilnCMS.Events.Index
  alias KilnCMS.Events.Sweep

  @moduletag :table_lock

  @refused "sweep-refused"

  setup do
    Repo.query!("""
    CREATE FUNCTION pg_temp.refuse_sweep_write() RETURNS trigger AS $$
    BEGIN
      IF OLD.title = '#{@refused}' THEN
        RAISE EXCEPTION 'entry write refused by the test';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_sweep_write BEFORE UPDATE ON entries
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_sweep_write()
    """)

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "swp-unwritable-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    name = "gig#{System.unique_integer([:positive])}"

    td =
      CMS.create_type_definition!(
        %{name: name, label: "Gig", plural_label: name, path_segment: name},
        actor: admin
      )

    for {field, type} <- [{"when", "datetime_range"}, {"repeats", "recurrence"}] do
      CMS.create_field_definition!(
        %{type_definition_id: td.id, name: field, label: field, field_type: type},
        actor: admin
      )
    end

    %{admin: admin, td: td, org: KilnCMS.Accounts.default_org_id()}
  end

  # A weekly event that started a year ago, with a stored value that has since
  # gone by: the row the sweep exists to advance.
  defp advanceable!(ctx, stale_at) do
    start = Date.utc_today() |> Date.add(-365) |> NaiveDateTime.new!(~T[12:00:00])

    %{
      title: "A gig",
      slug: "ev-#{System.unique_integer([:positive])}",
      type_definition_id: ctx.td.id,
      custom_fields: %{
        "when" => %{"start" => NaiveDateTime.to_iso8601(start), "time_zone" => "Europe/London"},
        "repeats" => %{"rrule" => "FREQ=WEEKLY"}
      }
    }
    |> CMS.create_entry!(actor: ctx.admin)
    |> Ash.Seed.update!(%{next_occurrence_at: stale_at})
  end

  # Seeded straight to the row: a stale value the trigger will not let anything
  # overwrite. `id` is optional so a test can pin the tie-break order.
  defp unwritable!(ctx, stale_at, attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.CMS.Entry,
      Map.merge(
        %{
          title: @refused,
          slug: "stuck-#{System.unique_integer([:positive])}",
          type_definition_id: ctx.td.id,
          org_id: ctx.org,
          next_occurrence_at: stale_at
        },
        attrs
      )
    )
  end

  defp reload(record), do: CMS.get_entry!(record.id, authorize?: false)

  test "one run advances a row behind a full batch it cannot advance", ctx do
    anchor = Index.anchor()
    front = DateTime.add(anchor, -10 * 86_400, :second)

    stuck =
      for i <- 1..200, do: unwritable!(ctx, DateTime.add(front, i, :second))

    behind = advanceable!(ctx, DateTime.add(anchor, -86_400, :second))

    log = capture_log(fn -> assert Sweep.run_org(ctx.org) == 1 end)

    assert DateTime.compare(reload(behind).next_occurrence_at, anchor) != :lt

    # The refused rows really were refused, and logged, not quietly skipped.
    assert log =~ "#{hd(stuck).id} not advanced"
    assert reload(hd(stuck)).next_occurrence_at == hd(stuck).next_occurrence_at
  end

  test "a tie on the timestamp does not skip the rest of the tie at a page boundary", ctx do
    anchor = Index.anchor()
    at = DateTime.add(anchor, -86_400, :second)

    # Ids below any random UUID, so the advanceable row sorts last in the tie
    # and the first page (batch 2) is two refused rows with the same timestamp.
    for n <- 1..3 do
      unwritable!(ctx, at, %{id: "00000000-0000-0000-0000-00000000000#{n}"})
    end

    behind = advanceable!(ctx, at)

    capture_log(fn -> assert Sweep.run_org(ctx.org, batch: 2) == 1 end)

    assert DateTime.compare(reload(behind).next_occurrence_at, anchor) != :lt
  end
end
