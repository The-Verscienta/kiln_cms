defmodule Rankscore.SyncTest do
  @moduledoc """
  The whole sync, against a stubbed API and a real database. Needs the overlay
  active, since its tables don't exist in a core build: see "Run the tests" in
  `projects/rankscore/README.md`.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.OrgFixtures
  alias Rankscore.Config
  alias Rankscore.Imports
  alias Rankscore.Sync

  @moduletag :capture_log

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=="
       )

  setup do
    Application.put_env(:kiln_cms, :rankscore_fetch_options, plug: {Req.Test, Rankscore.Client})
    on_exit(fn -> Application.delete_env(:kiln_cms, :rankscore_fetch_options) end)

    {:ok, api} = Agent.start_link(fn -> %{articles: [], status: %{}, requests: []} end)

    Req.Test.stub(Rankscore.Client, fn conn ->
      Agent.update(api, &%{&1 | requests: [conn.request_path | &1.requests]})
      respond(conn, Agent.get(api, & &1))
    end)

    org = OrgFixtures.org("rankscore")
    %{api: api, org: org, config: config(org, user(org, :admin))}
  end

  defp respond(%{request_path: "/v1/articles"} = conn, state) do
    case state.status[:list] do
      nil -> Req.Test.json(conn, Enum.map(state.articles, &Map.take(&1, ["id", "title"])))
      status -> Plug.Conn.send_resp(conn, status, "")
    end
  end

  defp respond(%{request_path: "/v1/articles/" <> id} = conn, state) do
    case state.status[id] do
      nil -> Req.Test.json(conn, Enum.find(state.articles, &(&1["id"] == id)))
      status -> Plug.Conn.send_resp(conn, status, "")
    end
  end

  defp user(org, role) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "rankscore-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org.id,
      role: role
    })

    user
  end

  defp config(org, user) do
    {:ok, config} =
      Config.load(%{
        "RANKSCORE_API_KEY" => "rs_test_key",
        "RANKSCORE_API_BASE" => "https://rankscore.test/v1",
        "RANKSCORE_SITE" => org.slug,
        "RANKSCORE_ACTOR_ID" => user.id
      })

    config
  end

  defp article(attrs \\ %{}) do
    n = System.unique_integer([:positive])

    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "title" => "Article #{n}",
        "slug" => "article-#{n}",
        "content_markdown" => "## Heading\n\nBody text."
      },
      attrs
    )
  end

  # Newest first, as RankScore lists them.
  defp add(api, article), do: Agent.update(api, &%{&1 | articles: [article | &1.articles]})

  defp answer(api, key, status),
    do: Agent.update(api, &%{&1 | status: Map.put(&1.status, key, status)})

  defp start(config), do: assert(Sync.run(config) == :ok)

  defp rows(org), do: Imports.list_articles!(actor: Imports.system(), tenant: org.id)

  defp row(org, article), do: Enum.find(rows(org), &(&1.article_id == article["id"]))

  # Assertions only: the test reads what any account may have written.
  defp posts(org), do: CMS.list_posts!(authorize?: false, tenant: org.id)

  test "the first sync imports nothing, and the next imports what is new", ctx do
    old = article()
    add(ctx.api, old)
    start(ctx.config)
    assert row(ctx.org, old).status == :skipped

    new = article(%{"meta_description" => "About it."})
    add(ctx.api, new)
    start(ctx.config)

    assert [post] = posts(ctx.org)
    assert post.title == new["title"]
    assert post.slug == new["slug"]
    assert post.seo_description == "About it."
    assert post.state == :draft
    assert post.author_id == ctx.config.actor_id
    assert post.blocks != []
    assert %{status: :drafted, post_id: post_id} = row(ctx.org, new)
    assert post_id == post.id

    # And nothing more the time after.
    start(ctx.config)
    assert [_one] = posts(ctx.org)
  end

  test "on an empty project, the first article ever is still imported", ctx do
    start(ctx.config)
    add(ctx.api, article())
    start(ctx.config)
    assert [_post] = posts(ctx.org)
  end

  test "a first sync that can't list every article is still the first sync", ctx do
    old = article()
    add(ctx.api, old)
    answer(ctx.api, :list, 500)
    assert {:error, _} = Sync.run(ctx.config)

    answer(ctx.api, :list, nil)
    start(ctx.config)
    assert row(ctx.org, old).status == :skipped
  end

  test "RANKSCORE_IMPORT_EXISTING imports what the first sync skipped", ctx do
    add(ctx.api, article())
    start(ctx.config)
    start(%{ctx.config | import_existing?: true})
    assert [_post] = posts(ctx.org)
  end

  test "a renamed or trashed post is not imported again", ctx do
    start(ctx.config)
    add(ctx.api, article())
    add(ctx.api, article())
    start(ctx.config)

    [renamed, trashed] = posts(ctx.org)
    opts = [authorize?: false, tenant: ctx.org.id]
    CMS.update_post!(renamed, %{slug: "renamed-by-hand"}, opts)
    CMS.destroy_post!(trashed, opts)

    start(ctx.config)
    assert [%{slug: "renamed-by-hand"}] = posts(ctx.org)
  end

  test "posts go to the configured site only", ctx do
    other = OrgFixtures.org("rankscore-other")
    start(ctx.config)
    add(ctx.api, article())
    start(ctx.config)

    assert [_post] = posts(ctx.org)
    assert posts(other) == []
    assert rows(other) == []
  end

  describe "publishing" do
    setup ctx do
      start(ctx.config)
      %{publishing: %{ctx.config | publish?: true}}
    end

    test "publishes as an admin", ctx do
      add(ctx.api, article = article())
      start(ctx.publishing)
      assert [%{state: :published}] = posts(ctx.org)
      assert row(ctx.org, article).status == :published
    end

    test "an editor who may not publish leaves a draft, and the reason", ctx do
      editor = user(ctx.org, :editor)
      add(ctx.api, article = article())
      start(%{ctx.publishing | actor_id: editor.id})

      assert [%{state: :draft}] = posts(ctx.org)
      assert %{status: :drafted, note: "Not published: " <> _} = row(ctx.org, article)
    end

    test "a run stopped between draft and publish is finished by the next", ctx do
      row = interrupted(ctx)
      start(ctx.publishing)
      assert [%{state: :published}] = posts(ctx.org)

      assert Imports.get_article!(row.id, actor: Imports.system(), tenant: ctx.org.id).status ==
               :published
    end

    test "a crash while finishing one doesn't hold up new articles", ctx do
      stuck = interrupted(ctx)

      # Recording this row as published now fails, so finishing it raises.
      Repo.query!("""
      ALTER TABLE rankscore_articles ADD CONSTRAINT rankscore_test_stuck
      CHECK (article_id <> '#{stuck.article_id}' OR status <> 'published')
      """)

      add(ctx.api, article = article())
      log = capture_log(fn -> start(ctx.publishing) end)

      assert log =~ stuck.article_id
      assert row(ctx.org, article).status == :published
    end

    test "but not once publishing is switched off", ctx do
      interrupted(ctx)
      start(ctx.config)
      assert [%{state: :draft}] = posts(ctx.org)
      assert [%{status: :drafted}] = rows(ctx.org)
    end

    defp interrupted(ctx) do
      opts = [actor: Imports.system(), tenant: ctx.org.id]
      author = Accounts.get_user!(ctx.config.actor_id, authorize?: false)
      row = Imports.track_article!(%{article_id: Ecto.UUID.generate()}, opts)
      opts = Keyword.put(opts, :context, %{rankscore_author: author})
      Imports.create_draft!(row, %{title: "Half done", body_markdown: "x"}, true, %{}, opts)
    end
  end

  test "an article can't get two posts, even from a stale record", ctx do
    opts = [actor: Imports.system(), tenant: ctx.org.id]
    author = Accounts.get_user!(ctx.config.actor_id, authorize?: false)
    stale = Imports.track_article!(%{article_id: Ecto.UUID.generate()}, opts)
    create_opts = Keyword.put(opts, :context, %{rankscore_author: author})

    create =
      &Imports.create_draft(stale, %{title: &1, body_markdown: "x"}, false, %{}, create_opts)

    assert {:ok, imported} = create.("First")
    assert {:error, _} = create.("Second")
    assert [%{title: "First"}] = posts(ctx.org)

    # Nor can a late failure put it back in the queue.
    assert {:error, _} = Imports.record_failure(stale, %{note: "late"}, opts)
    assert Imports.get_article!(imported.id, opts).status == :drafted
  end

  describe "when an article can't be imported" do
    setup ctx do
      start(ctx.config)
      :ok
    end

    test "a taken slug changes nothing, is noted, and waits an hour", ctx do
      taken = article()
      add(ctx.api, taken)
      start(ctx.config)

      clash = article(%{"slug" => taken["slug"]})
      add(ctx.api, clash)
      add(ctx.api, later = article())
      start(ctx.config)

      assert Enum.sort(Enum.map(posts(ctx.org), & &1.title)) ==
               Enum.sort([taken["title"], later["title"]])

      assert %{status: :failed, post_id: nil, note: note} = row(ctx.org, clash)
      assert note =~ "slug"

      [post] = Enum.filter(posts(ctx.org), &(&1.slug == taken["slug"]))
      CMS.update_post!(post, %{slug: "moved"}, authorize?: false, tenant: ctx.org.id)
      start(ctx.config)
      assert row(ctx.org, clash).status == :failed

      Repo.query!("UPDATE rankscore_articles SET updated_at = now() - interval '2 hours'")
      start(ctx.config)
      assert row(ctx.org, clash).status == :drafted
    end

    test "one that RankScore can't serve doesn't hold up the rest", ctx do
      add(ctx.api, broken = article())
      add(ctx.api, fine = article())
      answer(ctx.api, broken["id"], 500)
      start(ctx.config)

      assert row(ctx.org, broken).status == :failed
      assert row(ctx.org, fine).status == :drafted
    end

    test "the rate limit stops the run, and the rest wait for the next", ctx do
      add(ctx.api, first = article())
      add(ctx.api, second = article())
      answer(ctx.api, first["id"], 429)

      assert {:error, message} = Sync.run(ctx.config)
      assert message =~ "429"
      assert row(ctx.org, first).status == :pending
      assert row(ctx.org, second).status == :pending
      refute "/v1/articles/#{second["id"]}" in Agent.get(ctx.api, & &1.requests)

      assert [%{last_error: ^message}] =
               Imports.list_feeds!(actor: Imports.system(), tenant: ctx.org.id)

      answer(ctx.api, first["id"], nil)
      start(ctx.config)
      assert length(posts(ctx.org)) == 2
    end
  end

  describe "the hero image" do
    setup ctx do
      start(ctx.config)
      :ok
    end

    test "becomes the featured image", ctx do
      Req.Test.stub(KilnCMS.Media.Ingest, &Plug.Conn.send_resp(&1, 200, @png))
      add(ctx.api, article = article(%{"hero_image_url" => "https://img.test/hero.png"}))
      start(ctx.config)

      assert [%{featured_image_id: id}] = posts(ctx.org)
      assert id && id == row(ctx.org, article).hero_media_id
    end

    test "is noted, not fatal, when it can't be fetched", ctx do
      Req.Test.stub(KilnCMS.Media.Ingest, &Plug.Conn.send_resp(&1, 404, ""))
      add(ctx.api, article = article(%{"hero_image_url" => "https://img.test/hero.png"}))
      start(ctx.config)

      assert [%{featured_image_id: nil}] = posts(ctx.org)
      assert row(ctx.org, article).note =~ "hero image"
    end
  end

  test "an unknown site or account stops the sync before any request", ctx do
    for change <- [%{site: "no-such-site"}, %{actor_id: Ecto.UUID.generate()}] do
      assert {:error, _} = Sync.run(struct!(ctx.config, change))
    end

    assert Agent.get(ctx.api, & &1.requests) == []
  end

  test "an account with no role on the site writes nothing", ctx do
    start(ctx.config)
    outsider = user(OrgFixtures.org("rankscore-elsewhere"), :admin)
    add(ctx.api, article = article())
    start(%{ctx.config | actor_id: outsider.id})

    assert posts(ctx.org) == []
    assert row(ctx.org, article).status == :failed
  end

  test "only the site's admins can read the records", ctx do
    add(ctx.api, article())
    start(ctx.config)

    admin = Accounts.get_user!(ctx.config.actor_id, authorize?: false)
    assert [_row] = Imports.list_articles!(actor: admin, tenant: ctx.org.id)
    assert Imports.list_articles!(actor: user(ctx.org, :editor), tenant: ctx.org.id) == []
  end

  test "polls from several nodes share one job" do
    assert {:ok, %{conflict?: false, id: id}} = Oban.insert(Rankscore.SyncWorker.new(%{}))
    assert {:ok, %{conflict?: true, id: ^id}} = Oban.insert(Rankscore.SyncWorker.new(%{}))
  end

  # The doctor makes the plugin list its domain in `:content_domains`, which is
  # also what the public APIs are built from.
  test "neither public API mentions the plugin" do
    assert Rankscore.Imports in Application.fetch_env!(:kiln_cms, :content_domains)
    sdl = KilnCMSWeb.ApiSpecs.graphql_sdl()
    open_api = KilnCMSWeb.ApiSpecs.open_api()

    # The specs were really built, so finding nothing below means something.
    assert sdl =~ "type Post"
    assert open_api =~ "/posts"
    refute String.downcase(sdl) =~ "rankscore"
    refute String.downcase(open_api) =~ "rankscore"
    refute Enum.any?(CMS.ContentTypes.all(), &(&1.domain == Rankscore.Imports))
  end

  describe "an error that quotes a request or a row" do
    setup do
      # What production logs. At `:debug` Ecto logs every query's parameters.
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "a hero image whose request raises is noted by its kind", ctx do
      start(ctx.config)
      Req.Test.stub(KilnCMS.Media.Ingest, fn _conn -> raise ArgumentError, "S3NTINEL" end)
      add(ctx.api, article = article(%{"hero_image_url" => "https://img.test/S3NTINEL.png"}))

      log = capture_log(fn -> start(ctx.config) end)

      assert row(ctx.org, article).note =~
               "The hero image was not imported: the fetch crashed: ArgumentError"

      refute row(ctx.org, article).note <> log =~ "S3NTINEL"
    end

    test "a crash is noted and logged by its kind", ctx do
      start(ctx.config)
      Req.Test.stub(KilnCMS.Media.Ingest, &Plug.Conn.send_resp(&1, 200, @png))

      # Recording the hero image now fails, and the database quotes the row.
      Repo.query!("""
      CREATE FUNCTION rankscore_test_refuse() RETURNS trigger LANGUAGE plpgsql AS
      $$ BEGIN RAISE EXCEPTION 'refused: S3NTINEL'; END $$
      """)

      Repo.query!("""
      CREATE TRIGGER rankscore_test_refuse BEFORE UPDATE ON rankscore_articles
      FOR EACH ROW WHEN (NEW.hero_media_id IS NOT NULL)
      EXECUTE FUNCTION rankscore_test_refuse()
      """)

      add(
        ctx.api,
        article =
          article(%{"hero_image_url" => "https://img.test/hero.png"})
      )

      log = capture_log(fn -> start(ctx.config) end)

      assert %{status: :failed, note: "the import crashed: " <> kind} = row(ctx.org, article)
      assert kind =~ "Error"
      assert log =~ "sync.ex:"
      refute kind <> log =~ "S3NTINEL"
    end
  end

  test "the key is never logged", ctx do
    answer(ctx.api, :list, 401)
    log = capture_log(fn -> assert {:error, _} = Sync.run(ctx.config) end)
    assert log =~ "401"
    refute log =~ "rs_test_key"
  end
end
