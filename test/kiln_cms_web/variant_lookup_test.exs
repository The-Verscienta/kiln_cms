defmodule KilnCMSWeb.VariantLookupTest do
  @moduledoc """
  The one locale rule of the visual-editing surfaces (#3886), and what it says
  when the database cannot be reached. Each surface's own answer is tested with
  that surface.

  `async: true` because the outage tests need the sandbox's manual mode: there,
  a process the test never allowed cannot check out a connection, which is the
  same failure to reach the pool as an outage. Shared mode would hand it this
  test's connection.
  """
  use KilnCMSWeb.ConnCase, async: true

  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMSWeb.VariantLookup

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "vl-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    %{
      admin: admin,
      slug: "vl-#{System.unique_integer([:positive])}",
      page: ContentTypes.get(:page),
      opts: [actor: admin, tenant: KilnCMS.Accounts.default_org_id()]
    }
  end

  defp variant(ctx, locale) do
    CMS.create_page!(%{title: "In #{locale}", slug: ctx.slug, locale: locale}, actor: ctx.admin)
  end

  defp fetch(ctx, locale, extra \\ []),
    do: VariantLookup.fetch(ctx.page, ctx.slug, locale, extra ++ ctx.opts)

  # A plain `spawn` carries no `$callers`, so nothing allows it a connection.
  defp without_db(fun) do
    test = self()
    spawn(fn -> send(test, {:answered, fun.()}) end)
    assert_receive {:answered, answer}, 30_000
    answer
  end

  # Which variants an editor may read depends on their membership.
  test "a reader whose membership can't be read is not told there is no such page", ctx do
    variant(ctx, "en")

    editor =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "vl-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
      organization_id: KilnCMS.Accounts.default_org_id(),
      user_id: editor.id,
      role: :editor
    })

    ctx = put_in(ctx.opts[:actor], editor)
    assert {:ok, _page} = fetch(ctx, "en")

    assert KilnCMS.Test.FailingReads.error_reads(:org_membership, fn -> fetch(ctx, "en") end) ==
             :unavailable
  end

  test "one readable variant opens, whatever its locale", ctx do
    fr = variant(ctx, "fr")

    assert {:ok, %{id: id}} = fetch(ctx, nil)
    assert id == fr.id
    assert {:ok, %{id: ^id}} = fetch(ctx, nil, prefer_default: true)
  end

  test "several are ambiguous, and all of them are named", ctx do
    for locale <- ~w(fr en es), do: variant(ctx, locale)

    assert fetch(ctx, nil) == {:ambiguous, ~w(en es fr)}
  end

  test "`prefer_default` answers the default even when it was made last of three", ctx do
    variant(ctx, "fr")
    variant(ctx, "es")
    en = variant(ctx, "en")

    assert {:ok, %{id: id}} = fetch(ctx, nil, prefer_default: true)
    assert id == en.id
  end

  test "`prefer_default` does not guess when none is the default", ctx do
    variant(ctx, "fr")
    variant(ctx, "es")

    assert fetch(ctx, nil, prefer_default: true) == {:ambiguous, ~w(es fr)}
  end

  test "a named locale is that variant or nothing", ctx do
    fr = variant(ctx, "fr")
    variant(ctx, "en")

    assert {:ok, %{id: id}} = fetch(ctx, "fr")
    assert id == fr.id
    assert fetch(ctx, "es") == :not_found
    assert fetch(ctx, "zz", prefer_default: true) == :not_found
  end

  test "an unknown slug, and one the database refuses, are misses", ctx do
    assert fetch(ctx, nil) == :not_found

    ExUnit.CaptureLog.capture_log(fn ->
      assert fetch(%{ctx | slug: "nul\0byte"}, nil) == :not_found
    end)
  end

  test "an outage is :unavailable, never a miss or another language", ctx do
    variant(ctx, "fr")

    assert without_db(fn -> fetch(ctx, nil) end) == :unavailable
    assert without_db(fn -> fetch(ctx, nil, prefer_default: true) end) == :unavailable
    assert without_db(fn -> fetch(ctx, "fr") end) == :unavailable
  end

  test "the preview API answers an outage with a retryable 503", ctx do
    variant(ctx, "fr")

    conn =
      build_conn(:get, "/api/visual-editing/page/#{ctx.slug}")
      |> Plug.Conn.assign(:current_org, KilnCMS.Accounts.default_org())
      |> Ash.PlugHelpers.set_actor(ctx.admin)

    answered =
      without_db(fn ->
        KilnCMSWeb.VisualEditingController.show(conn, %{"type" => "page", "slug" => ctx.slug})
      end)

    assert answered.status == 503
    assert Plug.Conn.get_resp_header(answered, "retry-after") == ["2"]

    assert %{"errors" => [%{"code" => "temporarily_unavailable"}]} =
             Jason.decode!(answered.resp_body)
  end

  for live <- [KilnCMSWeb.InContextEditLive, KilnCMSWeb.PresentationLive] do
    test "#{inspect(live)} says an outage is one, not that the content is missing", ctx do
      variant(ctx, "fr")

      socket = %Phoenix.LiveView.Socket{
        assigns: %{
          __changed__: %{},
          flash: %{},
          current_user: ctx.admin,
          current_org: KilnCMS.Accounts.default_org()
        }
      }

      {:ok, socket} =
        without_db(fn ->
          unquote(live).mount(%{"type" => "page", "slug" => ctx.slug}, %{}, socket)
        end)

      assert Phoenix.Flash.get(socket.assigns.flash, :error) =~ "try again"
    end
  end
end
