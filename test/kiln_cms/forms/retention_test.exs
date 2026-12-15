defmodule KilnCMS.Forms.RetentionTest do
  @moduledoc """
  Form entry retention and erasure (#2265): `FormSubmission`'s `:prune_expired`
  at the cutoff, with a form's own setting over the site default, across every
  status and only in the caller's site; `:erase_by_email` for admins alone;
  the `form_entries_deleted` security event each writes; and
  `KilnCMS.Forms.RetentionWorker` over two sites.

  The cutoff is the database's `now()` less the form's days. Inside the test's
  sandbox transaction `now()` is fixed, so an entry placed exactly at the
  cutoff stays exactly there when the prune runs.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Retention
  alias KilnCMS.Forms.RetentionWorker
  alias KilnCMS.SystemActor

  @moduletag :capture_log

  setup do
    org = org("fr")
    %{org: org, admin: member(org, :admin)}
  end

  defp retention_actor, do: SystemActor.new(:form_retention)

  defp member(org, role) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "fr-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: role
    })

    user
  end

  defp form!(org, admin, attrs \\ %{}) do
    CMS.create_form!(
      Map.merge(%{name: "Contact", slug: "fr-#{System.unique_integer([:positive])}"}, attrs),
      actor: admin,
      tenant: org.id
    )
  end

  # The database's `now()`, as `inserted_at` stores it.
  defp db_now do
    %{rows: [[now]]} = KilnCMS.Repo.query!("SELECT (now() AT TIME ZONE 'utc')")
    DateTime.from_naive!(now, "Etc/UTC")
  end

  defp entry!(form, org, opts) do
    data = Keyword.get(opts, :data, %{"message" => "hi"})

    entry =
      CMS.create_form_submission!(%{form_id: form.id, data: data},
        authorize?: false,
        tenant: org.id
      )

    seeded =
      Map.new(
        [inserted_at: opts[:inserted_at], status: opts[:status]],
        & &1
      )
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    if seeded == %{}, do: entry, else: Ash.Seed.update!(entry, seeded)
  end

  defp days_ago(days, extra_seconds \\ 0),
    do: db_now() |> DateTime.add(-days, :day) |> DateTime.add(extra_seconds, :second)

  defp exists?(entry),
    do: match?({:ok, _}, CMS.get_form_submission(entry.id, authorize?: false))

  defp prune(form, org, actor \\ retention_actor()),
    do: CMS.prune_expired_form_submissions(form.id, actor: actor, tenant: org.id)

  defp events(org) do
    KilnCMS.Security.list_events!(%{type: :form_entries_deleted},
      tenant: org.id,
      authorize?: false
    )
  end

  describe "effective_days/2 and deletes_at/2" do
    test "a form's own setting wins; 0 keeps forever; nil follows the site" do
      assert Retention.effective_days(%{retention_days: 0}, 30) == nil
      assert Retention.effective_days(%{retention_days: 90}, 30) == 90
      assert Retention.effective_days(%{retention_days: nil}, 30) == 30
      assert Retention.effective_days(%{retention_days: nil}, nil) == nil
    end

    test "an entry is due the given number of days after it arrived" do
      assert Retention.deletes_at(~U[2026-12-01 09:00:00Z], 30) == ~U[2026-12-31 09:00:00Z]
      assert Retention.deletes_at(~N[2026-12-01 09:00:00], 1) == ~U[2026-12-02 09:00:00Z]
      assert Retention.deletes_at(~U[2026-12-01 09:00:00Z], nil) == nil
    end
  end

  describe "prune_expired" do
    test "deletes an entry exactly at the cutoff and keeps one a second newer",
         %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 30})
      at_cutoff = entry!(form, org, inserted_at: days_ago(30))
      newer = entry!(form, org, inserted_at: days_ago(30, 1))

      assert {:ok, 1} = prune(form, org)
      refute exists?(at_cutoff)
      assert exists?(newer)
    end

    test "a form's own days override the site default, and 0 keeps forever",
         %{org: org, admin: admin} do
      CMS.save_form_retention_settings!(%{retention_days: 30}, actor: admin, tenant: org.id)

      forever = form!(org, admin, %{retention_days: 0})
      longer = form!(org, admin, %{retention_days: 90})
      site = form!(org, admin)

      kept_forever = entry!(forever, org, inserted_at: days_ago(400))
      kept_longer = entry!(longer, org, inserted_at: days_ago(60))
      gone_longer = entry!(longer, org, inserted_at: days_ago(91))
      gone_site = entry!(site, org, inserted_at: days_ago(31))
      kept_site = entry!(site, org, inserted_at: days_ago(29))

      assert {:ok, 0} = prune(forever, org)
      assert {:ok, 1} = prune(longer, org)
      assert {:ok, 1} = prune(site, org)

      assert exists?(kept_forever)
      assert exists?(kept_longer)
      refute exists?(gone_longer)
      refute exists?(gone_site)
      assert exists?(kept_site)
    end

    test "with no site default and no setting of its own, a form keeps everything",
         %{org: org, admin: admin} do
      form = form!(org, admin)
      old = entry!(form, org, inserted_at: days_ago(3000))

      assert {:ok, 0} = prune(form, org)
      assert exists?(old)
      assert events(org) == []
    end

    test "a site default saved as forever keeps everything", %{org: org, admin: admin} do
      CMS.save_form_retention_settings!(%{retention_days: nil}, actor: admin, tenant: org.id)
      form = form!(org, admin)
      old = entry!(form, org, inserted_at: days_ago(3000))

      assert {:ok, 0} = prune(form, org)
      assert exists?(old)
    end

    test "deletes every status", %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})

      entries =
        for status <- [:new, :reviewed, :spam],
            do: entry!(form, org, inserted_at: days_ago(8), status: status)

      assert {:ok, 3} = prune(form, org)
      refute Enum.any?(entries, &exists?/1)
    end

    test "only the form named, and only in the caller's site", %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      sibling = form!(org, admin, %{retention_days: 7})
      sibling_entry = entry!(sibling, org, inserted_at: days_ago(8))

      other_org = org("fr-other")
      other_admin = member(other_org, :admin)
      other_form = form!(other_org, other_admin, %{retention_days: 7})
      other_entry = entry!(other_form, other_org, inserted_at: days_ago(8))

      entry!(form, org, inserted_at: days_ago(8))
      assert {:ok, 1} = prune(form, org)
      assert exists?(sibling_entry)
      assert exists?(other_entry)

      # Another site's form, named from this site: not found, nothing deleted.
      assert {:error, _not_found} = prune(other_form, org)
      assert exists?(other_entry)
      assert events(other_org) == []
    end

    test "records one form_entries_deleted event naming the form, and none for 0",
         %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      entry!(form, org, inserted_at: days_ago(8), data: %{"email" => "secret@example.com"})
      entry!(form, org, inserted_at: days_ago(9))

      assert {:ok, 2} = prune(form, org)
      assert {:ok, 0} = prune(form, org)

      assert [event] = events(org)
      assert event.actor_id == nil
      assert event.target_type == "form"
      assert event.target_id == form.id

      assert event.metadata == %{
               "deleted" => 2,
               "form_id" => form.id,
               "form_slug" => form.slug,
               "reason" => "retention"
             }
    end

    test "deletes in batches, and records one event summing them (#3813)",
         %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      due = for days <- 8..12, do: entry!(form, org, inserted_at: days_ago(days))
      kept = entry!(form, org, inserted_at: days_ago(6))

      # Five due rows, two per batch: three batches, the last one short.
      assert {:ok, 5} =
               CMS.prune_expired_form_submissions(form.id,
                 actor: retention_actor(),
                 tenant: org.id,
                 context: %{kiln_form_retention_batch_size: 2}
               )

      refute Enum.any?(due, &exists?/1)
      assert exists?(kept)
      assert [%{metadata: %{"deleted" => 5}}] = events(org)
    end

    test "a batch exactly the size of what is due ends at the next, empty one",
         %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      for days <- 8..11, do: entry!(form, org, inserted_at: days_ago(days))

      assert {:ok, 4} =
               CMS.prune_expired_form_submissions(form.id,
                 actor: retention_actor(),
                 tenant: org.id,
                 context: %{kiln_form_retention_batch_size: 2}
               )

      assert [%{metadata: %{"deleted" => 4}}] = events(org)
    end

    test "an admin may run it; the form pipeline, an editor and a stranger may not",
         %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      entry = entry!(form, org, inserted_at: days_ago(8))

      for actor <- [Forms.system(), member(org, :editor), SystemActor.new(:operator), nil] do
        assert {:error, %Ash.Error.Forbidden{}} = prune(form, org, actor),
               "expected #{inspect(actor)} to be refused"
      end

      assert exists?(entry)
      assert {:ok, 1} = prune(form, org, admin)
      refute exists?(entry)
    end

    test "is refused without a tenant", %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      entry = entry!(form, org, inserted_at: days_ago(8))

      assert {:error, _tenant_required} =
               CMS.prune_expired_form_submissions(form.id, actor: admin)

      assert exists?(entry)
    end

    test "fails, deleting nothing, when the site default can't be read",
         %{org: org, admin: admin} do
      CMS.save_form_retention_settings!(%{retention_days: 7}, actor: admin, tenant: org.id)
      form = form!(org, admin)
      entry = entry!(form, org, inserted_at: days_ago(8))

      # The site default is read as `Retention.system/0`; an actor without
      # the grant stands in for a lost one.
      SystemActor.with_override(:form_retention, Forms.system(), fn ->
        assert {:error, _unreadable} = prune(form, org, admin)
      end)

      assert exists?(entry)
    end
  end

  describe "erase_by_email" do
    test "deletes this site's entries holding the address in any field, any case",
         %{org: org, admin: admin} do
      form = form!(org, admin)
      other_form = form!(org, admin)

      by_email = entry!(form, org, data: %{"email" => "Ada@Example.com"})
      by_note = entry!(other_form, org, data: %{"note" => "  ada@example.COM "})
      spam = entry!(form, org, data: %{"contact" => "ada@example.com"}, status: :spam)
      quoted = entry!(form, org, data: %{"message" => "write to ada@example.com"})
      someone_else = entry!(form, org, data: %{"email" => "grace@example.com"})

      other_org = org("fr-erase-other")
      other_form = form!(other_org, member(other_org, :admin))
      elsewhere = entry!(other_form, other_org, data: %{"email" => "ada@example.com"})

      assert {:ok, 3} =
               CMS.erase_form_submissions_by_email(" ADA@example.com ",
                 actor: admin,
                 tenant: org.id
               )

      refute exists?(by_email)
      refute exists?(by_note)
      refute exists?(spam)
      assert exists?(quoted)
      assert exists?(someone_else)
      assert exists?(elsewhere)
    end

    test "records who asked and how many went, even when none did, and never the address",
         %{org: org, admin: admin} do
      form = form!(org, admin)
      entry!(form, org, data: %{"email" => "ada@example.com"})

      assert {:ok, 1} =
               CMS.erase_form_submissions_by_email("ada@example.com",
                 actor: admin,
                 tenant: org.id
               )

      assert {:ok, 0} =
               CMS.erase_form_submissions_by_email("nobody@example.com",
                 actor: admin,
                 tenant: org.id
               )

      events = Enum.sort_by(events(org), & &1.metadata["deleted"])

      assert [
               %{metadata: %{"deleted" => 0, "reason" => "erasure"}} = none,
               %{metadata: %{"deleted" => 1, "reason" => "erasure"}} = one
             ] = events

      for event <- [none, one] do
        assert event.actor_id == admin.id
        assert Map.keys(event.metadata) |> Enum.sort() == ["deleted", "reason"]
        refute inspect(event) =~ "ada@example.com"
        refute inspect(event) =~ "nobody@example.com"
      end
    end

    test "is admin-only: an editor and every system actor are refused",
         %{org: org, admin: admin} do
      form = form!(org, admin)
      entry = entry!(form, org, data: %{"email" => "ada@example.com"})

      for actor <- [member(org, :editor), Forms.system(), retention_actor(), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.erase_form_submissions_by_email("ada@example.com",
                   actor: actor,
                   tenant: org.id
                 ),
               "expected #{inspect(actor)} to be refused"
      end

      assert exists?(entry)
      assert events(org) == []
    end

    test "an admin of another site deletes nothing here", %{org: org, admin: admin} do
      form = form!(org, admin)
      entry = entry!(form, org, data: %{"email" => "ada@example.com"})
      other_admin = member(org("fr-erase-stranger"), :admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.erase_form_submissions_by_email("ada@example.com",
                 actor: other_admin,
                 tenant: org.id
               )

      assert exists?(entry)
    end

    test "refuses something that isn't an email address", %{org: org, admin: admin} do
      form = form!(org, admin)
      entry = entry!(form, org, data: %{"consent" => "yes"})

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.erase_form_submissions_by_email("yes", actor: admin, tenant: org.id)

      assert exists?(entry)
    end
  end

  describe "RetentionWorker" do
    test "prunes every form of every site", %{org: org, admin: admin} do
      form = form!(org, admin, %{retention_days: 7})
      kept = form!(org, admin)
      gone = entry!(form, org, inserted_at: days_ago(8))
      fresh = entry!(form, org, inserted_at: days_ago(1))
      kept_entry = entry!(kept, org, inserted_at: days_ago(800))

      other_org = org("fr-worker")
      other_admin = member(other_org, :admin)

      CMS.save_form_retention_settings!(%{retention_days: 30},
        actor: other_admin,
        tenant: other_org.id
      )

      other_form = form!(other_org, other_admin)
      other_gone = entry!(other_form, other_org, inserted_at: days_ago(31))
      other_fresh = entry!(other_form, other_org, inserted_at: days_ago(29))

      assert :ok = RetentionWorker.perform(%Oban.Job{})

      refute exists?(gone)
      assert exists?(fresh)
      assert exists?(kept_entry)
      refute exists?(other_gone)
      assert exists?(other_fresh)

      assert [%{metadata: %{"deleted" => 1, "form_id" => form_id}}] = events(org)
      assert form_id == form.id
      assert [%{metadata: %{"deleted" => 1}}] = events(other_org)
    end

    # #3843: a form whose prune raises, rather than returning an error, is
    # logged and skipped like one that errors, and every other form is still
    # pruned. Its cutoff is out of the database's range, so the prune's own
    # query raises.
    test "a form whose prune raises is logged and skipped", %{org: org, admin: admin} do
      broken = form!(org, admin, %{retention_days: 7})
      form = form!(org, admin, %{retention_days: 7})
      broken_entry = entry!(broken, org, inserted_at: days_ago(8))
      gone = entry!(form, org, inserted_at: days_ago(8))

      KilnCMS.Repo.query!("UPDATE forms SET retention_days = 2000000000 WHERE id = $1", [
        Ecto.UUID.dump!(broken.id)
      ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert %{failed: 1, deleted: deleted} = RetentionWorker.run()
          assert deleted >= 1
        end)

      assert log =~ "form retention: form_id=#{broken.id} org_id=#{org.id} not pruned"
      assert exists?(broken_entry)
      refute exists?(gone)
    end

    test "runs daily from the assembled crontab" do
      plugins = Keyword.fetch!(KilnCMS.Application.oban_config(), :plugins)
      assert {Oban.Plugins.Cron, cron} = List.keyfind(plugins, Oban.Plugins.Cron, 0)

      assert {"40 3 * * *", RetentionWorker} =
               List.keyfind(cron[:crontab], RetentionWorker, 1)
    end
  end
end
