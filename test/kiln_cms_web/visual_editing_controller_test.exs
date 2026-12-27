defmodule KilnCMSWeb.VisualEditingControllerTest do
  @moduledoc """
  `GET /api/visual-editing/:type/:slug` (#355) — the stega-annotated live preview
  the bridge overlay reads. Draft visibility follows the caller's preview token,
  or its actor.
  """
  # async: false — one test toggles the global `:visual_editing_enabled` config.
  use KilnCMSWeb.ConnCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.CMS.PreviewToken
  alias KilnCMS.VisualEditing.Stega

  @password "password123456"

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ve-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp key(owner, access) do
    k =
      Accounts.mint_api_key!(
        owner.id,
        "ve",
        DateTime.add(DateTime.utc_now(), 30, :day),
        %{access: access},
        actor: user(:admin)
      )

    Ash.Resource.get_metadata(k, :plaintext_api_key)
  end

  defp slug, do: "ve-#{System.unique_integer([:positive])}"

  defp draft_post(admin) do
    CMS.create_post!(
      %{
        title: "Live title",
        slug: slug(),
        block_tree:
          KilnCMS.TypedFixtures.typed_blocks([
            %{"type" => "heading", "content" => "A heading", "order" => 1}
          ])
      },
      actor: admin
    )
  end

  defp get_ve(conn, type, slug, opts \\ []) do
    conn =
      case opts[:bearer] do
        nil -> conn
        tok -> put_req_header(conn, "authorization", "Bearer #{tok}")
      end

    conn =
      case opts[:preview_token] do
        nil -> conn
        tok -> put_req_header(conn, "x-kiln-preview-token", tok)
      end

    get(conn, "/api/visual-editing/#{type}/#{slug}", Keyword.get(opts, :params, %{}))
  end

  # A preview token past its 15 minutes — the only way to hold an expired one
  # without waiting 15 minutes. Salt and claims are `PreviewToken.sign/1`'s.
  defp expired_token(record) do
    Phoenix.Token.sign(
      KilnCMSWeb.Endpoint,
      "content preview",
      %{type: ContentTypes.type_name_for(record), id: record.id, org_id: record.org_id},
      signed_at: System.system_time(:second) - PreviewToken.max_age_seconds() - 1
    )
  end

  defp assert_invalid_preview(conn) do
    assert %{"errors" => [%{"code" => "invalid_preview"}]} = json_response(conn, 404)
  end

  test "an editor API key sees the draft, stega-annotated with the doc address", %{conn: conn} do
    admin = user(:admin)
    post = draft_post(admin)

    conn = get_ve(conn, "post", post.slug, bearer: key(admin, :read))

    assert %{"id" => id, "type" => "post", "title" => title, "blocks" => blocks} =
             json_response(conn, 200)

    assert id == post.id
    # Title carries the document address and cleans back to the visible text.
    assert Stega.decode(title) ==
             %{
               "type" => "post",
               "id" => post.id,
               "slug" => post.slug,
               "locale" => post.locale,
               "field" => "title"
             }

    assert Stega.clean(title) == "Live title"

    # Blocks carry their stable _id (the bridge's addressing anchor).
    assert [%{"_id" => block_id, "_type" => "heading", "text" => text}] = blocks
    assert is_binary(block_id)

    assert Stega.decode(text) ==
             %{
               "type" => "post",
               "id" => post.id,
               "slug" => post.slug,
               "locale" => post.locale,
               "field" => "text",
               "block" => block_id
             }

    # Per-actor draft content must not be shared-cached.
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  # #3384, end to end: a stored FAQ and gallery go through the `:json` render
  # and the media enrichment before `annotate/1`, and still come out with each
  # item's prose addressed down to the item and its URL untouched.
  test "item-list prose rides the preview with an item address", %{conn: conn} do
    admin = user(:admin)
    faq_id = Ash.UUID.generate()
    gallery_id = Ash.UUID.generate()

    post =
      CMS.create_post!(
        %{
          title: "Items",
          slug: slug(),
          blocks: [
            %{
              "_type" => "faq",
              "id" => faq_id,
              "items" => [
                %{"question" => "How hot?", "answer" => "Very hot."},
                %{"question" => "How long?", "answer" => "All night."}
              ]
            },
            %{
              "_type" => "gallery",
              "id" => gallery_id,
              "images" => [
                %{"url" => "https://x.example/kiln.png", "alt" => "A kiln", "caption" => "Ours"}
              ]
            }
          ]
        },
        actor: admin
      )

    conn = get_ve(conn, "post", post.slug, bearer: key(admin, :read))
    assert %{"blocks" => [faq, gallery]} = json_response(conn, 200)

    assert [_, %{"answer" => answer}] = faq["items"]
    assert Stega.clean(answer) == "All night."

    assert Stega.decode(answer) == %{
             "type" => "post",
             "id" => post.id,
             "slug" => post.slug,
             "locale" => post.locale,
             "field" => "items",
             "block" => faq_id,
             "item" => 1,
             "key" => "answer"
           }

    assert [%{"url" => "https://x.example/kiln.png", "caption" => caption}] = gallery["images"]
    assert %{"field" => "images", "item" => 0, "key" => "caption"} = Stega.decode(caption)
  end

  test "custom fields ride the annotated preview, stega-encoded field-level", %{conn: conn} do
    admin = user(:admin)

    CMS.create_field_definition!(
      %{content_type: :post, name: "byline", label: "Byline", field_type: :string},
      actor: admin
    )

    post =
      CMS.create_post!(
        %{title: "CF post", slug: slug(), custom_fields: %{"byline" => "By A. Author"}},
        actor: admin
      )

    conn = get_ve(conn, "post", post.slug, bearer: key(admin, :read))

    assert %{"custom_fields" => %{"byline" => byline}} = json_response(conn, 200)

    # The value cleans back to the visible text and decodes to a block-less
    # address — the bridge routes it to /editor/content/:type/:id?focus=byline.
    assert Stega.clean(byline) == "By A. Author"

    assert Stega.decode(byline) ==
             %{
               "type" => "post",
               "id" => post.id,
               "slug" => post.slug,
               "locale" => post.locale,
               "field" => "byline"
             }
  end

  test "an anonymous caller cannot see a draft (404), only published", %{conn: conn} do
    admin = user(:admin)
    post = draft_post(admin)

    # Anonymous → draft invisible.
    assert conn |> get_ve("post", post.slug) |> json_response(404)

    # Publish, then anonymous can read it (annotated).
    CMS.publish_post!(post, %{}, actor: admin)
    body = build_conn() |> get_ve("post", post.slug) |> json_response(200)
    assert body["id"] == post.id
    assert Stega.clean(body["title"]) == "Live title"
  end

  test "unknown type/slug is a 404", %{conn: conn} do
    assert conn
           |> get_ve("post", "nope-#{System.unique_integer([:positive])}")
           |> json_response(404)

    assert conn |> get_ve("bogustype", "x") |> json_response(404)
  end

  test "the bridge.js SDK is served as a static asset", %{conn: conn} do
    conn = get(conn, "/bridge.js")
    assert conn.status == 200
    assert conn.resp_body =~ "KilnBridge"
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "javascript"
  end

  test "returns 404 when visual editing is disabled", %{conn: conn} do
    admin = user(:admin)
    post = draft_post(admin)

    Application.put_env(:kiln_cms, :visual_editing_enabled, false)
    on_exit(fn -> Application.delete_env(:kiln_cms, :visual_editing_enabled) end)

    assert conn |> get_ve("post", post.slug, bearer: key(admin, :read)) |> json_response(404)
  end

  describe "preview tokens" do
    test "a token minted for the draft reads it, annotated, with no API key", %{conn: conn} do
      admin = user(:admin)
      post = draft_post(admin)

      {:ok, %{token: token}} =
        PreviewToken.mint(:post, post.id, actor: admin, tenant: post.org_id)

      conn = get_ve(conn, "post", post.slug, preview_token: token)

      assert %{"id" => id, "title" => title, "blocks" => [%{"text" => text}]} =
               json_response(conn, 200)

      assert id == post.id
      assert Stega.clean(title) == "Live title"
      assert %{"field" => "text", "id" => ^id} = Stega.decode(text)
      # The token's answer, marked per-caller by `Plugs.PreviewGrant` (#1887).
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    end

    test "a token reads a live document's pending working copy, as /preview/:token does",
         %{conn: conn} do
      admin = user(:admin)
      post = admin |> draft_post() |> then(&CMS.publish_post!(&1, %{}, actor: admin))

      Ash.Seed.update!(post, %{
        working_title: "Pending title",
        working_blocks: post.blocks,
        working_copy_at: DateTime.utc_now()
      })

      body =
        conn
        |> get_ve("post", post.slug, preview_token: PreviewToken.sign(post))
        |> json_response(200)

      assert Stega.clean(body["title"]) == "Pending title"

      # An anonymous read of the same live document still gets what readers get.
      assert %{"title" => live} = build_conn() |> get_ve("post", post.slug) |> json_response(200)
      assert Stega.clean(live) == "Live title"
    end

    test "the token also rides the query string, for a client that cannot set headers",
         %{conn: conn} do
      admin = user(:admin)
      post = draft_post(admin)
      token = PreviewToken.sign(post)

      body =
        conn
        |> get_ve("post", post.slug, params: %{"preview_token" => token})
        |> json_response(200)

      assert body["id"] == post.id

      # And the locale, when named, must be the token's record's.
      assert conn
             |> get_ve("post", post.slug,
               preview_token: token,
               params: %{"locale" => post.locale}
             )
             |> json_response(200)

      assert_invalid_preview(
        get_ve(build_conn(), "post", post.slug,
          preview_token: token,
          params: %{"locale" => "zz"}
        )
      )
    end

    test "a token for another document is refused under that document's URL", %{conn: conn} do
      admin = user(:admin)
      mine = draft_post(admin)
      theirs = draft_post(admin)

      token = PreviewToken.sign(mine)

      # Another slug of the same type…
      assert_invalid_preview(get_ve(conn, "post", theirs.slug, preview_token: token))
      # …and the token's own slug under another type.
      assert_invalid_preview(get_ve(build_conn(), "page", mine.slug, preview_token: token))
    end

    test "an expired token is refused", %{conn: conn} do
      post = draft_post(user(:admin))

      assert_invalid_preview(get_ve(conn, "post", post.slug, preview_token: expired_token(post)))
    end

    test "a tampered token is refused", %{conn: conn} do
      admin = user(:admin)
      mine = draft_post(admin)
      theirs = draft_post(admin)

      # A genuine token for `mine` carrying `theirs`'s claims: the signature no
      # longer covers the payload.
      [protected, _payload, signature] = mine |> PreviewToken.sign() |> String.split(".")
      [_, payload, _] = theirs |> PreviewToken.sign() |> String.split(".")
      forged = Enum.join([protected, payload, signature], ".")

      assert_invalid_preview(get_ve(conn, "post", theirs.slug, preview_token: forged))
      assert_invalid_preview(get_ve(build_conn(), "post", theirs.slug, preview_token: "garbage"))
    end

    test "a presented token is the only credential consulted", %{conn: conn} do
      # A bad token next to a good editor key is refused rather than read with
      # the key — and, once published, rather than read anonymously: a front
      # end whose token lapsed must find out, not render the live page.
      admin = user(:admin)
      post = draft_post(admin)
      stale = expired_token(post)

      assert_invalid_preview(
        get_ve(conn, "post", post.slug, preview_token: stale, bearer: key(admin, :read))
      )

      CMS.publish_post!(post, %{}, actor: admin)
      assert_invalid_preview(get_ve(build_conn(), "post", post.slug, preview_token: stale))
    end

    test "a token minted on another site is refused on this host (#336)", %{conn: conn} do
      org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Org VT",
          slug: "vt-org-#{System.unique_integer([:positive])}",
          status: :active
        })

      post =
        CMS.create_post!(
          %{
            title: "Other-site post",
            slug: slug(),
            block_tree:
              KilnCMS.TypedFixtures.typed_blocks([
                %{"type" => "heading", "content" => "A heading", "order" => 1}
              ])
          },
          actor: user(:admin),
          tenant: org
        )

      token = PreviewToken.sign(post)

      assert_invalid_preview(get_ve(conn, "post", post.slug, preview_token: token))

      org_host_conn = %{build_conn() | host: "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"}

      assert %{"title" => title} =
               org_host_conn
               |> get_ve("post", post.slug, preview_token: token)
               |> json_response(200)

      assert Stega.clean(title) == "Other-site post"
    end
  end

  # #3886. The rule itself is `KilnCMSWeb.VariantLookupTest`'s; these are the
  # API's answers to it.
  describe "which language (#3886)" do
    setup do
      admin = user(:admin)
      %{admin: admin, bearer: key(admin, :read), slug: slug()}
    end

    defp variant(ctx, locale, attrs \\ %{}) do
      CMS.create_post!(
        Map.merge(%{title: "In #{locale}", slug: ctx.slug, locale: locale}, attrs),
        actor: ctx.admin
      )
    end

    defp published(ctx, locale, attrs \\ %{}),
      do: ctx |> variant(locale, attrs) |> CMS.publish_post!(%{}, actor: ctx.admin)

    defp read(ctx, opts \\ []), do: get_ve(build_conn(), "post", ctx.slug, opts)

    defp served(conn) do
      body = json_response(conn, 200)
      assert %{"locale" => locale} = Stega.decode(body["title"])
      assert body["locale"] == locale
      {body["id"], locale}
    end

    test "a slug with one variant answers it, whatever its language", ctx do
      fr = variant(ctx, "fr")
      assert ctx |> read(bearer: ctx.bearer) |> served() == {fr.id, "fr"}

      ctx = %{ctx | slug: slug()}
      en = variant(ctx, "en")
      assert ctx |> read(bearer: ctx.bearer) |> served() == {en.id, "en"}
    end

    test "several variants still answer the default one, made last or not", ctx do
      variant(ctx, "fr")
      variant(ctx, "es")
      en = variant(ctx, "en")

      assert ctx |> read(bearer: ctx.bearer) |> served() == {en.id, "en"}
    end

    test "several and no default is 404 ambiguous_locale, and naming one settles it", ctx do
      fr = variant(ctx, "fr")
      variant(ctx, "es")

      assert %{
               "errors" => [
                 %{
                   "status" => "404",
                   "code" => "ambiguous_locale",
                   "detail" => detail,
                   "source" => %{"parameter" => "locale"}
                 }
               ]
             } = ctx |> read(bearer: ctx.bearer) |> json_response(404)

      assert detail =~ "?locale="

      assert ctx
             |> read(bearer: ctx.bearer, params: %{"locale" => "fr"})
             |> served() == {fr.id, "fr"}
    end

    test "a named locale the slug has no variant in is a plain 404", ctx do
      variant(ctx, "en")

      for locale <- ["fr", "zz"] do
        assert %{"errors" => [%{"code" => "not_found"}]} =
                 ctx
                 |> read(bearer: ctx.bearer, params: %{"locale" => locale})
                 |> json_response(404)
      end
    end

    test "a bracketed locale reads as none", ctx do
      variant(ctx, "fr")
      en = variant(ctx, "en")

      assert ctx
             |> read(bearer: ctx.bearer, params: %{"locale" => ["fr"]})
             |> served() == {en.id, "en"}
    end

    test "an anonymous caller's answer never depends on a draft", ctx do
      fr = published(ctx, "fr")
      variant(ctx, "en")
      variant(ctx, "es")

      assert ctx |> read() |> served() == {fr.id, "fr"}
    end

    test "drafts in several languages answer an anonymous caller as an unknown slug does", ctx do
      unknown = json_response(read(ctx), 404)

      variant(ctx, "en")
      variant(ctx, "fr")
      assert json_response(read(ctx), 404) == unknown

      # With no default among them, where a reader of both gets `ambiguous_locale`.
      ctx = %{ctx | slug: slug()}
      variant(ctx, "es")
      variant(ctx, "fr")
      assert json_response(read(ctx), 404) == unknown
    end

    test "gated and passphrase-locked variants are not counted for an anonymous caller", ctx do
      fr = published(ctx, "fr")
      published(ctx, "en", %{audience: :member})
      published(ctx, "es", %{access_password: "let me in please"})

      assert ctx |> read() |> served() == {fr.id, "fr"}
    end

    test "another site's variants are not counted", ctx do
      fr = variant(ctx, "fr")

      CMS.create_post!(%{title: "Theirs", slug: ctx.slug, locale: "en"},
        actor: ctx.admin,
        tenant: KilnCMS.OrgFixtures.org("vevariant")
      )

      assert ctx |> read(bearer: ctx.bearer) |> served() == {fr.id, "fr"}
    end

    test "a preview token without a locale reads its own record", ctx do
      variant(ctx, "en")
      fr = variant(ctx, "fr")

      assert ctx |> read(preview_token: PreviewToken.sign(fr)) |> served() == {fr.id, "fr"}
    end
  end

  describe "tenant scoping (#336)" do
    @tag :console_host_declared
    test "the read is scoped to the request host's org", %{conn: conn} do
      org =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Org VE",
          slug: "ve-org-#{System.unique_integer([:positive])}",
          status: :active
        })

      admin = user(:admin)
      the_slug = slug()

      CMS.create_post!(
        %{
          title: "Other-site post",
          slug: the_slug,
          block_tree:
            KilnCMS.TypedFixtures.typed_blocks([
              %{"type" => "heading", "content" => "A heading", "order" => 1}
            ])
        },
        actor: admin,
        tenant: org
      )

      bearer = key(admin, :read)

      # On the default host the document belongs to another org — invisible,
      # even to an editor key that could read it on its own site.
      assert conn |> get_ve("post", the_slug, bearer: bearer) |> json_response(404)

      # On the owning org's subdomain the same request resolves it.
      org_host_conn = %{build_conn() | host: "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"}

      assert %{"title" => title} =
               org_host_conn |> get_ve("post", the_slug, bearer: bearer) |> json_response(200)

      assert Stega.clean(title) == "Other-site post"
    end
  end
end
