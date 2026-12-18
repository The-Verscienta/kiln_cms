defmodule KilnCMSWeb.RedirectCSVTest do
  @moduledoc """
  The redirect CSV codec (part of #2260): reading a file, the dry run, the
  upsert import, who may import, and that another site's redirects are never
  read or overwritten.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.Redirect
  alias KilnCMSWeb.RedirectCSV

  defp uniq, do: System.unique_integer([:positive])

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "rcsv-#{role}-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      role: role
    })
  end

  defp page(attrs \\ %{}) do
    Ash.Seed.seed!(
      Page,
      Map.merge(%{title: "T", slug: "rcsv-#{uniq()}", state: :published}, attrs)
    )
  end

  defp org, do: Accounts.default_org_id()

  defp parsed!(text) do
    assert {:ok, parsed} = RedirectCSV.parse(text)
    parsed
  end

  defp csv(rows), do: Enum.map_join([RedirectCSV.header() | rows], &KilnCMSWeb.CSV.line/1)

  defp redirects_at(path, tenant \\ org()) do
    CMS.list_redirects!(authorize?: false, tenant: tenant, query: [filter: [path: path]])
  end

  describe "parse/1" do
    test "reads the columns in any order, skips blank rows and strips a BOM" do
      text = "﻿target_slug, Locale ,path,target_type\r\nabout,en,/old,page\r\n,,,\r\n\r\n"

      assert {:ok, {[{2, ["about", "en", "/old", "page"]}], columns}} = RedirectCSV.parse(text)
      assert columns == ~w(target_slug locale path target_type)
    end

    test "refuses a file without the four columns, an empty one, and one with no rows" do
      assert {:error, msg} = RedirectCSV.parse("path,locale,target_type\n/a,en,page\n")
      assert msg =~ "path, locale, target_type, target_slug"

      assert {:error, msg} = RedirectCSV.parse("path,locale,target_type,target_slug,extra\n")
      assert msg =~ "first row"

      assert {:error, "The file is empty."} = RedirectCSV.parse("")
      assert {:error, msg} = RedirectCSV.parse(csv([]))
      assert msg =~ "no redirects"
    end

    test "refuses an unclosed quote, text that is not UTF-8, and too many rows" do
      assert {:error, msg} = RedirectCSV.parse(csv([]) <> ~s("/a,en,page,x\n))
      assert msg =~ "never closed"

      assert {:error, msg} = RedirectCSV.parse(csv([]) <> <<"/caf", 0xE9, ",en,page,x\n">>)
      assert msg =~ "UTF-8"

      rows = for n <- 1..(RedirectCSV.max_rows() + 1), do: ["/r-#{n}", "en", "page", "x"]
      assert {:error, msg} = RedirectCSV.parse(csv(rows))
      assert msg =~ "Split it"
    end
  end

  describe "plan/3 (the dry run)" do
    test "says what each row would do and writes nothing" do
      admin = user(:admin)
      target = page()
      other = page()
      fresh = "/rcsv-new-#{uniq()}"
      moved = "/rcsv-moved-#{uniq()}"
      same = "/rcsv-same-#{uniq()}"

      CMS.create_redirect!(%{path: moved, target_type: "page", target_id: other.id},
        actor: admin,
        tenant: org()
      )

      CMS.create_redirect!(%{path: same, target_type: "page", target_id: target.id},
        actor: admin,
        tenant: org()
      )

      rows =
        [
          [fresh <> "/", "", "page", target.slug],
          [moved, "en", "page", target.slug],
          [same, "en", "page", target.slug]
        ]
        |> csv()
        |> parsed!()
        |> RedirectCSV.plan(admin, org())

      assert [
               %{row: 2, status: :create, path: ^fresh, locale: "en"},
               %{row: 3, status: :update},
               %{row: 4, status: :unchanged, target_type: "page"}
             ] = rows

      assert Enum.all?(rows, &(&1.target_id == target.id))
      assert redirects_at(fresh) == []
      assert [%{target_id: other_id}] = redirects_at(moved)
      assert other_id == other.id
      assert %{create: 1, update: 1, unchanged: 1, error: 0} = RedirectCSV.counts(rows)
    end

    test "refuses malformed rows, each with its reason" do
      admin = user(:admin)
      target = page()
      dup = "/rcsv-dup-#{uniq()}"

      rows =
        [
          ["/a", "en", "page"],
          ["no-slash", "en", "page", target.slug],
          ["/", "en", "page", target.slug],
          ["/q?x=1", "en", "page", target.slug],
          ["", "en", "page", target.slug],
          ["/b", "xx", "page", target.slug],
          ["/c", "en", "nosuchtype", target.slug],
          ["/d", "en", "page", "no-such-slug-#{uniq()}"],
          ["/e", "en", "page", ""],
          ["/" <> target.slug, "en", "page", target.slug],
          [dup, "en", "page", target.slug],
          [dup <> "/", "en", "page", target.slug],
          ["/" <> String.duplicate("a", KilnCMS.Limits.url() + 1), "en", "page", target.slug]
        ]
        |> csv()
        |> parsed!()
        |> RedirectCSV.plan(admin, org())

      errors = Map.new(rows, &{&1.row, &1.error})

      assert errors[2] =~ "Expected 4 cells, found 3"
      assert errors[3] =~ "must start with /"
      assert errors[4] =~ "site root"
      assert errors[5] =~ "query string"
      assert errors[6] =~ "path is empty"
      assert errors[7] =~ "not a locale"
      assert errors[8] =~ "not a content type"
      assert errors[9] =~ "No page with the slug"
      assert errors[10] =~ "target slug is empty"
      assert errors[11] =~ "own URL"
      assert errors[12] == nil
      assert errors[13] =~ "Same path and locale as row 12"
      assert errors[14] =~ "too long"
      assert Enum.count(rows, &(&1.status == :error)) == 12
    end

    test "a slug is looked up in the row's locale" do
      admin = user(:admin)
      target = page(%{locale: "en"})

      assert [%{status: :error, error: error}] =
               [["/rcsv-loc-#{uniq()}", "es", "page", target.slug]]
               |> csv()
               |> parsed!()
               |> RedirectCSV.plan(admin, org())

      # "es" is not configured in test: either way the row is refused.
      assert error =~ "es"
    end
  end

  describe "import/3" do
    test "adds new redirects, repoints existing ones and leaves others alone" do
      admin = user(:admin)
      target = page()
      before = page()
      untouched = "/rcsv-untouched-#{uniq()}"
      fresh = "/rcsv-fresh-#{uniq()}"
      moved = "/rcsv-repoint-#{uniq()}"

      for path <- [untouched, moved] do
        CMS.create_redirect!(%{path: path, target_type: "page", target_id: before.id},
          actor: admin,
          tenant: org()
        )
      end

      rows =
        [
          [fresh, "en", "page", target.slug],
          [moved, "en", "page", target.slug],
          ["bad", "", "", ""]
        ]
        |> csv()
        |> parsed!()
        |> RedirectCSV.import(admin, org())

      assert %{create: 1, update: 1, error: 1} = RedirectCSV.counts(rows)
      assert [%{target_id: id}] = redirects_at(fresh)
      assert id == target.id
      assert [%{target_id: ^id}] = redirects_at(moved)
      assert [%{target_id: kept}] = redirects_at(untouched)
      assert kept == before.id

      # The imported row redirects in delivery.
      assert %{to: "/" <> _} = KilnCMS.CMS.Redirects.resolve(fresh, "en", org())
    end

    test "an editor's import writes nothing: every row is refused" do
      editor = user(:editor)
      target = page()
      path = "/rcsv-editor-#{uniq()}"

      rows =
        [[path, "en", "page", target.slug]]
        |> csv()
        |> parsed!()
        |> RedirectCSV.import(editor, org())

      assert [%{status: :error, error: error}] = rows
      assert error =~ "permission"
      assert redirects_at(path) == []
    end

    test "another site's redirects and records are out of reach" do
      admin = user(:admin)
      mine = page()
      other_org = KilnCMS.OrgFixtures.org("rcsv")
      theirs = page(%{org_id: other_org.id})
      path = "/rcsv-shared-#{uniq()}"

      their_redirect =
        Ash.Seed.seed!(Redirect, %{
          path: path,
          locale: "en",
          target_type: "page",
          target_id: theirs.id,
          org_id: other_org.id
        })

      rows =
        [[path, "en", "page", mine.slug], ["/rcsv-x-#{uniq()}", "en", "page", theirs.slug]]
        |> csv()
        |> parsed!()
        |> RedirectCSV.import(admin, org())

      # The same path in the other site is no existing row here: a new one.
      assert [%{status: :create}, %{status: :error, error: error}] = rows
      assert error =~ "No page with the slug"

      assert [%{target_id: mine_id}] = redirects_at(path)
      assert mine_id == mine.id

      assert [%{id: id, target_id: their_id}] = redirects_at(path, other_org.id)
      assert id == their_redirect.id
      assert their_id == theirs.id
    end

    test "formula-guarded cells read back as their values" do
      admin = user(:admin)

      # A spreadsheet formula in a cell is never a path or a slug: refused,
      # not evaluated and not written.
      rows =
        [["=HYPERLINK(\"http://x\")", "en", "page", "@SUM(1)"]]
        |> csv()
        |> tap(&assert(&1 =~ "'=HYPERLINK"))
        |> parsed!()
        |> RedirectCSV.import(admin, org())

      assert [%{status: :error, path: "=HYPERLINK(\"http://x\")", target_slug: "@SUM(1)"}] =
               rows
    end
  end

  describe "export/2" do
    test "a failed read is an error, not a raise" do
      assert {:error, :unavailable} = RedirectCSV.export(user(:admin), "not-a-uuid")
    end

    test "lists this site's redirects with their target slugs, sorted, guarded" do
      admin = user(:admin)
      target = page()
      a = "/rcsv-exp-a-#{uniq()}"
      b = "/rcsv-exp-b-#{uniq()}"

      for path <- [b, a] do
        CMS.create_redirect!(%{path: path, target_type: "page", target_id: target.id},
          actor: admin,
          tenant: org()
        )
      end

      other_org = KilnCMS.OrgFixtures.org("rcsv-exp")
      theirs = page(%{org_id: other_org.id})
      foreign = "/rcsv-exp-foreign-#{uniq()}"

      Ash.Seed.seed!(Redirect, %{
        path: foreign,
        locale: "en",
        target_type: "page",
        target_id: theirs.id,
        org_id: other_org.id
      })

      # A row the resource no longer accepts but a site can still hold: the
      # cells are written under the formula guard, the missing target as "".
      gone = "/rcsv-exp-gone-#{uniq()}"

      Ash.Seed.seed!(Redirect, %{
        path: gone,
        locale: "=1+1",
        target_type: "@cmd",
        target_id: Ash.UUID.generate(),
        org_id: org()
      })

      assert {:ok, [header | lines]} = RedirectCSV.export(admin, org())
      assert header == "path,locale,target_type,target_slug\r\n"
      body = Enum.join(lines)

      assert body =~ "#{a},en,page,#{target.slug}\r\n#{b},en,page,#{target.slug}\r\n"
      assert body =~ "#{gone},'=1+1,'@cmd,\r\n"
      refute body =~ foreign
    end
  end
end
