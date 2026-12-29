defmodule KilnCMS.Forms.LimitEmailTest do
  @moduledoc """
  The address the per-address entry limit counts an entry under, stored in
  `form_submissions.limit_email` (#3843): set on every create by
  `Changes.EnforceFormEntryLimits`, counted through its partial index, kept
  out of every public surface, filled for older entries by the backfill
  migration, and gone with the entry on erasure.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.Forms

  @moduletag :capture_log

  @backfill_version 20_261_215_011_047
  @backfill KilnCMS.Repo.Migrations.BackfillFormSubmissionLimitEmail
  @backfill_file "priv/repo/migrations/20261215011047_backfill_form_submission_limit_email.exs"

  defp admin do
    Ash.Seed.seed!(Accounts.User, %{
      email: "fle-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  @two_emails [
    %{name: "name", label: "Name", field_type: :string},
    %{name: "work_email", label: "Work email", field_type: :email},
    %{name: "email", label: "Email", field_type: :email}
  ]

  defp form!(attrs, fields \\ @two_emails) do
    actor = admin()
    slug = "fle-#{System.unique_integer([:positive])}"
    form = CMS.create_form!(Map.merge(%{name: "Contact", slug: slug}, attrs), actor: actor)

    for {field, position} <- Enum.with_index(fields) do
      CMS.create_form_field!(Map.merge(%{form_id: form.id, position: position}, field),
        actor: actor
      )
    end

    Forms.get_active(form.slug) || form
  end

  defp limit_email(id) do
    %{rows: [[value]]} =
      KilnCMS.Repo.query!("SELECT limit_email FROM form_submissions WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])

    value
  end

  defp entry!(form, data, opts \\ []) do
    CMS.create_form_submission!(
      %{form_id: form.id, data: data, challenge: opts[:challenge]},
      actor: Forms.system(),
      tenant: form.org_id
    )
  end

  describe "at submit time" do
    test "stores the first email field in form order that was filled, trimmed and lowercased" do
      form = form!(%{})

      {:ok, both} =
        Forms.submit(form, %{"work_email" => " Work@Example.COM ", "email" => "home@example.com"})

      {:ok, second} = Forms.submit(form, %{"work_email" => "", "email" => " Ada@Example.com"})
      {:ok, none} = Forms.submit(form, %{"name" => "Ada"})

      assert limit_email(both.id) == "work@example.com"
      assert limit_email(second.id) == "ada@example.com"
      assert limit_email(none.id) == nil
    end

    test "is stored for an entry held as spam" do
      form = form!(%{})

      # As `Forms.submit/3` creates it, with no human-verification token.
      held =
        CMS.create_form_submission!(
          %{form_id: form.id, data: %{"email" => "Ada@Example.com"}, challenge: :missing},
          actor: Forms.system(),
          tenant: form.org_id,
          context: KilnCMS.CMS.Changes.EnforceFormEntryLimits.limits_context(form)
        )

      assert held.status == :spam
      assert limit_email(held.id) == "ada@example.com"
    end

    # Another creator passes no fields: they are read, and the address
    # stored, only for a form with a per-address limit, as before the column.
    test "a create without the fields stores it only on a form with a per-address limit" do
      unlimited = form!(%{})
      limited = form!(%{max_entries_per_email: 5})

      assert limit_email(entry!(unlimited, %{"email" => "Ada@Example.com"}).id) == nil
      assert limit_email(entry!(limited, %{"email" => "Ada@Example.com"}).id) == "ada@example.com"
    end

    test "a limit added later counts the entries sent before it" do
      form = form!(%{})
      assert {:ok, _} = Forms.submit(form, %{"email" => "ada@example.com"})

      CMS.update_form!(CMS.get_form!(form.id, authorize?: false), %{max_entries_per_email: 1},
        authorize?: false
      )

      form = Forms.get_active(form.slug)

      assert {:error, %{"email" => _used}} = Forms.submit(form, %{"email" => "ADA@example.com"})
    end

    test "an entry keeps the address it was counted under when the fields change" do
      form = form!(%{max_entries_per_email: 1}, [Enum.at(@two_emails, 2)])
      assert {:ok, first} = Forms.submit(form, %{"email" => "ada@example.com"})

      # A new email field goes in above the one Ada's entry was counted on.
      [email] = form.fields
      CMS.update_form_field!(email, %{position: 1}, authorize?: false)

      CMS.create_form_field!(
        %{form_id: form.id, position: 0, name: "work_email", label: "Work", field_type: :email},
        authorize?: false
      )

      form = Forms.get_active(form.slug)

      # Grace is counted on the new first field; Ada, sending from it now, is
      # matched by address to the entry she sent on the other one.
      assert {:ok, _} =
               Forms.submit(form, %{
                 "work_email" => "grace@example.com",
                 "email" => "ada@example.com"
               })

      assert {:error, %{"work_email" => _used}} =
               Forms.submit(form, %{"work_email" => "ada@example.com"})

      assert limit_email(first.id) == "ada@example.com"
    end
  end

  describe "an entry stored without the column" do
    # A node still on the previous release (a rolling deploy, a rollback)
    # stores entries with no `limit_email`; they still count, on `data`.
    test "still counts toward the per-address limit" do
      form = form!(%{max_entries_per_email: 1}, [Enum.at(@two_emails, 2)])
      {:ok, entry} = Forms.submit(form, %{"email" => "Ada@Example.com"})

      KilnCMS.Repo.query!("UPDATE form_submissions SET limit_email = NULL WHERE id = $1", [
        Ecto.UUID.dump!(entry.id)
      ])

      assert {:error, %{"email" => _used}} = Forms.submit(form, %{"email" => " ada@example.COM"})
      assert {:ok, _} = Forms.submit(form, %{"email" => "grace@example.com"})
    end
  end

  # A prepared statement planned without its values, as Postgres plans a
  # cached one once a generic plan looks no worse.
  #
  # Planned on an empty temporary copy of the table that has only the index
  # under test. On the real one the planner also has the other indexes on
  # `form_id`, and once an autovacuum has counted a nearly empty table they
  # cost the same, so which one it picked changed from run to run. The copy
  # takes the table's name, because a temporary table is found first.
  defp generic_plan(query, tenant) do
    {:ok, query} = query |> Ash.Query.set_tenant(tenant) |> Ash.Query.data_layer_query()
    {sql, params} = KilnCMS.Repo.to_sql(:all, query)

    values =
      Enum.map_join(params, ", ", fn
        <<_::128>> = uuid -> "'#{Ecto.UUID.load!(uuid)}'"
        text when is_binary(text) -> "'#{text}'"
      end)

    {:ok, plan} =
      KilnCMS.Repo.transaction(fn ->
        KilnCMS.Repo.query!("SET LOCAL plan_cache_mode = force_generic_plan")
        KilnCMS.Repo.query!("SET LOCAL enable_seqscan = off")

        KilnCMS.Repo.query!(
          "CREATE TEMPORARY TABLE form_submissions (LIKE public.form_submissions) ON COMMIT DROP"
        )

        KilnCMS.Repo.query!(
          String.replace(index_definition(), " ON public.", " ON pg_temp.", global: false)
        )

        KilnCMS.Repo.query!("PREPARE kiln_limit_email AS " <> sql)
        %{rows: rows} = KilnCMS.Repo.query!("EXPLAIN EXECUTE kiln_limit_email(#{values})")
        KilnCMS.Repo.query!("DEALLOCATE kiln_limit_email")
        KilnCMS.Repo.query!("DROP TABLE pg_temp.form_submissions")
        Enum.map_join(rows, "\n", &hd/1)
      end)

    plan
  end

  defp index_definition do
    %{rows: [[definition]]} =
      KilnCMS.Repo.query!(
        "SELECT indexdef FROM pg_indexes " <>
          "WHERE schemaname = 'public' AND indexname = 'form_submissions_limit_email_index'"
      )

    definition
  end

  describe "the column" do
    test "is internal: not a public attribute, so not in the API or anything that lists them" do
      assert Ash.Resource.Info.attribute(FormSubmission, :limit_email)
      refute Ash.Resource.Info.public_attribute(FormSubmission, :limit_email)
    end

    test "is counted through a partial index that leaves spam out" do
      definition = index_definition()

      assert definition =~ "(form_id, limit_email)"
      assert definition =~ "WHERE (status <> 'spam'::text)"
    end

    # The count's queries read the index even planned generically, as a
    # cached statement is after a few runs: the index's `status <> 'spam'`
    # must be visible in the query, not hidden behind a parameter, and
    # `limit_email` must be an index condition, not a filter.
    test "the count's queries read it, under a generic plan too" do
      alias KilnCMS.CMS.Changes.EnforceFormEntryLimits

      form = form!(%{max_entries_per_email: 1})

      for query <- [
            EnforceFormEntryLimits.per_email_query(form.id, "ada@example.com"),
            EnforceFormEntryLimits.unstored_email_query(form.id, "email", "ada@example.com")
          ] do
        plan = generic_plan(query, form.org_id)
        assert plan =~ "form_submissions_limit_email_index"
        assert plan =~ ~r/Index Cond: .*limit_email/
      end
    end

    test "goes with the entry when an admin erases the address" do
      org_id = Accounts.default_org_id()
      form = form!(%{})
      {:ok, entry} = Forms.submit(form, %{"email" => "Ada@Example.com"})
      assert limit_email(entry.id) == "ada@example.com"

      assert {:ok, 1} =
               CMS.erase_form_submissions_by_email("ada@example.com",
                 actor: admin(),
                 tenant: org_id
               )

      assert %{rows: [[0]]} =
               KilnCMS.Repo.query!(
                 "SELECT count(*)::int FROM form_submissions WHERE limit_email = 'ada@example.com'"
               )
    end
  end

  describe "the backfill migration" do
    setup do
      unless Code.ensure_loaded?(@backfill), do: Code.require_file(@backfill_file)
      :ok
    end

    defp backfill! do
      Ecto.Migration.Runner.run(
        KilnCMS.Repo,
        KilnCMS.Repo.config(),
        @backfill_version,
        @backfill,
        :forward,
        :up,
        :up,
        log: false
      )
    end

    defp forget!(entry) do
      KilnCMS.Repo.query!("UPDATE form_submissions SET limit_email = NULL WHERE id = $1", [
        Ecto.UUID.dump!(entry.id)
      ])
    end

    test "fills older entries by the submit-time rule and leaves stored ones alone" do
      form = form!(%{})

      both = entry!(form, %{"work_email" => " W@Example.com", "email" => "e@example.com"})
      second = entry!(form, %{"work_email" => "  ", "email" => "Ada@Example.COM "})
      # Only a string counts, trimmed of every whitespace `String.trim/1` trims.
      tab = entry!(form, %{"work_email" => "\t", "email" => "tab@example.com"})
      number = entry!(form, %{"work_email" => 5, "email" => "number@example.com"})
      newline = entry!(form, %{"email" => "Line@Example.com\n"})
      spam = entry!(form, %{"email" => "Spam@example.com"}, challenge: :missing)
      none = entry!(form, %{"name" => "Ada"})
      stored = entry!(form, %{"email" => "kept@example.com"})

      for entry <- [both, second, tab, number, newline, spam, none], do: forget!(entry)

      KilnCMS.Repo.query!("UPDATE form_submissions SET limit_email = 'as-stored' WHERE id = $1", [
        Ecto.UUID.dump!(stored.id)
      ])

      backfill!()

      assert limit_email(both.id) == "w@example.com"
      assert limit_email(second.id) == "ada@example.com"
      assert limit_email(tab.id) == "tab@example.com"
      assert limit_email(number.id) == "number@example.com"
      assert limit_email(newline.id) == "line@example.com"
      assert limit_email(spam.id) == "spam@example.com"
      assert limit_email(none.id) == nil
      assert limit_email(stored.id) == "as-stored"

      # A rerun changes nothing.
      backfill!()
      assert limit_email(both.id) == "w@example.com"
    end

    test "orders by position, then name, as the form does" do
      form =
        form!(%{}, [
          %{name: "b_email", label: "B", field_type: :email},
          %{name: "a_email", label: "A", field_type: :email}
        ])

      # Same position: the name breaks the tie.
      for field <- form.fields do
        CMS.update_form_field!(field, %{position: 0}, authorize?: false)
      end

      entry = entry!(form, %{"b_email" => "b@example.com", "a_email" => "a@example.com"})
      forget!(entry)
      backfill!()
      assert limit_email(entry.id) == "a@example.com"
    end
  end
end
