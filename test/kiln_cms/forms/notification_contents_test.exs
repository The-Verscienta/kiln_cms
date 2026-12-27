defmodule KilnCMS.Forms.NotificationContentsTest do
  @moduledoc """
  A form's notification mail without the submitted answers (#3826): which
  forms get it, that nothing a visitor typed is in it, and where it links.

  Not async: the default follows `KILN_CRYPTO_PROFILE`, which is application
  config.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import Swoosh.TestAssertions

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Form
  alias KilnCMS.Crypto.TLS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.NotificationContents
  alias KilnCMS.Forms.NotificationWorker
  alias KilnCMS.Types.UnknownAtom
  alias KilnCMSWeb.Plugs.ConsoleHost

  @answers %{"diagnosis_field" => "secret-answer", "email" => "patient@example.org"}

  defp profile!(profile) do
    before = Application.get_env(:kiln_cms, TLS)
    Application.put_env(:kiln_cms, TLS, profile: profile)

    on_exit(fn ->
      if before,
        do: Application.put_env(:kiln_cms, TLS, before),
        else: Application.delete_env(:kiln_cms, TLS)
    end)
  end

  defp form!(attrs, tenant \\ KilnCMS.Accounts.default_org_id()) do
    CMS.create_form!(
      Map.merge(
        %{
          name: "HIV clinic intake",
          slug: "form-#{System.unique_integer([:positive])}",
          notify_email: "team@example.com"
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant
    )
  end

  defp args!(form) do
    submission =
      CMS.create_form_submission!(%{form_id: form.id, data: @answers},
        actor: Forms.system(),
        tenant: form.org_id
      )

    %{"form_id" => form.id, "org_id" => form.org_id, "submission_id" => submission.id}
  end

  defp sent! do
    assert_received {:email, email}
    email
  end

  # Everything a relay could read, whichever part of the mail it is in.
  defp all_text(email), do: inspect(email, limit: :infinity, printable_limit: :infinity)

  defp assert_only_a_link(email, form, args) do
    text = all_text(email)

    for private <- [
          "diagnosis_field",
          "secret-answer",
          "patient@example.org",
          "HIV clinic intake",
          form.slug,
          args["submission_id"]
        ],
        do: refute(text =~ private, "the mail holds #{private}")

    assert email.html_body =~ "/editor/forms/#{form.id}?tab=entries"
    assert email.html_body =~ "administrator"
  end

  describe "include?/2" do
    test "a form's own choice wins over the profile, and the default follows it" do
      for {choice, profile, expected} <- [
            {:include, :pq_preferred, true},
            {:include, :pq_required, true},
            {:omit, :pq_preferred, false},
            {:omit, :pq_required, false},
            {:default, :pq_preferred, true},
            {:default, :pq_required, false},
            {%UnknownAtom{value: "later"}, :pq_preferred, false}
          ] do
        assert NotificationContents.include?(%Form{notify_contents: choice}, profile) == expected
      end
    end
  end

  describe "the mail" do
    test "a new form's mail holds the answers under the default profile" do
      profile!(:pq_preferred)
      form = form!(%{})
      assert form.notify_contents == :default

      assert :ok = perform_job(NotificationWorker, args!(form))

      email = sent!()
      assert email.subject == "New submission: HIV clinic intake"
      assert email.html_body =~ "secret-answer"
      refute email.html_body =~ "/editor/forms"
    end

    test "set to omit, it holds only a link" do
      profile!(:pq_preferred)
      form = form!(%{notify_contents: :omit})
      args = args!(form)

      assert :ok = perform_job(NotificationWorker, args)

      email = sent!()
      assert email.to == [{"", "team@example.com"}]
      assert email.from == Application.fetch_env!(:kiln_cms, :email_from)
      assert_only_a_link(email, form, args)
    end

    test "by default it holds only a link under pq_required, unless the form says otherwise" do
      profile!(:pq_required)
      form = form!(%{})
      args = args!(form)

      assert :ok = perform_job(NotificationWorker, args)
      assert_only_a_link(sent!(), form, args)

      included = form!(%{notify_contents: :include})
      assert :ok = perform_job(NotificationWorker, args!(included))
      assert sent!().html_body =~ "secret-answer"
    end

    test "the choice is the form's when the job runs, not when it was queued" do
      profile!(:pq_preferred)
      form = form!(%{notify_contents: :include})
      args = args!(form)
      CMS.update_form!(form, %{notify_contents: :omit}, authorize?: false)

      assert :ok = perform_job(NotificationWorker, args)
      assert_only_a_link(sent!(), form, args)
    end

    test "a choice a later release stored still loads the form, and omits" do
      profile!(:pq_preferred)
      form = form!(%{})
      args = args!(form)

      Repo.update_all(
        from(f in "forms", where: f.id == type(^form.id, Ecto.UUID)),
        set: [notify_contents: "a_choice_no_atom_exists_for_3826"]
      )

      assert %{notify_contents: %UnknownAtom{}} =
               stored = CMS.get_form!(form.id, authorize?: false, tenant: form.org_id)

      assert :ok = perform_job(NotificationWorker, args)
      assert_only_a_link(sent!(), form, args)

      assert {:ok, %{copy: copy}} =
               Forms.Duplicate.run(stored, authorize?: false, tenant: form.org_id)

      assert copy.notify_contents == :omit
    end

    test "links to the form's own site, whose name is escaped" do
      profile!(:pq_preferred)
      slug = "clinic-#{System.unique_integer([:positive])}"

      org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Clinic <b>North</b>",
          slug: slug,
          status: :active
        })

      form = form!(%{notify_contents: :omit}, org.id)

      assert :ok = perform_job(NotificationWorker, args!(form))

      email = sent!()
      url = ConsoleHost.org_url("/editor/forms/#{form.id}?tab=entries", org)
      assert URI.parse(url).host =~ slug
      assert email.html_body =~ ~s(href="#{url}")
      refute email.html_body =~ "<b>North</b>"
    end

    test "a submission deleted before the job runs sends nothing" do
      form = form!(%{notify_contents: :omit})
      args = args!(form)

      Repo.delete_all(
        from(s in "form_submissions", where: s.id == type(^args["submission_id"], Ecto.UUID))
      )

      assert :ok = perform_job(NotificationWorker, args)
      assert_no_email_sent()
    end
  end
end
