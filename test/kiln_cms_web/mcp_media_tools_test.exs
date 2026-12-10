defmodule KilnCMSWeb.McpMediaToolsTest do
  @moduledoc """
  `read_media` and `search_media` over `/mcp` (#3340): the library under the
  key's own read policy, projected to the fields a model picks an asset by,
  with quarantined uploads left out for every role
  (`KilnCMS.CMS.Preparations.ExcludeQuarantinedOnMcp`).
  """
  use KilnCMSWeb.ConnCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1, grant_audiences: 2]
  import KilnCMSWeb.McpHelpers

  alias KilnCMS.CMS

  defp uniq, do: System.unique_integer([:positive])

  # Every item carries `word` in its alt text, so `search_media` finds them all
  # and nothing another test seeded.
  defp media(word, attrs) do
    n = uniq()

    Ash.Seed.seed!(
      CMS.MediaItem,
      Map.merge(
        %{
          filename: "mcp-#{n}.png",
          url: "/uploads/mcp-#{n}.png",
          storage_key: "mcp-#{n}.png",
          content_type: "image/png",
          alt: "#{word} picture"
        },
        attrs
      )
    )
  end

  defp ids(key, tool, arguments, conn \\ build_conn()) do
    resp = call(key, tool, arguments, conn)
    refute refused?(resp), inspect(resp)
    resp |> decoded() |> Map.fetch!("results") |> MapSet.new(& &1["id"])
  end

  defp read_ids(key, word, conn \\ build_conn()),
    do: ids(key, "read_media", %{filter: %{alt: %{eq: "#{word} picture"}}}, conn)

  defp search_ids(key, word, conn \\ build_conn()),
    do: ids(key, "search_media", %{input: %{query: word}}, conn)

  setup do
    word = "zq#{uniq()}"

    %{
      word: word,
      public: media(word, %{}),
      quarantined: media(word, %{content_type: "video/mp4", quarantined: true}),
      gated: media(word, %{audience: :member})
    }
  end

  test "the tools are listed for read, write and draft-write keys" do
    for key <- [
          mint(user(:viewer), :read),
          mint(user(:editor), :read_write),
          mint(user(:viewer), :draft_write)
        ] do
      names = tool_names(key)
      assert "read_media" in names
      assert "search_media" in names
    end
  end

  test "editor and admin keys never get a quarantined item; the code interface still does",
       ctx do
    editor = user(:editor)

    for key <- [mint(editor, :read_write), mint(user(:admin), :read)] do
      for found <- [read_ids(key, ctx.word), search_ids(key, ctx.word)] do
        assert found == MapSet.new([ctx.public.id, ctx.gated.id])
      end
    end

    # Off MCP the read policy still shows editors the upload in progress.
    assert [_] = CMS.list_media_items!(actor: editor, query: [filter: [id: ctx.quarantined.id]])
  end

  test "a member-audience item is hidden from a viewer key without that audience", ctx do
    outsider = mint(user(:viewer), :read)
    assert read_ids(outsider, ctx.word) == MapSet.new([ctx.public.id])
    assert search_ids(outsider, ctx.word) == MapSet.new([ctx.public.id])

    member = mint(grant_audiences(user(:viewer), [:member]), :read)
    assert read_ids(member, ctx.word) == MapSet.new([ctx.public.id, ctx.gated.id])
  end

  # Every selected field set, since the serializer omits a nil one. The
  # variants, download count and storage columns stay out regardless.
  test "an item is the selected fields plus kind, nothing more", ctx do
    full =
      media(ctx.word, %{
        caption: "A caption",
        width: 640,
        height: 480,
        byte_size: 1234,
        duration_seconds: 1.5,
        variants: %{"thumb" => "/uploads/thumb.png"},
        download_count: 3
      })

    resp =
      call(mint(user(:editor), :read_write), "read_media", %{
        filter: %{id: %{eq: full.id}}
      })

    assert %{"results" => [item]} = decoded(resp)

    assert item |> Map.keys() |> Enum.sort() ==
             Enum.sort(~w(id filename content_type url alt caption decorative width height
                          duration_seconds focal_x focal_y audience byte_size kind))

    assert item["kind"] == "image"
    assert item["url"] == full.url
  end

  test "another site's media is not listed on this site's host", ctx do
    # Minted before the second site exists (see McpTaxonomyToolsTest).
    key = mint(user(:viewer), :read)
    site = org("mcp-media")
    theirs = media(ctx.word, %{org_id: site.id})

    assert read_ids(key, ctx.word, org_conn(build_conn(), site)) == MapSet.new([theirs.id])
    assert search_ids(key, ctx.word, org_conn(build_conn(), site)) == MapSet.new([theirs.id])
    refute theirs.id in read_ids(key, ctx.word)
  end
end
