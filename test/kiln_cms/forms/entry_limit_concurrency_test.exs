defmodule KilnCMS.Forms.EntryLimitConcurrencyTest do
  @moduledoc """
  A form's `max_entries` under real concurrency (#2264): many visitors sending
  the form at once store exactly as many entries as it allows.

  The sandbox cannot show this: its tests share one connection (or sit in an
  uncommitted transaction), so an advisory lock never blocks anyone and a
  waiting submission never sees another's commit. This module therefore runs
  with the sandbox in `:auto` mode, every submission on its own connection and
  committing, and deletes what it made afterwards. Not async, and not a
  `DataCase`, for that reason: nothing else may use the sandbox pool while it
  is in `:auto` mode, and `async: false` modules run one at a time. The same
  shape as `KilnCMS.CMS.UniqueValuesConcurrencyTest`.
  """
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Repo

  @moduletag :capture_log

  setup_all do
    Sandbox.mode(Repo, :auto)
    on_exit(fn -> Sandbox.mode(Repo, :manual) end)
    :ok
  end

  setup do
    started = DateTime.utc_now()

    org =
      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "Concurrent forms",
        slug: "elc-#{System.unique_integer([:positive])}",
        status: :active
      })

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "elc-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    on_exit(fn -> cleanup(org, admin, started) end)

    %{org: org, admin: admin}
  end

  defp form!(org, admin, attrs) do
    form =
      CMS.create_form!(
        Map.merge(%{name: "Race", slug: "elc-#{System.unique_integer([:positive])}"}, attrs),
        actor: admin,
        tenant: org
      )

    CMS.create_form_field!(
      %{form_id: form.id, name: "email", label: "Email", field_type: :email},
      actor: admin,
      tenant: org
    )

    Forms.get_active(form.slug, org.id)
  end

  defp stored(form) do
    %{rows: [[n]]} =
      Repo.query!("SELECT count(*) FROM form_submissions WHERE form_id = $1", [
        Ecto.UUID.dump!(form.id)
      ])

    n
  end

  defp submit_all(form, emails) do
    emails
    |> Task.async_stream(&Forms.submit(form, %{"email" => &1}),
      max_concurrency: length(emails),
      timeout: 30_000
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  # Everything this test committed, child rows first; see
  # `KilnCMS.CMS.UniqueValuesConcurrencyTest`.
  defp cleanup(org, admin, started) do
    id = Ecto.UUID.dump!(org.id)

    %{rows: tables} =
      Repo.query!(
        "SELECT table_name FROM information_schema.columns " <>
          "WHERE table_schema = 'public' AND column_name = 'org_id' AND table_name <> 'organizations'"
      )

    Repo.query!("DELETE FROM oban_jobs WHERE inserted_at >= $1", [started])

    _ =
      Enum.reduce_while(1..5, Enum.map(tables, &hd/1), fn _pass, pending ->
        left =
          Enum.filter(pending, fn table ->
            try do
              Repo.query!("DELETE FROM #{table} WHERE org_id = $1", [id])
              false
            rescue
              Postgrex.Error -> true
            end
          end)

        if left == [], do: {:halt, []}, else: {:cont, left}
      end)

    Repo.query!("DELETE FROM organizations WHERE id = $1", [id])
    Repo.query!("DELETE FROM users WHERE id = $1", [Ecto.UUID.dump!(admin.id)])
  end

  test "of many simultaneous submissions, exactly max_entries are stored", %{
    org: org,
    admin: admin
  } do
    form = form!(org, admin, %{max_entries: 3})

    results = submit_all(form, for(n <- 1..10, do: "v#{n}@example.com"))

    assert Enum.count(results, &match?({:ok, %{}}, &1)) == 3
    assert Enum.count(results, &(&1 == {:error, {:closed, :full}})) == 7
    assert stored(form) == 3
  end

  test "simultaneous submissions from one address store exactly max_entries_per_email", %{
    org: org,
    admin: admin
  } do
    form = form!(org, admin, %{max_entries_per_email: 2})

    results = submit_all(form, List.duplicate("same@example.com", 8))

    assert Enum.count(results, &match?({:ok, %{}}, &1)) == 2

    assert Enum.count(
             results,
             &(&1 == {:error, %{"email" => "has already been used to send this form"}})
           ) == 6

    assert stored(form) == 2
  end
end
