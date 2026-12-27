defmodule KilnCMS.Notifications.MailContentsTest do
  @moduledoc """
  Workflow and task mail without its contents: when it is chosen, that nothing
  about the event is in any part of the mail, and where it links.

  Every mail here is queued by the action that causes it and sent by its
  worker. Not async: the mode is application config.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Crypto.TLS
  alias KilnCMS.Notifications.MailContents
  alias KilnCMS.Notifications.TaskDigestWorker
  alias KilnCMS.Notifications.WorkflowMailWorker

  @title "Confidential headline"
  @comment "Whispered remark"
  @task_note "Sensitive instruction"
  @actor "Ottoline Quillfeather"

  @inbox_subject "New notification in Kiln"
  @tasks_subject "You have open tasks in Kiln"

  setup do
    before = for key <- [MailContents, TLS], do: {key, Application.get_env(:kiln_cms, key)}

    on_exit(fn ->
      for {key, value} <- before do
        if value,
          do: Application.put_env(:kiln_cms, key, value),
          else: Application.delete_env(:kiln_cms, key)
      end
    end)
  end

  defp put_mode(mode), do: Application.put_env(:kiln_cms, MailContents, mode: mode)
  defp put_profile(profile), do: Application.put_env(:kiln_cms, TLS, profile: profile)

  defp unique, do: System.unique_integer([:positive])
  defp tenant, do: Accounts.default_org_id()
  defp drain, do: KilnCMS.DataCase.drain_oban()

  defp user(role, name \\ nil) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "mail-contents-#{unique()}@example.com",
      name: name || "Person #{unique()}",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp page!(author) do
    CMS.create_page!(
      %{
        title: @title,
        slug: "mail-contents-#{unique()}",
        blocks: [%{"_type" => "quote", "text" => "A quote"}]
      },
      actor: author
    )
  end

  defp block_id(page), do: page.blocks |> hd() |> Map.fetch!(:value) |> Map.fetch!(:id)

  defp comment!(page, body, actor) do
    CMS.add_comment!(
      %{content_type: "page", content_id: page.id, block_id: block_id(page), body: body},
      actor: actor
    )
  end

  defp assign!(page, assignee, actor) do
    {:ok, task} =
      CMS.assign_task(
        %{
          content_type: "page",
          content_id: page.id,
          block_id: block_id(page),
          assignee_id: assignee.id,
          note: @task_note,
          due_on: Date.utc_today()
        },
        actor: actor
      )

    task
  end

  defp emails do
    Stream.repeatedly(fn ->
      receive do
        {:email, email} -> email
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
  end

  # The one mail `user` gets once the queue has run.
  defp mail_to(user) do
    drain()
    address = to_string(user.email)
    assert [email] = Enum.filter(emails(), fn mail -> [{"", address}] == mail.to end)
    email
  end

  defp clear do
    drain()
    emails()
  end

  # Runs each event for real. Returns `{mail, page}`.
  defp send_mail("submitted_for_review") do
    admin = user(:admin)
    editor = user(:editor, @actor)
    page = page!(editor)
    CMS.submit_page_for_review!(page, %{}, actor: editor)
    {mail_to(admin), page}
  end

  defp send_mail("published") do
    author = user(:editor)
    page = page!(author)
    CMS.publish_page!(page, %{}, actor: user(:admin, @actor))
    {mail_to(author), page}
  end

  defp send_mail("returned_to_draft") do
    author = user(:editor)
    page = author |> page!() |> CMS.submit_page_for_review!(%{}, actor: author)
    clear()
    CMS.return_page_to_draft!(page, %{}, actor: user(:admin, @actor))
    {mail_to(author), page}
  end

  defp send_mail("comment_added") do
    author = user(:editor)
    page = page!(author)
    comment!(page, @comment, user(:editor, @actor))
    {mail_to(author), page}
  end

  defp send_mail("comment_resolved") do
    participant = user(:editor)
    author = user(:editor, @actor)
    page = page!(author)
    root = comment!(page, @comment, participant)
    clear()
    CMS.resolve_comment!(root, %{}, actor: author)
    {mail_to(participant), page}
  end

  defp send_mail("comment_mention") do
    mentioned = user(:editor)
    handle = String.replace(String.downcase(mentioned.name), ~r/[^a-z0-9]/, "")
    page = page!(user(:editor))
    comment!(page, "#{@comment} @#{handle}", user(:editor, @actor))
    {mail_to(mentioned), page}
  end

  defp send_mail("assigned") do
    assignee = user(:editor)
    page = page!(user(:editor))
    assign!(page, assignee, user(:editor, @actor))
    {mail_to(assignee), page}
  end

  defp send_mail("digest") do
    assignee = user(:editor)
    page = page!(user(:editor))
    assign!(page, assignee, user(:editor, @actor))
    clear()
    :ok = TaskDigestWorker.send_digests(tenant(), Date.add(Date.utc_today(), 3))
    {mail_to(assignee), page}
  end

  # What a relay reads besides the addresses.
  defp on_the_wire(email) do
    Enum.join(
      [email.subject, email.html_body, email.text_body, inspect(email.headers)],
      "\n"
    )
  end

  @events WorkflowMailWorker.events() ++ ["assigned", "digest"]

  describe "mode/1" do
    test "unset, the crypto profile decides" do
      Application.delete_env(:kiln_cms, MailContents)
      assert MailContents.mode(:pq_preferred) == :full
      assert MailContents.mode(:pq_required) == :minimal

      put_profile(:pq_required)
      assert MailContents.mode() == :minimal
    end

    test "a setting wins over the profile, either way" do
      put_mode(:full)
      assert MailContents.mode(:pq_required) == :full

      put_mode(:minimal)
      assert MailContents.mode(:pq_preferred) == :minimal
    end

    test "a configured value that is no mode is minimal" do
      put_mode("full")
      assert MailContents.mode(:pq_preferred) == :minimal
    end
  end

  for event <- @events do
    describe "#{event} mail" do
      @event event

      test "full, the default: names the document and links to it or lists it" do
        {email, page} = send_mail(@event)

        assert email.html_body =~ @title
        assert email.html_body =~ "/editor/content/page/#{page.id}"
        assert email.text_body == nil
        refute email.headers["Message-ID"] =~ "notification-"
      end

      test "minimal: nothing about the event in the subject, either body or a header" do
        put_mode(:minimal)
        {email, page} = send_mail(@event)
        wire = on_the_wire(email)

        for private <- [
              @title,
              @comment,
              @task_note,
              @actor,
              page.id,
              page.slug,
              block_id(page),
              "/editor/content",
              "page",
              "quote",
              "workflow-",
              "task-",
              Date.to_iso8601(Date.utc_today())
            ],
            do: refute(wire =~ private, "the #{@event} mail holds #{private}")

        {subject, path} =
          if @event == "digest",
            do: {@tasks_subject, "/editor/tasks"},
            else: {@inbox_subject, "/editor/inbox"}

        assert email.subject == subject
        assert [_, url] = Regex.run(~r/href="([^"]+)"/, email.html_body)
        assert String.ends_with?(url, path)
        assert email.text_body =~ url
        assert email.headers["Message-ID"] =~ "<notification-"
      end
    end
  end

  test "minimal: every inbox event sends the same subject and bodies" do
    put_mode(:minimal)

    assert [_one_text] =
             (@events -- ["digest"])
             |> Enum.map(fn event ->
               {email, _page} = send_mail(event)
               {email.subject, email.html_body, email.text_body}
             end)
             |> Enum.uniq()
  end

  test "mail queued before the change follows it" do
    admin = user(:admin)
    editor = user(:editor)
    CMS.submit_page_for_review!(page!(editor), %{}, actor: editor)

    put_profile(:pq_required)
    assert mail_to(admin).subject == @inbox_subject
  end

  test "minimal: a muted event still sends nothing" do
    put_mode(:minimal)
    author = user(:editor)
    CMS.publish_page!(page!(author), %{}, actor: user(:admin))
    Ash.Seed.update!(author, %{notify_on_publish: false})
    drain()

    refute Enum.any?(emails(), &(&1.to == [{"", to_string(author.email)}]))
  end

  describe "minimal_email/2" do
    test "links to the site's own host" do
      org =
        Ash.Seed.seed!(Accounts.Organization, %{
          name: "Riverside HIV Clinic",
          slug: "riverside-#{unique()}"
        })

      assert {:ok, email} = MailContents.minimal_email(org.id, :inbox)
      assert email.html_body =~ "//#{org.slug}."
      refute on_the_wire(email) =~ org.name

      # A job with no site is the default one's.
      assert {:ok, default} = MailContents.minimal_email(nil, :inbox)
      assert {:ok, ^default} = MailContents.minimal_email(tenant(), :inbox)
    end

    test "a site that cannot be read is an error, so the job retries" do
      assert {:error, _not_found} = MailContents.minimal_email(Ecto.UUID.generate(), :inbox)
    end

    test "is in the installation's language, not the sender's" do
      {:ok, english} = MailContents.minimal_email(nil, :inbox)

      Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
        assert {:ok, ^english} = MailContents.minimal_email(nil, :inbox)
        assert Gettext.get_locale(KilnCMSWeb.Gettext) == "fr"
      end)
    end

    test "its text is translated into Spanish and French" do
      for locale <- ~w(es fr), text <- [@inbox_subject, @tasks_subject] do
        Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn ->
          refute Gettext.gettext(KilnCMSWeb.Gettext, text) == text
        end)
      end
    end
  end
end
