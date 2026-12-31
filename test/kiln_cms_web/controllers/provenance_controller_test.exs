defmodule KilnCMSWeb.ProvenanceControllerTest do
  @moduledoc "Public provenance verification endpoints (#340)."
  # async: false — provenance config + signing key are global env state.
  use KilnCMSWeb.ConnCase, async: false

  import ExUnit.CaptureLog, only: [with_log: 1]

  import KilnCMS.Test.ProvenanceKeys,
    only: [key_id: 1, public_only: 0, require_both!: 1, store!: 1, store_pair!: 1]

  import KilnCMS.TypedFixtures

  alias KilnCMS.CMS

  setup do
    pem = KilnCMS.Keys.generate_rsa_pem()
    var = "KILN_TEST_PROV_C_#{System.unique_integer([:positive])}"
    System.put_env(var, pem)
    prev = Application.get_env(:kiln_cms, KilnCMS.Provenance)

    Application.put_env(:kiln_cms, KilnCMS.Provenance,
      enabled: true,
      signer: "Kiln Editorial",
      origin: "https://example.test",
      ai_disclosure: :human,
      signing_key: {:env, %{"var" => var}}
    )

    # The 503's server-log line is said once per distinct cause per node.
    :persistent_term.erase({KilnCMSWeb.ProvenanceController, :unavailable_logged})

    on_exit(fn ->
      if prev, do: Application.put_env(:kiln_cms, KilnCMS.Provenance, prev)
      System.delete_env(var)
    end)

    :ok
  end

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "provc-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp published_page(attrs \\ %{}) do
    actor = admin()
    slug = attrs[:slug] || "provc-#{System.unique_integer([:positive])}"

    page =
      CMS.create_page!(
        %{
          title: "Trusted",
          slug: slug,
          locale: attrs[:locale] || KilnCMS.I18n.default_locale(),
          blocks:
            typed_blocks([%{type: :heading, content: "Signed", data: %{"level" => 1}, order: 0}])
        },
        actor: actor
      )

    CMS.publish_page!(page, actor: actor)
    KilnCMS.DataCase.drain_oban()
    slug
  end

  test "serves the signed manifest for a published artifact", %{conn: conn} do
    slug = published_page()
    manifest = conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(200)

    assert manifest["kiln_provenance"] == "1.0"
    assert manifest["artifact"]["type"] == "page"
    assert manifest["artifact"]["surface"] == "json"
    assert manifest["artifact"]["hash"]["value"] |> is_binary()
    assert manifest["claim"]["signer"] == "Kiln Editorial"
    assert manifest["claim"]["ai_disclosure"] == "human"
    assert manifest["signature"]["value"] |> is_binary()
  end

  test "the manifest surface tracks ?surface=", %{conn: conn} do
    slug = published_page()
    manifest = conn |> get(~p"/api/provenance/page/#{slug}?surface=web") |> json_response(200)
    assert manifest["artifact"]["surface"] == "web"
  end

  test "verify returns a passing verdict for the live artifact", %{conn: conn} do
    slug = published_page()
    verdict = conn |> get(~p"/api/provenance/page/#{slug}/verify") |> json_response(200)

    assert verdict["verified"] == true
    assert verdict["unaltered"] == true
    assert verdict["authentic"] == true
    assert verdict["claim"]["signer"] == "Kiln Editorial"

    assert [%{"alg" => "rsa-sha256", "result" => "valid", "key_id" => id}] = verdict["signatures"]
    assert id == verdict["key_id"]
  end

  test "publishes the signing key for offline verification", %{conn: conn} do
    info = conn |> get(~p"/api/provenance/public-key") |> json_response(200)

    assert info["alg"] == "rsa-sha256"
    assert info["key_id"] =~ ~r/^sha256:[0-9a-f]{64}$/
    assert info["public_key_pem"] =~ "BEGIN PUBLIC KEY"
    assert is_binary(info["public_key_b64"])
    assert info["additional_keys"] == []
    assert info["required_signatures"] == ["rsa-sha256"]
  end

  describe "with both signatures required (#3829)" do
    setup do
      %{slug: published_page()}
    end

    test "the public key says so", %{conn: conn} do
      require_both!(true)
      info = conn |> get(~p"/api/provenance/public-key") |> json_response(200)
      assert info["required_signatures"] == ["rsa-sha256", "ml-dsa-65"]
    end

    test "content signed with RSA alone is unverifiable, and says why", ctx do
      path = "/api/provenance/verify/page/#{ctx.slug}"
      assert %{"status" => "verified"} = ctx.conn |> get(path) |> json_response(200)

      require_both!(true)
      body = ctx.conn |> get(path) |> json_response(200)
      assert %{"status" => "unverifiable", "reason" => "signature_required"} = body
      assert body["authentic"] == nil

      assert [%{"result" => "valid"}, missing] = body["signatures"]
      assert missing == %{"alg" => "ml-dsa-65", "key_id" => nil, "result" => "not_signed"}
    end

    test "server-side verify doesn't verify it either", ctx do
      require_both!(true)

      body = ctx.conn |> get(~p"/api/provenance/page/#{ctx.slug}/verify") |> json_response(200)
      assert %{"verified" => false, "unaltered" => nil, "authentic" => nil} = body
      assert Enum.map(body["signatures"], & &1["result"]) == ["valid", "not_signed"]
    end

    @tag :ml_dsa
    test "content and server-side verify are verified with both keys", ctx do
      {:ok, ml_dsa} = KilnCMS.Keys.Signing.generate(:mldsa65)
      store_pair!(ml_dsa)
      require_both!(true)
      slug = published_page()

      for path <- ["/api/provenance/verify/page/#{slug}", "/api/provenance/page/#{slug}/verify"] do
        body = ctx.conn |> get(path) |> json_response(200)
        assert Enum.map(body["signatures"], & &1["result"]) == ["valid", "valid"]
        assert Enum.at(body["signatures"], 1)["key_id"] == key_id(ml_dsa)
        assert body["status"] == "verified" or body["verified"]
      end
    end
  end

  test "publishes ML-DSA-65 keys apart from the RSA ones (#3829)", %{conn: conn} do
    [active, retired] = [public_only(), public_only()]
    store!(active)
    cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)

    Application.put_env(
      :kiln_cms,
      KilnCMS.Provenance,
      Keyword.put(cfg, :retired_keys, [KilnCMS.Keys.Signing.public_to_pem(retired)])
    )

    info = conn |> get(~p"/api/provenance/public-key") |> json_response(200)
    assert [%{"alg" => "rsa-sha256", "status" => "active"} = rsa] = info["keys"]

    assert [%{"status" => "active"} = first, %{"status" => "retired"} = second] =
             info["additional_keys"]

    assert Map.keys(first) == Map.keys(rsa)
    assert [first["key_id"], second["key_id"]] == [key_id(active), key_id(retired)]
    assert first["alg"] == "ml-dsa-65"
    assert first["public_key_pem"] == KilnCMS.Keys.Signing.public_to_pem(active)
    assert first["public_key_b64"] == KilnCMS.Keys.Signing.spki_b64(active)
  end

  test "a public-key answer missing keys it couldn't read is not cached", %{conn: conn} do
    KilnCMS.Repo.query!(
      "ALTER TABLE provenance_signing_keys RENAME TO provenance_signing_keys_gone"
    )

    conn = get(conn, ~p"/api/provenance/public-key")
    info = json_response(conn, 200)
    assert [%{"alg" => "rsa-sha256"}] = info["keys"]
    refute Map.has_key?(info, "additional_keys")
    assert get_resp_header(conn, "cache-control") == ["no-store"]
  end

  describe "revoking a key you no longer trust" do
    # Rotate to a fresh active key, keeping the outgoing one registered as
    # retired by its public half. Returns the outgoing key's id.
    defp rotate_keeping_retired! do
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)
      {:env, %{"var" => old_var}} = Keyword.fetch!(cfg, :signing_key)
      {:ok, outgoing} = KilnCMS.Keys.rsa_private_key(System.get_env(old_var))
      {:ok, %{key_id: outgoing_id}} = KilnCMS.Provenance.KeyRegistry.current()

      var = "KILN_TEST_PROV_NEW_#{System.unique_integer([:positive])}"
      System.put_env(var, KilnCMS.Keys.generate_rsa_pem())
      on_exit(fn -> System.delete_env(var) end)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.merge(cfg,
          signing_key: {:env, %{"var" => var}},
          retired_keys: [KilnCMS.Keys.rsa_public_key_pem(outgoing)]
        )
      )

      outgoing_id
    end

    defp revoke!(key_id) do
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.put(cfg, :revoked_key_ids, [key_id])
      )
    end

    test "the public key leaves a revoked key out of keys and lists its id", %{conn: conn} do
      retired = rotate_keeping_retired!()

      info = conn |> get(~p"/api/provenance/public-key") |> json_response(200)
      assert Enum.any?(info["keys"], &(&1["key_id"] == retired))
      assert info["revoked"] == []

      revoke!(retired)

      info = conn |> get(~p"/api/provenance/public-key") |> json_response(200)
      refute Enum.any?(info["keys"], &(&1["key_id"] == retired))
      assert info["revoked"] == [retired]
      refute info["key_id"] == retired
    end

    test "a revoked active key is not published; the log says why, the 503 does not",
         %{conn: conn} do
      {:ok, %{key_id: active}} = KilnCMS.Provenance.KeyRegistry.current()
      revoke!(active)

      {resp, log} = with_log(fn -> get(conn, ~p"/api/provenance/public-key") end)
      body = json_response(resp, 503)

      assert %{"errors" => [%{"code" => "provenance_unavailable", "detail" => detail}]} = body
      assert detail == "Signing key unavailable."
      # Additive beside the error: the ids a consumer must stop trusting, and
      # when to ask again.
      assert body["revoked"] == [active]
      assert body["additional_keys"] == []
      assert body["required_signatures"] == ["rsa-sha256"]
      assert get_resp_header(resp, "retry-after") == ["300"]

      assert log =~ "#{active} is revoked"
      assert log =~ "KILN_PROVENANCE_KEY_FILE"
      # Described, not `inspect`ed.
      refute log =~ "{:revoked_key_id"
    end

    # What was signed with ML-DSA-65 too still verifies with the RSA key revoked,
    # so a consumer needs that key.
    test "the 503 for a revoked active key has the ML-DSA-65 ones, when they were read",
         %{conn: conn} do
      public = public_only()
      store!(public)
      {:ok, %{key_id: active}} = KilnCMS.Provenance.KeyRegistry.current()
      revoke!(active)
      require_both!(true)

      body = conn |> get(~p"/api/provenance/public-key") |> json_response(503)
      assert [%{"key_id" => id, "alg" => "ml-dsa-65"}] = body["additional_keys"]
      assert id == key_id(public)
      assert body["required_signatures"] == ["rsa-sha256", "ml-dsa-65"]

      KilnCMS.Test.ProvenanceKeys.lose_signing_keys_table!()
      body = conn |> get(~p"/api/provenance/public-key") |> json_response(503)
      refute Map.has_key?(body, "additional_keys")
      assert body["revoked"] == [active]
    end

    test "a manifest signed with a revoked key is unverifiable, with reason revoked_key",
         %{conn: conn} do
      slug = published_page()
      retired = rotate_keeping_retired!()

      body = conn |> get("/api/provenance/verify/page/#{slug}") |> json_response(200)
      assert body["status"] == "verified"
      assert Map.has_key?(body, "reason")
      assert body["reason"] == nil

      revoke!(retired)

      body = conn |> get("/api/provenance/verify/page/#{slug}") |> json_response(200)
      assert body["status"] == "unverifiable"
      assert body["reason"] == "revoked_key"
      assert body["key_id"] == retired
      assert body["authentic"] == nil
    end
  end

  describe "an unavailable signing key" do
    defp set_signing_key!(source) do
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)
      Application.put_env(:kiln_cms, KilnCMS.Provenance, Keyword.put(cfg, :signing_key, source))
    end

    defp unavailable_detail(conn, path) do
      assert %{"errors" => [%{"code" => "provenance_unavailable", "detail" => detail}]} =
               conn |> get(path) |> json_response(503)

      detail
    end

    test "key material set as the source is never echoed into the 503", %{conn: conn} do
      pem = KilnCMS.Keys.generate_rsa_pem()
      set_signing_key!(pem)

      {_, log} =
        with_log(fn ->
          detail = unavailable_detail(conn, "/api/provenance/public-key")
          assert detail == "Signing key unavailable."
        end)

      # The server log names the shape of the mistake, never the value.
      assert log =~ "is a string"
      refute log =~ "BEGIN"
    end

    test "doesn't stop a manifest that was stored from being served", %{conn: conn} do
      slug = published_page()
      set_signing_key!({:env, %{"var" => "KILN_TEST_PROV_GONE"}})
      KilnCMS.Provenance.forget_stored_key()

      assert %{"signature" => _} =
               conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(200)

      body = conn |> get(~p"/api/provenance/page/#{slug}/verify") |> json_response(200)
      assert %{"verified" => false, "signatures" => [%{"result" => "unknown_key"}]} = body
    end

    test "an unreadable key file's path is not in the 503", %{conn: conn} do
      path = "/nonexistent/kiln-prov-#{System.unique_integer([:positive])}.pem"
      set_signing_key!({:file, %{"path" => path}})

      detail = unavailable_detail(conn, "/api/provenance/public-key")
      refute detail =~ path
      refute detail =~ "nonexistent"
    end

    test "a cause is logged once, and again after the key has recovered", %{conn: conn} do
      good = Application.get_env(:kiln_cms, KilnCMS.Provenance)[:signing_key]
      path = "/nonexistent/kiln-prov-latch-#{System.unique_integer([:positive])}.pem"
      fail = fn -> get(conn, ~p"/api/provenance/public-key") |> json_response(503) end
      count = fn log -> log |> String.split(path) |> length() |> Kernel.-(1) end

      set_signing_key!({:file, %{"path" => path}})
      {_, log} = with_log(fn -> for _ <- 1..3, do: fail.() end)
      assert count.(log) == 1

      set_signing_key!(good)
      assert conn |> get(~p"/api/provenance/public-key") |> json_response(200)

      set_signing_key!({:file, %{"path" => path}})
      {_, log} = with_log(fn -> fail.() end)
      assert count.(log) == 1
    end

    test "an unset variable's name is not in the 503", %{conn: conn} do
      var = "KILN_TEST_PROV_UNSET_#{System.unique_integer([:positive])}"
      set_signing_key!({:env, %{"var" => var}})
      KilnCMS.Provenance.forget_stored_key()

      detail = unavailable_detail(conn, "/api/provenance/public-key")
      refute detail =~ var
    end
  end

  test "advertises the manifest URL on the delivery response", %{conn: conn} do
    slug = published_page()
    served = get(conn, ~p"/api/content/page/#{slug}")
    assert json_response(served, 200)
    assert [url] = get_resp_header(served, "x-kiln-provenance")
    assert url == "/api/provenance/page/#{slug}?surface=json"
  end

  describe "GET /api/provenance/verify/:type/:slug (#1929)" do
    defp status(conn, slug, query \\ "") do
      conn |> get("/api/provenance/verify/page/#{slug}#{query}")
    end

    # The stored row, as the engine wrote it. SQL so the test reaches past
    # every cache to the bytes a tamperer would change.
    defp artifact_sql!(sql, slug) do
      KilnCMS.Repo.query!(
        """
        UPDATE published_artifacts a SET #{sql}
        FROM pages p
        WHERE a.document_id = p.id AND p.slug = $1 AND a.surface = 'json'
        """,
        [slug]
      )

      KilnCMS.Firing.Cache.clear()
    end

    test "a freshly fired artifact is verified, anonymously and cacheably", %{conn: conn} do
      slug = published_page()
      conn = status(conn, slug)
      body = json_response(conn, 200)

      assert body["status"] == "verified"
      assert body["type"] == "page"
      assert body["slug"] == slug
      assert body["surface"] == "json"
      assert body["unaltered"] == true and body["authentic"] == true
      assert body["key_id"] =~ ~r/^sha256:/

      assert body["signatures"] == [
               %{"alg" => "rsa-sha256", "key_id" => body["key_id"], "result" => "valid"}
             ]

      assert body["claim"]["signer"] == "Kiln Editorial"
      assert ["public, max-age=60"] = get_resp_header(conn, "cache-control")
    end

    test "a verdict that couldn't look a key up is not cached", %{conn: conn} do
      slug = published_page()
      manifest = conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(200)
      rsa = Map.take(manifest["signature"], ["alg", "key_id"])
      other = %{"alg" => "ml-dsa-65", "key_id" => key_id(public_only())}
      unsigned = manifest |> Map.delete("signature") |> Map.put("signed_with", [rsa, other])

      {:ok, value} =
        unsigned |> KilnCMS.Provenance.Canonical.encode() |> KilnCMS.Provenance.Signer.sign()

      signature =
        Map.merge(rsa, %{"value" => value, "additional" => [Map.put(other, "value", "AAAA")]})

      json = unsigned |> Map.put("signature", signature) |> Jason.encode!()
      artifact_sql!("manifest = $json$#{json}$json$::jsonb", slug)

      known = status(conn, slug)
      assert %{"status" => "unverifiable", "reason" => "unknown_key"} = json_response(known, 200)
      assert get_resp_header(known, "cache-control") == ["public, max-age=60"]

      KilnCMS.Repo.query!(
        "ALTER TABLE provenance_signing_keys RENAME TO provenance_signing_keys_gone"
      )

      unread = status(conn, slug)
      assert %{"status" => "unverifiable", "reason" => nil} = json_response(unread, 200)
      assert get_resp_header(unread, "cache-control") == ["no-store"]
    end

    test "a body changed after it was fired is tampered", %{conn: conn} do
      slug = published_page()
      artifact_sql!("body = jsonb_set(a.body, '{title}', '\"Forged\"')", slug)

      body = conn |> status(slug) |> json_response(200)
      assert body["status"] == "tampered"
      assert body["unaltered"] == false
    end

    test "a forged signature is tampered", %{conn: conn} do
      slug = published_page()
      forged = Base.encode64(:crypto.strong_rand_bytes(256))

      artifact_sql!(
        "manifest = jsonb_set(a.manifest, '{signature,value}', to_jsonb('#{forged}'::text))",
        slug
      )

      body = conn |> status(slug) |> json_response(200)
      assert body["status"] == "tampered"
      assert body["authentic"] == false
    end

    test "an artifact fired with no manifest is unsigned, not refused", %{conn: conn} do
      slug = published_page()
      artifact_sql!("manifest = NULL", slug)

      body = conn |> status(slug) |> json_response(200)
      assert body["status"] == "unsigned"
      assert body["key_id"] == nil
      assert body["signatures"] == []
      # And the content itself is still served.
      assert conn |> get(~p"/api/content/page/#{slug}") |> json_response(200)
    end

    test "a second signature by a key we don't hold is unverifiable, and named", %{conn: conn} do
      slug = published_page()
      {:ok, rsa_pem} = KilnCMS.Keys.fetch(:provenance)
      {:ok, rsa} = KilnCMS.Keys.Signing.private_from_pem(rsa_pem)
      public = public_only()

      %{rows: [[body]]} =
        KilnCMS.Repo.query!(
          "SELECT a.body FROM published_artifacts a JOIN pages p ON p.id = a.document_id WHERE p.slug = $1 AND a.surface = 'json'",
          [slug]
        )

      manifest = Jason.encode!(KilnCMS.Test.ProvenanceKeys.sign([rsa, public], body))
      artifact_sql!("manifest = '#{manifest}'::jsonb", slug)

      body = conn |> status(slug) |> json_response(200)
      assert body["status"] == "unverifiable"
      assert body["reason"] == "unknown_key"
      assert body["key_id"] == key_id(rsa)

      assert [%{"result" => "valid"}, %{"result" => "unknown_key", "alg" => "ml-dsa-65"} = second] =
               body["signatures"]

      assert second["key_id"] == key_id(public)
    end

    test "a stored manifest of any shape is a verdict, not a 500", %{conn: conn} do
      slug = published_page()

      for manifest <- [~s({}), ~s({"signature": 1}), ~s({"signature": {"additional": 1}})] do
        artifact_sql!("manifest = '#{manifest}'::jsonb", slug)
        body = conn |> status(slug) |> json_response(200)
        assert body["status"] == "tampered"
        assert body["signatures"] == []
        assert body["key_id"] == nil
      end
    end

    test "a manifest from a key this instance no longer holds is unverifiable", %{conn: conn} do
      slug = published_page()

      # Rotate to a new key without registering the old one as retired.
      pem = KilnCMS.Keys.generate_rsa_pem()
      var = "KILN_TEST_PROV_ROT_#{System.unique_integer([:positive])}"
      System.put_env(var, pem)
      on_exit(fn -> System.delete_env(var) end)
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Provenance,
        Keyword.put(cfg, :signing_key, {:env, %{"var" => var}})
      )

      body = conn |> status(slug) |> json_response(200)
      assert body["status"] == "unverifiable"
      # Additive: `status` keeps its closed set and `reason` says which kind.
      assert body["reason"] == "unknown_key"
    end

    test "?surface= picks the artifact, and an unknown one 404s", %{conn: conn} do
      slug = published_page()

      assert conn |> status(slug, "?surface=web") |> json_response(200) |> Map.fetch!("surface") ==
               "web"

      assert conn |> status(slug, "?surface=nope") |> json_response(404)
    end

    test "the manifest endpoint serves the manifest stored at fire time", %{conn: conn} do
      slug = published_page()
      manifest = conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(200)

      %{rows: [[stored]]} =
        KilnCMS.Repo.query!(
          "SELECT a.manifest FROM published_artifacts a JOIN pages p ON p.id = a.document_id WHERE p.slug = $1 AND a.surface = 'json'",
          [slug]
        )

      assert manifest == stored
    end

    test "404s when provenance is switched off", %{conn: conn} do
      slug = published_page()
      cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)
      Application.put_env(:kiln_cms, KilnCMS.Provenance, Keyword.put(cfg, :enabled, false))

      assert %{"errors" => [%{"code" => "provenance_disabled"}]} =
               conn |> status(slug) |> json_response(404)
    end
  end

  describe "a manifest made for something else" do
    @surfaces ~w(web json json_ld llm)

    # What a database writer can do without a key: another row's body and
    # manifest, both as they are.
    defp copy!({from, from_surface}, {to, to_surface}) do
      KilnCMS.Repo.query!(
        """
        UPDATE published_artifacts a
        SET body = b.body, manifest = b.manifest, manifest_key_ids = b.manifest_key_ids
        FROM published_artifacts b, pages p, pages q
        WHERE a.document_id = p.id AND p.slug = $1 AND p.locale = $2 AND a.surface = $3
          AND b.document_id = q.id AND q.slug = $4 AND q.locale = $5 AND b.surface = $6
        """,
        [to.slug, to.locale, to_surface, from.slug, from.locale, from_surface]
      )
      |> then(&assert &1.num_rows == 1)

      KilnCMS.Firing.Cache.clear()
    end

    # The manifests as 1.19.0 made them: signed, and naming no id or locale.
    defp as_1_19!(page) do
      for surface <- @surfaces do
        where =
          "FROM pages p WHERE a.document_id = p.id AND p.slug = $1 AND p.locale = $2 " <>
            "AND a.surface = $3"

        args = [page.slug, page.locale, surface]

        %{rows: [[manifest]]} =
          KilnCMS.Repo.query!(
            "SELECT a.manifest FROM published_artifacts a, pages p " <>
              String.replace_prefix(where, "FROM pages p ", ""),
            args
          )

        unsigned =
          manifest
          |> Map.delete("signature")
          |> Map.update!("artifact", &Map.drop(&1, ["id", "locale"]))

        {:ok, value} =
          unsigned |> KilnCMS.Provenance.Canonical.encode() |> KilnCMS.Provenance.Signer.sign()

        signature = %{manifest["signature"] | "value" => value}

        KilnCMS.Repo.query!(
          "UPDATE published_artifacts a SET manifest = $4 " <> where,
          args ++ [Map.put(unsigned, "signature", signature)]
        )
      end

      KilnCMS.Firing.Cache.clear()
      page
    end

    defp page(attrs \\ %{}) do
      %{slug: published_page(attrs), locale: attrs[:locale] || KilnCMS.I18n.default_locale()}
    end

    defp verdict(conn, page, surface) do
      query = "?surface=#{surface}&locale=#{page.locale}"

      short =
        conn |> get("/api/provenance/page/#{page.slug}/verify#{query}") |> json_response(200)

      body = conn |> get("/api/provenance/verify/page/#{page.slug}#{query}") |> json_response(200)

      assert short["verified"] == (body["status"] == "verified")
      for field <- ["unaltered", "authentic"], do: assert(short[field] == body[field])
      {body["status"], body["reason"], body["unaltered"]}
    end

    @verified {"verified", nil, true}
    @other {"unverifiable", "other_document", nil}

    test "names the document it is for", %{conn: conn} do
      page = page()
      row = KilnCMS.Repo.get_by!(KilnCMS.CMS.Page, slug: page.slug)
      manifest = conn |> get("/api/provenance/page/#{page.slug}") |> json_response(200)
      assert %{"id" => id, "locale" => locale} = manifest["artifact"]
      assert {id, locale} == {row.id, row.locale}
    end

    test "copied from another page is not verified, on any surface", %{conn: conn} do
      {one, two} = {page(), page()}

      for surface <- @surfaces do
        assert verdict(conn, two, surface) == @verified
        copy!({one, surface}, {two, surface})
        assert verdict(conn, two, surface) == @other
        assert verdict(conn, one, surface) == @verified
      end
    end

    test "copied from the same page in another language is not verified", %{conn: conn} do
      one = page()
      two = page(%{slug: one.slug, locale: "fr"})
      assert verdict(conn, two, "web") == @verified
      copy!({one, "web"}, {two, "web"})
      assert verdict(conn, two, "web") == @other
    end

    test "copied from another surface of the page is not verified", %{conn: conn} do
      page = page()
      copy!({page, "json"}, {page, "web"})
      assert verdict(conn, page, "web") == @other
    end

    test "from before manifests named an id goes by its slug and type", %{conn: conn} do
      {one, two} = {as_1_19!(page()), as_1_19!(page())}
      for surface <- @surfaces, do: assert(verdict(conn, one, surface) == @verified)

      for surface <- @surfaces do
        copy!({one, surface}, {two, surface})
        assert verdict(conn, two, surface) == @other
      end

      # Same slug and type in another language: only the JSON body, which carries the
      # document's id, tells such old ones apart.
      three = as_1_19!(page(%{slug: one.slug, locale: "fr"}))
      copy!({one, "json"}, {three, "json"})
      assert verdict(conn, three, "json") == @other

      # What docs/provenance.md says about the others.
      copy!({one, "web"}, {three, "web"})
      assert verdict(conn, three, "web") == @verified
    end

    # The document's own row moved to another address, its artifacts left as they are.
    test "is not verified at another address until it is fired there", %{conn: conn} do
      for {column, value} <- [{"slug", "moved"}, {"locale", "fr"}] do
        page = page()
        value = if column == "slug", do: "moved-#{page.slug}", else: value
        row = KilnCMS.Repo.get_by!(KilnCMS.CMS.Page, slug: page.slug)
        KilnCMS.Repo.query!("UPDATE pages SET #{column} = $1 WHERE slug = $2", [value, page.slug])
        moved = Map.put(page, String.to_existing_atom(column), value)
        for surface <- @surfaces, do: assert(verdict(conn, moved, surface) == @other)

        {:ok, 1} =
          KilnCMS.Firing.refire("page", [row.id],
            actor: KilnCMS.SystemActor.new(:overlay),
            tenant: KilnCMS.Accounts.default_org_id()
          )

        KilnCMS.DataCase.drain_oban()
        for surface <- @surfaces, do: assert(verdict(conn, moved, surface) == @verified)
      end
    end

    test "whose type name is unknown is not cached", %{conn: conn} do
      page = page()
      row = KilnCMS.Repo.get_by!(KilnCMS.CMS.Page, slug: page.slug)

      {:ok, artifact} =
        KilnCMS.Firing.get_artifact(:page, row.id, :web, authorize?: false, tenant: row.org_id)

      entry =
        struct(
          KilnCMS.CMS.Entry,
          Map.merge(Map.take(row, [:id, :slug, :locale, :org_id]), %{
            type_definition_id: Ash.UUID.generate()
          })
        )

      {:ok, nameless} = KilnCMS.Provenance.manifest_for(artifact, entry)

      KilnCMS.Repo.query!(
        "UPDATE published_artifacts SET manifest = $1 WHERE document_id = $2 AND surface = 'web'",
        [nameless, Ecto.UUID.dump!(row.id)]
      )

      KilnCMS.Firing.Cache.clear()

      conn = get(conn, "/api/provenance/verify/page/#{page.slug}?surface=web")
      assert %{"status" => "unverifiable", "reason" => nil} = json_response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["no-store"]
    end

    test "for a document of another type with the same id is not verified" do
      slug = page().slug
      row = KilnCMS.Repo.get_by!(KilnCMS.CMS.Page, slug: slug)

      {:ok, artifact} =
        KilnCMS.Firing.get_artifact(:page, row.id, :web, authorize?: false, tenant: row.org_id)

      post = struct(KilnCMS.CMS.Post, Map.take(row, [:id, :slug, :locale, :org_id]))
      assert {:verified, _} = KilnCMS.Provenance.verdict(artifact, row)

      assert {:unverifiable, %{"reason" => "other_document"}} =
               KilnCMS.Provenance.verdict(artifact, post)

      # A dynamic type whose name can't be read says nothing either way.
      entry =
        struct(
          KilnCMS.CMS.Entry,
          Map.merge(Map.take(row, [:id, :slug, :locale, :org_id]), %{
            type_definition_id: Ash.UUID.generate()
          })
        )

      assert {:unverifiable, %{"reason" => nil}} = KilnCMS.Provenance.verdict(artifact, entry)

      # Nor does a manifest made while it couldn't, not even to itself.
      {:ok, nameless} = KilnCMS.Provenance.manifest_for(artifact, entry)
      assert nameless["artifact"]["type"] == "entry"
      artifact = %{artifact | manifest: nameless}

      for document <- [entry, row] do
        assert {:unverifiable, %{"reason" => nil}} =
                 KilnCMS.Provenance.verdict(artifact, document)
      end
    end

    test "that was changed as well is tampered", %{conn: conn} do
      {one, two} = {page(), page()}
      copy!({one, "json"}, {two, "json"})
      artifact = "body = jsonb_set(a.body, '{title}', '\"Forged\"')"
      artifact_sql!(artifact, two.slug)
      assert {"tampered", nil, false} = verdict(conn, two, "json")
    end
  end

  describe "only the manifest stored at fire time" do
    setup do
      %{slug: published_page()}
    end

    defp change!(slug, sql \\ "") do
      artifact_sql!("body = jsonb_set(a.body, '{title}', '\"Changed\"')" <> sql, slug)
    end

    defp server_side(conn, slug) do
      conn |> get("/api/provenance/page/#{slug}/verify") |> json_response(200)
    end

    @nothing %{
      "verified" => false,
      "unaltered" => nil,
      "authentic" => nil,
      "key_id" => nil,
      "claim" => nil,
      "signatures" => []
    }

    test "is served, and there is a 404 when there is none", %{conn: conn, slug: slug} do
      change!(slug, ", manifest = NULL")

      body = conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(404)
      assert %{"errors" => [%{"code" => "unsigned"}]} = body
      assert Map.keys(body) == ["errors"]

      # It is per surface: the others still have theirs.
      assert %{"signature" => _} =
               conn |> get(~p"/api/provenance/page/#{slug}?surface=web") |> json_response(200)
    end

    test "decides what server-side verify says", %{conn: conn, slug: slug} do
      assert %{"verified" => true} = server_side(conn, slug)

      change!(slug)
      body = server_side(conn, slug)
      assert %{"verified" => false, "unaltered" => false, "authentic" => true} = body
      assert body["claim"]["signer"] == "Kiln Editorial"

      artifact_sql!("manifest = NULL", slug)
      assert server_side(conn, slug) == @nothing
    end

    test "is an answer, whatever its shape", %{conn: conn, slug: slug} do
      for manifest <- [~s({}), ~s({"signature": 1}), ~s({"signature": {"additional": 1}})] do
        artifact_sql!("manifest = '#{manifest}'::jsonb", slug)
        assert server_side(conn, slug) == @nothing

        assert conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(200) ==
                 Jason.decode!(manifest)
      end
    end

    test "by a revoked key is not verified", %{conn: conn, slug: slug} do
      {:ok, %{key_id: id}} = KilnCMS.Provenance.KeyRegistry.current()
      revoke!(id)

      assert %{
               "verified" => false,
               "key_id" => ^id,
               "signatures" => [%{"result" => "revoked_key"}]
             } =
               server_side(conn, slug)
    end

    test "comes back, with the document's own content, by firing it again", ctx do
      change!(ctx.slug, ", manifest = NULL")
      page = KilnCMS.Repo.get_by!(KilnCMS.CMS.Page, slug: ctx.slug)

      assert {:ok, 1} =
               KilnCMS.Firing.refire("page", [page.id],
                 actor: KilnCMS.SystemActor.new(:overlay),
                 tenant: KilnCMS.Accounts.default_org_id()
               )

      assert_signed_afresh(ctx)
    end

    test "comes back the same way for an artifact in an older format", ctx do
      change!(ctx.slug, ", manifest = NULL, format_version = 1")
      assert ctx.conn |> get(~p"/api/provenance/page/#{ctx.slug}") |> json_response(404)
      assert_signed_afresh(ctx)
    end

    defp assert_signed_afresh(%{conn: conn, slug: slug}) do
      KilnCMS.DataCase.drain_oban()
      KilnCMS.Firing.Cache.clear()

      assert %{"signature" => _} =
               conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(200)

      assert %{"verified" => true} = server_side(conn, slug)

      assert %{"title" => "Trusted"} =
               conn |> get(~p"/api/content/page/#{slug}") |> json_response(200)
    end
  end

  test "404s for unknown content", %{conn: conn} do
    assert conn |> get(~p"/api/provenance/page/does-not-exist") |> json_response(404)
    assert conn |> get(~p"/api/provenance/widget/whatever") |> json_response(404)
  end

  test "all endpoints 404 when provenance is disabled", %{conn: conn} do
    slug = published_page()
    cfg = Application.get_env(:kiln_cms, KilnCMS.Provenance)
    Application.put_env(:kiln_cms, KilnCMS.Provenance, Keyword.put(cfg, :enabled, false))

    assert %{"errors" => [%{"code" => "provenance_disabled"}]} =
             conn |> get(~p"/api/provenance/page/#{slug}") |> json_response(404)

    assert conn |> get(~p"/api/provenance/public-key") |> json_response(404)
    # And the delivery response no longer advertises a manifest.
    served = get(conn, ~p"/api/content/page/#{slug}")
    assert get_resp_header(served, "x-kiln-provenance") == []
  end
end
