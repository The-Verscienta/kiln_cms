defmodule KilnCMSWeb.GovernanceLiveTest do
  @moduledoc """
  Governance dashboard LiveView + export (#352).

  `async: false` since #858: the live-claims panel resolves
  `KilnCMS.Compliance.Settings`, which reads application env and a shared
  Cachex. Both are VM-global, so an async sibling would see this file's
  configuration — the failure that looks like a race and is not one.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Test.AccessibleNames

  @password "password123456"

  defp authed_user(role) do
    email = "gov-live-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp slug, do: "govl-#{System.unique_integer([:positive])}"

  test "editors are redirected away (admin-only)", %{conn: conn} do
    conn = log_in(conn, authed_user(:editor))
    assert {:error, {:redirect, _}} = live(conn, ~p"/editor/governance")
  end

  test "the index lists content and links to its trail", %{conn: conn} do
    admin = authed_user(:admin)
    CMS.create_post!(%{title: "Auditable Post", slug: slug()}, actor: admin)

    {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance")
    assert html =~ "Governance"
    assert html =~ "Auditable Post"
  end

  test "each row's Trail link names the content it opens (#1774)", %{conn: conn} do
    admin = authed_user(:admin)

    posts =
      for title <- ["Trail One", "Trail Two"],
          do: CMS.create_post!(%{title: title, slug: slug()}, actor: admin)

    {:ok, view, _html} = live(log_in(conn, admin), ~p"/editor/governance")
    html = render(view)

    for post <- posts do
      assert AccessibleNames.name(html, ~s(a.btn[href="/editor/governance/post/#{post.id}"])) ==
               "Trail for #{post.title}"
    end

    assert AccessibleNames.repeated(html, "li a.btn") == []
  end

  test "the detail shows the version timeline and consents", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Detailed Post", slug: slug()}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)

    CMS.record_consent!(
      %{content_type: "post", content_id: post.id, kind: :reviewer_signoff, grantor: "Dr. Ada"},
      actor: admin
    )

    {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")
    assert html =~ "Detailed Post"
    assert html =~ "Version timeline"
    assert html =~ "publish"
    assert html =~ "reviewer_signoff"
    assert html =~ "Dr. Ada"
  end

  # #1926: a retraction webhook that exhausted its retries is on the trail.
  describe "lost retractions" do
    # The trail and its exports name the endpoint masked (#2245): an
    # incoming-webhook URL carries its own token.
    @hook_url "https://mirror.test/hook/T0SECRET-token-Zq9x"
    @masked_url "https://mirror.test/…/Zq9x"
    @secret_segment "T0SECRET-token"

    defp lost_retraction!(admin, post) do
      endpoint = CMS.create_webhook_endpoint!(%{url: @hook_url}, actor: admin)

      %{
        endpoint_id: endpoint.id,
        endpoint_url: endpoint.url,
        event: "post.unpublished",
        payload: %{"id" => post.id}
      }
      |> CMS.create_webhook_delivery!(authorize?: false)
      |> CMS.record_webhook_delivery_attempt!(
        %{
          status: :failed,
          attempts: 30,
          last_status: 502,
          last_error: "endpoint returned HTTP 502"
        },
        authorize?: false
      )
    end

    defp delete_endpoint!(admin, id) do
      :ok =
        id
        |> CMS.get_webhook_endpoint!(actor: admin)
        |> CMS.destroy_webhook_endpoint(actor: admin)
    end

    test "the detail shows a lost retraction, and only when there is one", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Withdrawn Advice", slug: slug()}, actor: admin)
      conn = log_in(conn, admin)

      {:ok, view, _html} = live(conn, ~p"/editor/governance/post/#{post.id}")
      refute has_element?(view, "#lost-retractions")

      lost = lost_retraction!(admin, post)

      {:ok, view, _html} = live(conn, ~p"/editor/governance/post/#{post.id}")
      assert has_element?(view, "#lost-retractions", "Retractions not delivered")
      assert has_element?(view, "#lost-retraction-#{lost.id}", @masked_url)
      assert has_element?(view, "#lost-retraction-#{lost.id}", "endpoint returned HTTP 502")
      refute render(view) =~ @secret_segment
    end

    # The webhooks page lists the 25 newest deliveries; a retraction is given
    # up on a day after it was sent. The trail is where it can be replayed.
    test "a lost retraction can be redelivered from the trail", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Replay Advice", slug: slug()}, actor: admin)
      lost = lost_retraction!(admin, post)

      {:ok, view, _html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")

      view
      |> element("#lost-retraction-#{lost.id} button", "Redeliver")
      |> render_click()

      assert render(view) =~ "Redelivery queued."

      replay =
        Enum.find(
          CMS.recent_webhook_deliveries!(authorize?: false),
          &(&1.id != lost.id and &1.event == "post.unpublished")
        )

      assert replay.retraction
      assert replay.document_id == post.id
    end

    # #2330: the row keeps its URL copy once the endpoint is deleted, says
    # the endpoint is gone, and offers no redelivery.
    test "a lost retraction whose endpoint was deleted says so", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Orphaned Advice", slug: slug()}, actor: admin)
      lost = lost_retraction!(admin, post)
      delete_endpoint!(admin, lost.endpoint_id)

      {:ok, view, _html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")

      row = "#lost-retraction-#{lost.id}"
      assert has_element?(view, row, @masked_url)
      refute render(view) =~ @secret_segment
      assert has_element?(view, ~s(#{row} [data-role="deleted-endpoint"]), "(deleted endpoint)")
      refute has_element?(view, "#{row} button", "Redeliver")
    end

    # Another admin deletes the endpoint after the trail rendered.
    test "redelivering on a stale trail says the endpoint was deleted", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Stale Advice", slug: slug()}, actor: admin)
      lost = lost_retraction!(admin, post)

      {:ok, view, _html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")
      button = element(view, "#lost-retraction-#{lost.id} button", "Redeliver")

      delete_endpoint!(admin, lost.endpoint_id)

      html = render_click(button)

      assert html =~ "That delivery&#39;s endpoint was deleted, so it can&#39;t be redelivered."
      refute has_element?(view, "#lost-retraction-#{lost.id} button", "Redeliver")

      assert has_element?(
               view,
               ~s(#lost-retraction-#{lost.id} [data-role="deleted-endpoint"])
             )
    end

    test "the exports carry it", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Withdrawn Export", slug: slug()}, actor: admin)
      lost_retraction!(admin, post)
      conn = log_in(conn, admin)

      body = conn |> get(~p"/editor/governance/post/#{post.id}/export.json") |> json_response(200)

      assert [%{"event" => "post.unpublished", "endpoint_url" => @masked_url}] =
               body["lost_retractions"]

      refute Jason.encode!(body) =~ @secret_segment

      csv = conn |> get(~p"/editor/governance/post/#{post.id}/export.csv") |> response(200)
      assert csv =~ "retraction_lost"
      assert csv =~ @masked_url
      refute csv =~ @secret_segment
    end
  end

  test "the export endpoint returns the trail JSON to admins only", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Exported", slug: slug()}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)

    body =
      conn
      |> log_in(admin)
      |> get(~p"/editor/governance/post/#{post.id}/export.json")
      |> json_response(200)

    assert body["item"]["title"] == "Exported"
    assert is_list(body["timeline"])

    # Editors are forbidden.
    forbidden =
      conn
      |> log_in(authed_user(:editor))
      |> get(~p"/editor/governance/post/#{post.id}/export.json")

    assert forbidden.status == 403
  end

  test "the CSV export returns the flat trail to admins only", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "CSV, \"Exported\"", slug: slug()}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)

    CMS.record_consent!(
      %{content_type: "post", content_id: post.id, kind: :reviewer_signoff, grantor: "Dr. Ada"},
      actor: admin
    )

    response =
      conn
      |> log_in(admin)
      |> get(~p"/editor/governance/post/#{post.id}/export.csv")

    assert response.status == 200
    assert response.resp_headers |> List.keyfind("content-type", 0) |> elem(1) =~ "text/csv"

    body = response.resp_body
    assert String.starts_with?(body, "kind,at,action,who,publish,changed")
    assert body =~ "version,"
    assert body =~ "publish"
    # The acting user lands in the "who" column; consents ride along.
    assert body =~ to_string(admin.email)
    assert body =~ "consent,"
    assert body =~ "Dr. Ada"

    # Editors are forbidden.
    forbidden =
      conn
      |> log_in(authed_user(:editor))
      |> get(~p"/editor/governance/post/#{post.id}/export.csv")

    assert forbidden.status == 403
  end

  describe "the security log (#3816)" do
    defp governance_exports(admin) do
      KilnCMS.Security.list_events!(%{type: :governance_exported},
        actor: admin,
        tenant: KilnCMS.Accounts.default_org_id()
      )
      |> Enum.reverse()
    end

    test "each trail download records who, from where, the item and the format", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Audited", slug: slug()}, actor: admin)
      conn = conn |> log_in(admin) |> put_req_header("user-agent", "trail-test-agent")

      assert conn |> get(~p"/editor/governance/post/#{post.id}/export.json") |> json_response(200)
      assert conn |> get(~p"/editor/governance/post/#{post.id}/export.csv") |> response(200)

      assert [json, csv] = events = governance_exports(admin)
      assert json.metadata == %{"kind" => "trail", "format" => "json", "type" => "post"}
      assert csv.metadata == %{"kind" => "trail", "format" => "csv", "type" => "post"}

      for event <- events do
        assert event.actor_id == admin.id
        assert {event.target_type, event.target_id} == {"content", post.id}
        assert is_binary(event.ip)
        assert event.user_agent == "trail-test-agent"
      end
    end

    # What the server does when a client drops mid-answer.
    defmodule GoneAdapter do
      def send_resp(_payload, _status, _headers, _body), do: raise("client gone")
    end

    test "a download the client broke off is recorded too", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Broken off", slug: slug()}, actor: admin)
      params = %{"type" => "post", "id" => post.id}
      served = conn |> log_in(admin) |> get(~p"/editor/governance/post/#{post.id}/export.csv")
      assert [_complete] = governance_exports(admin)

      for action <- [:export, :export_csv, :export_health_csv] do
        seen = length(governance_exports(admin))
        gone = %{build_conn() | assigns: served.assigns, adapter: {GoneAdapter, nil}}

        assert_raise RuntimeError, "client gone", fn ->
          apply(KilnCMSWeb.GovernanceController, action, [gone, params])
        end

        assert length(governance_exports(admin)) == seen + 1
      end
    end

    test "an entry of an admin-defined type is recorded under its own type", %{conn: conn} do
      admin = authed_user(:admin)
      name = "govx#{System.unique_integer([:positive])}"
      type = CMS.create_type_definition!(%{name: name, label: "Gov"}, actor: admin)

      entry =
        CMS.create_entry!(%{title: "Entry", slug: slug(), type_definition_id: type.id},
          actor: admin
        )

      assert conn
             |> log_in(admin)
             |> get(~p"/editor/governance/#{name}/#{entry.id}/export.csv")
             |> response(200)

      assert [event] = governance_exports(admin)
      assert event.metadata["type"] == name
      assert event.target_id == entry.id
    end

    test "a refusal, an unknown item and a HEAD record nothing", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Quiet", slug: slug()}, actor: admin)
      signed_in = log_in(conn, admin)
      editor = log_in(conn, authed_user(:editor))

      for format <- ["json", "csv"] do
        path = "/editor/governance/post/#{post.id}/export.#{format}"
        assert editor |> get(path) |> json_response(403)
        assert head(signed_in, path).status == 200

        assert signed_in
               |> get("/editor/governance/post/#{Ecto.UUID.generate()}/export.#{format}")
               |> json_response(404)
      end

      assert governance_exports(admin) == []
    end
  end

  test "the timeline shows who made each change (#352)", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Who Post", slug: slug()}, actor: admin)

    {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")
    assert html =~ to_string(admin.email)
  end

  describe "a chain signed by a key this instance no longer uses" do
    # Publish under one key, then rotate to another, with the first key
    # registered as retired by its public half. Returns the first key's id.
    defp publish_then_rotate!(post, admin) do
      prev = Application.get_env(:kiln_cms, KilnCMS.Provenance)
      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Provenance, prev) end)

      old_pem = KilnCMS.Keys.generate_rsa_pem()
      new_pem = KilnCMS.Keys.generate_rsa_pem()
      old_var = "KILN_TEST_GOV_OLD_#{System.unique_integer([:positive])}"
      new_var = "KILN_TEST_GOV_NEW_#{System.unique_integer([:positive])}"
      System.put_env(old_var, old_pem)
      System.put_env(new_var, new_pem)

      on_exit(fn ->
        System.delete_env(old_var)
        System.delete_env(new_var)
      end)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.put(prev || [], :signing_key, {:env, %{"var" => old_var}})
      )

      {:ok, %{key_id: old_id}} = KilnCMS.Provenance.KeyRegistry.current()
      CMS.publish_post!(post, %{}, actor: admin)

      {:ok, old_private} = KilnCMS.Keys.rsa_private_key(old_pem)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.merge(prev || [],
          signing_key: {:env, %{"var" => new_var}},
          retired_keys: [KilnCMS.Keys.rsa_public_key_pem(old_private)]
        )
      )

      old_id
    end

    test "a revoked key gets no advice to register it as retired", %{conn: conn} do
      admin = authed_user(:admin)
      post = CMS.create_post!(%{title: "Revoked Chain", slug: slug()}, actor: admin)
      old_id = publish_then_rotate!(post, admin)
      conn = log_in(conn, admin)

      # Merely missing (no longer registered as retired): the advice to
      # register its public half is the right one.
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)
      Application.put_env(:kiln_cms, KilnCMS.Provenance, Keyword.put(cfg, :retired_keys, []))

      {:ok, view, html} = live(conn, ~p"/editor/governance/post/#{post.id}")
      assert html =~ "KILN_PROVENANCE_RETIRED_KEY_FILES"
      refute has_element?(view, "[data-role=chain-revoked-key]")

      # Revoked: registering it would change nothing, so the page says so.
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.put(cfg, :revoked_key_ids, [old_id])
      )

      {:ok, view, html} = live(conn, ~p"/editor/governance/post/#{post.id}")
      assert has_element?(view, "[data-role=chain-revoked-key]", "Signed by a revoked key")
      refute html =~ "KILN_PROVENANCE_RETIRED_KEY_FILES"
    end
  end

  test "the detail shows the chain status and can record a consent (#352/#356)", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Chain Post", slug: slug()}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)

    {:ok, view, html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")

    # An anchor was minted at publish; no signing key in test config → intact/unsigned.
    assert html =~ "chain-status"
    assert html =~ "History intact" or html =~ "History verified"

    # Record a consent from the dashboard.
    view
    |> form("#record-consent-form", %{
      "consent" => %{
        "kind" => "reviewer_signoff",
        "grantor" => "Dr. Grace",
        "reference" => "TICKET-42",
        "note" => ""
      }
    })
    |> render_submit()

    html = render(view)
    assert html =~ "Dr. Grace"
    assert html =~ "TICKET-42"

    assert [consent] = CMS.list_consents_for!("post", post.id, authorize?: false)
    assert consent.kind == :reviewer_signoff
  end

  # #1058: the annotation rides ALONGSIDE the red verdict, never replacing or
  # softening it — both the TAMPERED text and the note must be present.
  test "a tampered chain that predates the #598 fold-order fix carries the triage note",
       %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Legacy Chain", slug: slug()}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)

    org = KilnCMS.Accounts.default_org_id()
    [anchor] = KilnCMS.Governance.Chain.anchors("post", post.id, org)

    KilnCMS.Repo.update_all(
      from(a in "history_anchors", where: a.id == type(^anchor.id, :binary_id)),
      set: [payload_version: nil]
    )

    KilnCMS.Repo.update_all(
      from(v in "posts_versions",
        where: v.version_source_id == type(^post.id, :binary_id),
        update: [set: [changes: type(^%{"title" => "Doctored"}, :map)]]
      ),
      []
    )

    {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")

    assert html =~ "HISTORY TAMPERED"
    assert html =~ "chain-legacy-note"
    assert html =~ "may be the ordering bug rather than tampering"
  end

  # The other half: an all-v6 chain never earned the doubt, so the note must
  # not appear next to it even though the verdict is the same red TAMPERED.
  test "an ordinary tampered chain (no legacy anchor) has no triage note", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Genuine Chain", slug: slug()}, actor: admin)
    CMS.publish_post!(post, %{}, actor: admin)

    KilnCMS.Repo.update_all(
      from(v in "posts_versions",
        where: v.version_source_id == type(^post.id, :binary_id),
        update: [set: [changes: type(^%{"title" => "Doctored"}, :map)]]
      ),
      []
    )

    {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")

    assert html =~ "HISTORY TAMPERED"
    refute html =~ "chain-legacy-note"
  end

  test "old → new value diffs are shown in the timeline (#352)", %{conn: conn} do
    admin = authed_user(:admin)
    post = CMS.create_post!(%{title: "Before", slug: slug()}, actor: admin)
    CMS.update_post!(post, %{title: "After"}, actor: admin)

    {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance/post/#{post.id}")

    assert html =~ "Before"
    assert html =~ "After"
  end

  # #858. `docs/p3-plan.md` said claim checks would feed this dashboard and they
  # never did — the findings lived only in the editor's panel and the publish
  # gate's refusal, neither of which answers "what is published in our name".
  describe "live claims panel (#858)" do
    setup do
      original = Application.get_env(:kiln_cms, KilnCMS.Compliance)
      org = KilnCMS.Accounts.default_org_id()

      on_exit(fn ->
        Application.put_env(:kiln_cms, KilnCMS.Compliance, original || [])
        KilnCMS.Cache.bust_compliance(org)
      end)

      # `Settings.for_org/1` is cached per org, so setting application env
      # without busting leaves the page rendering the previous configuration.
      configure = fn opts ->
        Application.put_env(:kiln_cms, KilnCMS.Compliance, opts)
        KilnCMS.Cache.bust_compliance(org)
      end

      %{configure: configure}
    end

    test "a published claim is named on the dashboard", %{conn: conn, configure: configure} do
      configure.(enabled: true, rules: :default)
      admin = authed_user(:admin)

      %{title: "Our clinically proven method", slug: slug()}
      |> CMS.create_page!(actor: admin)
      |> CMS.publish_page!(%{}, actor: admin)

      {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance")

      assert html =~ "Live claims"
      assert html =~ "Our clinically proven method"
      # The phrase itself, not just the document: a report that says a page is
      # flagged without saying what it said sends the reader back to the editor
      # to find out, which is the trip this panel exists to save.
      assert html =~ "clinically proven"
      assert html =~ "would refuse a publish"
    end

    test "off is rendered as off, not as a clean bill of health", %{
      conn: conn,
      configure: configure
    } do
      configure.(enabled: false, rules: :default)
      admin = authed_user(:admin)

      %{title: "Our clinically proven method", slug: slug()}
      |> CMS.create_page!(actor: admin)
      |> CMS.publish_page!(%{}, actor: admin)

      {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance")

      assert html =~ "Claim checking is off for this site"
      # And it must not quietly report the flagged page as clean.
      refute html =~ "No flagged claims"
    end

    test "a site with nothing flagged says so", %{conn: conn, configure: configure} do
      configure.(enabled: true, rules: :default)
      admin = authed_user(:admin)

      %{title: "An ordinary page", slug: slug()}
      |> CMS.create_page!(actor: admin)
      |> CMS.publish_page!(%{}, actor: admin)

      {:ok, _view, html} = live(log_in(conn, admin), ~p"/editor/governance")

      assert html =~ "No flagged claims"
      assert html =~ "scanned"
    end
  end
end
