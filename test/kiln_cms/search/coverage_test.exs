defmodule KilnCMS.Search.CoverageTest do
  @moduledoc """
  Phase D (#7): media is searchable (filename/alt/caption), taxonomy is
  searchable (category/tag names, typo-tolerant), and
  `KilnCMS.Search.global/2` returns sectioned results across pages, posts,
  media, and taxonomy.
  """
  # async: false — sets the global `KilnCMS.Search` app env below.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.Search

  # Sections one at a time (#3310, as #3149). At the default 2, two section
  # tasks wait on this test's one sandbox connection through its ownership
  # proxy, and a loaded host drops a waiter queued past `queue_target * 2`:
  # a `DBConnection.ConnectionError`, not a wrong result. Fan-out is
  # `GlobalSectionsTest`'s subject, not this file's.
  setup do
    original = Application.get_env(:kiln_cms, KilnCMS.Search, [])
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Search, original) end)
    Application.put_env(:kiln_cms, KilnCMS.Search, Keyword.put(original, :section_concurrency, 1))
    :ok
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "cov-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp uniq, do: System.unique_integer([:positive])
  defp slug, do: "cov-#{uniq()}"

  test "media is searchable by alt text" do
    admin = admin()
    term = "waterfall#{uniq()}"

    match =
      CMS.create_media_item!(
        %{filename: "img-#{uniq()}.png", alt: "A #{term} in the forest", url: "/u/#{uniq()}"},
        actor: admin
      )

    _other =
      CMS.create_media_item!(%{filename: "other.png", url: "/u/#{uniq()}"}, actor: admin)

    ids = CMS.search_media!(term, actor: admin) |> Enum.map(& &1.id)
    assert ids == [match.id]
  end

  test "global/2 returns sectioned results across pages, posts, and media" do
    admin = admin()
    term = "quasar#{uniq()}"

    page = CMS.create_page!(%{title: "#{term} page", slug: slug()}, actor: admin)
    post = CMS.create_post!(%{title: "#{term} post", slug: slug()}, actor: admin)

    media =
      CMS.create_media_item!(
        %{filename: "#{term}.png", alt: "#{term} shot", url: "/u/#{uniq()}"},
        actor: admin
      )

    results = Search.global(term, actor: admin)

    assert page.id in Enum.map(results.pages, & &1.id)
    assert post.id in Enum.map(results.posts, & &1.id)
    assert media.id in Enum.map(results.media, & &1.id)
  end

  test "global/2 covers taxonomy: categories, tags and tag groups match by name" do
    admin = admin()
    term = "orchard#{uniq()}"

    category =
      CMS.create_category!(
        %{name: "#{term} ideas", slug: slug(), description: "Seasonal"},
        actor: admin
      )

    tag = CMS.create_tag!(%{name: "#{term}-tag", slug: slug()}, actor: admin)

    # TagGroup was the one taxonomy resource without a `:search` action, so it
    # was unfindable everywhere search is offered — and the leg was a literal
    # list, so nothing failed to say so (#530).
    group = CMS.create_tag_group!(%{name: "#{term} themes", slug: slug()}, actor: admin)

    results = Search.global(term, actor: admin)

    assert category.id in Enum.map(results.categories, & &1.id)
    assert tag.id in Enum.map(results.tags, & &1.id)
    assert group.id in Enum.map(results.tag_groups, & &1.id)
  end

  test "category search matches descriptions and tolerates typos in names" do
    admin = admin()

    by_description =
      CMS.create_category!(
        %{name: "Misc #{uniq()}", slug: slug(), description: "All about viticulture"},
        actor: admin
      )

    # Same stemmer-proof typo pair as the suggestion tests: "fermentaton" is
    # trigram-close to "fermentation" but no keyword/substring match.
    by_typo =
      CMS.create_category!(%{name: "Fermentation #{uniq()}", slug: slug()}, actor: admin)

    assert by_description.id in ids(CMS.search_categories!("viticulture", actor: admin))
    assert by_typo.id in ids(CMS.search_categories!("fermentaton", actor: admin))
  end

  defp ids(records), do: Enum.map(records, & &1.id)
end
