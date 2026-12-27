defmodule KilnCMSWeb.ProvenanceController do
  @moduledoc """
  Public verification surface for signed, provenance-verified content (#340).

  - `GET /api/provenance/:type/:slug?surface=json` — the **detached manifest**:
    a signed hash of the artifact bound to a claim (signer, AI-disclosure,
    origin, version, timestamp). A consumer recomputes the artifact's canonical
    hash, checks it against the manifest, and verifies the signature against the
    published public key — proving the content is unaltered and came from us.
  - `GET /api/provenance/:type/:slug/verify?surface=json` — server-side
    convenience: re-runs that verification against the current artifact and
    returns a verdict plus the attested claim.
  - `GET /api/provenance/public-key` — the signing key's public half (PEM +
    base64 SPKI DER + fingerprint) for offline verification, with every other
    key that still verifies: RSA ones in `keys`, ML-DSA-65 ones in
    `additional_keys` (#3829). `required_signatures` names the algorithms a
    manifest needs a signature by to be verified here
    (`KilnCMS.Provenance.required_signatures/0`).
  - `GET /api/provenance/verify/:type/:slug?surface=json` (#1929) — the
    served artifact checked against the manifest stored when it was fired:
    `verified`, `tampered`, `unsigned` (nothing was signed) or `unverifiable`
    (signed with a key this instance no longer holds or has revoked, or, with
    both signatures required, without an ML-DSA-65 signature it can check;
    `reason` says which). Anonymous and cacheable, and it answers for every
    published document, signed or not. Unlike `…/verify` above, it can fail:
    that one re-derives the manifest from the body it then checks.

  Both verdicts list what came of each signature in `signatures`
  (`t:KilnCMS.Provenance.Verdict.signature/0`).

  All routes 404 when provenance is disabled (`KilnCMS.Provenance.enabled?/0`).
  """
  use KilnCMSWeb, :controller

  require Logger

  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Firing
  alias KilnCMS.Firing.Delivery
  alias KilnCMS.Firing.Engine
  alias KilnCMS.Provenance
  alias KilnCMSWeb.ApiError
  alias KilnCMSWeb.Params

  @surfaces KilnCMS.Firing.Surfaces.name_map()
  @max_age_seconds 300

  # What the 503 log lines below were last said about. Two, because the public
  # key can be answered while no manifest Kiln makes would be verified: one
  # would be cleared by every request for the key.
  @latch {__MODULE__, :unavailable_logged}
  @verdict_latch {__MODULE__, :unverified_logged}

  def public_key(conn, _params) do
    if Provenance.enabled?() do
      case Provenance.Signer.public_key_info() do
        {:ok, info} ->
          signing_recovered()

          conn
          |> put_resp_header("cache-control", public_key_cache_control(info))
          |> json(info)

        # The active key is revoked and nothing replaces it yet. Still a 503
        # (the active-key fields have nothing true to say), but a consumer that
        # cached the old key learns to stop trusting it, and when to ask again.
        # What was signed with ML-DSA-65 too still verifies, so it also gets
        # those keys.
        {:error, {:revoked_key_id, _key_id} = reason} ->
          conn
          |> put_resp_header("retry-after", "#{@max_age_seconds}")
          |> unavailable(reason, Provenance.Signer.trust_info())

        {:error, reason} ->
          unavailable(conn, reason)
      end
    else
      disabled(conn)
    end
  end

  # An answer missing the keys that could not be read is for this caller only.
  defp public_key_cache_control(%{"additional_keys" => _read}),
    do: "public, max-age=#{@max_age_seconds}"

  defp public_key_cache_control(_incomplete), do: "no-store"

  # The manifest stored at fire time when there is one (#1929). An artifact
  # fired before 1.7 has none and gets one derived from its body, as before.
  def manifest(conn, params) do
    with_artifact(conn, params, fn record, artifact ->
      case stored_or_derived(artifact, record) do
        {:ok, manifest} ->
          conn
          |> put_resp_header("cache-control", "public, max-age=#{@max_age_seconds}")
          |> json(manifest)

        {:error, reason} ->
          unavailable(conn, reason)
      end
    end)
  end

  # Short: a re-fire replaces the artifact and its manifest, and a verdict
  # should not outlive the body it describes by long.
  @status_max_age_seconds 60

  def status(conn, params) do
    with_artifact(conn, params, fn record, artifact ->
      {status, result} = Provenance.verdict(artifact)
      manifest = artifact.manifest || %{}

      conn
      |> put_resp_header("cache-control", status_cache_control(result))
      |> json(%{
        "status" => Atom.to_string(status),
        "type" => Engine.public_type(record),
        "slug" => record.slug,
        "locale" => record.locale,
        "surface" => Atom.to_string(artifact.surface),
        "version" => artifact.source_version_id,
        "fired_at" => artifact.fired_at,
        "key_id" => signing_key_id(manifest),
        # Why an `unverifiable` artifact could not be verified: "unknown_key"
        # (a key this instance does not hold), "revoked_key" (one it no
        # longer trusts), or with both signatures required
        # "signature_required" (there is no ML-DSA-65 one) or
        # "signature_not_checked" (this server can't check it). `null` when the
        # keys could not be read just now, and for every other status.
        "reason" => result && result["reason"],
        "unaltered" => result && result["unaltered"],
        "authentic" => result && result["authentic"],
        # Each signature's own outcome. Empty when there is no manifest, or
        # none that can be read.
        "signatures" => (result && result["signatures"]) || [],
        "claim" => manifest["claim"]
      })
    end)
  end

  # Keys that can't be read just now may be readable for the next caller.
  defp status_cache_control(%{"signatures" => signatures}) do
    if Enum.any?(signatures, &(&1["result"] == "key_unavailable")),
      do: "no-store",
      else: "public, max-age=#{@status_max_age_seconds}"
  end

  defp status_cache_control(_no_signatures), do: "public, max-age=#{@status_max_age_seconds}"

  defp signing_key_id(%{"signature" => %{"key_id" => key_id}}), do: key_id
  defp signing_key_id(_none), do: nil

  defp stored_or_derived(%{manifest: %{} = manifest}, _record), do: {:ok, manifest}
  defp stored_or_derived(artifact, record), do: Provenance.manifest_for(artifact, record)

  def verify(conn, params) do
    with_artifact(conn, params, fn record, artifact ->
      with {:ok, manifest} <- Provenance.manifest_for(artifact, record),
           {:ok, verdict} <- Provenance.verify(manifest, artifact.body) do
        signing_recovered()
        signing_recovered(@verdict_latch)
        json(conn, verdict)
      else
        # Also when Kiln can only make a manifest it would not accept itself:
        # both signatures are required and there is no ML-DSA-65 key.
        {:error, reason} -> unavailable(conn, reason)
      end
    end)
  end

  # Resolve the published record + its fired artifact row, then hand both to
  # `fun`. Mirrors ArtifactController's lookup, but reads the artifact *row*
  # (not just the body) since the manifest needs `fired_at`/`source_version_id`.
  defp with_artifact(conn, %{"type" => type, "slug" => slug} = params, fun) do
    if Provenance.enabled?() do
      locale = Params.string(params, "locale", KilnCMS.I18n.default_locale())
      surface = Map.get(@surfaces, params["surface"] || "json")
      org_id = KilnCMSWeb.Tenant.current_org_id(conn)

      with false <- is_nil(surface),
           ct when not is_nil(ct) <- ContentTypes.get(type, org_id),
           {:ok, record} <- Delivery.published(org_id, ct.type, slug, locale),
           {:ok, artifact} <- artifact_row(record, surface) do
        fun.(record, artifact)
      else
        _ -> ApiError.send(conn, :not_found, "not_found", "No provenance for this content.")
      end
    else
      disabled(conn)
    end
  end

  # The manifest needs the artifact *row* (`fired_at`/`source_version_id`), not
  # just the body Delivery.read_artifact returns, so read the row here.
  defp artifact_row(record, surface) do
    type = Engine.document_type(record)

    # `record.org_id` is the request tenant (resolved through Delivery.published/4).
    #
    # authorize?: false — no actor on this public endpoint, and the artifact's
    # read policy (`DocumentReadable`) re-asks a question already answered —
    # `record` came back from the published, public-audience delivery read, so
    # this is the artifact of a document the anonymous reader may see; `tenant:`
    # and the `record.id` argument pin it to that one row.
    case Firing.get_artifact(type, record.id, surface, authorize?: false, tenant: record.org_id) do
      {:ok, %_{} = artifact} ->
        # The third artifact reader, and it migrates like the other two (#615).
        # Without this, a document read only through provenance never converges:
        # its manifest would keep attesting to an old shape while /api/content
        # serves the new one for the same document. The manifest returned by THIS
        # request still describes the body just read, which is the body currently
        # served — the re-fire lands behind it, as on the delivery path.
        Engine.migrate_if_stale(record.org_id, type, record.id, artifact)
        {:ok, artifact}

      _ ->
        :error
    end
  end

  defp disabled(conn),
    do:
      ApiError.send(conn, :not_found, "provenance_disabled", "Content provenance is not enabled.")

  # A fixed sentence for anonymous callers. The cause names the server's own
  # configuration (a file path, a variable, a key id), so it goes to the server
  # log instead.
  #
  # `extra` is merged beside `errors`: public facts only (the revoked key ids),
  # never anything read from the key's configuration.
  defp unavailable(conn, reason, extra \\ %{}) do
    log_unavailable(reason)

    body =
      :service_unavailable
      |> ApiError.body("provenance_unavailable", "Signing key unavailable.")
      |> Map.merge(extra)

    conn
    |> put_status(:service_unavailable)
    |> json(body)
  end

  # Once per distinct cause on this node, not once per request: an endpoint
  # answering 503 to every caller would otherwise repeat the same line for
  # each of them. The stored value changes only when the cause does.
  defp log_unavailable(reason) do
    detail = KilnCMS.Keys.describe_error(reason)
    latch = latch(reason)

    if :persistent_term.get(latch, nil) != detail do
      :persistent_term.put(latch, detail)
      Logger.warning("Provenance endpoint answered 503, signing key unavailable: " <> detail)
    end
  end

  defp latch(reason)
       when reason in [:signature_required, :signature_not_checked, :keys_unavailable],
       do: @verdict_latch

  defp latch(_key_unresolved), do: @latch

  # The key resolved again: a later return of the same cause is news and is
  # logged again. Erased only when set, because every `:persistent_term`
  # write is felt by the whole node.
  defp signing_recovered(latch \\ @latch) do
    if :persistent_term.get(latch, nil), do: :persistent_term.erase(latch)
    :ok
  end
end
