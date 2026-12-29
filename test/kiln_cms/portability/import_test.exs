defmodule KilnCMS.Portability.ImportTest do
  @moduledoc """
  Writing an import into the CMS (#487) — end to end, through the real Ash
  actions, with the WordPress fixture as input.

  Media is skipped in most tests: sideloading is a network operation, and the
  behaviour worth pinning here is what happens to the *content* around it. The
  one test that lets it run asserts the property that matters — an unreachable
  image does not cost you the post.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Portability.Import
  alias KilnCMS.Portability.WXR
  alias KilnCMS.WXRFixture

  setup do
    actor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "import-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    {:ok, parsed} = WXR.parse(WXRFixture.wxr())

    %{actor: actor, parsed: parsed, scope: [actor: actor, skip_media: true]}
  end

  defp import!(parsed, scope, extra \\ []) do
    {:ok, report} = Import.run(parsed, scope ++ extra)
    report
  end

  defp posts(actor), do: CMS.list_posts!(actor: actor)
  defp pages(actor), do: CMS.list_pages!(actor: actor)

  defp find(records, slug), do: Enum.find(records, &(&1.slug == slug))

  describe "dry run" do
    test "writes nothing at all", %{parsed: parsed, scope: scope, actor: actor} do
      report = import!(parsed, scope, dry_run: true)

      assert report.dry_run
      assert length(report.created) == 3
      assert posts(actor) == []
      assert pages(actor) == []
      assert CMS.list_tags!(actor: actor) == []
      assert CMS.list_redirects!(actor: actor) == []
    end

    test "plans the same records a real run creates", %{parsed: parsed, scope: scope} do
      planned =
        import!(parsed, scope, dry_run: true).created |> Enum.map(& &1.slug) |> Enum.sort()

      real = import!(parsed, scope).created |> Enum.map(& &1.slug) |> Enum.sort()

      assert planned == real
    end

    test "counts the same redirects a real run writes", %{parsed: parsed, scope: scope} do
      # `/about` is the imported page's own address, so both skip it.
      planned = import!(parsed, scope, dry_run: true).redirects
      real = import!(parsed, scope).redirects

      assert planned == real
    end

    test "reports media it would fetch without fetching it", %{parsed: parsed, actor: actor} do
      report = import!(parsed, [actor: actor], dry_run: true)
      assert report.media == %{would_import: 1}
    end
  end

  describe "records" do
    test "creates posts and pages of the right type", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)

      assert Enum.map(posts(actor), & &1.slug) |> Enum.sort() == ["hello-world", "soon"]
      assert Enum.map(pages(actor), & &1.slug) == ["about"]
    end

    test "the body arrives as typed blocks, not as one text slab", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)
      post = posts(actor) |> find("hello-world")

      kinds = Enum.map(post.blocks, & &1.type)
      assert :rich_text in kinds
      assert :image in kinds
    end

    test "the excerpt is carried", %{parsed: parsed, scope: scope, actor: actor} do
      import!(parsed, scope)
      assert posts(actor) |> find("hello-world") |> Map.fetch!(:excerpt) == "A short summary."
    end

    test "a published source record is published here, through the state machine", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)

      assert posts(actor) |> find("hello-world") |> Map.fetch!(:state) == :published
      # A `future` post must NOT go live early.
      assert posts(actor) |> find("soon") |> Map.fetch!(:state) == :draft
      assert pages(actor) |> find("about") |> Map.fetch!(:state) == :draft
    end

    test "publishing is a real publish, not a state write", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)
      post = posts(actor) |> find("hello-world")

      # A state-attribute write would leave these unset.
      assert post.published_at
      assert post.published_version_id
    end
  end

  describe "taxonomy" do
    test "categories and tags are created and attached", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      report = import!(parsed, scope)

      assert report.taxonomy.categories == %{created: 1, matched: 0}
      assert report.taxonomy.tags == %{created: 2, matched: 0}

      post = CMS.list_posts!(actor: actor, load: [:tags, :category]) |> find("hello-world")
      assert post.category.slug == "news"
      assert Enum.map(post.tags, & &1.slug) |> Enum.sort() == ["beginner", "how-to"]
    end

    test "a term whose source slug Kiln cannot store is re-slugified, not dropped", %{
      scope: scope,
      actor: actor
    } do
      # WordPress and Kiln disagree about what a slug may contain: WP keeps
      # underscores, and `WXR.decode_slug/1` deliberately percent-DECODES a
      # non-ASCII `nicename` (`%d0%bf…` → `при`). Taking either verbatim fails
      # the #1044 shape validation — and `resolve_terms/4` maps a failed term
      # create to `:failed` and then drops it with no counter and no report
      # entry. A Cyrillic blog would import with every category missing and a
      # success report.
      parsed = %{
        records: [
          %{
            kind: :post,
            title: "Translated",
            slug: "translated",
            blocks: [],
            excerpt: nil,
            state: :published,
            published_at: DateTime.utc_now(),
            source_url: nil,
            source_id: "1",
            author: nil,
            # WordPress keeps underscores, and `WXR.decode_slug/1` percent-
            # DECODES a non-ASCII nicename — neither is a shape Kiln stores.
            categories: [%{name: "Привет", slug: "привет"}],
            tags: [%{name: "How To", slug: "how_to"}],
            featured_source_id: nil,
            image_urls: []
          }
        ]
      }

      report = Import.run(parsed, scope) |> elem(1)

      assert report.taxonomy.categories.created == 1
      assert report.taxonomy.tags.created == 1

      post = CMS.list_posts!(actor: actor, load: [:tags, :category]) |> find("translated")

      # Attached, not lost — and under slugs Kiln can actually put in a URL.
      assert post.category
      assert post.category.name == "Привет"
      assert post.category.slug =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/
      assert Enum.map(post.tags, & &1.slug) == ["how-to"]
    end

    test "an existing term is matched, not duplicated", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      {:ok, _} = CMS.create_tag(%{name: "How To", slug: "how-to"}, actor: actor)

      report = import!(parsed, scope)

      assert report.taxonomy.tags == %{created: 1, matched: 1}
      assert CMS.list_tags!(actor: actor) |> Enum.count(&(&1.slug == "how-to")) == 1
    end
  end

  describe "redirects" do
    test "every old permalink becomes a redirect at its path", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)

      paths = CMS.list_redirects!(actor: actor) |> Enum.map(& &1.path) |> Enum.sort()
      assert "/2024/03/hello-world" in paths
    end

    test "an old permalink that is already the record's new address is not a redirect", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)

      # The imported `about` page lives at `/about`, its old permalink: a
      # redirect there would point at its own path, which
      # `Changes.CheckRedirect` refuses and delivery never followed anyway.
      refute "/about" in (CMS.list_redirects!(actor: actor) |> Enum.map(& &1.path))
    end

    test "a redirect points at the imported record", %{parsed: parsed, scope: scope, actor: actor} do
      import!(parsed, scope)

      post = posts(actor) |> find("hello-world")

      redirect =
        CMS.list_redirects!(actor: actor) |> Enum.find(&(&1.path == "/2024/03/hello-world"))

      assert redirect.target_type == "post"
      assert redirect.target_id == post.id
    end

    test "--no-redirects skips them", %{parsed: parsed, scope: scope, actor: actor} do
      import!(parsed, scope, redirects: false)
      assert CMS.list_redirects!(actor: actor) == []
    end
  end

  describe "re-running" do
    test "a second run skips everything rather than duplicating", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)
      second = import!(parsed, scope)

      assert second.created == []
      assert length(second.skipped) == 3
      assert length(posts(actor)) == 2
      assert length(pages(actor)) == 1
    end

    test "on_conflict: :error reports the collision instead", %{parsed: parsed, scope: scope} do
      import!(parsed, scope)
      second = import!(parsed, scope, on_conflict: :error)

      assert second.created == []
      assert length(second.failed) == 3
      assert Enum.all?(second.failed, &(&1.reason == :already_exists))
    end

    test "a resumed run creates only what is missing", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope, limit: 1)
      assert length(posts(actor)) + length(pages(actor)) == 1

      second = import!(parsed, scope)
      assert length(second.created) == 2
      assert length(second.skipped) == 1
    end
  end

  describe "media" do
    test "--skip-media leaves the block pointing at the source URL", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      report = import!(parsed, scope)

      assert report.media == %{skipped: 1}

      image =
        posts(actor)
        |> find("hello-world")
        |> Map.fetch!(:blocks)
        |> Enum.find(&(&1.type == :image))

      assert image.value.url == "https://old.example.com/wp-content/pic.jpg"
      assert image.value.media_id == nil
    end

    # The property that matters: a migration must not lose a post because one
    # of its images 404s.
    #
    # The 404 is stubbed rather than left to a real connection attempt against
    # the fixture's host. Before `Ingest.req_options/0` existed this test got
    # its failure from the network — hermetic only by accident, and a different
    # failure on every machine.
    test "an unreachable image does not fail the record", %{parsed: parsed, actor: actor} do
      Req.Test.stub(KilnCMS.Media.Ingest, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

      report = import!(parsed, actor: actor)

      assert length(report.created) == 3
      assert report.media.imported == 0
      assert [%{url: "https://old.example.com/wp-content/pic.jpg"}] = report.media.failed

      image =
        posts(actor)
        |> find("hello-world")
        |> Map.fetch!(:blocks)
        |> Enum.find(&(&1.type == :image))

      assert image.value.url == "https://old.example.com/wp-content/pic.jpg"
      assert [%{reason: {:http_status, 404}}] = report.media.failed
    end

    # The other half, which had no test at all while the fetch could not be
    # stubbed: an image that DOES resolve is stored and the post's block points
    # at the stored item rather than at the site being migrated away from.
    test "a reachable image is sideloaded and linked", %{parsed: parsed, actor: actor} do
      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("image/png")
        |> Plug.Conn.send_resp(200, png())
      end)

      report = import!(parsed, actor: actor)

      assert report.media.imported == 1
      assert report.media.failed == []

      image =
        posts(actor)
        |> find("hello-world")
        |> Map.fetch!(:blocks)
        |> Enum.find(&(&1.type == :image))

      assert is_binary(image.value.media_id)
      refute image.value.url == "https://old.example.com/wp-content/pic.jpg"
    end
  end

  # 1x1 PNG — the same bytes `AVQuarantineTest` uses.
  defp png do
    Base.decode64!(
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
    )
  end

  describe "envelope fidelity" do
    # `audience` defaults to `:public`. Dropping it does not merely lose
    # fidelity — it republishes a members-only document to the open web.
    test "audience travels, so gated content does not become public", %{actor: actor} do
      envelope = %{
        "records" => [
          %{
            "type" => "post",
            "title" => "Members only",
            "slug" => "members-only",
            "state" => "published",
            "audience" => "member"
          }
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)
      assert report.failed == []

      assert posts(actor) |> find("members-only") |> Map.fetch!(:audience) == :member
    end

    # Every record collapsing to one locale makes the second translation of a
    # slug look like a duplicate, so it is reported "already present" and lost.
    test "per-record locale is honoured, so translations survive", %{actor: actor} do
      envelope = %{
        "records" => [
          %{"type" => "post", "title" => "Hello", "slug" => "hello", "locale" => "en"},
          %{"type" => "post", "title" => "Bonjour", "slug" => "hello", "locale" => "fr"}
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert length(report.created) == 2
      assert report.skipped == []
      assert posts(actor) |> Enum.map(& &1.locale) |> Enum.sort() == ["en", "fr"]
    end

    # An exported translation may hold its own value for a field that has
    # since become shared (#1327). The import keeps the pair rather than
    # refusing the translation (#1860); the next shared-field copy settles it.
    test "a translation's own value for a shared field survives the import", %{actor: actor} do
      CMS.create_field_definition!(
        %{content_type: :post, name: "price", label: "Price", localization: :shared},
        actor: actor
      )

      envelope = %{
        "records" => [
          %{
            "type" => "post",
            "title" => "Hello",
            "slug" => "priced",
            "locale" => "en",
            "custom_fields" => %{"price" => "10"}
          },
          %{
            "type" => "post",
            "title" => "Bonjour",
            "slug" => "priced",
            "locale" => "fr",
            "custom_fields" => %{"price" => "12"}
          }
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert report.failed == []
      fr = posts(actor) |> Enum.find(&(&1.slug == "priced" and &1.locale == "fr"))
      assert fr.custom_fields["price"] == "12"
    end

    test "an explicit --locale still overrides the envelope", %{actor: actor} do
      envelope = %{
        "records" => [%{"type" => "post", "title" => "T", "slug" => "t", "locale" => "fr"}]
      }

      {:ok, _} = Import.run_envelope(envelope, actor: actor, skip_media: true, locale: "en")
      assert posts(actor) |> find("t") |> Map.fetch!(:locale) == "en"
    end

    test "SEO fields and custom_fields travel", %{actor: actor} do
      envelope = %{
        "records" => [
          %{
            "type" => "post",
            "title" => "SEO",
            "slug" => "seo",
            "seo_title" => "The SEO title",
            "seo_description" => "A description",
            "canonical_url" => "https://example.com/seo"
          }
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)
      assert report.failed == []

      post = posts(actor) |> find("seo")
      assert post.seo_title == "The SEO title"
      assert post.seo_description == "A description"

      # canonical_url deliberately does NOT travel: it names the SOURCE's
      # canonical URL, so carrying it tells search engines the site being
      # migrated away from is authoritative. ContentCopy excludes it for the
      # same reason.
      assert post.canonical_url == nil
    end

    # `:publish` stamps `utc_now`, so without a restore a decade of archives
    # all land in one arbitrary-ordered second.
    test "the source publication date survives publishing", %{actor: actor} do
      envelope = %{
        "records" => [
          %{
            "type" => "post",
            "title" => "Old news",
            "slug" => "old-news",
            "state" => "published",
            "published_at" => "2015-06-01T09:00:00Z"
          }
        ]
      }

      {:ok, _} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      post = posts(actor) |> find("old-news")
      assert post.state == :published
      assert DateTime.to_date(post.published_at) == ~D[2015-06-01]
    end

    test "a WordPress post keeps its publication date too", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      import!(parsed, scope)

      assert posts(actor)
             |> find("hello-world")
             |> Map.fetch!(:published_at)
             |> DateTime.to_date() ==
               ~D[2024-03-01]
    end

    # `Page` has no `excerpt` attribute, so sending one raised NoSuchInput and
    # discarded the whole page — blocks and all — over its summary.
    test "a page carrying an excerpt imports, minus the excerpt", %{actor: actor} do
      envelope = %{
        "records" => [
          %{"type" => "page", "title" => "About", "slug" => "about-us", "excerpt" => "A summary."}
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert report.failed == []
      assert length(report.created) == 1
      assert pages(actor) |> find("about-us")
    end
  end

  describe "envelope import" do
    test "a malformed envelope element is skipped, not fatal", %{actor: actor} do
      envelope = %{
        "records" => [
          "oops",
          %{"type" => "post", "title" => "Fine", "slug" => "fine"},
          %{
            "type" => "post",
            "title" => "Bad block",
            "slug" => "bad",
            "blocks" => [%{"type" => "image", "value" => "not-a-map"}]
          }
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert Enum.any?(report.created, &(&1.slug == "fine"))
      assert posts(actor) |> find("fine")
    end

    test "a JSON envelope goes through the same write path", %{actor: actor} do
      envelope = %{
        "kiln_export" => %{"version" => 1},
        "records" => [
          %{
            "type" => "post",
            "title" => "From an envelope",
            "slug" => "from-envelope",
            "locale" => "en",
            "state" => "published",
            "excerpt" => "Carried over.",
            "blocks" => [],
            "tags" => ["migrated"]
          }
        ],
        "media" => []
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert length(report.created) == 1

      post = posts(actor) |> find("from-envelope")
      assert post.state == :published
      assert post.excerpt == "Carried over."

      assert CMS.list_tags!(actor: actor) |> Enum.map(& &1.slug) == ["migrated"]
    end

    # #3326. A manifest entry is what a real export carries for every image, and
    # the remap used to delete the `media_id` that marked the block before its
    # url was collected, so none of them was fetched. Nested on purpose: a
    # gallery's item is as much an image as a top-level block. The video's
    # `poster_media_id` does not make its own url an image.
    test "manifest-resolved images are sideloaded and repointed; a video is not fetched", %{
      actor: actor
    } do
      test = self()

      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        send(test, {:fetched, conn.request_path})

        conn
        |> Plug.Conn.put_resp_content_type("image/png")
        |> Plug.Conn.send_resp(200, png())
      end)

      cover = Ecto.UUID.generate()
      shot = Ecto.UUID.generate()
      poster = Ecto.UUID.generate()

      envelope = %{
        "records" => [
          %{
            "type" => "post",
            "title" => "Moved images",
            "slug" => "moved-images",
            "state" => "draft",
            "blocks" => [
              %{
                "type" => "image",
                "value" => %{"media_id" => cover, "url" => "https://stale.example.com/c.png"}
              },
              %{
                "type" => "gallery",
                "value" => %{"images" => [%{"media_id" => shot, "url" => "https://stale/s.png"}]}
              },
              %{
                "type" => "video",
                "value" => %{
                  "url" => "https://old.example.com/clip.mp4",
                  "poster_media_id" => poster
                }
              }
            ]
          }
        ],
        "media" => [
          %{"id" => cover, "url" => "https://old.example.com/cover.png", "filename" => "c.png"},
          %{"id" => shot, "url" => "https://old.example.com/shot.png", "filename" => "s.png"},
          %{"id" => poster, "url" => "https://old.example.com/poster.png", "filename" => "p.png"}
        ]
      }

      {:ok, report} = Import.run_envelope(envelope, actor: actor)

      assert report.failed == []
      assert report.media.failed == []
      assert report.media.imported == 2
      assert_received {:fetched, "/cover.png"}
      assert_received {:fetched, "/shot.png"}
      refute_received {:fetched, _path}

      items = CMS.list_media_items!(actor: actor) |> Map.new(&{&1.id, &1})
      post = posts(actor) |> find("moved-images")

      image = Enum.find(post.blocks, &(&1.type == :image))
      assert %{url: url} = Map.fetch!(items, image.value.media_id)
      assert image.value.url == url

      gallery = Enum.find(post.blocks, &(&1.type == :gallery))
      assert [shot_item] = gallery.value.images
      assert %{url: url} = Map.fetch!(items, shot_item["media_id"])
      assert shot_item["url"] == url

      for {_id, item} <- items, do: refute(item.url =~ "old.example.com")
    end

    test "a file that is not an envelope is refused", %{actor: actor} do
      assert {:error, :not_an_export_envelope} = Import.run_envelope(%{"nope" => 1}, actor: actor)
    end

    test "an envelope re-run skips, same as WXR", %{actor: actor} do
      envelope = %{
        "records" => [
          %{"type" => "page", "title" => "Twice", "slug" => "twice", "state" => "draft"}
        ]
      }

      {:ok, _} = Import.run_envelope(envelope, actor: actor, skip_media: true)
      {:ok, second} = Import.run_envelope(envelope, actor: actor, skip_media: true)

      assert second.created == []
      assert length(second.skipped) == 1
    end
  end

  describe "author mapping (#950)" do
    # The fixture's `hello-world` carries `<dc:creator>jo</dc:creator>`, and its
    # channel declares `jo <jo@old.example.com>`.
    defp kiln_user(email) do
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: email,
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :editor
      })
    end

    test "every source author is reported, mapped or not", %{parsed: parsed, scope: scope} do
      report = import!(parsed, scope)

      assert [%{login: "jo", name: "Jo Example", email: "jo@old.example.com"}] =
               report.authors.found

      assert report.authors.unmapped == ["jo"]
      assert report.authors.mapped == []
    end

    test "an author whose email already exists in Kiln is matched automatically", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      jo = kiln_user("jo@old.example.com")

      report = import!(parsed, scope)
      assert report.authors.mapped == ["jo"]

      post = posts(actor) |> find("hello-world")
      assert post.author_id == jo.id
      refute post.author_id == actor.id
    end

    test "--author-map attributes by login", %{parsed: parsed, scope: scope, actor: actor} do
      new_home = kiln_user("newhome-#{System.unique_integer([:positive])}@example.com")

      report = import!(parsed, scope, author_map: %{"jo" => new_home.email})

      assert report.authors.mapped == ["jo"]
      assert posts(actor) |> find("hello-world") |> Map.fetch!(:author_id) == new_home.id
    end

    test "an explicit map wins over the source email", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      _same_email = kiln_user("jo@old.example.com")
      preferred = kiln_user("preferred-#{System.unique_integer([:positive])}@example.com")

      import!(parsed, scope, author_map: %{"jo" => preferred.email})

      assert posts(actor) |> find("hello-world") |> Map.fetch!(:author_id) == preferred.id
    end

    # The operator's actor is what is authorized; an unmapped author must not
    # leave the record author-less or fail it.
    test "an unmapped author falls back to the acting user", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      report = import!(parsed, scope, author_map: %{"nobody" => "nobody@example.com"})

      assert report.failed == []
      assert posts(actor) |> find("hello-world") |> Map.fetch!(:author_id) == actor.id
    end

    test "a mapping naming a user who does not exist is reported, not fatal", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      report = import!(parsed, scope, author_map: %{"jo" => "ghost@nowhere.example.com"})

      assert report.failed == []
      assert report.authors.unmapped == ["jo"]
      assert posts(actor) |> find("hello-world") |> Map.fetch!(:author_id) == actor.id
    end

    test "attribution does not disturb the workflow state", %{
      parsed: parsed,
      scope: scope,
      actor: actor
    } do
      kiln_user("jo@old.example.com")
      import!(parsed, scope)

      assert posts(actor) |> find("hello-world") |> Map.fetch!(:state) == :published
    end
  end

  describe "CLI.author_map/1" do
    test "parses repeated login=email pairs" do
      assert KilnCMS.Portability.CLI.author_map(["jo=jo@x.com", "sam=sam@x.com"]) ==
               {:ok, %{"jo" => "jo@x.com", "sam" => "sam@x.com"}}
    end

    test "refuses a pair with no = rather than dropping it silently" do
      assert {:error, _} = KilnCMS.Portability.CLI.author_map(["jo"])
      assert {:error, _} = KilnCMS.Portability.CLI.author_map(["=jo@x.com"])
    end
  end

  describe "a record that landed, but not as the source had it" do
    # The import used to log these and count the record as created, so a report
    # saying "4,000 created" could mean 4,000 drafts of content that was live
    # on the source site. `report.incomplete` says which, and why.

    setup do
      org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Import Target",
          slug: "import-target-#{System.unique_integer([:positive])}",
          status: :active
        })

      editor =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "import-editor-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        })

      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: editor.id,
        organization_id: org.id,
        role: :editor
      })

      %{org: org, editor: editor}
    end

    # An editor may not publish unless the site says so, so importing a
    # published record as one leaves a draft — the exact case that was silent.
    test "a publish the actor may not make is reported, not just logged", %{
      parsed: parsed,
      org: org,
      editor: editor
    } do
      {:ok, report} =
        Import.run(parsed, actor: editor, tenant: org.id, skip_media: true)

      assert length(report.created) == 3
      assert [%{kind: kind, title: title, issues: [issue]}] = report.incomplete
      assert kind in [:post, :page]
      assert is_binary(title)
      assert issue =~ "left as a draft — the publish was refused"
      # The gist of the error, not the hundred-line inspect of it.
      assert String.length(issue) < 200

      # And it is the record that stayed a draft: every other one is unremarked.
      imported =
        CMS.list_posts!(actor: editor, tenant: org.id) ++
          CMS.list_pages!(actor: editor, tenant: org.id)

      refute Enum.any?(imported, &(&1.state == :published))
    end

    test "an import where everything worked reports nothing incomplete", %{
      parsed: parsed,
      actor: actor
    } do
      {:ok, report} = Import.run(parsed, actor: actor, skip_media: true)

      assert length(report.created) == 3
      assert report.incomplete == []
      assert Enum.all?(report.created, &(&1.issues == []))
    end
  end

  describe "scale (#951)" do
    test "progress is reported to the caller's sink", %{parsed: parsed, scope: scope} do
      me = self()
      import!(parsed, scope, progress: fn line -> send(me, {:progress, line}) end)

      # 3 records, so the only tick is the final "records: 3/3".
      assert_received {:progress, "records: 3/3"}
    end

    test "no sink means no output and no crash", %{parsed: parsed, scope: scope} do
      report = import!(parsed, scope)
      assert length(report.created) == 3
    end

    test "media failures survive the concurrent fetch", %{parsed: parsed, actor: actor} do
      # The fixture's one image is unreachable, so this exercises the error path
      # through Task.async_stream rather than the serial reduce it replaced. The
      # stub is registered in the test process and reaches the stream's workers
      # through `$callers`.
      Req.Test.stub(KilnCMS.Media.Ingest, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

      report = import!(parsed, actor: actor)

      assert length(report.created) == 3
      assert [%{url: "https://old.example.com/wp-content/pic.jpg"}] = report.media.failed
    end
  end

  describe "sideload deadlines (#2720)" do
    # One post with an image block per path, all on one host, so every asset
    # lands in the same host group and is fetched one after another.
    #
    # `"media_id" => nil` marks each block as an image (so its url is collected
    # for sideloading) without naming a manifest entry, which keeps the fixture
    # to one list of paths.
    defp sideload_envelope(paths) do
      %{
        "records" => [
          %{
            "type" => "post",
            "title" => "Gallery of a slow origin",
            "slug" => "slow-origin",
            "locale" => "en",
            "state" => "draft",
            "blocks" =>
              Enum.map(paths, fn path ->
                %{
                  "type" => "image",
                  "value" => %{"url" => "https://old.example.com#{path}", "media_id" => nil}
                }
              end)
          }
        ]
      }
    end

    # "/slow…" paths answer after `slow_ms`, far past any deadline these tests
    # set, so a slow asset only ever fails by being killed; every other path
    # answers after `fast_ms`. Each request is reported to the test.
    defp stub_origin(fast_ms, slow_ms \\ 5_000) do
      test = self()

      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        send(test, {:fetched, conn.request_path})

        conn.request_path
        |> String.starts_with?("/slow")
        |> if(do: slow_ms, else: fast_ms)
        |> Process.sleep()

        conn
        |> Plug.Conn.put_resp_content_type("image/png")
        |> Plug.Conn.send_resp(200, png())
      end)
    end

    defp image_blocks(actor) do
      posts(actor)
      |> find("slow-origin")
      |> Map.fetch!(:blocks)
      |> Enum.filter(&(&1.type == :image))
    end

    defp media_ids(actor), do: actor |> media_items() |> MapSet.new(& &1.id)
    defp media_items(actor), do: CMS.list_media_items!(actor: actor)

    test "a slow asset fails alone; the rest of its host's assets import and are linked", %{
      actor: actor
    } do
      stub_origin(0)
      fast = for n <- 1..8, do: "/fast-#{n}.png"
      slow = ["/slow-1.png", "/slow-2.png"]
      # Interleaved, so the slow ones sit between fast ones in the serial run.
      paths =
        Enum.take(fast, 3) ++
          [hd(slow)] ++ Enum.slice(fast, 3, 3) ++ tl(slow) ++ Enum.drop(fast, 6)

      before = media_ids(actor)

      {:ok, report} =
        Import.run_envelope(sideload_envelope(paths), actor: actor, media_fetch_timeout: 1_000)

      assert report.media.imported == 8

      assert report.media.failed |> Enum.map(& &1.url) |> Enum.sort() ==
               Enum.map(slow, &"https://old.example.com#{&1}")

      assert Enum.all?(report.media.failed, &(&1.reason == {:fetch_timeout, 1_000}))

      # Exactly the 8 that arrived were created, and every one is referenced:
      # nothing orphaned in the library, nothing killed halfway through a write.
      created = MapSet.difference(media_ids(actor), before)
      assert MapSet.size(created) == 8

      blocks = image_blocks(actor)
      assert length(blocks) == 10
      {linked, unlinked} = Enum.split_with(blocks, &is_binary(&1.value.media_id))

      assert MapSet.new(linked, & &1.value.media_id) == created

      assert unlinked |> Enum.map(& &1.value.url) |> Enum.sort() ==
               Enum.map(slow, &"https://old.example.com#{&1}")
    end

    test "a host group whose assets each meet the deadline imports them all, however long it runs",
         %{actor: actor} do
      # 10 × 100 ms is 1 s of serial fetching against a 500 ms deadline. This
      # guards against the deadline being applied to a whole host group, which
      # would kill this one halfway.
      stub_origin(100)
      paths = for n <- 1..10, do: "/fast-#{n}.png"

      {:ok, report} =
        Import.run_envelope(sideload_envelope(paths), actor: actor, media_fetch_timeout: 500)

      assert report.media.imported == 10
      assert report.media.failed == []
      assert Enum.all?(image_blocks(actor), &is_binary(&1.value.media_id))
    end

    test "after three timeouts in a row a host's remaining assets are not requested", %{
      actor: actor
    } do
      stub_origin(0)
      slow = ["/slow-1.png", "/slow-2.png", "/slow-3.png"]
      rest = ["/fast-1.png", "/fast-2.png"]

      {:ok, report} =
        Import.run_envelope(sideload_envelope(slow ++ rest),
          actor: actor,
          media_fetch_timeout: 200
        )

      assert report.media.imported == 0

      reasons = Map.new(report.media.failed, &{&1.url, &1.reason})

      for path <- slow do
        assert reasons["https://old.example.com#{path}"] == {:fetch_timeout, 200}
        assert_received {:fetched, ^path}
      end

      for path <- rest do
        assert reasons["https://old.example.com#{path}"] == :host_unresponsive
        refute_received {:fetched, ^path}
      end
    end

    # SafeFetch's own connect or receive timeout reaches the import as a string
    # (`"request failed: " <> inspect(%Req.TransportError{reason: :timeout})`),
    # not as our `{:fetch_timeout, ms}`. A dead origin usually fails this way,
    # well inside the deadline, so the breaker has to count it too.
    defp stub_transport_errors(reason) do
      test = self()

      Req.Test.stub(KilnCMS.Media.Ingest, fn conn ->
        send(test, {:fetched, conn.request_path})

        if String.starts_with?(conn.request_path, "/dead") do
          Req.Test.transport_error(conn, reason)
        else
          conn
          |> Plug.Conn.put_resp_content_type("image/png")
          |> Plug.Conn.send_resp(200, png())
        end
      end)
    end

    test "three transport timeouts in a row trip the breaker too", %{actor: actor} do
      stub_transport_errors(:timeout)
      dead = ["/dead-1.png", "/dead-2.png", "/dead-3.png"]
      rest = ["/fast-1.png", "/fast-2.png"]

      {:ok, report} = Import.run_envelope(sideload_envelope(dead ++ rest), actor: actor)

      assert report.media.imported == 0
      reasons = Map.new(report.media.failed, &{&1.url, &1.reason})

      for path <- dead do
        assert reasons["https://old.example.com#{path}"] =~ "TransportError"
        assert reasons["https://old.example.com#{path}"] =~ "reason: :timeout"
        assert_received {:fetched, ^path}
      end

      for path <- rest do
        assert reasons["https://old.example.com#{path}"] == :host_unresponsive
        refute_received {:fetched, ^path}
      end
    end

    for reason <- [:econnrefused, :closed] do
      test "a #{inspect(reason)} transport error answers fast and does not trip the breaker", %{
        actor: actor
      } do
        stub_transport_errors(unquote(reason))
        dead = ["/dead-1.png", "/dead-2.png", "/dead-3.png"]
        rest = ["/fast-1.png", "/fast-2.png"]

        {:ok, report} = Import.run_envelope(sideload_envelope(dead ++ rest), actor: actor)

        assert report.media.imported == 2
        assert length(report.media.failed) == 3
        refute Enum.any?(report.media.failed, &(&1.reason == :host_unresponsive))

        for path <- rest, do: assert_received({:fetched, ^path})
      end
    end

    for bad <- [nil, 0, -5, :infinity] do
      test "a media_fetch_timeout of #{inspect(bad)} means the default, not a failed asset", %{
        actor: actor
      } do
        stub_origin(0)

        {:ok, report} =
          Import.run_envelope(sideload_envelope(["/fast-1.png"]),
            actor: actor,
            media_fetch_timeout: unquote(bad)
          )

        assert report.media.imported == 1
        assert report.media.failed == []
      end
    end

    # The path can be a credential, as in a signed or tokened URL.
    test "the log names a failed image by its masked URL, the report by its own", %{
      actor: actor
    } do
      Req.Test.stub(KilnCMS.Media.Ingest, &Plug.Conn.send_resp(&1, 404, ""))
      path = "/media/S3NTINEL/pic.jpg?sig=S3NTINEL"

      log =
        ExUnit.CaptureLog.capture_log([level: :info], fn ->
          {:ok, report} = Import.run_envelope(sideload_envelope([path]), actor: actor)
          send(self(), {:failed, report.media.failed})
        end)

      assert_received {:failed, [%{url: "https://old.example.com" <> ^path}]}
      assert log =~ "could not sideload https://old.example.com/…/INEL: {:http_status, 404}"
      refute log =~ "S3NTINEL"
    end

    test "a success resets the count, so scattered timeouts never trip the breaker", %{
      actor: actor
    } do
      stub_origin(0)
      paths = ["/slow-1.png", "/slow-2.png", "/fast-1.png", "/slow-3.png", "/fast-2.png"]

      {:ok, report} =
        Import.run_envelope(sideload_envelope(paths), actor: actor, media_fetch_timeout: 200)

      assert report.media.imported == 2
      assert length(report.media.failed) == 3
      assert Enum.all?(report.media.failed, &(&1.reason == {:fetch_timeout, 200}))
    end
  end

  describe "WXR size ceiling (#951)" do
    test "a file past the parser's ceiling is refused with the size, not OOM-killed" do
      path = Path.join(System.tmp_dir!(), "huge-#{System.unique_integer([:positive])}.xml")
      # Sparse: allocates no real bytes but reports a large size to File.stat.
      {:ok, file} = File.open(path, [:write, :binary])
      :file.position(file, 100 * 1024 * 1024)
      IO.binwrite(file, "x")
      File.close(file)
      on_exit(fn -> File.rm(path) end)

      assert {:error, {:too_large, size, max}} = WXR.parse_file(path)
      assert size > max
    end

    test "an ordinary file still parses" do
      path = Path.join(System.tmp_dir!(), "ok-#{System.unique_integer([:positive])}.xml")
      File.write!(path, WXRFixture.wxr())
      on_exit(fn -> File.rm(path) end)

      assert {:ok, parsed} = WXR.parse_file(path)
      assert length(parsed.records) == 3
    end
  end
end
