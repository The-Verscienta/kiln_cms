defmodule KilnCMS.Forms.MailWorkersTest do
  @moduledoc """
  The two mail jobs a form submission queues: `NotificationWorker` (the admin
  copy) and `AutoresponderWorker` (the submitter's confirmation).

  `KilnCMS.FormsTest` proves both are *enqueued* under the right conditions and
  stops there, so until now nothing ran `perform/1` — which is where the parts
  that matter live. Every value in either mail is anonymous, visitor-supplied
  input: the notification builds its table by string concatenation and relies
  entirely on its own `h/1` to escape it, and both re-fetch the form at
  *perform* time, so a form deleted or switched off between enqueue and run
  must send nothing rather than crash a job that will then retry four times.

  Since #2992 a job carries the submission's id and the worker reads the
  submission back, so the visitor's data never sits in `oban_jobs`. The
  "legacy jobs" block runs the shape queued before that (`data`, and the
  autoresponder's `to`, in the args), which both workers no longer read
  (#3445): they cancel it, visibly, rather than complete it unsent.

  Since #3051 both workers ask the suppression lists at send time: a
  suppressed address completes the job unsent, and a list that cannot be read
  fails it, which retries.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import Swoosh.TestAssertions

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.Autoresponder
  alias KilnCMS.Forms.AutoresponderWorker
  alias KilnCMS.Forms.NotificationWorker
  alias KilnCMS.Mail

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "form-mail-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp form!(attrs \\ %{}, fields \\ []) do
    actor = admin()

    form =
      CMS.create_form!(
        Map.merge(%{name: "Contact", slug: "form-#{System.unique_integer([:positive])}"}, attrs),
        actor: actor
      )

    for {field, position} <- Enum.with_index(fields) do
      CMS.create_form_field!(
        Map.merge(%{form_id: form.id, position: position}, field),
        actor: actor
      )
    end

    form
  end

  # A second site, to show the `org_id` arg really scopes the re-fetch. The
  # *fallback* it guards (`args["org_id"] || default_org_id()`) is not
  # observable here: this build is fail-open, where a nil tenant reads globally
  # and finds the row by its unique id anyway — only the strict build
  # (`KILN_STRICT_TEST`, its own smoke suite) can tell those two apart.
  defp other_org do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: "other",
      slug: "other-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  # The autoresponder's subject/body reference `[field:<name>]` tokens, and the
  # config-time validation only knows the fields that exist at *this* save — so
  # the fields have to be created before the autoresponder attrs are set, not
  # alongside them (same ordering `KilnCMS.FormsTest` needs).
  defp autoresponder_form!(attrs, fields) do
    form = form!(%{}, fields)

    CMS.update_form!(CMS.get_form!(form.id, authorize?: false), attrs, authorize?: false)
  end

  # A stored submission, recorded the way `Forms.submit/3` records one, and
  # the args a job queued for it carries (#2992).
  defp submission!(form, data) do
    submission =
      CMS.create_form_submission!(%{form_id: form.id, data: data},
        actor: Forms.system(),
        tenant: form.org_id,
        context: %{kiln_form_fields: Autoresponder.fields_for_form(form.id, form.org_id)}
      )

    assert submission.status == :new
    submission
  end

  defp args!(form, data) do
    %{
      "form_id" => form.id,
      "org_id" => form.org_id,
      "submission_id" => submission!(form, data).id
    }
  end

  defp job_row(id), do: Repo.one!(from(j in Oban.Job, where: j.id == ^id))

  defp simple_autoresponder_form! do
    autoresponder_form!(
      %{
        autoresponder_enabled: true,
        autoresponder_subject: "Thanks!",
        autoresponder_body: "<p>Hi.</p>"
      },
      [%{name: "email", label: "Email", field_type: :email}]
    )
  end

  # A job inserted for real and run through the queue, so the worker's own
  # write to its row (`PrivateArgs.finishing/3`) happens: `perform_job/3`
  # builds a job with no id, which that write leaves alone.
  defp insert!(worker, args), do: args |> worker.new() |> Oban.insert!()

  describe "NotificationWorker" do
    test "goes out through the site's own relay when it has one (#1322)" do
      form = form!(%{name: "Contact", notify_email: "team@example.com"})
      org_id = KilnCMS.Accounts.default_org_id()

      CMS.save_site_mail_relay!(
        %{host: "smtp.example.com", from_email: "forms@site.example"},
        tenant: org_id,
        authorize?: false
      )

      assert :ok = perform_job(NotificationWorker, args!(form, %{"message" => "hello"}))

      assert_received {:site_relay_email, %{from: {_name, "forms@site.example"}}, config}
      assert config[:relay] == "smtp.example.com"
      assert_no_email_sent()
    end

    test "mails notify_email a table of the submission" do
      form = form!(%{name: "Contact", notify_email: "team@example.com"})

      assert :ok = perform_job(NotificationWorker, args!(form, %{"message" => "hello"}))

      assert_email_sent(fn email ->
        assert email.to == [{"", "team@example.com"}]
        assert email.from == Application.fetch_env!(:kiln_cms, :email_from)
        assert email.subject == "New submission: Contact"
        assert email.html_body =~ "<strong>message</strong>"
        assert email.html_body =~ "hello"
      end)
    end

    test "escapes the visitor's keys and values, and the form name, into the table" do
      form = form!(%{name: "Contact <b>us</b>", notify_email: "team@example.com"})

      assert :ok =
               perform_job(
                 NotificationWorker,
                 args!(form, %{
                   "<img src=x onerror=\"alert(1)\">" => "<script>alert(\"xss\")</script>"
                 })
               )

      assert_email_sent(fn email ->
        # The whole point of `h/1`: nothing a visitor typed reaches the admin's
        # mail client as live markup. Asserting the escaped forms are *present*
        # would pass on a body that also contained the raw tag, so assert the
        # raw ones are absent too.
        refute email.html_body =~ "<script>"
        refute email.html_body =~ "<img"
        refute email.html_body =~ "onerror=\"alert"
        assert email.html_body =~ "&lt;script&gt;alert(&quot;xss&quot;)&lt;/script&gt;"
        assert email.html_body =~ "&lt;img src=x onerror=&quot;alert(1)&quot;&gt;"

        # The form name is the site's own copy rather than the visitor's, but it
        # goes through the same table and is escaped with it. (A `refute` returns
        # false, and Swoosh requires this function to end truthy — so the
        # positive assertion goes last.)
        refute email.html_body =~ "<b>us</b>"
        assert email.html_body =~ "&lt;b&gt;us&lt;/b&gt;"
      end)
    end

    test "a checkboxes list and a decimal render as joined text (#2261)" do
      form = form!(%{notify_email: "team@example.com"})

      assert :ok =
               perform_job(
                 NotificationWorker,
                 args!(form, %{"topics" => ["a", "b"], "amount" => 2.5})
               )

      assert_email_sent(fn email ->
        assert email.html_body =~ "a, b"
        assert email.html_body =~ "2.5"
      end)
    end

    test "a non-string value still renders (data comes back from the stored JSON)" do
      form = form!(%{notify_email: "team@example.com"})

      assert :ok =
               perform_job(NotificationWorker, args!(form, %{"agree" => true, "count" => 3}))

      assert_email_sent(fn email ->
        assert email.html_body =~ "true"
        assert email.html_body =~ "3"
      end)
    end

    test "a pre-#336 job carrying no org_id is still delivered" do
      form = form!(%{notify_email: "team@example.com"})

      args = Map.delete(args!(form, %{"message" => "hi"}), "org_id")

      assert :ok = perform_job(NotificationWorker, args)

      assert_email_sent(fn email -> assert email.to == [{"", "team@example.com"}] end)
    end

    test "the org_id in the args is what scopes the re-fetch" do
      form = form!(%{notify_email: "team@example.com"})
      args = Map.put(args!(form, %{"message" => "hi"}), "org_id", other_org().id)

      assert :ok = perform_job(NotificationWorker, args)

      assert_no_email_sent()
    end

    test "sends nothing when the form has no notify_email, or lost it since enqueue" do
      never_had_one = form!()

      assert :ok = perform_job(NotificationWorker, args!(never_had_one, %{"message" => "hi"}))

      switched_off = form!(%{notify_email: "team@example.com"})
      args = args!(switched_off, %{"message" => "hi"})

      CMS.update_form!(CMS.get_form!(switched_off.id, authorize?: false), %{notify_email: ""},
        authorize?: false
      )

      assert :ok = perform_job(NotificationWorker, args)

      assert_no_email_sent()
    end

    test "a form deleted between enqueue and run is :ok, not a failing job" do
      assert :ok =
               perform_job(NotificationWorker, %{
                 "form_id" => Ecto.UUID.generate(),
                 "submission_id" => Ecto.UUID.generate()
               })

      assert_no_email_sent()
    end

    test "a submission deleted between enqueue and run sends nothing, and the job is done" do
      form = form!(%{notify_email: "team@example.com"})
      args = args!(form, %{"message" => "hi"})

      CMS.get_form_submission!(args["submission_id"], authorize?: false, tenant: form.org_id)
      |> CMS.destroy_form_submission!(authorize?: false, tenant: form.org_id)

      assert :ok = perform_job(NotificationWorker, args)
      assert_no_email_sent()
    end

    test "a submission marked spam between enqueue and run sends nothing" do
      form = form!(%{notify_email: "team@example.com"})
      args = args!(form, %{"message" => "hi"})

      CMS.get_form_submission!(args["submission_id"], authorize?: false, tenant: form.org_id)
      |> CMS.mark_form_submission_spam!(authorize?: false, tenant: form.org_id)

      assert :ok = perform_job(NotificationWorker, args)
      assert_no_email_sent()
    end

    test "backoff is the shared mail schedule, not Oban's default" do
      assert NotificationWorker.backoff(%Oban.Job{attempt: 1}) ==
               KilnCMS.Mail.backoff_seconds(1)

      assert NotificationWorker.backoff(%Oban.Job{attempt: 4}) ==
               KilnCMS.Mail.backoff_seconds(4)
    end
  end

  describe "AutoresponderWorker" do
    test "mails the submitter their rendered confirmation" do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks, [field:name]!",
            autoresponder_body: "<p>We got it, [field:name] — from [form-name].</p>"
          },
          [
            %{name: "name", label: "Name", field_type: :select, options: ["Ada"]},
            %{name: "email", label: "Email", field_type: :email}
          ]
        )

      assert :ok =
               perform_job(
                 AutoresponderWorker,
                 args!(form, %{"name" => "Ada", "email" => "ada@example.com"})
               )

      assert_email_sent(fn email ->
        # Addressed to the submitter, not to the form's notify_email — the one
        # difference from its twin that a swapped argument would silently undo.
        assert email.to == [{"", "ada@example.com"}]
        assert email.from == Application.fetch_env!(:kiln_cms, :email_from)
        assert email.subject == "Thanks, Ada!"
        assert email.html_body == "<p>We got it, Ada — from Contact.</p>"
      end)
    end

    test "a field renamed after the template was saved still renders its value (#2343)" do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks, [field:name]!",
            autoresponder_body: "<p>Hi [field:name].</p>"
          },
          [
            %{name: "name", label: "Name", field_type: :select, options: ["Ada"]},
            %{name: "email", label: "Email", field_type: :email}
          ]
        )

      admin = admin()
      name = form.id |> CMS.form_fields_for!(actor: admin) |> Enum.find(&(&1.name == "name"))
      CMS.update_form_field!(name, %{name: "full_name"}, actor: admin)

      # Submissions from now on carry the value under the new key.
      assert :ok =
               perform_job(
                 AutoresponderWorker,
                 args!(form, %{"full_name" => "Ada", "email" => "ada@example.com"})
               )

      assert_email_sent(fn email ->
        assert email.subject == "Thanks, Ada!"
        assert email.html_body == "<p>Hi Ada.</p>"
      end)
    end

    test "the mail carries the escaped body and a header-safe subject" do
      # An option is the admin's own text, and may still hold markup or a line
      # break.
      option = "Ada\r\nBcc: other@example.com <script>alert(1)</script>"

      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks, [field:name]!",
            autoresponder_body: "<p>Hi [field:name].</p>"
          },
          [
            %{name: "name", label: "Name", field_type: :select, options: [option]},
            %{name: "email", label: "Email", field_type: :email}
          ]
        )

      assert :ok =
               perform_job(
                 AutoresponderWorker,
                 args!(form, %{"name" => option, "email" => "ada@example.com"})
               )

      assert_email_sent(fn email ->
        # `Autoresponder.render/3` decides both of these; this asserts the
        # worker mails *that* rendering rather than re-deriving either.
        refute email.subject =~ "\r"
        refute email.subject =~ "\n"
        refute email.html_body =~ "<script>"
        assert email.html_body =~ "&lt;script&gt;"
      end)
    end

    test "text a visitor typed is not in the mail, whatever the saved template names" do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks",
            autoresponder_body: "We got it."
          },
          [
            %{name: "message", label: "Message", field_type: :text},
            %{name: "email", label: "Email", field_type: :email}
          ]
        )

      # A template from a release that still accepted the token.
      Ash.Seed.update!(form, %{
        autoresponder_subject: "Thanks[field:message]",
        autoresponder_body: "<p>You wrote: [field:message]</p>"
      })

      assert :ok =
               perform_job(
                 AutoresponderWorker,
                 args!(form, %{"message" => "typed-words", "email" => "ada@example.com"})
               )

      assert_email_sent(fn email ->
        assert email.subject == "Thanks"
        assert email.html_body == "<p>You wrote: </p>"
      end)
    end

    test "a pre-#336 job carrying no org_id is still delivered, tokens and all" do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks, [field:name]!",
            autoresponder_body: "<p>Hi [field:name].</p>"
          },
          [
            %{name: "name", label: "Name", field_type: :select, options: ["Ada"]},
            %{name: "email", label: "Email", field_type: :email}
          ]
        )

      args =
        form
        |> args!(%{"name" => "Ada", "email" => "ada@example.com"})
        |> Map.delete("org_id")

      assert :ok = perform_job(AutoresponderWorker, args)

      # The fields read is the one that would come back empty on a wrong
      # tenant: the mail would still send, with the token unresolved.
      assert_email_sent(fn email -> assert email.subject == "Thanks, Ada!" end)
    end

    test "the org_id in the args is what scopes the re-fetch" do
      form = simple_autoresponder_form!()
      args = Map.put(args!(form, %{"email" => "ada@example.com"}), "org_id", other_org().id)

      assert :ok = perform_job(AutoresponderWorker, args)

      assert_no_email_sent()
    end

    test "an autoresponder switched off between enqueue and run sends nothing" do
      form = simple_autoresponder_form!()
      args = args!(form, %{"email" => "ada@example.com"})

      CMS.update_form!(CMS.get_form!(form.id, authorize?: false), %{autoresponder_enabled: false},
        authorize?: false
      )

      assert :ok = perform_job(AutoresponderWorker, args)

      assert_no_email_sent()
    end

    test "an email field removed between enqueue and run sends nothing (eligibility is re-asked)" do
      form = simple_autoresponder_form!()
      args = args!(form, %{"email" => "ada@example.com"})

      admin = admin()

      form.id
      |> CMS.form_fields_for!(actor: admin)
      |> Enum.each(&CMS.destroy_form_field!(&1, actor: admin))

      assert :ok = perform_job(AutoresponderWorker, args)

      assert_no_email_sent()
    end

    # A form with a text field above its email field, a submission that filled
    # both, and the text field made an email field before the job runs.
    defp retyped_before_run!(text) do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks!",
            autoresponder_body: "<p>Hi.</p>"
          },
          [
            %{name: "note", label: "Note", field_type: :string},
            %{name: "email", label: "Email", field_type: :email}
          ]
        )

      args = args!(form, %{"note" => text, "email" => "ada@example.com"})
      admin = admin()
      note = form.id |> CMS.form_fields_for!(actor: admin) |> hd()
      CMS.update_form_field!(note, %{field_type: :email}, actor: admin)
      args
    end

    test "a text answer is no recipient once its field is an email field" do
      for text <- ["words <other@example.com>", "other@example.com", "just words"] do
        args = retyped_before_run!(text)
        assert :ok = perform_job(AutoresponderWorker, args)
        assert_no_email_sent()
      end
    end

    test "an entry that was charged for no address is sent nothing" do
      form = simple_autoresponder_form!()

      submission =
        CMS.create_form_submission!(
          %{form_id: form.id, data: %{"email" => "ada@example.com"}},
          actor: Forms.system(),
          tenant: form.org_id
        )

      args = %{
        "form_id" => form.id,
        "org_id" => form.org_id,
        "submission_id" => submission.id
      }

      Logger.put_module_level(AutoresponderWorker, :info)
      on_exit(fn -> Logger.delete_module_level(AutoresponderWorker) end)
      log = capture_log(fn -> assert :ok = perform_job(AutoresponderWorker, args) end)
      assert log =~ "doesn't say which address was charged"
      refute log =~ "ada@example.com"
      assert_no_email_sent()
    end

    test "an address with a tag gets the mail, with its token empty" do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks",
            autoresponder_body: "<p>To [field:email].</p>"
          },
          [%{name: "email", label: "Email", field_type: :email}]
        )

      args = args!(form, %{"email" => "Ada+some.words/here@example.com"})
      assert :ok = perform_job(AutoresponderWorker, args)

      assert_email_sent(fn email ->
        assert email.to == [{"", "Ada+some.words/here@example.com"}]
        assert email.html_body == "<p>To .</p>"
      end)
    end

    test "a form deleted between enqueue and run is :ok, not a failing job" do
      assert :ok =
               perform_job(AutoresponderWorker, %{
                 "form_id" => Ecto.UUID.generate(),
                 "submission_id" => Ecto.UUID.generate()
               })

      assert_no_email_sent()
    end

    test "a submission deleted between enqueue and run sends nothing, and the job is done" do
      form = simple_autoresponder_form!()
      args = args!(form, %{"email" => "ada@example.com"})

      CMS.get_form_submission!(args["submission_id"], authorize?: false, tenant: form.org_id)
      |> CMS.destroy_form_submission!(authorize?: false, tenant: form.org_id)

      assert :ok = perform_job(AutoresponderWorker, args)
      assert_no_email_sent()
    end

    test "a submission marked spam between enqueue and run sends nothing" do
      form = simple_autoresponder_form!()
      args = args!(form, %{"email" => "ada@example.com"})

      CMS.get_form_submission!(args["submission_id"], authorize?: false, tenant: form.org_id)
      |> CMS.mark_form_submission_spam!(authorize?: false, tenant: form.org_id)

      assert :ok = perform_job(AutoresponderWorker, args)
      assert_no_email_sent()
    end

    test "backoff is the shared mail schedule, not Oban's default" do
      assert AutoresponderWorker.backoff(%Oban.Job{attempt: 1}) ==
               KilnCMS.Mail.backoff_seconds(1)

      assert AutoresponderWorker.backoff(%Oban.Job{attempt: 4}) ==
               KilnCMS.Mail.backoff_seconds(4)
    end
  end

  describe "legacy jobs, queued before 1.11 with the data in their args (#3445)" do
    # No longer read. Each is cancelled, not completed: a completed job would
    # be a mail lost without a trace, a cancelled one is listed as a delivery
    # failure on /editor/mail.
    test "a notification job is cancelled unsent, listed as a failure, and forgets its data" do
      form = form!(%{notify_email: "team@example.com"})

      job =
        insert!(NotificationWorker, %{
          "form_id" => form.id,
          "org_id" => form.org_id,
          "data" => %{"message" => "legacy-secret"}
        })

      drain_mail()

      assert_no_email_sent()
      row = job_row(job.id)
      assert row.state == "cancelled"
      assert row.args == %{"form_id" => form.id, "org_id" => form.org_id, "unsent" => true}
      assert [error] = row.errors
      assert error["error"] =~ "queued by a release before 1.11"
      refute error["error"] =~ "legacy-secret"

      assert Enum.any?(Mail.recent_delivery_failures(100), fn failure ->
               failure.state == "cancelled" and
                 failure.reason =~ "notification not sent"
             end)
    end

    test "an autoresponder job is cancelled unsent and forgets its data and address" do
      form = simple_autoresponder_form!()

      job =
        insert!(AutoresponderWorker, %{
          "form_id" => form.id,
          "org_id" => form.org_id,
          "to" => "legacy@example.com",
          "data" => %{"email" => "legacy@example.com"}
        })

      drain_mail()

      assert_no_email_sent()
      row = job_row(job.id)
      assert row.state == "cancelled"
      assert row.args == %{"form_id" => form.id, "org_id" => form.org_id, "unsent" => true}
      assert [error] = row.errors
      assert error["error"] =~ "confirmation not sent"
      refute String.downcase(error["error"]) =~ "legacy@example.com"
    end

    test "both are listed for the job's own site, as unsent" do
      form = form!(%{notify_email: "team@example.com"})

      for worker <- [NotificationWorker, AutoresponderWorker] do
        insert!(worker, %{
          "form_id" => form.id,
          "org_id" => form.org_id,
          "data" => %{"message" => "legacy-secret"}
        })
      end

      drain_mail()

      assert [%{unsent: true, state: "cancelled"}, %{unsent: true, state: "cancelled"}] =
               failures = Mail.recent_site_delivery_failures(form.org_id)

      assert Enum.any?(failures, &(&1.reason =~ "notification not sent"))
      assert Enum.any?(failures, &(&1.reason =~ "confirmation not sent"))
      assert Mail.recent_site_delivery_failures(Ecto.UUID.generate()) == []
    end

    # The row is written before Oban records the cancel (#3888): a node lost
    # in between leaves it without its data, and Lifeline re-queues it.
    test "one re-queued after its data was dropped is cancelled again, not completed" do
      form = form!(%{notify_email: "team@example.com"})

      for worker <- [NotificationWorker, AutoresponderWorker] do
        job =
          insert!(worker, %{
            "form_id" => form.id,
            "org_id" => form.org_id,
            "data" => %{"message" => "legacy-secret"}
          })

        assert {:cancel, _reason} = worker.perform(job)
        assert job_row(job.id).state == "available"
        refute Map.has_key?(job_row(job.id).args, "data")

        drain_mail()

        assert job_row(job.id).state == "cancelled"
      end

      assert_no_email_sent()
    end

    test "a job without a form_id or org_id is cancelled all the same" do
      for worker <- [NotificationWorker, AutoresponderWorker] do
        assert {:cancel, reason} =
                 perform_job(worker, %{"to" => "a@example.com", "data" => %{"m" => "x"}})

        assert reason =~ "before 1.11"
      end

      assert_no_email_sent()
    end
  end

  describe "new jobs carry ids, not the submission (#2992)" do
    test "a finished notification job's row is the three ids, before and after" do
      form = form!(%{notify_email: "team@example.com"})
      args = args!(form, %{"message" => "new-secret"})
      job = insert!(NotificationWorker, args)

      Oban.drain_queue(queue: :mail)

      assert_email_sent(fn email -> assert email.html_body =~ "new-secret" end)
      row = job_row(job.id)
      assert row.state == "completed"
      assert row.args == args
      refute inspect(row) =~ "new-secret"
    end

    test "a finished autoresponder job's row is the three ids, and holds no address or data" do
      form =
        autoresponder_form!(
          %{
            autoresponder_enabled: true,
            autoresponder_subject: "Thanks!",
            autoresponder_body: "<p>Hi.</p>"
          },
          [
            %{name: "email", label: "Email", field_type: :email},
            %{name: "message", label: "Message", field_type: :string}
          ]
        )

      args = args!(form, %{"email" => "ada@example.com", "message" => "new-secret"})
      job = insert!(AutoresponderWorker, args)

      Oban.drain_queue(queue: :mail)

      assert_email_sent(fn email -> assert email.to == [{"", "ada@example.com"}] end)
      row = job_row(job.id)
      assert row.state == "completed"
      assert row.args == args
      assert Enum.sort(Map.keys(row.args)) == ["form_id", "org_id", "submission_id"]
      refute inspect(row) =~ "ada@example.com"
      refute inspect(row) =~ "new-secret"
    end
  end

  describe "the suppression lists (#3051)" do
    defp suppress!(address), do: Mail.suppress_recipient!(%{email: address}, authorize?: false)

    defp suppress_on_site!(address, org_id),
      do: Mail.suppress_site_recipient!(%{email: address}, tenant: org_id, authorize?: false)

    defp failed_job_ids, do: Enum.map(Mail.recent_delivery_failures(100), & &1.id)

    # Mail jobs are drained as the queue would run them: a raise is caught by
    # Oban and recorded in the row's `errors`.
    defp drain_mail, do: capture_log(fn -> Oban.drain_queue(queue: :mail) end)

    defp retry_now!(job_id, attempt) do
      Repo.update_all(from(j in Oban.Job, where: j.id == ^job_id),
        set: [state: "available", attempt: attempt, scheduled_at: DateTime.utc_now()]
      )
    end

    test "a notify_email on the instance-wide list is not sent, and the job completes" do
      form = form!(%{notify_email: "team@example.com"})
      job = insert!(NotificationWorker, args!(form, %{"message" => "hi"}))

      # Case-insensitive, as every lookup of the list is.
      suppress!("TEAM@EXAMPLE.COM")
      log = drain_mail()

      assert_no_email_sent()
      # A skip, not a cancel: a cancelled mail job is listed as a delivery
      # failure on /editor/mail, and nothing failed.
      assert job_row(job.id).state == "completed"
      refute job.id in failed_job_ids()
      assert log =~ "[warning]"
      assert log =~ "form notification job #{job.id} not sent"
      refute String.downcase(log) =~ "team@example.com"
    end

    test "a submitter's address on the instance-wide list is not sent, and the job completes" do
      form = simple_autoresponder_form!()
      job = insert!(AutoresponderWorker, args!(form, %{"email" => "ada@example.com"}))

      suppress!("ADA@EXAMPLE.COM")

      # The skip is logged at info (a visitor's bounced address is the list
      # working), below the test env's `:warning`; a per-module level reaches
      # it without lowering the level every other test relies on.
      Logger.put_module_level(AutoresponderWorker, :info)

      log =
        try do
          drain_mail()
        after
          Logger.delete_module_level(AutoresponderWorker)
        end

      assert_no_email_sent()
      assert job_row(job.id).state == "completed"
      refute job.id in failed_job_ids()
      assert log =~ "[info]"
      assert log =~ "form autoresponder job #{job.id} not sent"
      refute String.downcase(log) =~ "ada@example.com"
    end

    test "the form's site's own list stops both mails" do
      form = form!(%{notify_email: "team@example.com"})
      suppress_on_site!("team@example.com", form.org_id)

      capture_log(fn ->
        assert :ok = perform_job(NotificationWorker, args!(form, %{"message" => "hi"}))
      end)

      responder = simple_autoresponder_form!()
      suppress_on_site!("ada@example.com", responder.org_id)

      assert :ok =
               perform_job(AutoresponderWorker, args!(responder, %{"email" => "ada@example.com"}))

      assert_no_email_sent()
    end

    test "another site's list does not stop this site's form mail" do
      other = other_org()
      form = form!(%{notify_email: "team@example.com"})
      responder = simple_autoresponder_form!()
      suppress_on_site!("team@example.com", other.id)
      suppress_on_site!("ada@example.com", other.id)

      assert :ok = perform_job(NotificationWorker, args!(form, %{"message" => "hi"}))
      assert_email_sent(fn email -> assert email.to == [{"", "team@example.com"}] end)

      assert :ok =
               perform_job(AutoresponderWorker, args!(responder, %{"email" => "ada@example.com"}))

      assert_email_sent(fn email -> assert email.to == [{"", "ada@example.com"}] end)
    end

    test "a list that cannot be read raises, for either worker, and sends nothing" do
      form = form!(%{notify_email: "team@example.com"})
      responder = simple_autoresponder_form!()
      notification = args!(form, %{"message" => "hi"})
      autoresponse = args!(responder, %{"email" => "ada@example.com"})

      # A lost grant on the list: `Mail.suppressed?/2` reads it with
      # `authorize_with: :error`, so the refusal raises rather than reading as
      # "not suppressed".
      for {worker, args} <- [
            {NotificationWorker, notification},
            {AutoresponderWorker, autoresponse}
          ] do
        assert_raise Ash.Error.Forbidden, fn ->
          Mail.with_actor(nil, fn -> perform_job(worker, args) end)
        end
      end

      assert_no_email_sent()

      # Not vacuous: with the list readable, both deliver.
      assert :ok = perform_job(NotificationWorker, notification)
      assert :ok = perform_job(AutoresponderWorker, autoresponse)
      assert_email_sent(fn email -> assert email.to == [{"", "team@example.com"}] end)
      assert_email_sent(fn email -> assert email.to == [{"", "ada@example.com"}] end)
    end

    test "an unreadable list leaves the job retryable, with no address in its errors" do
      form = simple_autoresponder_form!()
      job = insert!(AutoresponderWorker, args!(form, %{"email" => "ada@example.com"}))

      Mail.with_actor(nil, fn -> drain_mail() end)

      row = job_row(job.id)
      assert row.state == "retryable"
      assert_no_email_sent()
      # The test build shows policy breakdowns (`show_policy_breakdowns?`), the
      # wordiest a Forbidden gets; the stored error still names no address.
      assert [_error] = row.errors
      refute String.downcase(inspect(row.errors)) =~ "ada@example.com"

      # The retry, with the list readable again, sends.
      retry_now!(job.id, row.attempt)
      drain_mail()

      assert_email_sent(fn email -> assert email.to == [{"", "ada@example.com"}] end)
      assert job_row(job.id).state == "completed"
    end
  end

  describe "a job holding neither shape (#2992)" do
    # A legacy job whose data `finishing/3` already dropped, re-queued by
    # Lifeline: an earlier release may have sent its mail, so it completes (a
    # cancelled mail job reads as a delivery failure on /editor/mail) rather
    # than crashing on every remaining attempt, and leaves a warning naming
    # the job and the form.
    test "both workers complete it, send nothing, and warn" do
      form_id = Ecto.UUID.generate()
      args = %{"form_id" => form_id, "org_id" => Ecto.UUID.generate()}

      log =
        capture_log(fn ->
          assert :ok = perform_job(NotificationWorker, args)
          assert :ok = perform_job(AutoresponderWorker, args)
        end)

      assert_no_email_sent()
      assert log =~ "[warning]"
      assert log =~ "form notification job"
      assert log =~ "form autoresponder job"
      assert log =~ "(form #{form_id})"
    end
  end
end
