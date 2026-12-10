defmodule KilnCMS.Firing.SiteRefireTest do
  @moduledoc """
  A new `slug` or `custom_domain` re-fires the site's fired artifacts (#3282).

  Fired artifacts bake absolute URLs in at fire time (a byline's profile link,
  `KilnCMS.Firing.Bylines`), so before this a fired document kept linking to
  the old host until it was next published, edited or re-fired by hand.
  """
  # async: false — the org update drops node-global host cache entries.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  # A second org through the action logs the multi-org advisories.
  @moduletag :capture_log

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.Firing.{Engine, SiteRefireWorker, Sweep}

  defp uniq, do: System.unique_integer([:positive])

  defp admin do
    Ash.Seed.seed!(Accounts.User, %{
      email: "site-refire-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp org! do
    Accounts.create_organization!(%{name: "Refire", slug: "refire-#{uniq()}"},
      authorize?: false
    )
  end

  defp published_page!(actor, org, title) do
    %{title: title, slug: "page-#{uniq()}"}
    |> CMS.create_page!(actor: actor, tenant: org.id)
    |> CMS.publish_page!(actor: actor, tenant: org.id)
  end

  defp author_url(org, post) do
    {:ok, body} = Engine.read(org.id, :post, post.id, :json_ld)
    body = if is_binary(body), do: Jason.decode!(body), else: body
    body |> Map.fetch!("@graph") |> hd() |> Map.fetch!("author") |> hd() |> Map.fetch!("url")
  end

  describe "the org update" do
    test "a new slug queues one re-fire of the site" do
      org = org!()
      Accounts.update_organization!(org, %{slug: "moved-#{uniq()}"}, authorize?: false)

      assert_enqueued(worker: SiteRefireWorker, args: %{"org_id" => org.id})
    end

    test "a new custom domain queues one too" do
      org = org!()

      Accounts.update_organization!(org, %{custom_domain: "site-#{uniq()}.example.org"},
        authorize?: false
      )

      assert_enqueued(worker: SiteRefireWorker, args: %{"org_id" => org.id})
    end

    test "an update that leaves the slug and domain alone queues nothing" do
      org = org!()
      Accounts.update_organization!(org, %{name: "Renamed"}, authorize?: false)
      # The slug written back as it is stored is no change either.
      Accounts.update_organization!(org, %{slug: org.slug}, authorize?: false)

      refute_enqueued(worker: SiteRefireWorker)
    end

    test "two changes before the sweep starts share one job" do
      org = org!()
      org = Accounts.update_organization!(org, %{slug: "one-#{uniq()}"}, authorize?: false)
      Accounts.update_organization!(org, %{slug: "two-#{uniq()}"}, authorize?: false)

      assert [_one] = all_enqueued(worker: SiteRefireWorker, args: %{"org_id" => org.id})
    end
  end

  describe "Sweep.run_org/1" do
    test "re-fires the org's published documents only" do
      actor = admin()
      org = org!()
      other = org!()

      page = published_page!(actor, org, "Here")

      draft =
        CMS.create_page!(%{title: "Draft", slug: "draft-#{uniq()}"}, actor: actor, tenant: org.id)

      elsewhere = published_page!(actor, other, "There")
      KilnCMS.DataCase.drain_oban()

      assert %{page: 1} = Sweep.run_org(org.id)

      jobs = all_enqueued(worker: KilnCMS.Firing.FireWorker)
      ids = Enum.map(jobs, & &1.args["id"])
      assert page.id in ids
      refute draft.id in ids
      refute elsewhere.id in ids
    end
  end

  test "a fired byline names the new host once the sweep drains" do
    actor = admin()
    org = org!()
    n = uniq()

    # A byline that links to a page: a compiled type, so the field resolves
    # in any org.
    person = published_page!(actor, org, "Ada Lovelace")

    field =
      CMS.create_field_definition!(
        %{
          content_type: :post,
          name: "people_#{n}",
          label: "People",
          field_type: :reference,
          target_type: "page",
          multiple: true,
          schema_org_property: :author
        },
        actor: actor,
        tenant: org.id
      )

    post =
      %{
        title: "Story",
        slug: "story-#{n}",
        custom_fields: %{field.name => [%{"id" => person.id}]}
      }
      |> CMS.create_post!(actor: actor, tenant: org.id)
      |> CMS.publish_post!(actor: actor, tenant: org.id)

    KilnCMS.DataCase.drain_oban()
    assert author_url(org, post) =~ "//#{org.slug}."

    moved = Accounts.update_organization!(org, %{slug: "moved-#{n}"}, authorize?: false)
    KilnCMS.DataCase.drain_oban()

    url = author_url(org, post)
    assert url == "#{KilnCMSWeb.Tenant.base_url(moved)}/#{person.slug}"
    assert url =~ "//moved-#{n}."
  end
end
