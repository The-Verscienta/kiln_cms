defmodule KilnCMS.Notifications.EditorialReadScopeMailTest do
  @moduledoc """
  Comment and task notices reach only people who can open the thread or the
  task (`KilnCMS.CMS.EditorialReadScope`), when they are queued and again
  when they are sent: an editor scoped to posts hears nothing about a page —
  no mention, no thread notice, no assignment, no digest line, no inbox row.
  Viewers are off the mention roster.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.CMS
  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.TaskDigestWorker
  alias KilnCMS.Notifications.TaskMailWorker
  alias KilnCMS.Notifications.WorkflowMailWorker

  defp unique, do: System.unique_integer([:positive])

  # Unique names, so a handle is never ambiguous across async tests.
  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "scope-mail-#{unique()}@example.com",
          name: "Person #{unique()}",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp narrow!(user, readable_types) do
    Ash.Seed.seed!(OrgMembership, %{
      user_id: user.id,
      organization_id: tenant(),
      role: :editor,
      readable_types: readable_types
    })
  end

  defp tenant, do: Accounts.default_org_id()

  defp handle(user), do: "@" <> String.replace(String.downcase(user.name), ~r/[^a-z0-9]/, "")

  defp address(user), do: to_string(user.email)

  defp drain, do: KilnCMS.DataCase.drain_oban()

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

  defp to(emails, user),
    do: Enum.filter(emails, fn email -> Enum.any?(email.to, &(elem(&1, 1) == address(user))) end)

  defp jobs_for(worker, user),
    do: Enum.filter(all_enqueued(worker: worker), &(&1.args["user_id"] == user.id))

  defp inbox(user), do: Notifications.notifications_for_user!(user.id, actor: user)

  defp record!(:page, actor) do
    CMS.create_page!(
      %{title: "Scoped #{unique()}", slug: "scoped-#{unique()}", blocks: blocks()},
      actor: actor
    )
  end

  defp record!(:post, actor) do
    CMS.create_post!(
      %{title: "Scoped #{unique()}", slug: "scoped-#{unique()}", blocks: blocks()},
      actor: actor
    )
  end

  defp blocks do
    KilnCMS.TypedFixtures.typed_blocks([
      %{type: :heading, content: "Body", data: %{"level" => 2}, order: 0}
    ])
  end

  defp comment!(type, record, body, actor) do
    block =
      record.blocks |> hd() |> Map.get(:value) |> Map.get(:id)

    CMS.add_comment!(
      %{content_type: to_string(type), content_id: record.id, block_id: block, body: body},
      actor: actor
    )
  end

  setup do
    drain()
    emails()
    :ok
  end

  describe "a mention" do
    test "of an editor scoped away from the type queues nothing; in scope it does" do
      admin = user(:admin)
      scoped = user(:editor, %{readable_types: ["post"]})
      page = record!(:page, admin)
      post = record!(:post, admin)

      comment!(:page, page, "see #{handle(scoped)}", admin)
      assert jobs_for(WorkflowMailWorker, scoped) == []
      drain()
      assert inbox(scoped) == []
      assert to(emails(), scoped) == []

      comment!(:post, post, "see #{handle(scoped)}", admin)
      assert [%{args: %{"event" => "comment_mention"}}] = jobs_for(WorkflowMailWorker, scoped)
      drain()
      assert [_mention] = to(emails(), scoped)
      assert [_row] = inbox(scoped)
    end

    test "of a viewer queues nothing" do
      admin = user(:admin)
      viewer = user(:viewer)
      page = record!(:page, admin)

      comment!(:page, page, "see #{handle(viewer)}", admin)
      drain()

      assert inbox(viewer) == []
      assert to(emails(), viewer) == []
      refute viewer.id in Enum.map(Notifications.mention_roster(nil, "page"), & &1.id)
    end

    # A viewer and an editor whose names give the same handle: viewers are
    # not on the roster, so the handle names the editor alone.
    test "a handle a viewer shares resolves to the editor" do
      admin = user(:admin)
      name = "Homonym #{unique()}"
      viewer = user(:viewer, %{name: name})
      editor = user(:editor, %{name: name})
      page = record!(:page, admin)

      assert [%{id: id}] =
               KilnCMS.CMS.Mentions.resolve(
                 handle(editor),
                 Notifications.mention_roster(nil, "page")
               )

      assert id == editor.id

      comment!(:page, page, "see #{handle(editor)}", admin)
      drain()

      assert [_mention] = to(emails(), editor)
      assert to(emails(), viewer) == []
    end

    test "queued in scope and then narrowed is not sent" do
      admin = user(:admin)
      mentioned = user(:editor)
      page = record!(:page, admin)

      comment!(:page, page, "see #{handle(mentioned)}", admin)
      assert [job] = jobs_for(WorkflowMailWorker, mentioned)

      narrow!(mentioned, ["post"])
      drain()

      assert to(emails(), mentioned) == []
      assert Repo.get!(Oban.Job, job.id).state == "completed"
    end
  end

  describe "a thread notice" do
    test "skips a participant and an author whose scope narrowed; others still hear" do
      author = user(:editor)
      participant = user(:editor)
      bystander = user(:editor)
      admin = user(:admin)
      page = record!(:page, author)

      comment!(:page, page, "first", participant)
      comment!(:page, page, "second", bystander)
      drain()
      emails()

      narrow!(participant, ["post"])
      narrow!(author, ["post"])

      comment!(:page, page, "third", admin)
      assert jobs_for(WorkflowMailWorker, participant) == []
      assert jobs_for(WorkflowMailWorker, author) == []
      assert [_] = jobs_for(WorkflowMailWorker, bystander)
      drain()

      sent = emails()
      assert [_notice] = to(sent, bystander)
      assert to(sent, participant) == []
      assert to(sent, author) == []
    end

    test "queued in scope and then narrowed is not sent" do
      author = user(:editor)
      participant = user(:editor)
      page = record!(:page, author)

      comment!(:page, page, "first", participant)
      drain()
      emails()

      comment!(:page, page, "second", user(:admin))
      assert [%{args: %{"event" => "comment_added"}}] = jobs_for(WorkflowMailWorker, participant)

      narrow!(participant, ["post"])
      drain()

      sent = emails()
      assert to(sent, participant) == []
      assert [_notice] = to(sent, author)
    end
  end

  describe "entitled/3" do
    test "skips every comment event for someone who cannot open the thread" do
      admin = user(:admin)
      scoped = user(:editor, %{readable_types: ["post"]})
      page = record!(:page, admin)
      comment = comment!(:page, page, "first", admin)

      context = %{org_id: tenant(), author_id: scoped.id, comment: comment}

      for event <- ["comment_added", "comment_resolved", "comment_mention"] do
        assert Notifications.entitled(event, scoped, context) == {:skip, :cannot_read_thread}
      end

      # Not vacuous: the content's author with the scope gone is entitled.
      unscoped = user(:editor)

      assert Notifications.entitled("comment_added", unscoped, %{context | author_id: unscoped.id}) ==
               :ok

      # A job without a comment names the type itself; with neither, skipped.
      assert Notifications.entitled("comment_mention", scoped, %{
               org_id: tenant(),
               content_type: "page"
             }) == {:skip, :cannot_read_thread}

      assert Notifications.entitled("comment_mention", scoped, %{org_id: tenant()}) ==
               {:skip, :cannot_read_thread}

      drain()
    end

    test "a legacy comment job is checked by the type it names" do
      scoped = user(:editor, %{readable_types: ["post"]})
      unscoped = user(:editor)

      for person <- [scoped, unscoped], event <- ["comment_added", "comment_mention"] do
        %{
          "to" => address(person),
          "event" => event,
          "kind" => "page",
          "title" => "Legacy #{unique()}",
          "id" => Ecto.UUID.generate(),
          "actor_name" => "Legacy Actor",
          "excerpt" => "legacy excerpt",
          "org_id" => tenant()
        }
        |> WorkflowMailWorker.new()
        |> Oban.insert!()
      end

      # As in `SendTimeEntitlementTest`: the column default is the sandbox
      # transaction's start, which would make every account look younger.
      Repo.update_all(Oban.Job, set: [inserted_at: DateTime.utc_now()])
      drain()

      sent = emails()
      assert to(sent, scoped) == []
      assert length(to(sent, unscoped)) == 2
    end
  end

  describe "task mail" do
    test "an assignment whose assignee's scope narrowed since is not sent" do
      admin = user(:admin)
      kept = user(:editor)
      narrowed = user(:editor)
      page = record!(:page, admin)

      for assignee <- [kept, narrowed] do
        CMS.assign_task!(
          %{content_type: "page", content_id: page.id, assignee_id: assignee.id},
          actor: admin
        )
      end

      assert [_] = jobs_for(TaskMailWorker, narrowed)
      narrow!(narrowed, ["post"])
      drain()

      sent = emails()
      assert to(sent, narrowed) == []
      assert [_assigned] = to(sent, kept)
    end

    test "a digest lists only the lines on types the assignee can open" do
      admin = user(:admin)
      assignee = user(:editor)
      page = record!(:page, admin)
      post = record!(:post, admin)
      today = Date.utc_today()

      for {type, record} <- [{"page", page}, {"post", post}] do
        CMS.assign_task!(
          %{content_type: type, content_id: record.id, assignee_id: assignee.id, due_on: today},
          actor: admin
        )
      end

      drain()
      emails()
      narrow!(assignee, ["post"])

      assert :ok = TaskDigestWorker.send_digests(tenant(), Date.add(today, 3))
      assert [%{args: %{"items" => [item]}}] = jobs_for(TaskMailWorker, assignee)
      assert item["content_type"] == "post"
      drain()

      assert [digest] = to(emails(), assignee)
      assert digest.subject =~ "1 item"
    end

    test "a digest queued before the scope narrowed drops the lines at send time" do
      admin = user(:admin)
      assignee = user(:editor)
      page = record!(:page, admin)
      post = record!(:post, admin)
      today = Date.utc_today()

      tasks =
        for {type, record} <- [{"page", page}, {"post", post}] do
          CMS.assign_task!(
            %{content_type: type, content_id: record.id, assignee_id: assignee.id, due_on: today},
            actor: admin
          )
        end

      drain()
      emails()

      %{
        "event" => "digest",
        "user_id" => assignee.id,
        "org_id" => tenant(),
        "items" =>
          Enum.map(tasks, fn task ->
            %{
              "task_id" => task.id,
              "content_type" => task.content_type,
              "content_id" => task.content_id,
              "due_on" => Date.to_iso8601(today)
            }
          end)
      }
      |> TaskMailWorker.new()
      |> Oban.insert!()

      narrow!(assignee, ["post"])
      drain()

      assert [digest] = to(emails(), assignee)
      assert digest.subject =~ "1 item"
      refute digest.html_body =~ page.title
      assert digest.html_body =~ post.title
    end
  end
end
