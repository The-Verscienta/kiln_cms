defmodule KilnCMS.CMS.RedirectChecksTest do
  @moduledoc """
  `Changes.CheckRedirect`: the rules every `Redirect.create` meets, whoever
  calls it. The path is normalized and must be a real request path; the target
  must be a record of the named type in the same site, and not one already at
  that path.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Page
  alias KilnCMS.CMS.Post

  defp uniq, do: System.unique_integer([:positive])

  defp page(attrs \\ %{}),
    do: Ash.Seed.seed!(Page, Map.merge(%{title: "T", slug: "rc-pg-#{uniq()}"}, attrs))

  defp create(attrs, tenant) do
    CMS.create_redirect(
      Map.merge(%{locale: "en", target_type: "page"}, attrs),
      authorize?: false,
      tenant: tenant
    )
  end

  defp error_on(field, {:error, %Ash.Error.Invalid{errors: errors}}) do
    Enum.find_value(errors, fn
      %{field: ^field} = error -> Exception.message(error)
      _ -> nil
    end)
  end

  defp error_on(_field, other), do: flunk("expected an invalid error, got #{inspect(other)}")

  describe "the path" do
    test "is trimmed and loses its trailing slashes" do
      target = page()

      assert {:ok, redirect} =
               create(%{path: "  /old/place//  ", target_id: target.id}, target.org_id)

      assert redirect.path == "/old/place"
    end

    test "must start with /, not be the root, and carry no query or fragment" do
      target = page()

      for {path, message} <- [
            {"old", "must start with /"},
            {"/", "cannot be the site root"},
            {"///", "cannot be the site root"},
            {"/old?x=1", "without a query string"},
            {"/old#top", "without a query string"}
          ] do
        assert error_on(:path, create(%{path: path, target_id: target.id}, target.org_id)) =~
                 message,
               "for #{inspect(path)}"
      end
    end

    test "may not be the target's own address" do
      target = page(%{slug: "rc-self-#{uniq()}"})

      assert error_on(
               :path,
               create(%{path: "/#{target.slug}", target_id: target.id}, target.org_id)
             ) =~
               "own address"
    end
  end

  describe "the target" do
    test "may be a draft" do
      target = page(%{state: :draft})
      assert {:ok, _} = create(%{path: "/rc-#{uniq()}", target_id: target.id}, target.org_id)
    end

    test "must be a content type this site knows" do
      target = page()

      assert error_on(
               :target_type,
               create(
                 %{path: "/rc-#{uniq()}", target_type: "no-such-type", target_id: target.id},
                 target.org_id
               )
             ) =~ "not a content type"
    end

    test "must be a record of that type" do
      target = page()

      assert error_on(
               :target_id,
               create(%{path: "/rc-#{uniq()}", target_id: Ash.UUID.generate()}, target.org_id)
             ) =~ "does not match"

      # A post's id named as a page.
      post = Ash.Seed.seed!(Post, %{title: "T", slug: "rc-po-#{uniq()}"})

      assert error_on(
               :target_id,
               create(%{path: "/rc-#{uniq()}", target_id: post.id}, post.org_id)
             ) =~
               "does not match"
    end

    test "must belong to the same site" do
      elsewhere = page(%{org_id: org("rc-other").id})
      here = page()

      assert error_on(
               :target_id,
               create(%{path: "/rc-#{uniq()}", target_id: elsewhere.id}, here.org_id)
             ) =~
               "does not match"
    end
  end

  test "renaming a published record still records its 301" do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "rc-admin-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        role: :admin
      })

    target = page(%{state: :published})
    old_path = "/#{target.slug}"

    CMS.update_page!(target, %{slug: "rc-renamed-#{uniq()}"}, actor: admin)

    assert [%{target_id: id}] =
             CMS.list_redirects!(
               tenant: target.org_id,
               query: [filter: [path: old_path, locale: "en"]]
             )

    assert id == target.id
  end
end
