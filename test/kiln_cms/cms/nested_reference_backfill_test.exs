defmodule KilnCMS.CMS.NestedReferenceBackfillTest do
  @moduledoc """
  `mix kiln.links.backfill --reconcile` (#3357): the nested reference edges a
  group row or a flexible item implies (#2282), written back exactly as a save
  writes them, in every org, for live and trashed records, insert-only, and
  without writing the records themselves. The default mode still leaves them
  alone.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureIO

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentLinks
  alias KilnCMS.CMS.ContentLinks.Backfill

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "nrb-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slug, do: "nrb-#{System.unique_integer([:positive])}"

  defp def!(admin, org_id, attrs) do
    CMS.create_field_definition!(Map.merge(%{label: "Field"}, attrs),
      actor: admin,
      tenant: org_id
    )
  end

  # A reference sub-field. Item and row sub-fields cannot be created as
  # references yet, so it is retyped directly, as a later release or a
  # restored backup would hold it.
  defp reference_sub!(admin, org_id, parent_key, parent, name) do
    admin
    |> def!(org_id, %{:name => name, parent_key => parent.id, :field_type => :string})
    |> Ash.Seed.update!(%{field_type: :reference, target_type: "page"})
  end

  # `visits` (a group list) with `doctor`, and `sections` (flexible) whose
  # `hero` items hold `cta`, both references; plus a top-level `hero_page`.
  defp definitions!(admin, org_id) do
    visits =
      def!(admin, org_id, %{
        content_type: :post,
        name: "visits",
        field_type: :group,
        multiple: true
      })

    reference_sub!(admin, org_id, :group_of_id, visits, "doctor")

    sections =
      def!(admin, org_id, %{content_type: :post, name: "sections", field_type: :flexible})

    hero =
      def!(admin, org_id, %{name: "hero", field_type: :group, flex_of_id: sections.id})

    reference_sub!(admin, org_id, :group_of_id, hero, "cta")

    def!(admin, org_id, %{
      content_type: :post,
      name: "hero_page",
      field_type: :reference,
      target_type: "page"
    })
  end

  defp page!(admin, org_id, title) do
    page = CMS.create_page!(%{title: title, slug: slug()}, actor: admin, tenant: org_id)
    CMS.publish_page!(page, %{}, actor: admin, tenant: org_id)
  end

  defp snapshot(page),
    do: %{"id" => page.id, "type" => "page", "slug" => page.slug, "title" => page.title}

  # A post whose stored value holds a group-row reference, a flexible-item
  # reference and a top-level one, with the edges a save writes for them
  # (`ContentLinks.reconcile/1`, what `Changes.SyncReferenceLinks` calls).
  defp post!(admin, org_id) do
    a = page!(admin, org_id, "Doctor")
    b = page!(admin, org_id, "Call to action")
    c = page!(admin, org_id, "Hero")

    post =
      %{title: "Referrer", slug: slug()}
      |> CMS.create_post!(actor: admin, tenant: org_id)
      |> Ash.Seed.update!(%{
        custom_fields: %{
          "visits" => [%{"doctor" => snapshot(a)}, %{"doctor" => snapshot(a)}],
          "sections" => [
            %{"_id" => Ecto.UUID.generate(), "_type" => "hero", "cta" => snapshot(b)}
          ],
          "hero_page" => snapshot(c)
        }
      })

    :ok = ContentLinks.reconcile(post)
    post
  end

  defp edges(post) do
    post.id
    |> CMS.list_reference_links!(authorize?: false, tenant: post.org_id)
    |> Enum.map(
      &{&1.field, &1.target_id, &1.position, &1.metadata, &1.source_type, &1.target_type}
    )
    |> Enum.sort()
  end

  defp nested(edges), do: Enum.filter(edges, fn {field, _, _, _, _, _} -> field =~ "." end)

  defp delete_nested_edges!(post) do
    Ecto.Adapters.SQL.query!(
      KilnCMS.Repo,
      "DELETE FROM content_links WHERE source_id = $1 AND strpos(field, '.') > 0",
      [Ecto.UUID.dump!(post.id)]
    )
  end

  defp versions(post) do
    CMS.list_post_versions!(authorize?: false, tenant: post.org_id)
    |> Enum.count(&(&1.version_source_id == post.id))
  end

  setup do
    admin = admin()
    org_id = Accounts.default_org_id()
    definitions!(admin, org_id)
    %{admin: admin, org_id: org_id}
  end

  test "restores exactly the nested edges a save writes, and a second run writes none",
       %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)
    saved = edges(post)

    assert [{"sections.hero.cta", _, 0, %{}, "post", "page"}, {"visits.doctor", _, 0, %{}, _, _}] =
             nested(saved)

    delete_nested_edges!(post)
    assert nested(edges(post)) == []

    stored = CMS.get_post!(post.id, authorize?: false, tenant: org_id)
    version_count = versions(post)

    assert %{visited: visited, inserted: inserted} = Backfill.insert_nested()
    assert visited >= 1
    assert inserted >= 2
    assert edges(post) == saved

    # The record itself is never written.
    after_run = CMS.get_post!(post.id, authorize?: false, tenant: org_id)
    assert after_run.updated_at == stored.updated_at
    assert after_run.custom_fields == stored.custom_fields
    assert versions(post) == version_count

    assert %{inserted: 0} = Backfill.insert_nested()
    assert edges(post) == saved
  end

  test "walks every org", %{admin: admin, org_id: org_id} do
    other = KilnCMS.OrgFixtures.org("nrb").id
    definitions!(admin, other)

    here = post!(admin, org_id)
    there = post!(admin, other)
    saved = {edges(here), edges(there)}
    delete_nested_edges!(here)
    delete_nested_edges!(there)

    Backfill.insert_nested()

    assert {edges(here), edges(there)} == saved
    assert Enum.all?(nested(edges(there)), &(elem(&1, 4) == "post"))
  end

  test "covers a trashed record, whose edges a restore needs", %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)
    saved = edges(post)
    CMS.destroy_post!(post, actor: admin, tenant: org_id)
    delete_nested_edges!(post)

    Backfill.insert_nested(batch_size: 1)

    assert edges(post) == saved
  end

  test "deletes nothing: a stale nested edge and a top-level edge stay",
       %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)

    # The value no longer names the doctor; a save would drop that edge, but
    # this pass is insert-only.
    Ash.Seed.update!(post, %{
      custom_fields: Map.delete(post.custom_fields, "visits")
    })

    saved = edges(post)
    assert Enum.any?(saved, &(elem(&1, 0) == "visits.doctor"))

    Backfill.insert_nested()

    assert edges(post) == saved
  end

  test "the default mode still neither writes nor removes nested edges",
       %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)
    saved = edges(post)
    delete_nested_edges!(post)

    Backfill.run()
    assert edges(post) == Enum.reject(saved, &(elem(&1, 0) =~ "."))

    output = capture_io(fn -> Mix.Tasks.Kiln.Links.Backfill.run([]) end)
    assert output =~ "Reference links:"
    refute output =~ "Nested"
    assert nested(edges(post)) == []

    output = capture_io(fn -> Mix.Tasks.Kiln.Links.Backfill.run(["--reconcile"]) end)

    assert output =~
             ~r/Nested reference links: \d+ records visited, [1-9]\d* written, 0 removed\./

    assert edges(post) == saved

    output = capture_io(fn -> Mix.Tasks.Kiln.Links.Backfill.run(["--reconcile"]) end)
    assert output =~ ~r/Nested reference links: \d+ records visited, 0 written, 0 removed\./
  end
end
