defmodule KilnCMSWeb.FormAfterSaveTest do
  @moduledoc """
  What happens after a submission is stored, when a read that follows it fails
  or is slow (#3550). An error page or a timeout there would tell the visitor
  to send the form again, so each case must show the normal success message,
  with exactly one entry stored.

    * In an embed, the thank-you page's framing policy can need the org's
      default (`KilnCMS.Forms.EmbedPolicy.org_default/1`). If that read
      raises, exits or throws, framing is closed (`'self'` only).
    * The redirect check (`KilnCMS.Forms.Redirect.after_submission/3`) has one
      overall time limit.

  `async: false`: the time limit is application config, and two tests stand
  in a process of their own for the repo in `Ecto.Repo.Registry`.
  """
  use KilnCMSWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 2]
  import KilnCMS.Test.FailingReads

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Form
  alias KilnCMS.CMS.SiteFormRedirects
  alias KilnCMS.Repo

  @moduletag :capture_log

  @partner "https://partner.example"
  @away "https://partner.example/thanks"

  # A database adapter whose every function throws.
  defmodule ThrowingAdapter do
    @moduledoc false
    def unquote(:"$handle_undefined_function")(_function, _args), do: throw("secret-thrown")
  end

  setup do
    org = org("fasave", custom_domain: "own-#{uniq()}.example")
    Ash.Seed.seed!(SiteFormRedirects, %{org_id: org.id, redirect_origins: [@partner]})

    # A wider default than "closed", so a test can tell the two apart.
    CMS.save_site_embed_settings!(%{embed_origins: ["https://framer.test"]},
      authorize?: false,
      tenant: org.id
    )

    %{org: org}
  end

  defp uniq, do: System.unique_integer([:positive])

  defp form!(org, url) do
    form =
      Ash.Seed.seed!(Form, %{
        name: "Contact",
        slug: "fasave-#{uniq()}",
        success_message: "Merci!",
        org_id: org.id,
        redirect_url: url
      })

    CMS.create_form_field!(
      %{form_id: form.id, name: "email", label: "Email", field_type: :email, required: true},
      authorize?: false,
      tenant: org.id
    )

    form
  end

  defp submit(org, form, params \\ %{}) do
    build_conn()
    |> unique_ip()
    |> org_conn(org)
    |> post("/forms/#{form.slug}", Map.merge(%{"email" => "a@b.co"}, params))
  end

  defp submit_embed(org, form), do: submit(org, form, %{"_kiln_embed" => "1"})

  defp submit_json(org, form) do
    build_conn()
    |> unique_ip()
    |> org_conn(org)
    |> put_req_header("content-type", "application/json")
    |> post("/api/forms/#{form.slug}", Jason.encode!(%{"email" => "a@b.co"}))
  end

  defp submissions(org, form),
    do: CMS.recent_form_submissions!(form.id, authorize?: false, tenant: org.id)

  defp frame_ancestors(conn) do
    [_head, sources] =
      conn
      |> get_resp_header("content-security-policy")
      |> List.first()
      |> String.split("frame-ancestors ")

    sources
  end

  # Every read of `resource` by this test (and the processes it started) goes
  # to `repo`, a name registered in `Ecto.Repo.Registry`, and nothing else.
  defp with_repo_for_reads(resource, repo, fun) do
    real = Repo.get_dynamic_repo()

    around_reads(
      resource,
      fn -> Repo.put_dynamic_repo(repo) end,
      fn -> Repo.put_dynamic_repo(real) end,
      fun
    )
  end

  # This process stands in for the real repo, with `changes` to its entry. The
  # registry forgets it when the test ends.
  defp stand_in_repo(changes) do
    meta = Map.merge(Ecto.Repo.Registry.lookup(Repo.get_dynamic_repo()), changes)
    :ok = Ecto.Repo.Registry.associate(self(), nil, meta)
    self()
  end

  defp assert_closed_success(conn, org, form) do
    assert html_response(conn, 200) =~ "Merci!"
    assert conn.resp_body =~ "kiln-embed-body"
    assert frame_ancestors(conn) == "'self'"
    assert length(submissions(org, form)) == 1
  end

  describe "in an embed, when the framing policy can't be read after the entry is stored" do
    test "it is a working read first: the org's default", %{org: org} do
      form = form!(org, nil)
      conn = submit_embed(org, form)

      assert html_response(conn, 200) =~ "Merci!"
      assert frame_ancestors(conn) == "'self' https://framer.test"
    end

    test "when the database fails", %{org: org} do
      form = form!(org, nil)
      conn = fail_reads(:site_embed_settings, fn -> submit_embed(org, form) end)
      assert_closed_success(conn, org, form)
    end

    # A call to a pool that has stopped is an exit, which `rescue` doesn't catch.
    test "when the connection pool has stopped", %{org: org} do
      form = form!(org, nil)
      {dead, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^dead, _reason}
      repo = stand_in_repo(%{pid: dead})

      log =
        capture_log(fn ->
          conn =
            with_repo_for_reads(:site_embed_settings, repo, fn -> submit_embed(org, form) end)

          assert_closed_success(conn, org, form)
        end)

      assert log =~ "form #{form.id}: its framing policy could not be read"
      assert log =~ ":exit"
    end

    # `rescue` doesn't catch a throw either. What was thrown isn't logged.
    test "when something throws while it is read", %{org: org} do
      form = form!(org, nil)
      repo = stand_in_repo(%{adapter: ThrowingAdapter})

      log =
        capture_log(fn ->
          conn =
            with_repo_for_reads(:site_embed_settings, repo, fn -> submit_embed(org, form) end)

          assert_closed_success(conn, org, form)
        end)

      assert log =~ "form #{form.id}: its framing policy could not be read"
      assert log =~ ":throw"
      refute log =~ "secret-thrown"
    end
  end

  describe "the redirect check after the entry is stored" do
    setup do
      KilnCMS.Test.RedirectConfig.put_check_timeout(100)
    end

    defp slow_list_read(fun) do
      around_reads(:site_form_redirects, fn -> Process.sleep(5_000) end, fn -> :ok end, fun)
    end

    defp timed(fun) do
      {micros, result} = :timer.tc(fun)
      {div(micros, 1000), result}
    end

    test "is used when it answers in time", %{org: org} do
      conn = submit(org, form!(org, @away))
      assert get_resp_header(conn, "refresh") == ["0; url=" <> @away]
    end

    test "that takes too long is the normal success page, at the limit", %{org: org} do
      form = form!(org, @away)

      log =
        capture_log(fn ->
          {elapsed, conn} = timed(fn -> slow_list_read(fn -> submit(org, form) end) end)

          assert html_response(conn, 200) =~ "Merci!"
          assert get_resp_header(conn, "refresh") == []
          refute conn.resp_body =~ "partner.example"
          assert elapsed < 4_000
        end)

      assert length(submissions(org, form)) == 1
      assert log =~ "form #{form.id}: its redirect was not used"
      assert log =~ ":timeout"
      refute log =~ "partner.example"
    end

    test "that takes too long, in an embed and over JSON", %{org: org} do
      form = form!(org, @away)

      {elapsed, embedded} = timed(fn -> slow_list_read(fn -> submit_embed(org, form) end) end)
      assert html_response(embedded, 200) =~ "Merci!"
      refute embedded.resp_body =~ "partner.example"
      assert elapsed < 4_000

      {elapsed, json} = timed(fn -> slow_list_read(fn -> submit_json(org, form) end) end)
      assert json_response(json, 200) == %{"ok" => true, "message" => "Merci!"}
      assert elapsed < 4_000

      assert length(submissions(org, form)) == 2
    end
  end
end
