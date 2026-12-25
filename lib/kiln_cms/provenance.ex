defmodule KilnCMS.Provenance do
  @moduledoc """
  Cryptographically signed, provenance-verified content (#340).

  Every fired `:web`/`:json`/`:json_ld` artifact can carry a **detached,
  signed manifest** — C2PA-*style* (adapted from C2PA's media-asset model to
  HTML/JSON *content* artifacts): a signed hash binding the exact bytes to a
  claim (signer identity, AI-generation disclosure, origin, version, timestamp).
  A consumer independently verifies "this exact content came from us, unaltered,
  at version N, disclosed as human/AI" against a published public key.

  Manifests are derived *statelessly* from the immutable artifact (no extra
  table, the firing hot path is untouched): re-deriving a manifest for the same
  artifact yields the same bytes, because the artifact is immutable per publish
  and the signature is deterministic. A later phase may persist manifests at
  fire-time to pin the signer/key as-of-publish (see docs/provenance.md).

  **On by default since 1.7** (#1929). `/setup` generates a signing key
  (`KilnCMS.Provenance.Settings`) unless one is mounted, and every fire stores
  the artifact's signed manifest beside it (`sign_fired/4`), so
  `GET /api/provenance/verify/:type/:slug` can tell `verified` from `tampered`.
  An install with no key keeps working: its artifacts are `unsigned`, never
  refused, and the console says which variable to set. `enabled: false`
  (`KILN_PROVENANCE_ENABLED=false`) still turns all of it off and 404s the
  endpoints.
  """

  alias KilnCMS.Firing.Engine
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.Verdict

  @manifest_version "1.0"
  @disclosures ~w(human ai_assisted ai_generated)

  @doc "Whether signed provenance is enabled (`config … KilnCMS.Provenance, enabled:`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true)

  @doc """
  The PEM of the key `/setup` generated, decrypted, or `{:error,
  :no_key_generated}`. Read as the system: signing has no actor of its own.

  `{:error, :decrypt_failed}` when the row exists but none of the configured
  `SECRET_KEY_BASE`s opens it (#3699): the secret was rotated without
  `mix kiln.vault.reencrypt` and the old value is gone. That is logged once
  per node, not once per fire, with the recovery step.

  Cached once found. The row has no update action, so the key it holds never
  changes; a miss is not cached, so a key generated later is picked up on the
  next fire.
  """
  @spec stored_key() :: {:ok, binary()} | {:error, term()}
  def stored_key do
    case :persistent_term.get({__MODULE__, :stored_key}, nil) do
      nil -> read_stored_key()
      pem -> {:ok, pem}
    end
  end

  defp read_stored_key do
    # authorize?: false — the signer reads key material as the system, the
    # way `KilnCMS.Billing.get_settings/0` reads its credentials; the row's
    # policy is for people (platform admins).
    with {:ok, %{private_key_encrypted: encrypted}} <-
           KilnCMS.Firing.get_provenance_settings(authorize?: false),
         {:ok, pem} <- KilnCMS.Keys.Vault.decrypt(encrypted) do
      :persistent_term.put({__MODULE__, :stored_key}, pem)
      {:ok, pem}
    else
      {:error, :decrypt_failed} = error ->
        warn_undecryptable_once()
        error

      _none ->
        {:error, :no_key_generated}
    end
  rescue
    # No table yet (a release whose migration has not run): no key.
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> {:error, :no_key_generated}
  end

  # Every fire with no mounted key reads the row again (a miss is not cached),
  # so without the flag an undecryptable key would log once per fire.
  defp warn_undecryptable_once do
    unless :persistent_term.get({__MODULE__, :undecryptable_logged}, false) do
      :persistent_term.put({__MODULE__, :undecryptable_logged}, true)

      require Logger

      Logger.warning(
        "Provenance: the generated signing key cannot be decrypted with SECRET_KEY_BASE " <>
          "(was it rotated without mix kiln.vault.reencrypt?). Unless a key is mounted, " <>
          "new fires are served unsigned. " <> undecryptable_recovery()
      )
    end

    :ok
  end

  # The console strip (`KilnCMSWeb.OverviewLive`) says the same, translated.
  defp undecryptable_recovery do
    "Set PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt, " <>
      "or, if it is lost, mount a new key with KILN_PROVENANCE_KEY_FILE and register the " <>
      "stored key's public half (SELECT public_key_pem FROM provenance_settings) in " <>
      "KILN_PROVENANCE_RETIRED_KEY_FILES so what it signed still verifies."
  end

  @doc false
  # Tests that generate and drop keys; the staging scrub, which removes the key
  # on a clone (`KilnCMS.Staging.Scrub`, #2974); and the worker that generates
  # staging's own. Node-local: other nodes keep their cache until restarted.
  # Also re-arms the undecryptable-key warning, and the ones about ignored
  # `SigningKey` rows, so a key that goes bad again after this is reported again.
  def forget_stored_key do
    KilnCMS.Provenance.StoredKeys.forget_logged()
    :persistent_term.erase({__MODULE__, :undecryptable_logged})
    :persistent_term.erase({__MODULE__, :stored_key})
  end

  @doc """
  Whether a signing key resolves right now: a mounted one, or the generated one.
  """
  @spec key_available?() :: boolean()
  def key_available?, do: key_status() == :available

  @doc """
  The signing key's state: `:available`; `{:revoked, key_id}` when the key
  that would sign is revoked (`KilnCMS.Provenance.KeyRegistry.revoked/0`), so
  nothing signs until a new key is mounted; `:undecryptable` when nothing is
  mounted and the generated key is stored but no configured
  `SECRET_KEY_BASE` opens it (#3699); or `:missing` when no key resolves.
  Generating a key only helps when it is `:missing`: the generated key's row
  is a singleton and is never replaced.
  """
  @spec key_status() :: :available | {:revoked, String.t()} | :undecryptable | :missing
  def key_status do
    case KilnCMS.Provenance.KeyRegistry.current() do
      {:ok, _entry} ->
        :available

      {:error, {:revoked_key_id, key_id}} ->
        {:revoked, key_id}

      {:error, _none} ->
        if stored_key() == {:error, :decrypt_failed}, do: :undecryptable, else: :missing
    end
  end

  @doc """
  Generate and store the instance's signing key, as `actor` (a platform
  admin), unless a key already resolves. `/setup` calls it for the admin it
  has just created. `{:ok, :exists}` when there was nothing to do, and
  `{:error, {:revoked_key_id, id}}` when the key that would sign is revoked:
  the fix is a mounted key, not a generated one. `{:error,
  :stored_key_undecryptable}` when the generated key is stored but cannot be
  decrypted (#3699): a second row would only fail on the singleton identity.
  """
  @spec ensure_key(term()) :: {:ok, :exists | :generated} | {:error, term()}
  def ensure_key(actor) do
    case enabled?() && key_status() do
      :missing ->
        case KilnCMS.Firing.generate_provenance_key(actor: actor) do
          {:ok, _settings} -> {:ok, :generated}
          {:error, error} -> {:error, error}
        end

      {:revoked, key_id} ->
        {:error, {:revoked_key_id, key_id}}

      :undecryptable ->
        {:error, :stored_key_undecryptable}

      _off_or_available ->
        {:ok, :exists}
    end
  end

  @doc """
  The manifest to store with an artifact as it is fired, or `nil` — provenance
  off, or no key (the artifact is then served `unsigned`). Never raises: a
  signing failure must not fail the fire.

  `body` is hashed as it will read back from the database (a JSON round trip),
  which is what every later verification hashes.
  """
  @spec sign_fired(struct(), atom(), map(), keyword()) :: map() | nil
  def sign_fired(document, surface, body, opts) do
    if enabled?() do
      artifact = %{
        surface: surface,
        body: body |> Jason.encode!() |> Jason.decode!(),
        fired_at: Keyword.fetch!(opts, :fired_at),
        source_version_id: Keyword.get(opts, :source_version_id)
      }

      case manifest_for(artifact, document) do
        {:ok, manifest} -> manifest
        {:error, _no_key} -> nil
      end
    end
  rescue
    error ->
      require Logger
      Logger.warning("Provenance: could not sign a fired artifact: #{Exception.message(error)}")
      nil
  end

  @doc """
  The verdict on a fired artifact against the manifest stored with it:

    * `:verified` — the body hashes to the manifest's hash and the signature
      verifies against the key it names;
    * `:tampered` — either check fails against a key we hold, or the
      signatures are not the ones the manifest says it was made with;
    * `:unsigned` — no manifest was stored (fired before 1.7, or with no key);
    * `:unverifiable` — signed with a key this instance no longer holds
      (`{:unknown_key_id, _}`), or with a revoked one (`{:revoked_key_id, _}`).
      Not holding or not trusting a key says nothing about the content, so it
      is never reported as tampering. The result is `%{"reason" => reason,
      "signatures" => signatures}`, the reason being `"unknown_key"`,
      `"revoked_key"`, or `nil` for anything else.

  `KilnCMS.Provenance.Verdict` has the rules for a manifest with two
  signatures.
  """
  @spec verdict(%{manifest: map() | nil, body: map()}) ::
          {:verified | :tampered | :unsigned | :unverifiable, map() | nil}
  def verdict(%{manifest: nil}), do: {:unsigned, nil}

  def verdict(%{manifest: manifest, body: body}) do
    case Verdict.evaluate(manifest, body) do
      {:ok, status, result} ->
        {status, result}

      {:error, :malformed_manifest, _signatures} ->
        {:tampered, nil}

      {:error, reason, signatures} ->
        {:unverifiable, %{"reason" => reason_code(reason), "signatures" => signatures}}
    end
  end

  defp reason_code({:unknown_key_id, _key_id}), do: "unknown_key"
  defp reason_code({:revoked_key_id, _key_id}), do: "revoked_key"
  defp reason_code(_other), do: nil

  @doc """
  Parse a comma-separated list of PEM **file paths**, for
  `KILN_PROVENANCE_RETIRED_KEY_FILES` (#608). Returns the paths, which
  `KilnCMS.Provenance.KeyRegistry` reads as `:retired_key_files`.

  Retired keys could only be listed in `config/config.exs`, which a released
  image cannot edit — so an operator who rotated and followed the docs' advice
  to destroy the outgoing private half could permanently lose the ability to
  verify everything signed before the rotation. This is the runtime route.

  Paths only, deliberately: a key is a multi-line PEM and `.env` parsers do not
  carry embedded newlines, which is the same reason the signing key itself is
  better mounted than exported. Blank entries are dropped, so a trailing comma
  is harmless. Unreadable paths are logged and skipped at *use* time by
  `KeyRegistry` — one bad path must not blind the rest.

  Plain paths rather than the `{:file, %{"path" => …}}` provider tuples they
  become, because a list of those tuples *is* a keyword list, and `Config`
  deep-merges keyword lists: setting the env var would then `Keyword.merge`
  into a `:retired_keys` configured in source and silently delete every
  `:file` entry already there. A list of binaries is not a keyword list, so it
  replaces `:retired_key_files` cleanly, and `KeyRegistry` unions that with
  `:retired_keys` — so the env var cannot make a source-registered key stop
  verifying. That holds because `:retired_key_files` has exactly one writer;
  source config belongs in `:retired_keys`.
  """
  @spec parse_key_files(String.t()) :: [String.t()]
  def parse_key_files(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  Parse `KILN_PROVENANCE_REVOKED_KEY_IDS`: key ids separated by commas or
  whitespace, each normalized by
  `KilnCMS.Provenance.KeyRegistry.normalize_key_id/1` (case, surrounding space
  and the `sha256:` prefix are optional). `config/runtime.exs` writes the
  result to `:revoked_key_ids_env`, which `KeyRegistry.revoked/0` unions with
  the source `:revoked_key_ids`.

  Raises `ArgumentError` on an entry that is not a key id: a typo must refuse
  to boot, not quietly leave the key it meant trusted.
  """
  @spec parse_revoked_key_ids!(String.t()) :: [String.t()]
  def parse_revoked_key_ids!(value) when is_binary(value) do
    normalized =
      value
      |> String.split(~r/[\s,]+/, trim: true)
      |> Enum.map(&KilnCMS.Provenance.KeyRegistry.normalize_key_id/1)

    # Positions, not values: whatever was pasted here by mistake (a PEM line,
    # say) must not be echoed into the boot log.
    case for({:error, position} <- Enum.with_index(normalized, 1), do: position) do
      [] ->
        normalized |> Enum.map(fn {:ok, key_id} -> key_id end) |> Enum.uniq()

      positions ->
        which =
          case positions do
            [one] -> "entry #{one} is not a key id"
            many -> "entries #{Enum.join(many, ", ")} are not key ids"
          end

        raise ArgumentError,
              "KILN_PROVENANCE_REVOKED_KEY_IDS: #{which}. A key id is \"sha256:\" and " <>
                "64 hex digits, as /api/provenance/public-key lists it."
    end
  end

  @doc "The human-readable signer identity embedded in every manifest."
  @spec signer() :: String.t()
  def signer do
    config()[:signer] || Application.get_env(:kiln_cms, :site_name, "KilnCMS")
  end

  @doc "The origin URL recorded in the claim."
  @spec origin() :: String.t()
  def origin do
    config()[:origin] || Application.get_env(:kiln_cms, :public_base_url, "http://localhost:4000")
  end

  @doc "The default AI-disclosure when a document doesn't declare its own."
  @spec default_disclosure() :: String.t()
  def default_disclosure do
    (config()[:ai_disclosure] || :human) |> to_string() |> normalize_disclosure()
  end

  @doc "Valid AI-disclosure values: human | ai_assisted | ai_generated."
  @spec disclosures() :: [String.t()]
  def disclosures, do: @disclosures

  @doc """
  The AI-generation disclosure for a document: its own `custom_fields`
  `"ai_disclosure"` when set to a valid value, otherwise the configured default.
  This lets an editor declare disclosure per-document with no schema change.

  `nil` when the document declares one that may not be shown: the field is
  private (#2044) and the manifest is public, or no definition declares the key,
  so nothing says whether it was. The manifest then makes no claim rather than
  the default one, which the document may contradict. The definitions are read
  here, not taken from a cache: a signed manifest outlasts it.
  """
  @spec disclosure_for(struct()) :: String.t() | nil
  def disclosure_for(document) do
    case Map.get(document, :custom_fields) do
      %{"ai_disclosure" => value} when not is_nil(value) ->
        public =
          document
          |> KilnCMS.Firing.CustomFields.definitions()
          |> KilnCMS.CMS.PrivateFields.public_names()

        if "ai_disclosure" in public, do: normalize_disclosure(to_string(value))

      _undeclared ->
        default_disclosure()
    end
  end

  @doc """
  Build a signed manifest for `artifact` (a `PublishedArtifact` row) belonging
  to `document`. Returns `{:ok, manifest_map}` or `{:error, reason}` when the
  signing key can't be resolved.
  """
  @spec manifest_for(map(), struct()) :: {:ok, map()} | {:error, term()}
  def manifest_for(artifact, document) do
    surface = to_string(artifact.surface)
    fired_at = DateTime.to_iso8601(artifact.fired_at)

    unsigned = %{
      "kiln_provenance" => @manifest_version,
      "artifact" => %{
        "type" => Engine.public_type(document),
        "slug" => Map.get(document, :slug),
        "surface" => surface,
        "hash" => %{
          "alg" => "sha-256",
          "canonicalization" => Canonical.id(),
          "value" => Canonical.digest(artifact.body)
        }
      },
      "claim" =>
        put_disclosure(
          %{
            "signer" => signer(),
            "origin" => origin(),
            "version" => artifact.source_version_id,
            # The artifact is immutable per publish, so "signed as of firing" is
            # the honest timestamp — not the wall-clock of this (re-)derivation.
            "fired_at" => fired_at,
            "signed_at" => fired_at
          },
          disclosure_for(document)
        )
    }

    with {:ok, key_id} <- Signer.key_id(),
         {:ok, signature} <- Signer.sign(Canonical.encode(unsigned)) do
      manifest =
        Map.put(unsigned, "signature", %{
          "alg" => "rsa-sha256",
          "key_id" => key_id,
          "value" => signature
        })

      {:ok, manifest}
    end
  end

  defp put_disclosure(claim, nil), do: claim
  defp put_disclosure(claim, disclosure), do: Map.put(claim, "ai_disclosure", disclosure)

  @doc """
  Verify a manifest against an artifact `body`: the hash must match the body's
  canonical digest (unaltered) and the signature must verify (authentic).
  Returns a verdict map; both checks must pass for `"verified" => true`.

  The signature is checked against the key the manifest **names**
  (`signature.key_id`), resolved through `KilnCMS.Provenance.KeyRegistry` — so
  a manifest published before a key rotation still verifies, provided the
  retired key's public half is registered. An unregistered `key_id` is an
  error, not a `false` verdict: we cannot check it, which is not the same as
  it being wrong.

  A manifest that says it was made with an ML-DSA-65 signature too
  (`signed_with`) is judged on both; see `KilnCMS.Provenance.Verdict`. The
  result's `"signatures"` lists what came of each, `"key_id"` stays the RSA
  one, and `"authentic"` is `nil` when an altered body is all there is to go on.
  """
  @spec verify(map(), map()) :: {:ok, map()} | {:error, term()}
  def verify(manifest, body) do
    case Verdict.evaluate(manifest, body) do
      {:ok, _status, result} -> {:ok, result}
      {:error, reason, _signatures} -> {:error, reason}
    end
  end

  @doc """
  The ids of the keys a manifest says it was signed with, the RSA one first, or
  `nil` for no manifest (or one that names no key). Stored beside the manifest
  (`published_artifacts.manifest_key_ids`) for `coverage/1` to count from.
  """
  @spec manifest_key_ids(term()) :: [String.t()] | nil
  def manifest_key_ids(%{"signature" => %{"key_id" => key_id} = signature})
      when is_binary(key_id) do
    additional =
      for %{"key_id" => id} when is_binary(id) <- List.wrap(signature["additional"]), do: id

    [key_id | additional]
  end

  def manifest_key_ids(_none), do: nil

  @doc """
  The number 1.7 has to produce (#1929): the share of published artifacts
  carrying a verifiable manifest.

  Counted over the `:json` surface, one row per published document (every
  surface is fired and signed together). `verifiable` is a stored manifest
  whose keys this instance can judge it by (`KilnCMS.Provenance.Verdict`) —
  the active key or a registered retired one; a manifest naming a key we no
  longer hold is `signed` but not `verifiable`. No signature is checked here.
  `org_id` scopes it to one site; `nil` counts the instance.

  The key ids come from `manifest_key_ids`. Reading them out of the manifest
  means fetching each one from where Postgres keeps large values, so that is
  only for the rows fired before the column existed. A release from before it,
  running after a rollback, replaces a manifest and not its ids, so such a row
  is counted by its earlier keys until it is next fired.
  """
  @spec coverage(Ecto.UUID.t() | nil) :: %{
          total: non_neg_integer(),
          signed: non_neg_integer(),
          verifiable: non_neg_integer(),
          share: float()
        }
  # The only interpolation is a constant clause; the org id is a bound
  # parameter.
  # sobelow_skip ["SQL.Query"]
  def coverage(org_id \\ nil) do
    {scope, params} =
      if org_id, do: {"AND org_id = $1", [Ecto.UUID.dump!(org_id)]}, else: {"", []}

    %{rows: rows} =
      KilnCMS.Repo.query!(
        """
        SELECT
          CASE
            WHEN manifest IS NULL THEN NULL
            WHEN manifest_key_ids IS NOT NULL THEN manifest_key_ids
            WHEN manifest -> 'signature' ->> 'key_id' IS NULL THEN NULL
            ELSE (manifest -> 'signature' ->> 'key_id') || ARRAY(
              SELECT jsonb_path_query(manifest, '$.signature.additional[*].key_id') #>> '{}'
            )
          END,
          count(*)
        FROM published_artifacts
        WHERE surface = 'json' #{scope}
        GROUP BY 1
        """,
        params
      )

    {total, signed, verifiable} =
      KilnCMS.Provenance.KeyRegistry.with_cache(fn -> Enum.reduce(rows, {0, 0, 0}, &tally/2) end)

    %{
      total: total,
      signed: signed,
      verifiable: verifiable,
      share: if(total == 0, do: 0.0, else: verifiable / total)
    }
  end

  # One `coverage/1` row: `[key_ids | nil, count]` into `{total, signed, verifiable}`.
  defp tally([nil, n], {total, signed, verifiable}), do: {total + n, signed, verifiable}

  defp tally([key_ids, n], {total, signed, verifiable}) do
    judged = if Verdict.verifiable?(key_ids), do: n, else: 0
    {total + n, signed + n, verifiable + judged}
  end

  @doc """
  `[:kiln_cms, :provenance, :coverage]` with `coverage/1`'s numbers for the
  instance, for the telemetry poller (`KilnCMSWeb.Telemetry`). Emits nothing
  when the count cannot be read (no database yet, or a test's sandbox).
  """
  @spec emit_coverage() :: :ok
  def emit_coverage do
    if enabled?() do
      :telemetry.execute([:kiln_cms, :provenance, :coverage], coverage(), %{})
    end

    :ok
  rescue
    _unavailable -> :ok
  end

  defp normalize_disclosure(value) when value in @disclosures, do: value
  defp normalize_disclosure(_), do: "human"

  defp config, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
