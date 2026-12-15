defmodule KilnCMS.AutomationTest do
  @moduledoc "Oban-backed editorial automation — Directus Flows answer (#342)."
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import Swoosh.TestAssertions

  alias KilnCMS.Automation
  alias KilnCMS.Automation.DispatchWorker
  alias KilnCMS.Automation.Rule
  alias KilnCMS.Automation.RuleWorker
  alias KilnCMS.CMS
  alias KilnCMS.Jobs.PrivateArgs

  defp rule(attrs) do
    Ash.Seed.seed!(
      Rule,
      Map.merge(
        %{name: "Rule #{System.unique_integer([:positive])}", enabled: true, config: %{}},
        attrs
      )
    )
  end

  defp payload(overrides \\ %{}) do
    Map.merge(%{"id" => Ash.UUID.generate(), "title" => "Hello", "slug" => "hello"}, overrides)
  end

  describe "handle_event/2 (on the publish path)" do
    test "enqueues a DispatchWorker for a supported event (no DB read on the publish path)" do
      Automation.handle_event("post.published", payload())
      assert_enqueued(worker: DispatchWorker, args: %{"event" => "post.published"})
    end

    test "ignores unsupported events without enqueuing or raising" do
      assert :ok = Automation.handle_event("form.submitted", payload())
      assert :ok = Automation.handle_event("garbage", payload())
      refute_enqueued(worker: DispatchWorker)
    end
  end

  describe "dispatch/2 rule matching" do
    test "enqueues a worker for a matching enabled rule" do
      r = rule(%{trigger_event: :published, action: :broadcast})
      Automation.dispatch("post.published", payload())
      assert_enqueued(worker: RuleWorker, args: %{"rule_id" => r.id, "event" => "post.published"})
    end

    test "respects the content_type filter" do
      scoped = rule(%{trigger_event: :published, action: :broadcast, content_type: "post"})
      Automation.dispatch("page.published", payload())
      refute_enqueued(worker: RuleWorker, args: %{"rule_id" => scoped.id})

      Automation.dispatch("post.published", payload())
      assert_enqueued(worker: RuleWorker, args: %{"rule_id" => scoped.id})
    end

    test "ignores disabled rules and non-matching triggers" do
      off = rule(%{trigger_event: :published, action: :broadcast, enabled: false})
      other = rule(%{trigger_event: :unpublished, action: :broadcast})

      Automation.dispatch("post.published", payload())
      refute_enqueued(worker: RuleWorker, args: %{"rule_id" => off.id})
      refute_enqueued(worker: RuleWorker, args: %{"rule_id" => other.id})
    end

    test "ignores unsupported events without raising" do
      _r = rule(%{trigger_event: :published, action: :broadcast})
      assert :ok = Automation.dispatch("form.submitted", payload())
      assert :ok = Automation.dispatch("garbage", payload())
    end

    # #501: task.assigned/task.overdue are task-domain events, not
    # content-type-domain — but `handle_event/2`/`dispatch/2` only ever split
    # the event string on its first "." and match the verb, so a literal
    # `content_type: "task"` rule works with no executor changes.
    test "a rule scoped to content_type \"task\" matches task.assigned" do
      r = rule(%{trigger_event: :assigned, action: :broadcast, content_type: "task"})
      Automation.dispatch("task.assigned", payload())
      assert_enqueued(worker: RuleWorker, args: %{"rule_id" => r.id, "event" => "task.assigned"})
    end

    test "task.overdue matches an :overdue-triggered rule" do
      r = rule(%{trigger_event: :overdue, action: :broadcast, content_type: "task"})
      Automation.dispatch("task.overdue", payload())
      assert_enqueued(worker: RuleWorker, args: %{"rule_id" => r.id, "event" => "task.overdue"})
    end
  end

  describe "RuleWorker reactions" do
    defp run(rule, event, payload) do
      RuleWorker.perform(%Oban.Job{
        args: %{"rule_id" => rule.id, "event" => event, "sealed" => PrivateArgs.seal(payload)}
      })
    end

    test "broadcast publishes an automation event on the (namespaced) configured topic" do
      name = "test-#{System.unique_integer([:positive])}"
      # The worker namespaces the admin-supplied topic so it can't collide with
      # internal topics.
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, "automation:#{name}")
      r = rule(%{trigger_event: :published, action: :broadcast, config: %{"topic" => name}})

      run(r, "post.published", payload())
      assert_receive {:automation_event, "post.published", %{"slug" => "hello"}}, 2_000
    end

    test "send_email delivers an email with interpolated subject/body" do
      r =
        rule(%{
          trigger_event: :published,
          action: :send_email,
          config: %{"to" => "team@example.com", "subject" => "Live: {{title}} ({{type}})"}
        })

      run(r, "post.published", payload(%{"title" => "Big News"}))

      assert_email_sent(fn email ->
        assert email.subject == "Live: Big News (post)"
        assert {_, "team@example.com"} = hd(email.to)
      end)
    end

    test "send_email strips CR/LF from a templated title so the subject can't inject headers" do
      r =
        rule(%{
          trigger_event: :published,
          action: :send_email,
          config: %{"to" => "team@example.com", "subject" => "New: {{title}}"}
        })

      run(r, "post.published", payload(%{"title" => "Hi\r\nBcc: evil@example.com"}))

      assert_email_sent(fn email ->
        refute email.subject =~ "\n"
        refute email.subject =~ "\r"
        assert email.subject == "New: Hi Bcc: evil@example.com"
      end)
    end

    test "reindex re-fires the record" do
      id = Ash.UUID.generate()
      r = rule(%{trigger_event: :published, action: :reindex})

      run(r, "post.published", payload(%{"id" => id}))
      assert_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"type" => "post", "id" => id})
    end

    test "invalidate_cache runs without error" do
      r = rule(%{trigger_event: :updated, action: :invalidate_cache})
      assert :ok = run(r, "post.updated", payload())
    end

    test "a disabled-since-enqueue rule is a no-op" do
      r = rule(%{trigger_event: :published, action: :broadcast, enabled: false})
      assert :ok = run(r, "post.published", payload())
    end
  end

  describe "end-to-end from a publish" do
    test "publishing a page fires its matching rule" do
      name = "e2e-#{System.unique_integer([:positive])}"
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, "automation:#{name}")
      rule(%{trigger_event: :published, action: :broadcast, config: %{"topic" => name}})

      actor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "auto-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      page =
        CMS.create_page!(%{title: "Auto", slug: "auto-#{System.unique_integer([:positive])}"},
          actor: actor
        )

      CMS.publish_page!(page, actor: actor)
      # The event → rule → worker chain runs on Oban; drain to execute it.
      drain_oban()

      assert_receive {:automation_event, "page.published", %{"title" => "Auto"}}, 2_000
    end

    test "a broadcast carries the access fields through the Oban JSON round trip (#1014)" do
      # The automation path is the second consumer of `ContentSerializer`, and
      # it is the one with a JSON round trip in the middle: the payload goes
      # into Oban's args, where the `:member` ATOM becomes a string, and back
      # out again. A rule that forwards content outward needs those fields to
      # survive it, so this asserts the far end rather than the serializer.
      topic = "e2e-gated-#{System.unique_integer([:positive])}"
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, "automation:#{topic}")
      rule(%{trigger_event: :published, action: :broadcast, config: %{"topic" => topic}})

      actor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "auto-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      page =
        CMS.create_page!(
          %{
            title: "Gated auto",
            slug: "auto-#{System.unique_integer([:positive])}",
            audience: :member
          },
          actor: actor
        )

      CMS.publish_page!(page, actor: actor)
      drain_oban()

      assert_receive {:automation_event, "page.published",
                      %{"title" => "Gated auto", "audience" => "member", "locked" => false}},
                     2_000
    end

    test "the review-workflow transitions fire in_review / returned_to_draft rules (#375)" do
      in_review = "e2e-rev-#{System.unique_integer([:positive])}"
      returned = "e2e-ret-#{System.unique_integer([:positive])}"
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, "automation:#{in_review}")
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, "automation:#{returned}")
      rule(%{trigger_event: :in_review, action: :broadcast, config: %{"topic" => in_review}})

      rule(%{
        trigger_event: :returned_to_draft,
        action: :broadcast,
        config: %{"topic" => returned}
      })

      actor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "auto-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      page =
        CMS.create_page!(%{title: "Review", slug: "rev-#{System.unique_integer([:positive])}"},
          actor: actor
        )

      page = CMS.submit_page_for_review!(page, %{}, actor: actor)
      drain_oban()
      assert_receive {:automation_event, "page.in_review", %{"title" => "Review"}}, 2_000

      CMS.return_page_to_draft!(page, %{}, actor: actor)
      drain_oban()
      assert_receive {:automation_event, "page.returned_to_draft", %{"title" => "Review"}}, 2_000
    end
  end

  # #1995: automation used to match an event on its verb alone, so a domain
  # event whose verb is also a trigger (`release.published`) counted as a
  # `:published` event for "type" `release` — and every "any content type, on
  # published" rule fired for it, with a release where a document should be.
  describe "non-content events (#1995)" do
    defp admin do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "auto-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })
    end

    test "release.published matches no \"any type, on published\" rule in dispatch" do
      any_type = rule(%{trigger_event: :published, action: :broadcast})

      assert :ok = Automation.dispatch("release.published", payload())
      refute_enqueued(worker: RuleWorker, args: %{"rule_id" => any_type.id})

      # Positive control: the same rule does match a content event.
      Automation.dispatch("post.published", payload())
      assert_enqueued(worker: RuleWorker, args: %{"rule_id" => any_type.id})
    end

    # docs/content-releases.md: "an automation rule scoped to content type
    # `release` with trigger `published` fires on them too".
    test "a rule scoped to \"release\" still fires on release.published" do
      scoped = rule(%{trigger_event: :published, action: :broadcast, content_type: "release"})
      any_type = rule(%{trigger_event: :published, action: :broadcast})

      # Enqueued on the publish path, since a scoped rule may want it.
      assert :ok = Automation.handle_event("release.published", payload())
      assert_enqueued(worker: DispatchWorker, args: %{"event" => "release.published"})

      assert :ok = Automation.dispatch("release.published", payload())
      assert_enqueued(worker: RuleWorker, args: %{"rule_id" => scoped.id})
      refute_enqueued(worker: RuleWorker, args: %{"rule_id" => any_type.id})
    end

    test "a rule scoped to \"release\" does not fire on a document's publish" do
      scoped = rule(%{trigger_event: :published, action: :broadcast, content_type: "release"})
      Automation.dispatch("post.published", payload())
      refute_enqueued(worker: RuleWorker, args: %{"rule_id" => scoped.id})
    end

    test "trigger/1 classifies content, task, health and domain events" do
      assert {:ok, "post", :published, :any} = Automation.trigger("post.published")
      assert {:ok, "page", :health_overdue, :any} = Automation.trigger("page.health_overdue")
      assert {:ok, "task", :assigned, :any} = Automation.trigger("task.assigned")
      assert {:ok, "task", :overdue, :any} = Automation.trigger("task.overdue")
      assert {:ok, "release", :published, :scoped} = Automation.trigger("release.published")
      assert {:ok, "tag", :updated, :scoped} = Automation.trigger("tag.updated")

      # Exact events, not namespaces: a dynamic type that shares a domain
      # namespace (created before #1994 reserved them) keeps its content
      # events.
      assert {:ok, "experiment", :published, :any} = Automation.trigger("experiment.published")
      assert {:ok, "form", :updated, :any} = Automation.trigger("form.updated")

      for event <- ~w(experiment.concluded form.submitted membership.activated
                      membership.canceled release.failed release.rolled_back ping) do
        assert Automation.trigger(event) == :error, event
      end
    end

    # The guard for the next event family: one added to `WebhookEndpoint.events/1`
    # with a trigger verb fails here until it joins `domain_events/0`.
    test "no subscribable domain event matches an \"any type\" rule" do
      org_id = KilnCMS.Accounts.default_org_id()

      admin = admin()

      dynamic = "gadget#{System.unique_integer([:positive])}"

      CMS.create_type_definition!(%{name: dynamic, label: "Gadget"},
        actor: admin,
        tenant: org_id
      )

      types = Enum.map(CMS.ContentTypes.all_for_org(org_id), &to_string(&1.type))
      assert dynamic in types

      content_events =
        for type <- types, verb <- CMS.WebhookEndpoint.verbs(), do: "#{type}.#{verb}"

      task_events = ~w(task.assigned task.overdue)

      for event <- CMS.WebhookEndpoint.events(org_id),
          event not in content_events and event not in task_events do
        refute match?({:ok, _type, _trigger, :any}, Automation.trigger(event)), event
      end

      triggers = Enum.map(Rule.triggers(), &to_string/1)

      for type <- types, verb <- triggers do
        assert {:ok, ^type, _trigger, :any} = Automation.trigger("#{type}.#{verb}")
      end
    end

    test "publishing a release fires the rule for its documents, never for the release" do
      topic = "e2e-release-#{System.unique_integer([:positive])}"
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, "automation:#{topic}")
      rule(%{trigger_event: :published, action: :broadcast, config: %{"topic" => topic}})

      admin = admin()

      n = System.unique_integer([:positive])
      page = CMS.create_page!(%{title: "In release", slug: "in-release-#{n}"}, actor: admin)
      release = CMS.create_release!(%{name: "Launch #{n}"}, actor: admin)

      CMS.add_release_item!(
        %{release_id: release.id, content_type: "page", content_id: page.id, action: :publish},
        actor: admin
      )

      CMS.start_release!(release, %{}, actor: admin)
      drain_oban()

      assert CMS.get_release!(release.id, actor: admin).state == :published
      assert_receive {:automation_event, "page.published", %{"title" => "In release"}}, 2_000
      refute_received {:automation_event, "release.published", _payload}
    end
  end
end
