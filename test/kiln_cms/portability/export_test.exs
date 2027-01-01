defmodule KilnCMS.Portability.ExportTest do
  @moduledoc """
  Dumping content to a portable envelope (#487), and loading it back.

  The round-trip test is the one that matters: an export the importer cannot
  read is a report, not a backup.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  require Ash.Query

  alias KilnCMS.CMS
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Portability.Export
  alias KilnCMS.Portability.Import

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "export-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  setup do
    actor = user(:admin)

    {:ok, tag} = CMS.create_tag(%{name: "Guides", slug: "guides"}, actor: actor)
    {:ok, category} = CMS.create_category(%{name: "News", slug: "news"}, actor: actor)

    {:ok, post} =
      CMS.create_post(
        %{
          title: "Exportable",
          slug: "exportable",
          excerpt: "A summary.",
          seo_title: "SEO title",
          category_id: category.id,
          tag_ids: [tag.id],
          block_tree: [
            %{
              "_type" => "rich_text",
              "body" => [
                %{
                  "_type" => "block",
                  "style" => "normal",
                  "children" => [%{"_type" => "span", "text" => "Body text", "marks" => []}],
                  "markDefs" => []
                }
              ]
            },
            %{"_type" => "heading", "text" => "A heading", "level" => 2}
          ]
        },
        actor: actor
      )

    {:ok, draft} = CMS.create_page(%{title: "A draft", slug: "a-draft"}, actor: actor)

    %{actor: actor, post: post, draft: draft}
  end

  defp record(envelope, slug), do: Enum.find(envelope["records"], &(&1["slug"] == slug))

  describe "envelope" do
    test "carries a version and the types exported", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      assert envelope["kiln_export"]["version"] == 1
      assert "post" in envelope["kiln_export"]["types"]
      assert envelope["kiln_export"]["exported_at"]
    end

    test "carries the authored fields", %{actor: actor} do
      {:ok, envelope} = Export.run([:post], actor: actor)
      post = record(envelope, "exportable")

      assert post["title"] == "Exportable"
      assert post["excerpt"] == "A summary."
      assert post["seo_title"] == "SEO title"
      assert post["locale"] == "en"
      assert post["type"] == "post"
    end

    # Slug AND display name. A uuid is meaningless in the target database, but
    # the slug alone made the importer rebuild every term as %{name: slug}, so a
    # fresh org's nav read "how-to" instead of "How To".
    test "references travel by slug and name, not by uuid", %{actor: actor} do
      {:ok, envelope} = Export.run([:post], actor: actor)
      post = record(envelope, "exportable")

      assert post["category"] == %{"slug" => "news", "name" => "News"}
      assert post["tags"] == [%{"slug" => "guides", "name" => "Guides"}]
    end

    test "blocks are dumped in the shape a create action accepts", %{actor: actor} do
      {:ok, envelope} = Export.run([:post], actor: actor)
      blocks = record(envelope, "exportable")["blocks"]

      assert length(blocks) == 2
      assert Enum.all?(blocks, &Map.has_key?(&1, "type"))
      assert Enum.any?(blocks, &(&1["type"] == "rich_text"))
    end

    # `dump_to_embedded` emits atom keys and an atom union tag. If those reached
    # the envelope, the same data would import from a FILE but not in memory —
    # a difference nothing would notice until someone piped the two together.
    test "the in-memory envelope is identical to its JSON round trip", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      assert envelope["records"] ==
               envelope |> Jason.encode!() |> Jason.decode!() |> Map.fetch!("records")
    end

    test "no block carries an atom key or an atom type", %{actor: actor} do
      {:ok, envelope} = Export.run([:post], actor: actor)

      for block <- record(envelope, "exportable")["blocks"] do
        assert is_binary(block["type"])
        assert Enum.all?(Map.keys(block), &is_binary/1)
        assert Enum.all?(Map.keys(block["value"] || %{}), &is_binary/1)
      end
    end

    test "nil fields are omitted rather than carried as null", %{actor: actor} do
      {:ok, envelope} = Export.run([:page], actor: actor)
      refute Map.has_key?(record(envelope, "a-draft"), "canonical_url")
    end

    test "encodes to JSON", %{actor: actor} do
      {:ok, json} = Export.to_json([:post], actor: actor)
      assert {:ok, decoded} = Jason.decode(json)
      assert decoded["records"] |> length() == 1
    end
  end

  describe "filters" do
    test "only the named types are exported", %{actor: actor} do
      {:ok, envelope} = Export.run([:post], actor: actor)
      assert Enum.map(envelope["records"], & &1["type"]) |> Enum.uniq() == ["post"]
    end

    test "states restrict what is included", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor, states: [:published])
      assert envelope["records"] == []

      {:ok, all} = Export.run(:all, actor: actor, states: [:draft])
      assert length(all["records"]) == 2
    end

    test "limit caps the records per type", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor, limit: 1)
      # One post and one page — the limit is per type, not per envelope.
      assert length(envelope["records"]) == 2
    end
  end

  describe "round trip" do
    test "an export loads back into an empty target", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      # A second organization would be the honest target, but multi-tenancy is
      # not the subject here — purging and re-importing exercises the same
      # path: the envelope must stand alone. `purge`, not `destroy` — see the
      # trashed-slug test below for why that distinction matters.
      for post <- CMS.list_posts!(actor: actor), do: purge_post!(post, actor)
      for page <- CMS.list_pages!(actor: actor), do: purge_page!(page, actor)

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert length(report.created) == 2

      reloaded = CMS.list_posts!(actor: actor, load: [:tags, :category]) |> List.first()
      assert reloaded.title == "Exportable"
      assert reloaded.excerpt == "A summary."
      assert reloaded.category.slug == "news"
      assert Enum.map(reloaded.tags, & &1.slug) == ["guides"]
      assert Enum.map(reloaded.blocks, & &1.type) == [:rich_text, :heading]
    end

    # `destroy` is a SOFT delete: the row and its `[slug, locale]` unique index
    # survive while the ordinary read hides it. Reporting that as importable
    # would produce a raw "slug has already been taken" from the database with
    # nothing to point the operator at.
    test "a slug held by a TRASHED record is reported, not attempted", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      for post <- CMS.list_posts!(actor: actor), do: CMS.destroy_post!(post, actor: actor)
      for page <- CMS.list_pages!(actor: actor), do: CMS.destroy_page!(page, actor: actor)

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert report.created == []
      assert length(report.failed) == 2
      assert Enum.all?(report.failed, &(&1.reason == :slug_held_by_trashed_record))
    end

    test "a dry run reports the trashed collision too", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)
      for post <- CMS.list_posts!(actor: actor), do: CMS.destroy_post!(post, actor: actor)

      {:ok, report} =
        Import.run_envelope(envelope, actor: actor, skip_media: true, dry_run: true)

      assert Enum.any?(report.failed, &(&1.reason == :slug_held_by_trashed_record))
    end

    test "re-importing into the same site skips rather than duplicating", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)
      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert report.created == []
      assert length(report.skipped) == 2
      assert length(CMS.list_posts!(actor: actor)) == 1
    end
  end

  describe "media manifest" do
    setup %{actor: actor} do
      {:ok, item} =
        CMS.create_media_item(
          %{
            filename: "pic.jpg",
            content_type: "image/jpeg",
            storage_key: "k/pic.jpg",
            url: "https://cdn.example.com/pic.jpg",
            alt: "A picture"
          },
          actor: actor
        )

      {:ok, post} =
        CMS.create_post(
          %{
            title: "With media",
            slug: "with-media",
            featured_image_id: item.id,
            block_tree: [%{"_type" => "image", "url" => item.url, "media_id" => item.id}]
          },
          actor: actor
        )

      %{item: item, post: post}
    end

    # This read used to be `authorize?: false` with NO tenant. Under strict
    # tenancy (the production default) that raises and a rescue turned the
    # manifest into [] — silently losing every featured image on every round
    # trip — while a fail-open build leaked media across orgs and past policy.
    test "carries the media a record references", %{actor: actor, item: item} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      assert [entry] = envelope["media"]
      assert entry["id"] == item.id
      assert entry["url"] == "https://cdn.example.com/pic.jpg"
      assert entry["alt"] == "A picture"
    end

    test "a nested media_id is remapped on import, not left dangling", %{actor: actor, item: item} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      # A gallery carries its media_ids inside a list of maps — deeper than the
      # top-level image block the remapper used to handle.
      envelope =
        put_in(envelope, ["records"], [
          %{
            "type" => "page",
            "title" => "Gallery page",
            "slug" => "gallery-page",
            "blocks" => [
              %{
                "type" => "gallery",
                "value" => %{"images" => [%{"media_id" => item.id, "url" => "https://old/x.jpg"}]}
              }
            ]
          }
        ])

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)
      assert report.failed == []

      page = CMS.list_pages!(actor: actor) |> Enum.find(&(&1.slug == "gallery-page"))
      [gallery] = page.blocks

      # The source uuid must be gone — it names a row the target has no copy of.
      assert [image] = gallery.value.images
      refute image["media_id"] == item.id
      assert image["url"] == "https://cdn.example.com/pic.jpg"
    end

    # #3326: the remap deleted the `media_id` that marked a block as an image
    # before its url was harvested, so a manifest-resolved body image was never
    # fetched. It kept the source site's url and no `media_id`: hotlinking the
    # old site, and invisible to media-usage tracking and the delete guard.
    test "a body image moves to another site with its media, not as a hotlink", %{
      actor: actor,
      item: item
    } do
      test = self()

      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        send(test, {:fetched, conn.host, conn.request_path})

        conn
        |> Plug.Conn.put_resp_content_type("image/png")
        |> Plug.Conn.send_resp(200, png())
      end)

      {:ok, envelope} = Export.run(:all, actor: actor)
      target = KilnCMS.OrgFixtures.org("sideload-body-image")
      scope = [actor: actor, tenant: target.id]

      {:ok, report} = Import.run_envelope(envelope, scope)

      assert report.failed == []
      assert report.media.failed == []
      # The body image and the featured image are the same asset: one fetch.
      assert report.media.imported == 1
      assert_received {:fetched, "cdn.example.com", "/pic.jpg"}
      refute_received {:fetched, _host, _path}

      assert [new_item] = CMS.list_media_items!(scope)
      refute new_item.id == item.id
      refute new_item.url == item.url

      post = CMS.list_posts!(scope) |> Enum.find(&(&1.slug == "with-media"))
      assert [image] = Enum.filter(post.blocks, &(&1.type == :image))
      assert image.value.media_id == new_item.id
      assert image.value.url == new_item.url
      assert post.featured_image_id == new_item.id
    end
  end

  # 1x1 PNG — the same bytes `KilnCMS.Portability.ImportTest` uses.
  defp png do
    Base.decode64!(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    )
  end

  describe "every workflow state (#487)" do
    # An export is what people keep as a backup. Until this, it held published
    # and draft records only, and the importer turned anything that was not
    # published into a draft — so a restore dropped the review queue and the
    # archive, and anything that did come back came back in the wrong state.

    setup %{actor: actor, post: post} do
      in_review =
        CMS.create_page!(%{title: "Waiting", slug: "waiting"}, actor: actor)
        |> CMS.submit_page_for_review!(%{}, actor: actor)

      archived = CMS.archive_post!(post, %{}, actor: actor)

      %{in_review: in_review, archived: archived}
    end

    test "the default export carries all four states", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      assert envelope["records"] |> Enum.map(& &1["state"]) |> Enum.sort() ==
               ["archived", "draft", "in_review"]

      {:ok, published_only} = Export.run(:all, actor: actor, states: [:published])
      assert published_only["records"] == []
    end

    test "they import back in the state they had, and quietly", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)
      target = KilnCMS.OrgFixtures.org("restore-states")

      # Someone who WOULD be told about a submission, and an endpoint that WOULD
      # receive a webhook — so "nothing was sent" is a claim with a recipient.
      reviewer = user(:admin)

      Ash.Seed.seed!(KilnCMS.CMS.WebhookEndpoint, %{
        org_id: target.id,
        url: "https://example.com/hooks/restore",
        # Everything but `created`: an import does create records, and says so
        # to a subscriber that asked. What this pins is that putting each one
        # back in its state — review, archive — is quiet.
        events:
          target.id
          |> KilnCMS.CMS.WebhookEndpoint.events()
          |> Enum.reject(&String.ends_with?(&1, ".created")),
        active: true,
        secret_encrypted: KilnCMS.CMS.WebhookEndpoint.generate_encrypted_secret()
      })

      scope = [actor: actor, tenant: target.id]
      {:ok, report} = Import.run_envelope(envelope, scope ++ [skip_media: true])
      assert length(report.created) == 3

      states =
        (CMS.list_posts!(scope) ++ CMS.list_pages!(scope))
        |> Map.new(&{&1.slug, &1.state})

      assert states == %{"exportable" => :archived, "waiting" => :in_review, "a-draft" => :draft}

      # Before draining: a drained delivery job is no longer "enqueued".
      refute_enqueued(worker: KilnCMS.Webhooks.DeliveryWorker)

      KilnCMS.DataCase.drain_oban()
      Swoosh.TestAssertions.assert_no_email_sent()
      assert KilnCMS.Notifications.notifications_for_user!(reviewer.id, actor: reviewer) == []
    end

    test "an envelope state the importer does not know imports as a draft", %{actor: actor} do
      {:ok, envelope} = Export.run([:post], actor: actor)
      envelope = update_in(envelope, ["records", Access.all(), "state"], fn _ -> "pending" end)
      for post <- CMS.list_posts!(actor: actor), do: purge_post!(post, actor)

      {:ok, _report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert [%{state: :draft}] = CMS.list_posts!(actor: actor)
    end

    test "the restore action moves only a draft, and only to in_review or archived", %{
      actor: actor,
      draft: draft,
      archived: archived
    } do
      restore = fn record, state ->
        record
        |> Ash.Changeset.for_update(:restore_imported_state, %{state: state}, actor: actor)
        |> Ash.update()
      end

      assert {:error, %Ash.Error.Invalid{}} = restore.(draft, :published)
      # Not a draft: refused (the state machine allows only `from: :draft`, and
      # the action's compare-and-swap filter would match no row besides).
      assert {:error, _stale} = restore.(archived, :in_review)
      assert {:ok, %{state: :archived}} = restore.(draft, :archived)

      # Recorded, unlike the other import-only actions: a state change is an
      # editorial fact the record's history should show.
      assert KilnCMS.CMS.Page.Version
             |> Ash.Query.filter(
               version_source_id == ^draft.id and version_action_name == :restore_imported_state
             )
             |> Ash.count!(authorize?: false) == 1
    end
  end

  # A record a newer release put in a state this one doesn't know (#4084).
  describe "records in an unknown state" do
    setup %{actor: actor} do
      held =
        for {title, locale} <- [{"held-one", "en"}, {"held-two", "en"}, {"held-three", "es"}] do
          page = CMS.create_page!(%{title: title, slug: title, locale: locale}, actor: actor)
          NewerReleaseRows.triggered_column!("pages", page.id, "state")
          page
        end

      %{held: held}
    end

    defp left_out(envelope), do: envelope["kiln_export"]["left_out_unknown_state"]

    test "are left out, and the header says how many, per type", %{actor: actor} do
      {:ok, envelope} = Export.run(:all, actor: actor)

      refute record(envelope, "held-one")
      assert record(envelope, "a-draft")
      # Only the type that left something out is named.
      assert left_out(envelope) == %{"page" => 3}
      assert Export.left_out_unknown_state(envelope) == %{"page" => 3}
    end

    test "the count follows the types and the locale, and no limit caps it", %{actor: actor} do
      {:ok, posts} = Export.run([:post], actor: actor)
      refute Map.has_key?(posts["kiln_export"], "left_out_unknown_state")
      assert Export.left_out_unknown_state(posts) == %{}

      {:ok, spanish} = Export.run(:all, actor: actor, locale: "es")
      assert left_out(spanish) == %{"page" => 1}

      {:ok, limited} = Export.run([:page], actor: actor, limit: 1)
      assert length(limited["records"]) == 1
      assert left_out(limited) == %{"page" => 3}
    end

    test "nothing is said when the caller named the states", %{actor: actor} do
      for states <- [[:draft], KilnCMS.CMS.Content.states()] do
        {:ok, envelope} = Export.run(:all, actor: actor, states: states)
        refute Map.has_key?(envelope["kiln_export"], "left_out_unknown_state")
      end
    end

    test "a dynamic type's are counted under its own name", %{actor: actor} do
      name = "held#{System.unique_integer([:positive])}"
      CMS.create_type_definition!(%{name: name, label: "Held"}, actor: actor)

      entry =
        KilnCMS.CMS.ContentTypes.create!(name, %{title: "E", slug: "e-#{name}"}, actor: actor)

      NewerReleaseRows.triggered_column!("entries", entry.id, "state")

      {:ok, envelope} = Export.run(:all, actor: actor)
      assert left_out(envelope) == %{"page" => 3, name => 1}
    end

    # The count must not tell a caller about rows it can't read.
    test "a caller who can't read them is told of none", _ctx do
      for actor <- [user(:viewer), nil] do
        {:ok, envelope} = Export.run(:all, actor: actor)
        refute Map.has_key?(envelope["kiln_export"], "left_out_unknown_state")
      end
    end

    test "another site's are not counted", %{actor: actor} do
      other = KilnCMS.OrgFixtures.org("left-out")
      {:ok, envelope} = Export.run(:all, actor: actor, tenant: other.id)
      refute Map.has_key?(envelope["kiln_export"], "left_out_unknown_state")
    end

    test "the importer ignores the count", %{actor: actor} do
      {:ok, envelope} = Export.run([:page], actor: actor)
      assert left_out(envelope)
      target = KilnCMS.OrgFixtures.org("left-out-import")

      assert {:ok, report} = Import.run_envelope(envelope, actor: actor, tenant: target.id)
      assert [%{slug: "a-draft"}] = CMS.list_pages!(actor: actor, tenant: target.id)

      plain = update_in(envelope["kiln_export"], &Map.delete(&1, "left_out_unknown_state"))
      again = KilnCMS.OrgFixtures.org("left-out-import-plain")
      assert {:ok, same} = Import.run_envelope(plain, actor: actor, tenant: again.id)
      kept = &Enum.map(&1.created, fn row -> Map.delete(row, :id) end)
      assert kept.(report) == kept.(same)
    end
  end

  describe "authorization" do
    test "an export reads under the actor's own policies", %{actor: admin} do
      viewer = user(:viewer)

      {:ok, as_admin} = Export.run(:all, actor: admin)
      {:ok, as_viewer} = Export.run(:all, actor: viewer)

      assert length(as_admin["records"]) == 2
      # Whatever the viewer can read, it must not be MORE than the admin — an
      # export must never be a way around authorization.
      assert length(as_viewer["records"]) <= length(as_admin["records"])
    end
  end

  # `:purge` takes only a trashed row (#2531): trash, then purge.
  defp purge_post!(post, actor) do
    CMS.destroy_post!(post, actor: actor)
    CMS.purge_post!(post, actor: actor)
  end

  defp purge_page!(page, actor) do
    CMS.destroy_page!(page, actor: actor)
    CMS.purge_page!(page, actor: actor)
  end
end
