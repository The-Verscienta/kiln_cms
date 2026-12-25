defmodule KilnCMS.CMS.AppIconReverifyTest do
  @moduledoc """
  Nightly re-check of a stored app icon URL (#1147).

  Save-time verification leaves a measured size on the row; nothing else used
  to re-run it. These cases are the reason the sweep exists: a URL that later
  404s must stop being treated as installable (size cleared, URL kept), and a
  single transient failure must not yank a working icon.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias KilnCMS.Branding.AppIcon
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteBranding
  alias KilnCMS.OrganizeFixtures
  alias KilnCMS.PostureFixtures

  @stub AppIcon
  @cdn "https://cdn.test/icon.png"

  setup do
    previous = Application.get_env(:kiln_cms, :csp_img_src, [])
    Application.put_env(:kiln_cms, :csp_img_src, ["cdn.test"])
    on_exit(fn -> Application.put_env(:kiln_cms, :csp_img_src, previous) end)

    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "icon-reverify-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    org = KilnCMS.Accounts.default_org_id()
    %{admin: admin, org: org}
  end

  defp image(width, height) do
    {:ok, image} = Image.new(width, height, color: :green)
    path = Path.join(System.tmp_dir!(), "icon-#{System.unique_integer([:positive])}.png")
    {:ok, _image} = Image.write(image, path)
    bytes = File.read!(path)
    File.rm(path)
    bytes
  end

  defp serve(bytes) do
    Req.Test.stub(@stub, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("image/png")
      |> Plug.Conn.send_resp(200, bytes)
    end)
  end

  defp serve_404 do
    Req.Test.stub(@stub, fn conn ->
      Plug.Conn.send_resp(conn, 404, "gone")
    end)
  end

  defp save!(admin, org, size) do
    CMS.save_site_branding!(
      %{
        "app_icon_url" => @cdn,
        "app_icon_size" => size,
        "show_attribution" => true
      },
      actor: admin,
      tenant: org
    )
  end

  defp reverify!(row, org) do
    # The action alone, past the policies; the trigger's own tests are below.
    CMS.reverify_site_branding_app_icon!(row, tenant: org, authorize?: false)
  end

  test "a successful re-verify refreshes the size and clears the failure streak", ctx do
    serve(image(512, 512))
    row = save!(ctx.admin, ctx.org, 512)

    # Seed a prior near-miss without going through PairAppIcon (which resets).
    {1, _} =
      SiteBranding
      |> where([b], b.id == ^row.id)
      |> KilnCMS.Repo.update_all(set: [app_icon_verify_failures: 1])

    row = Ash.get!(SiteBranding, row.id, authorize?: false, tenant: ctx.org)

    serve(image(1024, 1024))
    updated = reverify!(row, ctx.org)

    assert updated.app_icon_url == @cdn
    assert updated.app_icon_size == 1024
    assert updated.app_icon_verify_failures == 0
  end

  test "one failure keeps the size; the threshold clears it without wiping the URL", ctx do
    serve(image(512, 512))
    row = save!(ctx.admin, ctx.org, 512)
    assert row.app_icon_size == 512

    serve_404()
    after_one = reverify!(row, ctx.org)
    assert after_one.app_icon_url == @cdn
    assert after_one.app_icon_size == 512
    assert after_one.app_icon_verify_failures == 1

    serve_404()
    after_two = reverify!(after_one, ctx.org)
    assert after_two.app_icon_url == @cdn
    assert is_nil(after_two.app_icon_size)
    assert after_two.app_icon_verify_failures == SiteBranding.app_icon_failure_threshold()
  end

  # Scheduler, queue and worker, as the cron runs them. The write used to be
  # refused by the resource's own policies, and the job discarded (#4058).
  describe "the nightly trigger" do
    defp run_trigger do
      AshOban.schedule_and_run_triggers({SiteBranding, :reverify_app_icon},
        drain_queues?: true,
        with_recursion: true,
        with_scheduled: true
      )
    end

    defp stored(org) do
      [row] = CMS.list_site_branding!(authorize?: false, tenant: org)
      {row.app_icon_url, row.app_icon_size, row.app_icon_verify_failures}
    end

    test "stores the new size, on every site that has an icon", ctx do
      other = OrganizeFixtures.org!().id
      for org <- [ctx.org, other], do: save!(ctx.admin, org, 512)

      serve(image(1024, 1024))
      assert %{failure: 0, discard: 0, cancelled: 0} = run_trigger()

      for org <- [ctx.org, other], do: assert(stored(org) == {@cdn, 1024, 0})
    end

    test "counts a failure, then clears the size and keeps the URL", ctx do
      save!(ctx.admin, ctx.org, 512)
      serve_404()

      assert %{failure: 0, discard: 0} = run_trigger()
      assert stored(ctx.org) == {@cdn, 512, 1}

      assert %{failure: 0, discard: 0} = run_trigger()
      assert stored(ctx.org) == {@cdn, nil, 2}
    end

    # An operator dropped the host from CSP_IMG_SRC: the stored URLs no longer
    # pass the settings form's validation, and the icon no longer renders.
    test "clears an icon whose host the image policy no longer allows", ctx do
      save!(ctx.admin, ctx.org, 512)
      Application.put_env(:kiln_cms, :csp_img_src, [])

      for _night <- 1..2, do: assert(%{failure: 0, discard: 0} = run_trigger())
      assert stored(ctx.org) == {@cdn, nil, 2}
    end

    test "leaves an icon saved while the old one was being fetched", ctx do
      save!(ctx.admin, ctx.org, 512)
      new_url = "https://cdn.test/new.png"
      old = image(1024, 1024)

      Req.Test.stub(@stub, fn conn ->
        CMS.save_site_branding!(
          %{"app_icon_url" => new_url, "app_icon_size" => 600},
          actor: ctx.admin,
          tenant: ctx.org
        )

        conn |> Plug.Conn.put_resp_content_type("image/png") |> Plug.Conn.send_resp(200, old)
      end)

      assert %{cancelled: 1, failure: 0, discard: 0} = run_trigger()
      assert stored(ctx.org) == {new_url, 600, 0}
    end

    # The same URL saved again, with the image repaired: the late failure must
    # not clear the size that save just measured.
    test "leaves the same icon re-saved while the fetch was failing", ctx do
      save!(ctx.admin, ctx.org, 512)
      serve_404()
      run_trigger()

      Req.Test.stub(@stub, fn conn ->
        save!(ctx.admin, ctx.org, 700)
        Plug.Conn.send_resp(conn, 404, "gone")
      end)

      assert %{cancelled: 1, failure: 0, discard: 0} = run_trigger()
      assert stored(ctx.org) == {@cdn, 700, 0}
    end

    # The head generation is in every content page's ETag.
    test "touches the site's page caches only when the size changed", ctx do
      save!(ctx.admin, ctx.org, 512)
      generation = fn -> KilnCMS.Cache.head_generation(ctx.org) end
      before = generation.()

      serve(image(512, 512))
      run_trigger()
      serve_404()
      run_trigger()
      assert stored(ctx.org) == {@cdn, 512, 1}
      assert generation.() == before

      run_trigger()
      assert stored(ctx.org) == {@cdn, nil, 2}
      refute generation.() == before
    end

    test "logs no error", ctx do
      save!(ctx.admin, ctx.org, 512)
      serve(image(512, 512))
      refute capture_log(&run_trigger/0) =~ "Error occurred"
    end
  end

  test "the trigger's grant is the trigger's alone", ctx do
    # Building the changeset measures the icon, whoever asks.
    serve(image(512, 512))
    row = save!(ctx.admin, ctx.org, 512)
    elsewhere = OrganizeFixtures.org!()

    outsider =
      :viewer |> PostureFixtures.user() |> PostureFixtures.member!(elsewhere, :admin)

    for {who, actor} <- [
          editor: PostureFixtures.user(:editor),
          viewer: PostureFixtures.user(:viewer),
          outsider: outsider,
          anonymous: nil,
          system: KilnCMS.OrgSettings.system(:branding)
        ],
        action <- [:reverify_app_icon, :update, :destroy] do
      refute Ash.can?({row, action}, actor, tenant: ctx.org), "#{who} may run #{action}"
    end

    refute Ash.can?({SiteBranding, :save}, outsider, tenant: ctx.org)
    assert Ash.can?({row, :reverify_app_icon}, ctx.admin, tenant: ctx.org)
  end
end
