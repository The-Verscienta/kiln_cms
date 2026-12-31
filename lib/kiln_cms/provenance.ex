defmodule KilnCMS.Provenance do
  @moduledoc """
  Cryptographically signed, provenance-verified content (#340).

  Every fired `:web`/`:json`/`:json_ld` artifact can carry a **detached,
  signed manifest** — C2PA-*style* (adapted from C2PA's media-asset model to
  HTML/JSON *content* artifacts): a signed hash binding the exact bytes to a
  claim (signer identity, AI-generation disclosure, origin, version, timestamp).
  A consumer independently verifies "this exact content came from us, unaltered,
  at version N, disclosed as human/AI" against a published public key.

  A manifest is signed with RSA and, when there is a key for it, with ML-DSA-65
  as well (#3829; `KilnCMS.Provenance.MlDsaKey` for the key,
  `KilnCMS.Provenance.Verdict` for the shape and what it is worth). It is stored
  beside the artifact as it is fired, and at no other time. An artifact fired
  before 1.7 has none until it is fired again.

  **On by default since 1.7** (#1929). `/setup` generates a signing key
  (`KilnCMS.Provenance.Settings`) unless one is mounted, and every fire stores
  the artifact's signed manifest beside it (`sign_fired/4`), so
  `GET /api/provenance/verify/:type/:slug` can tell `verified` from `tampered`.
  An install with no key keeps working: its artifacts are `unsigned`, never
  refused, and the console says which variable to set. `enabled: false`
  (`KILN_PROVENANCE_ENABLED=false`) still turns all of it off and 404s the
  endpoints.
  """
  require Logger

  alias KilnCMS.Firing.Engine
  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance.Canonical
  alias KilnCMS.Provenance.KeyRegistry
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.Signer
  alias KilnCMS.Provenance.StoredRsaKey
  alias KilnCMS.Provenance.Verdict

  @manifest_version "1.0"
  @disclosures ~w(human ai_assisted ai_generated)
  @rsa_alone_logged {__MODULE__, :rsa_alone_logged}

  @doc "Whether signed provenance is enabled (`config … KilnCMS.Provenance, enabled:`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(config(), :enabled, true)

  @doc """
  Whether only a manifest with both signatures is taken for verified
  (`:require_both_signatures`, `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES`; off by
  default). About manifests alone: what governance signs has one RSA signature
  either way. `KilnCMS.Provenance.Verdict` has the rules.
  """
  @spec require_both_signatures?() :: boolean()
  def require_both_signatures?, do: config()[:require_both_signatures] == true

  @doc """
  The algorithms a manifest must carry a signature by, and `signed_with` name, to
  be verified here. Each must verify, except that one by an RSA key in the
  `revoked` list is not counted when the ML-DSA-65 one is valid. A manifest from
  before `signed_with` has none, and is verified by its RSA signature while that
  is the only one required.
  """
  @spec required_signatures() :: [String.t()]
  def required_signatures do
    if require_both_signatures?(),
      do: [Signing.alg(:rsa), Signing.alg(:mldsa65)],
      else: [Signing.alg(:rsa)]
  end

  @doc """
  With both signatures required, why what is fired now gets only one, and so
  can't be verified: the `t:KilnCMS.Provenance.MlDsaKey.problem/0`. `nil` when it
  gets both, when one is enough, and with no RSA key either: nothing is signed
  then, which is reported by itself (`key_status/0`).
  """
  @spec both_signatures_problem() :: nil | MlDsaKey.problem()
  def both_signatures_problem do
    if enabled?() and require_both_signatures?() and key_available?() do
      with :available <- MlDsaKey.status(), do: nil
    end
  end

  @doc """
  `both_signatures_problem/0` for the boot report, as `{source, message}` pairs
  for `KilnCMS.Config.Report.warn/2`.
  """
  @spec both_signatures_report() :: [{String.t(), String.t()}]
  def both_signatures_report do
    case both_signatures_problem() do
      nil ->
        []

      problem ->
        [
          {"provenance_both_signatures_impossible",
           "KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES is on and nothing can be signed with " <>
             "ML-DSA-65, so what is published now can't be verified. " <>
             MlDsaKey.describe(problem) <>
             " Turn the setting off until there is a key, and re-fire what was " <>
             "published meanwhile once there is."}
        ]
    end
  end

  @doc """
  The PEM of the key `/setup` generated, decrypted, or `{:error,
  :no_key_generated}`. Read as the system: signing has no actor of its own.

  `{:error, :decrypt_failed}` when the row exists but none of the configured
  `SECRET_KEY_BASE`s opens it (#3699): the secret was rotated without
  `mix kiln.vault.reencrypt` and the old value is gone. That is logged once
  per node, not once per fire, with the recovery step.

  `{:error, :unverified_stored_key}` when it opens and is not a key Kiln sealed
  there (`KilnCMS.Provenance.StoredRsaKey`). It signs and verifies nothing, and that
  is logged once per node too.

  Cached once found. No action replaces the key in the row, so it never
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
    with {:ok, %{sealed_private_key: _} = row} <-
           KilnCMS.Firing.get_provenance_settings(authorize?: false),
         {:ok, pem} <- StoredRsaKey.open(row) do
      :persistent_term.put({__MODULE__, :stored_key}, pem)
      {:ok, pem}
    else
      {:error, :decrypt_failed} = error ->
        warn_undecryptable_once()
        error

      {:error, :unverified_stored_key} = error ->
        warn_unverified_once()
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

      Logger.warning(
        "Provenance: the generated signing key cannot be decrypted with SECRET_KEY_BASE " <>
          "(was it rotated without mix kiln.vault.reencrypt?). Unless a key is mounted, " <>
          "new fires are served unsigned. " <> undecryptable_recovery()
      )
    end

    :ok
  end

  defp warn_unverified_once do
    unless :persistent_term.get({__MODULE__, :unverified_logged}, false) do
      :persistent_term.put({__MODULE__, :unverified_logged}, true)

      Logger.warning(
        "Provenance: the stored RSA signing key is not one Kiln is known to have put there, " <>
          "so it signs and verifies nothing. A key from release 1.18.1 or earlier has to be " <>
          "accepted once. Otherwise the row was changed outside Kiln. " <>
          "Unless a key is mounted, new fires are served unsigned. " <> StoredRsaKey.recovery()
      )
    end

    :ok
  end

  @doc false
  # For `KilnCMS.Keys`, which refuses the key.
  def warn_mail_key_once(reason) do
    unless :persistent_term.get({__MODULE__, :mail_key_logged}, false) do
      :persistent_term.put({__MODULE__, :mail_key_logged}, true)

      Logger.warning(
        "Provenance: content is set to be signed with the mail key, and it is refused: " <>
          Keys.describe_error(reason) <>
          ". New fires are served unsigned, and what the key signed can't be verified. See " <>
          "\"If Kiln refuses the mail key\" in docs/direct-email-delivery.md."
      )
    end

    :ok
  end

  @doc false
  # Read first: erasing a term that is there costs every process a scan, and this
  # runs at each signature.
  def forget_mail_key_logged do
    if :persistent_term.get({__MODULE__, :mail_key_logged}, false),
      do: :persistent_term.erase({__MODULE__, :mail_key_logged})

    :ok
  end

  # The console strip (`KilnCMSWeb.OverviewLive`) says the same, translated.
  defp undecryptable_recovery do
    "Set PREVIOUS_SECRET_KEY_BASE to the old secret and run mix kiln.vault.reencrypt, " <>
      "or, if it is lost, mount a new key with KILN_PROVENANCE_KEY_FILE and re-fire existing " <>
      "content. docs/provenance.md says when it is safe to register the stored key's public " <>
      "half instead."
  end

  @doc false
  # Tests that generate and drop keys; the staging scrub, which removes the key
  # on a clone (`KilnCMS.Staging.Scrub`, #2974); and the worker that generates
  # staging's own. Node-local: other nodes keep their cache until restarted.
  # Also re-arms the undecryptable- and unverified-key warnings, and the ones about ignored
  # `SigningKey` rows and about signing with RSA alone, so a key that goes bad
  # again after this is reported again.
  def forget_stored_key do
    KilnCMS.Provenance.StoredKeys.forget_logged()
    :persistent_term.erase(@rsa_alone_logged)
    :persistent_term.erase({__MODULE__, :undecryptable_logged})
    :persistent_term.erase({__MODULE__, :unverified_logged})
    :persistent_term.erase({__MODULE__, :mail_key_logged})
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
  `SECRET_KEY_BASE` opens it (#3699); `:unverified` when it opens and is not
  known to be Kiln's (`KilnCMS.Provenance.StoredRsaKey`); `:unconfirmed_mail_key` when the
  mail key is to sign (`signing_key: :dkim`) and isn't confirmed or can't be decrypted
  (`KilnCMS.Mail.KeySource`);
  or `:missing` when no key resolves, or the one that does can't sign.
  Generating a key only helps when it is `:missing`: the generated key's row
  is a singleton and is never replaced.
  """
  @spec key_status() ::
          :available
          | {:revoked, String.t()}
          | :undecryptable
          | :unverified
          | :unconfirmed_mail_key
          | :missing
  def key_status do
    # The key as it would sign, so one that loads and can't is not `:available`.
    case Signer.signing_key() do
      {:ok, _key} ->
        :available

      {:error, {:revoked_key_id, key_id}} ->
        {:revoked, key_id}

      # Only when it is the stored key that would sign. A mounted one that can't
      # be read is that file's problem.
      {:error, :unverified_stored_key} ->
        :unverified

      # `signing_key: :dkim`. The other sources never answer these two, and the Mail
      # page tells them apart.
      {:error, reason} when reason in [:unconfirmed_mail_key, :decrypt_failed] ->
        :unconfirmed_mail_key

      {:error, _none} ->
        if stored_key() == {:error, :decrypt_failed}, do: :undecryptable, else: :missing
    end
  end

  @doc """
  Generate and store the instance's signing keys, as `actor` (a platform
  admin), unless they already resolve: the RSA one, which the result is about,
  and beside it the ML-DSA-65 one (#3829). Failing to make the second is logged
  and changes nothing else: manifests are then signed with RSA alone.

  `/setup` calls it for the admin it has just created. `{:ok, :exists}` when
  there was no RSA key to make, and
  `{:error, {:revoked_key_id, id}}` when the key that would sign is revoked:
  the fix is a mounted key, not a generated one. `{:error,
  :stored_key_undecryptable}` when the generated key is stored but cannot be
  decrypted (#3699), and `{:error, :unverified_stored_key}` when it is refused: a
  second row would only fail on the singleton identity. `{:error, :unconfirmed_mail_key}`
  when the mail key is to sign and isn't confirmed: a generated key would not be used.
  """
  @spec ensure_key(term()) :: {:ok, :exists | :generated} | {:error, term()}
  def ensure_key(actor) do
    with {:ok, _done} = result <- ensure_rsa_key(actor) do
      if enabled?(), do: ensure_ml_dsa_key(MlDsaKey.status(), actor)
      result
    end
  end

  defp ensure_ml_dsa_key(:missing, actor) do
    with {:error, reason} <- MlDsaKey.generate(actor: actor) do
      Logger.warning(
        "Could not generate an ML-DSA-65 provenance signing key: #{MlDsaKey.describe(reason)}"
      )
    end
  end

  # Nothing to do, or nothing an operator has to.
  defp ensure_ml_dsa_key(done, _actor) when done in [:available, :unsupported], do: :ok
  defp ensure_ml_dsa_key(problem, _actor), do: Logger.warning(MlDsaKey.describe(problem))

  defp ensure_rsa_key(actor) do
    case enabled?() && key_status() do
      :missing ->
        with {:ok, _settings} <- KilnCMS.Firing.generate_provenance_key(actor: actor),
             do: {:ok, :generated}

      {:revoked, key_id} ->
        {:error, {:revoked_key_id, key_id}}

      :undecryptable ->
        {:error, :stored_key_undecryptable}

      :unverified ->
        {:error, :unverified_stored_key}

      :unconfirmed_mail_key ->
        {:error, :unconfirmed_mail_key}

      _off_or_available ->
        {:ok, :exists}
    end
  end

  @doc """
  The manifest to store with an artifact as it is fired, or `nil` — provenance
  off, or no RSA key (the artifact is then served `unsigned`). Never raises: a
  signing failure must not fail the fire. A database error while a key is read
  still can, when the fire runs in a caller's transaction: Postgres refuses
  whatever comes after it there.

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
      Logger.warning("Provenance: could not sign a fired artifact: #{Exception.message(error)}")
      nil
  end

  @doc """
  Resolve the keys the manifests of one fire are signed with, before any of them
  is written. For `KilnCMS.Firing.Engine`, inside a `KeyRegistry.with_cache/1`
  scope, which keeps the answer (a failure as well): a key that turns up or goes
  away part way through doesn't leave a document's surfaces signed differently.
  Never raises, like `sign_fired/4`.
  """
  @spec resolve_signing_keys() :: :ok
  def resolve_signing_keys do
    if enabled?(), do: signing_keys()
    :ok
  rescue
    # `sign_fired/4` meets it again and says so.
    _error -> :ok
  end

  @doc """
  The verdict on a fired artifact against the manifest stored with it:

    * `:verified` — the body hashes to the manifest's hash and its signatures
      are enough (`KilnCMS.Provenance.Verdict`);
    * `:tampered` — either check fails against a key we hold, or the
      signatures are not the ones the manifest says it was made with;
    * `:unsigned` — no manifest was stored (fired before 1.7, or with no key);
    * `:unverifiable` — signed with a key this instance no longer holds
      (`{:unknown_key_id, _}`), or with a revoked one (`{:revoked_key_id, _}`).
      Not holding or not trusting a key says nothing about the content, so it
      is never reported as tampering. Also, with both signatures required, a
      manifest with no ML-DSA-65 one, or with one this server can't check. The
      result is `%{"reason" => reason, "signatures" => signatures}`, the reason
      being `"unknown_key"`, `"revoked_key"`, `"signature_required"`,
      `"signature_not_checked"`, or `nil` when a key could not be read.

  With only the artifact, it can't say what the manifest was made for: one copied
  from another page is `:verified` here. To answer for a document, ask `verdict/2`.
  """
  @spec verdict(%{
          required(:manifest) => map() | nil,
          required(:body) => map(),
          optional(atom()) => term()
        }) ::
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

  @doc """
  `verdict/1` for the artifact served as `document`: a manifest that verifies and was
  made for something else is `:unverifiable` with the reason `"other_document"`.

  The surface, type, slug, id and language it names all have to be the document's. One
  made by 1.19.0 or earlier names no id or language; the id its `:json` body carries is
  compared instead. Not `:tampered`, because a slug changed a moment ago looks the same
  until the document has been fired again.
  """
  @spec verdict(
          %{
            required(:manifest) => map() | nil,
            required(:body) => map(),
            required(:surface) => atom(),
            optional(atom()) => term()
          },
          struct()
        ) ::
          {:verified | :tampered | :unsigned | :unverifiable, map() | nil}
  def verdict(artifact, document) do
    with {:verified, result} <- verdict(artifact) do
      artifact |> made_for(document) |> subject_verdict(result)
    end
  end

  defp subject_verdict(:this, result), do: {:verified, result}
  defp subject_verdict(:another, result), do: not_its_own("other_document", result)
  defp subject_verdict(:unknown, result), do: not_its_own(nil, result)

  defp not_its_own(reason, result),
    do: {:unverifiable, %{"reason" => reason, "signatures" => result["signatures"]}}

  defp made_for(%{manifest: %{"artifact" => %{} = named}} = artifact, document) do
    same? =
      named["surface"] == to_string(artifact.surface) and named["slug"] == document.slug and
        same_document?(named, artifact, document)

    if same?, do: same_type(named["type"], document), else: :another
  end

  defp made_for(_artifact, _document), do: :another

  defp same_document?(%{"id" => id} = named, _artifact, document),
    do: id == document.id and named["locale"] == document.locale

  defp same_document?(_made_before_ids, %{surface: :json, body: body}, document),
    do: body["id"] == document.id

  defp same_document?(_made_before_ids, _artifact, _document), do: true

  # `Engine.public_type/1` answers "entry" when it can't read a dynamic type's name. That
  # is no type's name, so it proves nothing on either side, also not when both say it.
  defp same_type("entry", _document), do: :unknown

  defp same_type(type, document) do
    case Engine.public_type(document) do
      "entry" -> :unknown
      ^type -> :this
      _another -> :another
    end
  end

  defp reason_code({:unknown_key_id, _key_id}), do: "unknown_key"
  defp reason_code({:revoked_key_id, _key_id}), do: "revoked_key"
  defp reason_code(:signature_required), do: "signature_required"
  defp reason_code(:signature_not_checked), do: "signature_not_checked"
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
      |> Enum.map(&KeyRegistry.normalize_key_id/1)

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
  RSA signing key can't be resolved.

  For `sign_fired/4`: `artifact` holds the body just made from the document.

  `signed_with` names the signatures it was made with, and is itself signed.
  Without an ML-DSA-65 key, or if signing with it fails, that is RSA alone; the
  reason is logged once per node.
  """
  @spec manifest_for(map(), struct()) :: {:ok, map()} | {:error, term()}
  def manifest_for(artifact, document) do
    surface = to_string(artifact.surface)
    fired_at = DateTime.to_iso8601(artifact.fired_at)

    unsigned = %{
      "kiln_provenance" => @manifest_version,
      "artifact" => %{
        # Which document this is. The type and slug alone name one in each language
        # and on each site, and one key signs for them all.
        "id" => Map.get(document, :id),
        "locale" => Map.get(document, :locale),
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

    KeyRegistry.with_cache(fn ->
      with {:ok, rsa, ml_dsa} <- signing_keys(), do: sign_manifest(unsigned, rsa, ml_dsa)
    end)
  end

  # Each key with its id, so a signature is by the very key it names.
  defp signing_keys do
    with {:ok, rsa} <- Signer.signing_key() do
      case MlDsaKey.fetch() do
        {:ok, ml_dsa} ->
          {:ok, rsa, ml_dsa}

        {:error, problem} ->
          log_rsa_alone_once(problem, MlDsaKey.describe(problem))
          {:ok, rsa, nil}
      end
    end
  end

  defp sign_manifest(unsigned, rsa, ml_dsa) do
    names = for key <- [rsa, ml_dsa], key, do: signature_name(key)
    unsigned = Map.put(unsigned, "signed_with", names)
    payload = Canonical.encode(unsigned)

    with {:ok, signature} <- signature(rsa, payload) do
      case ml_dsa && signature(ml_dsa, payload) do
        nil ->
          {:ok, Map.put(unsigned, "signature", signature)}

        {:ok, second} ->
          forget_rsa_alone_logged()
          {:ok, Map.put(unsigned, "signature", Map.put(signature, "additional", [second]))}

        # `signed_with` must not name a signature that isn't there, and is
        # under the RSA one: start again without it.
        {:error, reason} ->
          log_rsa_alone_once(
            {:signing_failed, reason},
            "Signing with ML-DSA-65 failed: #{Keys.describe_error(reason)}."
          )

          sign_manifest(unsigned, rsa, nil)
      end
    end
  end

  # Signing with both again, so the next time it stops is news. Erased only when
  # set: every `:persistent_term` write is felt by the whole node.
  defp forget_rsa_alone_logged do
    if :persistent_term.get(@rsa_alone_logged, nil),
      do: :persistent_term.erase(@rsa_alone_logged)
  end

  defp signature_name(%{key_id: key_id, private_key: private_key}),
    do: %{"alg" => Signing.alg(private_key), "key_id" => key_id}

  defp signature(%{private_key: private_key} = key, payload) do
    with {:ok, raw} <- Signing.sign(private_key, payload),
         do: {:ok, Map.put(signature_name(key), "value", Base.encode64(raw))}
  end

  # Every manifest asks, so once per reason on this node. Info where it is no
  # fault: a key not made yet, or a runtime that can't have one.
  defp log_rsa_alone_once(reason, detail) do
    logged = :persistent_term.get(@rsa_alone_logged, [])

    unless reason in logged do
      :persistent_term.put(@rsa_alone_logged, [reason | logged])
      level = if reason in [:missing, :unsupported], do: :info, else: :warning
      Logger.log(level, "Provenance: manifests get an RSA signature alone. " <> detail)
    end
  end

  defp put_disclosure(claim, nil), do: claim
  defp put_disclosure(claim, disclosure), do: Map.put(claim, "ai_disclosure", disclosure)

  @doc """
  Verify a manifest against an artifact `body`: the hash must match the body's
  canonical digest (unaltered) and the signatures must be enough (authentic).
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

  With both signatures required, a manifest that rests on RSA alone is
  `{:error, :signature_required}` or `{:error, :signature_not_checked}`.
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
  (`published_artifacts.manifest_key_ids`) for `coverage/2` to count from.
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
  longer hold is `signed` but not `verifiable`. With both signatures required,
  one signed with RSA alone isn't either. `both_signed` is how many would be
  verifiable with that required, whether it is or not: turning it on is safe
  once that is all of them. No signature is checked here. `org_id` scopes it to
  one site; `nil` counts the instance.

  The key ids come from `manifest_key_ids`. Reading them out of the manifest
  means fetching each one from where Postgres keeps large values, so that is
  only for the rows fired before the column existed. A release from before it,
  running after a rollback, replaces a manifest and not its ids, so such a row
  is counted by its earlier keys until it is next fired. `key_ids: :manifest`
  reads every row's manifest instead, which is slower and always right.
  """
  @spec coverage(Ecto.UUID.t() | nil, key_ids: :column | :manifest) :: %{
          total: non_neg_integer(),
          signed: non_neg_integer(),
          verifiable: non_neg_integer(),
          both_signed: non_neg_integer(),
          share: float()
        }
  # The only interpolations are constant clauses; the org id is a bound
  # parameter.
  # sobelow_skip ["SQL.Query"]
  def coverage(org_id \\ nil, opts \\ []) do
    {scope, params} =
      if org_id, do: {"AND org_id = $1", [Ecto.UUID.dump!(org_id)]}, else: {"", []}

    # Reading every manifest can outlast the pool's usual limit on a large
    # instance, and only an operator asks for it.
    {column, query_opts} =
      case Keyword.get(opts, :key_ids, :column) do
        :column -> {"WHEN manifest_key_ids IS NOT NULL THEN manifest_key_ids", []}
        :manifest -> {"", [timeout: :infinity]}
      end

    %{rows: rows} =
      KilnCMS.Repo.query!(
        """
        SELECT
          CASE
            WHEN manifest IS NULL THEN NULL
            #{column}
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
        params,
        query_opts
      )

    counts = %{total: 0, signed: 0, verifiable: 0, both_signed: 0}
    counts = KeyRegistry.with_cache(fn -> Enum.reduce(rows, counts, &tally/2) end)
    share = if counts.total == 0, do: 0.0, else: counts.verifiable / counts.total
    Map.put(counts, :share, share)
  end

  # One `coverage/2` row, `[key_ids | nil, count]`, into its counts.
  defp tally([nil, n], counts), do: %{counts | total: counts.total + n}

  defp tally([key_ids, n], counts) do
    count = fn counted? -> if counted?, do: n, else: 0 end

    %{
      total: counts.total + n,
      signed: counts.signed + n,
      verifiable: counts.verifiable + count.(Verdict.verifiable?(key_ids)),
      both_signed: counts.both_signed + count.(Verdict.verifiable?(key_ids, true))
    }
  end

  @doc """
  `[:kiln_cms, :provenance, :coverage]` with `coverage/2`'s numbers for the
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
