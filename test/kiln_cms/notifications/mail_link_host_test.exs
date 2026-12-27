defmodule KilnCMS.Notifications.MailLinkHostTest do
  @moduledoc """
  Full workflow and task mail links to the console of the site it is about.

  The console resolves its site from the host, so a link on another host opens
  another site's console. Every mail here is queued by the action that causes
  it and sent by its worker, on a second site and on the default one, with and
  without `KILN_CONSOLE_HOST`. Not async: the console host is application config.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Notifications.Link
  alias KilnCMS.Notifications.MailContents
  alias KilnCMS.Notifications.TaskDigestWorker
  alias KilnCMS.Notifications.WorkflowMailWorker
  alias KilnCMSWeb.Tenant

  @console "console.example.test"
  @events WorkflowMailWorker.events() ++ ["assigned", "digest"]

  setup do
    before = for key <- [MailContents, :console_host], do: {key, env(key)}

    on_exit(fn ->
      for {key, value} <- before do
        if value,
          do: Application.put_env(:kiln_cms, key, value),
          else: Application.delete_env(:kiln_cms, key)
      end
    end)

    Application.put_env(:kiln_cms, MailContents, mode: :full)
    Application.delete_env(:kiln_cms, :console_host)
  end

  defp env(key), do: Application.get_env(:kiln_cms, key)
  defp unique, do: System.unique_integer([:positive])
  defp drain, do: KilnCMS.DataCase.drain_oban()

  defp second_site(attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.Organization,
      Map.merge(%{name: "Riverside", slug: "riverside-#{unique()}"}, attrs)
    )
  end

  defp default_site, do: Accounts.default_org()

  # A member of `site` and of no other.
  defp member(site, role) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "mail-link-#{unique()}@example.com",
        name: "Person #{unique()}",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: if(site.id == Accounts.default_org_id(), do: role, else: :viewer)
      })

    if site.id != Accounts.default_org_id() do
      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: site.id,
        role: role,
        status: :active
      })
    end

    user
  end

  defp page!(site, author) do
    CMS.create_page!(
      %{
        title: "Linked",
        slug: "mail-link-#{unique()}",
        blocks: [%{"_type" => "quote", "text" => "A quote"}]
      },
      actor: author,
      tenant: site.id
    )
  end

  defp block_id(page), do: page.blocks |> hd() |> Map.fetch!(:value) |> Map.fetch!(:id)

  defp comment!(site, page, body, actor) do
    CMS.add_comment!(
      %{content_type: "page", content_id: page.id, block_id: block_id(page), body: body},
      actor: actor,
      tenant: site.id
    )
  end

  defp assign!(site, page, assignee) do
    CMS.assign_task!(
      %{
        content_type: "page",
        content_id: page.id,
        block_id: block_id(page),
        assignee_id: assignee.id,
        due_on: Date.utc_today()
      },
      actor: member(site, :editor),
      tenant: site.id
    )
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

  # Runs each event for real. Returns the mail and the paths it links to.
  defp send_mail("submitted_for_review", site) do
    admin = member(site, :admin)
    editor = member(site, :editor)
    page = page!(site, editor)
    CMS.submit_page_for_review!(page, %{}, actor: editor, tenant: site.id)
    {mail_to(admin), [document(page)]}
  end

  defp send_mail("published", site) do
    author = member(site, :editor)
    page = page!(site, author)
    CMS.publish_page!(page, %{}, actor: member(site, :admin), tenant: site.id)
    {mail_to(author), [document(page)]}
  end

  defp send_mail("returned_to_draft", site) do
    author = member(site, :editor)
    page = page!(site, author)
    page = CMS.submit_page_for_review!(page, %{}, actor: author, tenant: site.id)
    clear()
    CMS.return_page_to_draft!(page, %{}, actor: member(site, :admin), tenant: site.id)
    {mail_to(author), [document(page)]}
  end

  defp send_mail("comment_added", site) do
    author = member(site, :editor)
    page = page!(site, author)
    comment!(site, page, "A remark", member(site, :editor))
    {mail_to(author), [thread(page)]}
  end

  defp send_mail("comment_resolved", site) do
    participant = member(site, :editor)
    author = member(site, :editor)
    page = page!(site, author)
    root = comment!(site, page, "A remark", participant)
    clear()
    CMS.resolve_comment!(root, %{}, actor: author, tenant: site.id)
    {mail_to(participant), [thread(page)]}
  end

  defp send_mail("comment_mention", site) do
    mentioned = member(site, :editor)
    handle = String.replace(String.downcase(mentioned.name), ~r/[^a-z0-9]/, "")
    page = page!(site, member(site, :editor))
    comment!(site, page, "A remark @#{handle}", member(site, :editor))
    {mail_to(mentioned), [thread(page)]}
  end

  defp send_mail("assigned", site) do
    assignee = member(site, :editor)
    page = page!(site, member(site, :editor))
    assign!(site, page, assignee)
    {mail_to(assignee), [thread(page)]}
  end

  defp send_mail("digest", site) do
    assignee = member(site, :editor)
    page = page!(site, member(site, :editor))
    assign!(site, page, assignee)
    clear()
    :ok = TaskDigestWorker.send_digests(site.id, Date.add(Date.utc_today(), 3))
    {mail_to(assignee), [document(page), "/editor/tasks"]}
  end

  defp document(page), do: "/editor/content/page/#{page.id}"
  defp thread(page), do: document(page) <> "?comment=#{block_id(page)}"

  defp links(email) do
    ~r/href="([^"]+)"/
    |> Regex.scan(email.html_body, capture: :all_but_first)
    |> List.flatten()
  end

  defp on(host, path),
    do: %{KilnCMSWeb.Endpoint.struct_url() | host: host, path: path} |> URI.to_string()

  for event <- @events do
    describe "#{event} mail" do
      @event event

      test "opens a second site's console on that site's host" do
        site = second_site()
        {email, paths} = send_mail(@event, site)

        assert links(email) == Enum.map(paths, &on("#{site.slug}.#{Tenant.base_host()}", &1))
      end

      test "opens a second site's console on its console host when there is one" do
        Application.put_env(:kiln_cms, :console_host, @console)
        site = second_site()
        {email, paths} = send_mail(@event, site)

        assert links(email) == Enum.map(paths, &on("#{site.slug}.#{@console}", &1))
      end

      test "links to the endpoint's own URL for the default site, console host or not" do
        for host <- [nil, @console] do
          Application.put_env(:kiln_cms, :console_host, host)
          {email, paths} = send_mail(@event, default_site())

          assert links(email) == Enum.map(paths, &(KilnCMSWeb.Endpoint.url() <> &1))
        end
      end
    end
  end

  test "a site with its own domain is linked there" do
    site = second_site(%{custom_domain: "riverside-#{unique()}.example.test"})
    {email, [path]} = send_mail("published", site)

    assert links(email) == [on(site.custom_domain, path)]
  end

  test "a subject that carries its site links there, and one that does not to the default" do
    site = second_site()
    subject = %{content_type: "page", content_id: "abc", block_id: nil}

    assert Link.editor_url(Map.put(subject, :org, site)) ==
             on("#{site.slug}.#{Tenant.base_host()}", "/editor/content/page/abc")

    for bare <- [subject, Map.put(subject, :org, %Ash.NotLoaded{type: :relationship})],
        do:
          assert(Link.editor_url(bare) == KilnCMSWeb.Endpoint.url() <> "/editor/content/page/abc")
  end

  describe "the site a job names" do
    test "none is the default one" do
      author = member(default_site(), :editor)
      page = page!(default_site(), author)
      assert :ok = perform(WorkflowMailWorker, published(author, page, nil))

      assert links(mail_to(author)) == [KilnCMSWeb.Endpoint.url() <> document(page)]
    end

    test "one that cannot be read is an error, so the job retries" do
      assert {:error, _not_found} = MailContents.site(Ecto.UUID.generate())
    end
  end

  defp published(user, page, org_id) do
    %{
      "user_id" => user.id,
      "event" => "published",
      "kind" => "page",
      "id" => page.id,
      "org_id" => org_id
    }
  end

  defp perform(worker, args), do: worker.perform(%Oban.Job{id: unique(), args: args})
end
