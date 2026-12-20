defmodule KilnCMS.CMS.ReadbackResourcesTest do
  @moduledoc """
  Who may approve a read-back target and who may see what came of it (#3951),
  and what a target may be.

  `async: false`: it spans two sites.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.ReadbackFixtures

  alias KilnCMS.CMS
  alias KilnCMS.Readback
  alias KilnCMS.Webhooks

  setup do
    stub_hook()
    admin = user(:admin)
    endpoint = endpoint!(admin)
    %{admin: admin, endpoint: endpoint, target: target!(endpoint, admin)}
  end

  defp member!(org, role) do
    user = user(:viewer)

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: role
    })

    user
  end

  defp check!(ctx) do
    page!(ctx.admin)
    [check] = checks()
    check
  end

  describe "a target" do
    test "is refused to everyone but the site's admins", ctx do
      attrs = %{endpoint_id: ctx.endpoint.id, document_type: "post", url_template: template()}

      for actor <- [user(:editor), user(:viewer), nil] do
        assert {:error, %Ash.Error.Forbidden{}} = CMS.create_readback_target(attrs, actor: actor)

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.update_readback_target(ctx.target, %{active: false}, actor: actor)

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.destroy_readback_target(ctx.target, actor: actor)

        assert CMS.list_readback_targets!(actor: actor) == []
        refute CMS.can_create_readback_target?(actor)
      end

      assert CMS.can_create_readback_target?(ctx.admin)
    end

    test "the pipeline reads it and can do nothing else to it", ctx do
      system = Webhooks.system()
      assert [_] = CMS.list_readback_targets!(actor: system)

      attrs = %{endpoint_id: ctx.endpoint.id, document_type: "post", url_template: template()}
      assert {:error, %Ash.Error.Forbidden{}} = CMS.create_readback_target(attrs, actor: system)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.update_readback_target(ctx.target, %{active: false}, actor: system)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.destroy_readback_target(ctx.target, actor: system)
    end

    test "another site's admin cannot see, change or borrow it", ctx do
      other = org("readback")
      theirs = member!(other, :admin)
      opts = [actor: theirs, tenant: other]

      assert CMS.list_readback_targets!(opts) == []
      assert {:error, _} = CMS.get_readback_target(ctx.target.id, opts)
      assert {:error, _} = CMS.update_readback_target(ctx.target, %{active: false}, opts)
      assert {:error, _} = CMS.destroy_readback_target(ctx.target, opts)

      # Nor hang a target of their own on this site's endpoint.
      assert {:error, error} =
               CMS.create_readback_target(
                 %{endpoint_id: ctx.endpoint.id, document_type: "page", url_template: template()},
                 opts
               )

      assert Exception.message(error) =~ "is not a webhook endpoint of this site"

      # With an endpoint of their own it works, and stays on their site.
      own = endpoint!(theirs, %{}, tenant: other)
      assert %{org_id: org_id} = target!(own, theirs)
      assert org_id == other.id
      assert [%{id: id}] = CMS.list_readback_targets!(actor: ctx.admin, tenant: ctx.target.org_id)
      assert id == ctx.target.id
      assert CMS.get_readback_target!(ctx.target.id, authorize?: false).active
    end

    test "names a content type of the site, and one endpoint and type once", ctx do
      create = fn attrs ->
        CMS.create_readback_target(
          Map.merge(
            %{endpoint_id: ctx.endpoint.id, document_type: "post", url_template: template()},
            attrs
          ),
          actor: ctx.admin
        )
      end

      assert {:error, error} = create.(%{document_type: "nonsense"})
      assert Exception.message(error) =~ "is not a content type of this site"
      assert {:error, %Ash.Error.Invalid{}} = create.(%{document_type: "page"})
      assert {:ok, _} = create.(%{})
    end

    test "takes only an address Kiln may fetch", ctx do
      for {template, message} <- [
            {"http://www.example.com/{slug}", "https://"},
            {"https://127.0.0.1/{slug}", "private"},
            {"https://localhost/{slug}", "loopback"},
            {"https://{slug}.example.com/{slug}", "placeholder in the host"},
            {"https://www.example.com/", "{slug} or {id}"}
          ] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 CMS.update_readback_target(ctx.target, %{url_template: template},
                   actor: ctx.admin
                 )

        assert Exception.message(error) =~ message, template
      end
    end

    test "is not for an endpoint that hears about no content", ctx do
      slack =
        endpoint!(ctx.admin, %{url: "https://hooks.slack.com/services/T/B/x", format: :slack})

      assert {:error, error} =
               CMS.create_readback_target(
                 %{endpoint_id: slack.id, document_type: "page", url_template: template()},
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "Kiln's own webhook format"
    end

    test "goes with its endpoint, and its checks stay", ctx do
      check = check!(ctx)
      CMS.destroy_webhook_endpoint!(ctx.endpoint, actor: ctx.admin)

      assert CMS.list_readback_targets!(authorize?: false) == []
      assert %{target_id: nil, endpoint_id: nil, url: url} = reload(check)
      assert url == check.url
      assert Readback.currency(reload(check)) == :moved_on
    end
  end

  describe "a check" do
    test "is read by the site's admins and nobody else", ctx do
      check = check!(ctx)
      assert [%{id: id}] = CMS.list_readback_checks!(actor: ctx.admin)
      assert id == check.id

      for actor <- [user(:editor), user(:viewer), nil],
          do: assert(CMS.list_readback_checks!(actor: actor) == [])

      other = org("readback")
      opts = [actor: member!(other, :admin), tenant: other]
      assert CMS.list_readback_checks!(opts) == []
      assert {:error, _} = CMS.get_readback_check(check.id, opts)
    end

    test "is written by nobody but the pipeline, an admin included", ctx do
      check = check!(ctx)
      observation = %{at: DateTime.utc_now(), state: :verified}

      for actor <- [ctx.admin, user(:editor), nil] do
        for write <- [
              &CMS.supersede_readback_check(check, %{}, &1),
              &CMS.mark_readback_check_not_delivered(check, %{}, &1),
              &CMS.expire_readback_check(check, %{}, &1),
              &CMS.requeue_readback_check(check, %{next_look_at: DateTime.utc_now()}, &1),
              &CMS.record_readback_look(check, %{observation: observation}, &1),
              &CMS.acknowledge_readback_check(
                check,
                %{acknowledged_at: DateTime.utc_now(), next_look_at: DateTime.utc_now()},
                &1
              )
            ] do
          assert {:error, %Ash.Error.Forbidden{}} = write.(actor: actor)
        end
      end

      for actor <- [ctx.admin, Webhooks.system()],
          do: assert({:error, %Ash.Error.Forbidden{}} = Ash.destroy(check, actor: actor))

      assert reload(check).state == :waiting
    end

    test "another subsystem's actor reads nothing, and is told so", ctx do
      check!(ctx)
      stranger = KilnCMS.Mail.system()

      # What the worker relies on: without the grant it fails, and does not
      # conclude that the target is gone.
      opts = Keyword.put(Readback.read_opts(ctx.target.org_id), :actor, stranger)

      for read <- [&CMS.list_readback_targets/1, &CMS.list_readback_checks/1],
          do: assert({:error, %Ash.Error.Forbidden{}} = read.(opts))
    end

    test "each site's checks are its own", ctx do
      other = org("readback")
      theirs = member!(other, :admin)
      own = endpoint!(theirs, %{}, tenant: other)
      target!(own, theirs)

      page = page!(ctx.admin)
      assert [%{org_id: org_id}] = checks_of(page)
      assert org_id == page.org_id

      n = System.unique_integer([:positive])

      draft =
        CMS.create_page!(%{title: "T", slug: "t-#{n}"}, actor: theirs, tenant: other)

      CMS.publish_page!(draft, %{}, actor: theirs, tenant: other)
      assert [%{org_id: org_id, endpoint_id: endpoint_id}] = checks_of(draft)
      assert org_id == other.id
      assert endpoint_id == own.id
    end
  end
end
