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

  # `nrb_visits` (a group list) with `doctor`, and `nrb_sections` (flexible) whose
  # `hero` items hold `cta`, both references; plus a top-level `hero_page`.
  defp definitions!(admin, org_id) do
    visits =
      def!(admin, org_id, %{
        content_type: :post,
        name: "nrb_visits",
        field_type: :group,
        multiple: true
      })

    reference_sub!(admin, org_id, :group_of_id, visits, "doctor")

    sections =
      def!(admin, org_id, %{content_type: :post, name: "nrb_sections", field_type: :flexible})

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
          "nrb_visits" => [%{"doctor" => snapshot(a)}, %{"doctor" => snapshot(a)}],
          "nrb_sections" => [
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

    assert [
             {"nrb_sections.hero.cta", _, 0, %{}, "post", "page"},
             {"nrb_visits.doctor", _, 0, %{}, _, _}
           ] =
             nested(saved)

    delete_nested_edges!(post)
    assert nested(edges(post)) == []

    stored = CMS.get_post!(post.id, authorize?: false, tenant: org_id)
    version_count = versions(post)

    # One edge per (path, target): the two visits naming one doctor are one.
    assert %{visited: visited, inserted: 2, skipped: 0} = Backfill.insert_nested()
    assert visited >= 1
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

    Backfill.insert_nested()

    assert edges(post) == saved
  end

  test "pages through the table by keyset", %{admin: admin, org_id: org_id} do
    posts = for _ <- 1..3, do: post!(admin, org_id)
    saved = Enum.map(posts, &edges/1)
    Enum.each(posts, &delete_nested_edges!/1)

    assert %{inserted: 6} = Backfill.insert_nested(batch_size: 1)

    assert Enum.map(posts, &edges/1) == saved
  end

  test "restores a dynamic type's nested edges, named by the type", %{admin: admin} do
    type =
      CMS.create_type_definition!(
        %{name: "gadget#{System.unique_integer([:positive])}", label: "Gadget"},
        actor: admin
      )

    slots =
      CMS.create_field_definition!(
        %{
          type_definition_id: type.id,
          name: "slots",
          label: "Slots",
          field_type: :group,
          multiple: true
        },
        actor: admin
      )

    %{name: "speaker", label: "Speaker", group_of_id: slots.id, field_type: :string}
    |> CMS.create_field_definition!(actor: admin)
    |> Ash.Seed.update!(%{field_type: :reference, target_type: "page"})

    speaker = page!(admin, Accounts.default_org_id(), "Speaker")

    entry =
      Ash.Seed.seed!(KilnCMS.CMS.Entry, %{
        title: "Event",
        slug: slug(),
        type_definition_id: type.id,
        custom_fields: %{"slots" => [%{"speaker" => snapshot(speaker)}]}
      })

    :ok = ContentLinks.reconcile(entry)
    saved = edges(entry)
    assert [{"slots.speaker", _, 0, %{}, source_type, "page"}] = saved
    assert source_type == type.name

    delete_nested_edges!(entry)
    assert edges(entry) == []

    Backfill.insert_nested()

    assert edges(entry) == saved
  end

  test "an edge another writer committed first counts as held, not inserted",
       %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)
    saved = edges(post)

    [edge | _] =
      post.custom_fields
      |> ContentLinks.desired(ContentLinks.reference_definitions(post))
      |> Enum.filter(&(&1.field =~ "."))

    # The edge is there already, as it would be had a save committed it
    # between the run's read and its insert: the insert neither raises nor
    # writes a second row, and the transaction around it carries on.
    assert {:ok, :held} =
             KilnCMS.Repo.transaction(fn -> ContentLinks.insert_edge(post, "post", edge) end)

    assert edges(post) == saved

    delete_nested_edges!(post)

    assert {:ok, :inserted} =
             KilnCMS.Repo.transaction(fn -> ContentLinks.insert_edge(post, "post", edge) end)
  end

  test "deletes nothing: a stale nested edge and a top-level edge stay",
       %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)

    # The value no longer names the doctor; a save would drop that edge, but
    # this pass is insert-only.
    Ash.Seed.update!(post, %{
      custom_fields: Map.delete(post.custom_fields, "nrb_visits")
    })

    saved = edges(post)
    assert Enum.any?(saved, &(elem(&1, 0) == "nrb_visits.doctor"))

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
             ~r/Nested reference links: \d+ records visited, 2 written, 0 skipped \(purged mid-run\), 0 removed\./

    assert edges(post) == saved

    output = capture_io(fn -> Mix.Tasks.Kiln.Links.Backfill.run(["--reconcile"]) end)
    assert output =~ ~r/Nested reference links: \d+ records visited, 0 written, 0 skipped/
  end

  test "the release entry point runs both passes on a serving node, and refuses otherwise",
       %{admin: admin, org_id: org_id} do
    post = post!(admin, org_id)
    saved = edges(post)
    delete_nested_edges!(post)

    output =
      capture_io(fn ->
        assert {:error, _message} = KilnCMS.Release.run_nested_reference_links(false)
      end)

    assert output =~ "bin/kiln_cms rpc"
    assert nested(edges(post)) == []

    output =
      capture_io(fn ->
        assert %{links: %{deleted: _}, nested: %{inserted: 2}} =
                 KilnCMS.Release.run_nested_reference_links(true)
      end)

    assert output =~ "Reference links:"
    assert output =~ "Nested reference links:"
    assert edges(post) == saved
  end
end
