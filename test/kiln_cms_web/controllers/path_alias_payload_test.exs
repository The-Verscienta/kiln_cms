defmodule KilnCMSWeb.PathAliasPayloadTest do
  @moduledoc """
  A document served at its `path_alias` renders what its slug route renders
  (#3193): the public byline its `:reference` fields name (#2044) and the
  `:fallback` fields it inherits along the locale chain (#1327).

  `async: false`: the record-attribute opt-in is operator config
  (`Application.put_env/3`, node-wide), and the delivery caches are shared.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import KilnCMS.DataCase, only: [drain_oban: 0]

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Translations

  setup do
    KilnCMS.Cache.bust_published()
    on_exit(fn -> KilnCMS.Cache.bust_locale_fallbacks(Accounts.default_org_id()) end)
    %{admin: admin()}
  end

  defp uniq, do: System.unique_integer([:positive])
  defp slug, do: "alias-payload-#{uniq()}"

  defp admin do
    Ash.Seed.seed!(Accounts.User, %{
      email: "alias-payload-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  test "an aliased post renders the byline its reference field names", %{
    conn: conn,
    admin: admin
  } do
    n = uniq()

    type =
      CMS.create_type_definition!(
        %{name: "person#{n}", label: "Person", path_segment: "people-#{n}"},
        actor: admin
      )

    person =
      %{title: "Ada Byline#{n}", slug: slug(), type_definition_id: type.id}
      |> CMS.create_entry!(actor: admin)
      |> CMS.publish_entry!(actor: admin)

    field =
      CMS.create_field_definition!(
        %{
          content_type: :post,
          name: "people_#{n}",
          label: "People",
          field_type: :reference,
          target_type: type.name,
          multiple: true,
          schema_org_property: :author
        },
        actor: admin
      )

    alias_path = "/stories/aliased/#{n}"

    post =
      %{
        title: "Story",
        slug: slug(),
        path_alias: alias_path,
        custom_fields: %{field.name => [%{"id" => person.id}]}
      }
      |> CMS.create_post!(actor: admin)
      |> CMS.publish_post!(actor: admin)

    drain_oban()

    # The slug route 301s to the alias; the alias is where the page lives.
    assert redirected_to(get(conn, "/blog/#{post.slug}"), 301) == alias_path

    html = build_conn() |> get(alias_path) |> html_response(200)
    assert html =~ "Ada Byline#{n}"
  end

  describe "a record attribute opted into :fallback" do
    setup do
      previous = Application.get_env(:kiln_cms, :i18n)

      Application.put_env(
        :kiln_cms,
        :i18n,
        Keyword.put(previous, :field_localization, page: [fallback: [:seo_description]])
      )

      on_exit(fn -> Application.put_env(:kiln_cms, :i18n, previous) end)
      :ok
    end

    test "an aliased translation inherits it, as its slug route would", %{
      conn: conn,
      admin: admin
    } do
      en =
        %{title: "Product", slug: slug(), locale: "en", seo_description: "Handmade shoes"}
        |> CMS.create_page!(actor: admin)
        |> CMS.publish_page!(%{}, actor: admin)

      alias_path = "/shop/chaussures/#{uniq()}"

      fr = Translations.create_translation!(:page, en, "fr", actor: admin)

      fr =
        CMS.update_page!(fr, %{seo_description: nil, path_alias: alias_path}, actor: admin)

      CMS.publish_page!(fr, %{}, actor: admin)
      drain_oban()

      html = conn |> get("/fr" <> alias_path) |> html_response(200)
      assert html =~ ~s(<meta name="description" content="Handmade shoes">)
    end
  end
end
