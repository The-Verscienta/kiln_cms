defmodule KilnCMS.Seo.BulkTest do
  @moduledoc """
  The SEO bulk editor's data side (#2259): issue filters in SQL on the value
  the editor shows, keyset pages at scale, and per-row saves through the
  editor's own writes — `:update` for a draft, the working copy for a live
  page — with the optimistic lock, field grants and type scopes deciding.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.WorkingCopy
  alias KilnCMS.Seo.Bulk

  defp user(role, extra \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "seo-bulk-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )
  end

  defp page!(admin, attrs) do
    CMS.create_page!(
      Map.merge(%{title: "Bulk #{System.unique_integer([:positive])}"}, attrs),
      actor: admin
    )
  end

  defp publish!(page, admin) do
    CMS.publish_page!(page, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()
    reload(page)
  end

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp page_type, do: ContentTypes.get!(:page)

  defp ids(admin, filters, page_opts \\ []) do
    page_type()
    |> Bulk.list_page(filters, page_opts, actor: admin, tenant: admin_tenant())
    |> Map.fetch!(:results)
    |> Enum.map(& &1.id)
    |> MapSet.new()
  end

  defp admin_tenant, do: KilnCMS.Accounts.default_org_id()

  @good_title "A search title of a perfectly good length"
  @good_description "A meta description long enough to pass. "
                    |> String.duplicate(3)
                    |> String.trim()

  describe "issue filters" do
    setup do
      admin = user(:admin)

      pages = %{
        good:
          page!(admin, %{
            seo_title: @good_title,
            seo_description: @good_description,
            seo_keywords: "good length, other",
            seo_image: "https://example.com/og.png"
          }),
        missing: page!(admin, %{}),
        short: page!(admin, %{seo_title: "Short", seo_description: "Too short."}),
        long:
          page!(admin, %{
            seo_title: String.duplicate("x", KilnCMS.Seo.title_max() + 1),
            seo_description: String.duplicate("y", KilnCMS.Seo.description_max() + 1)
          }),
        blank: page!(admin, %{seo_title: "   "})
      }

      %{admin: admin, pages: pages}
    end

    test "each issue selects exactly the documents with it", %{admin: admin, pages: p} do
      expect = fn issue, keys ->
        assert ids(admin, %{issue: issue}) == MapSet.new(keys, &p[&1].id)
      end

      expect.("title_missing", [:missing, :blank])
      expect.("title_short", [:short])
      expect.("title_long", [:long])
      expect.("description_missing", [:missing, :blank])
      expect.("description_short", [:short])
      expect.("description_long", [:long])
      expect.("keyphrase_missing", [:missing, :short, :long, :blank])
      expect.("image_missing", [:missing, :short, :long, :blank])
    end

    # What `Checks.Keyphrase` judges is the first entry, not the whole list.
    test "keywords with an empty first entry have no focus keyphrase", %{admin: admin} do
      leading_comma = page!(admin, %{seo_keywords: ", kiln glaze"})
      assert MapSet.member?(ids(admin, %{issue: "keyphrase_missing"}), leading_comma.id)

      assert :keyphrase_missing in (Bulk.values(leading_comma)
                                    |> Bulk.findings(leading_comma.title, "en")
                                    |> Enum.map(& &1.code))
    end

    test "an unknown issue or state filters nothing rather than raising", %{
      admin: admin,
      pages: p
    } do
      all = MapSet.new(Map.values(p), & &1.id)
      assert ids(admin, %{issue: "drop table"}) == all
      assert ids(admin, %{state: "nonsense"}) == all
    end

    test "status and locale narrow the list", %{admin: admin, pages: p} do
      live = publish!(p.good, admin)

      assert ids(admin, %{state: "published"}) == MapSet.new([live.id])
      refute MapSet.member?(ids(admin, %{state: "draft"}), live.id)
      assert ids(admin, %{locale: "zz"}) == MapSet.new()
      assert MapSet.member?(ids(admin, %{locale: live.locale}), live.id)
    end

    # The filter judges what the editor shows: a live page whose working copy
    # cleared the SEO title is "missing" though its live column still has one,
    # and one whose copy fixed it is not.
    test "a live page is judged by its working copy", %{admin: admin, pages: p} do
      live = publish!(p.good, admin)
      {:ok, held} = save_fields(live, %{"seo_title" => ""}, admin)

      assert WorkingCopy.pending?(held)
      assert reload(held).seo_title == @good_title
      assert MapSet.member?(ids(admin, %{issue: "title_missing"}), live.id)
      assert Bulk.values(reload(held))["seo_title"] == ""

      fixed = publish!(p.missing, admin)
      {:ok, _held} = save_fields(fixed, %{"seo_title" => @good_title}, admin)
      refute MapSet.member?(ids(admin, %{issue: "title_missing"}), fixed.id)
    end
  end

  defp save_fields(record, fields, actor),
    do: CMS.save_page_working_copy(record, %{fields: fields}, actor: actor, tenant: record.org_id)

  describe "pagination at scale" do
    test "keyset pages cover every match once, in both directions" do
      admin = user(:admin)

      for _n <- 1..120, do: page!(admin, %{})
      for _n <- 1..15, do: page!(admin, %{seo_title: @good_title})

      read = fn page_opts ->
        Bulk.list_page(page_type(), %{issue: "title_missing"}, page_opts,
          actor: admin,
          tenant: admin_tenant()
        )
      end

      first = read.([])
      second = read.(after: List.last(first.results).__metadata__.keyset)
      third = read.(after: List.last(second.results).__metadata__.keyset)

      assert Enum.map([first, second, third], &length(&1.results)) == [50, 50, 20]
      assert first.more? and second.more?
      refute third.more?

      all = Enum.flat_map([first, second, third], & &1.results) |> Enum.map(& &1.id)
      assert length(Enum.uniq(all)) == 120

      back = read.(before: hd(second.results).__metadata__.keyset)
      assert Enum.map(back.results, & &1.id) == Enum.map(first.results, & &1.id)
    end
  end

  describe "save/4" do
    setup do
      %{admin: user(:admin)}
    end

    test "a draft is saved through :update", %{admin: admin} do
      page = page!(admin, %{})

      assert {:ok, saved, :saved} =
               Bulk.save(page_type(), page, %{"seo_title" => @good_title},
                 actor: admin,
                 tenant: admin_tenant()
               )

      assert saved.seo_title == @good_title
      assert saved.lock_version == page.lock_version + 1
      assert reload(page).seo_title == @good_title
    end

    test "a published page is saved into its working copy, not live", %{admin: admin} do
      live = publish!(page!(admin, %{seo_title: @good_title}), admin)

      assert {:ok, held, :held} =
               Bulk.save(page_type(), live, %{"seo_description" => @good_description},
                 actor: admin,
                 tenant: admin_tenant()
               )

      row = reload(held)
      assert row.seo_description == nil
      assert WorkingCopy.pending?(row)
      assert Bulk.values(row)["seo_description"] == @good_description
      assert Bulk.values(row)["seo_title"] == @good_title
    end

    test "a struct older than the row is refused as stale, never overwritten", %{admin: admin} do
      page = page!(admin, %{})
      CMS.update_page!(page, %{seo_title: "Someone else's title"}, actor: admin)

      assert {:error, :stale} =
               Bulk.save(page_type(), page, %{"seo_title" => @good_title},
                 actor: admin,
                 tenant: admin_tenant()
               )

      assert reload(page).seo_title == "Someone else's title"
    end

    test "a stale live page is refused too", %{admin: admin} do
      live = publish!(page!(admin, %{}), admin)
      {:ok, _newer} = save_fields(live, %{"seo_title" => "Theirs"}, admin)

      assert {:error, :stale} =
               Bulk.save(page_type(), live, %{"seo_title" => @good_title},
                 actor: admin,
                 tenant: admin_tenant()
               )

      assert Bulk.values(reload(live))["seo_title"] == "Theirs"
    end

    # A workflow transition keeps `lock_version`, so the lock alone would let a
    # draft published since the page loaded be written live through `:update`.
    test "a draft published since it was loaded is refused as stale", %{admin: admin} do
      page = page!(admin, %{seo_title: @good_title})
      live = publish!(page, admin)
      assert live.lock_version == page.lock_version

      assert {:error, :stale} =
               Bulk.save(page_type(), page, %{"seo_title" => "Not live"},
                 actor: admin,
                 tenant: admin_tenant()
               )

      row = reload(live)
      assert row.seo_title == @good_title
      refute WorkingCopy.pending?(row)
    end

    test "keys outside the four SEO fields are dropped", %{admin: admin} do
      page = page!(admin, %{title: "Original"})

      assert {:ok, saved, :saved} =
               Bulk.save(page_type(), page, %{"title" => "Forged", "seo_title" => @good_title},
                 actor: admin,
                 tenant: admin_tenant()
               )

      assert saved.title == "Original"
    end

    test "an editor scoped to other types is refused", %{admin: admin} do
      page = page!(admin, %{})
      posts_only = user(:editor, %{editable_types: ["post"]})

      assert {:error, :forbidden} =
               Bulk.save(page_type(), page, %{"seo_title" => @good_title},
                 actor: posts_only,
                 tenant: admin_tenant()
               )

      assert reload(page).seo_title == nil
    end

    test "a viewer is refused", %{admin: admin} do
      page = page!(admin, %{})

      # A viewer cannot even read a draft, so the re-read before the write
      # finds nothing: refused before any write is attempted.
      assert {:error, reason} =
               Bulk.save(page_type(), page, %{"seo_title" => @good_title},
                 actor: user(:viewer),
                 tenant: admin_tenant()
               )

      assert reason in [:forbidden, :gone]
      assert reload(page).seo_title == nil
    end

    test "a field grant limits which fields save, on drafts and live pages", %{admin: admin} do
      granted = user(:editor, %{field_grants: %{"page" => ["seo_title"]}})
      assert Bulk.writable_fields(granted, admin_tenant(), page_type()) == ["seo_title"]
      assert Bulk.writable_fields(admin, admin_tenant(), page_type()) == Bulk.fields()

      draft = page!(admin, %{})

      assert {:error, [%Ash.Error.Changes.InvalidAttribute{field: :seo_description}]} =
               Bulk.save(page_type(), draft, %{"seo_description" => @good_description},
                 actor: granted,
                 tenant: admin_tenant()
               )

      assert {:ok, _saved, :saved} =
               Bulk.save(page_type(), draft, %{"seo_title" => @good_title},
                 actor: granted,
                 tenant: admin_tenant()
               )

      live = publish!(page!(admin, %{}), admin)

      assert {:error, [_ | _]} =
               Bulk.save(page_type(), live, %{"seo_description" => @good_description},
                 actor: granted,
                 tenant: admin_tenant()
               )

      refute WorkingCopy.pending?(reload(live))
    end
  end

  describe "findings/3" do
    test "reports the SEO panel's findings on the four fields only" do
      codes =
        %{"seo_title" => "", "seo_description" => "", "seo_keywords" => "", "seo_image" => ""}
        |> Bulk.findings("A page", "en")
        |> Enum.map(& &1.code)
        |> Enum.sort()

      assert codes ==
               Enum.sort([
                 :seo_title_missing,
                 :seo_description_missing,
                 :keyphrase_missing,
                 :og_image_missing
               ])

      assert :seo_title_long in (%{
                                   "seo_title" =>
                                     String.duplicate("x", KilnCMS.Seo.title_max() + 1),
                                   "seo_description" => @good_description,
                                   "seo_keywords" => "x",
                                   "seo_image" => "https://example.com/i.png"
                                 }
                                 |> Bulk.findings("A page", "en")
                                 |> Enum.filter(&(&1.field == :seo_title))
                                 |> Enum.map(& &1.code))
    end
  end
end
