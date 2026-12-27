defmodule KilnCMS.Provenance.KeyRegistry do
  @moduledoc """
  Which key verifies which signature (#340 phase 2, #356).

  Everything Kiln signs — provenance manifests (#340) and tamper-evident
  history anchors (#356) — records the `key_id` of the key that made the
  signature. Rotating the signing key must not blind what was signed before
  the rotation: an audit trail that goes dark the moment you rotate is not an
  audit trail, and a consumer holding a manifest we published last year must
  still be able to check it.

  So verification resolves a key **by `key_id`** rather than assuming the
  active one: the current signing key, or any key listed in `retired_keys`.

      config :kiln_cms, KilnCMS.Provenance,
        signing_key: {:env, %{"var" => "KILN_PROVENANCE_PRIVATE_KEY"}},
        retired_keys: [
          {:file, %{"path" => "/etc/kiln/keys/2025-provenance.pub.pem"}},
          {:env, %{"var" => "KILN_PROVENANCE_RETIRED_2024"}}
        ]

  Each `:retired_keys` entry is a `KilnCMS.Keys` provider tuple (`:env` /
  `:file`) or a raw PEM binary. On a released image, where editing the config
  above means a rebuild, set `KILN_PROVENANCE_RETIRED_KEY_FILES` instead — a
  comma-separated list of PEM paths, parsed by
  `KilnCMS.Provenance.parse_key_files/1` into `:retired_key_files`, which
  `retired/0` unions with `:retired_keys`.

  Source config belongs in `:retired_keys`; `:retired_key_files` is the runtime
  channel and `config/runtime.exs` is its only writer, which replaces it
  wholesale. Setting it in source too would be silently overwritten the first
  time the env var is used — the union holds *between* the two keys, not within
  either one.

  Registering the **public half alone** is enough — that is all verification
  needs — so a rotated-out private key can be destroyed, but only *after* the
  public half is registered: until then those signatures resolve to
  `{:error, {:unknown_key_id, …}}`, and a destroyed private key cannot be asked
  for its public one. A private key PEM is accepted too (its public half is
  derived), but publishing the public half is the better habit.

  ## ML-DSA-65 keys

  A manifest may carry an ML-DSA-65 signature beside its RSA one (#3829). Those
  keys come from the mounted one (`KilnCMS.Provenance.MlDsaKey`), from
  `KilnCMS.Provenance.SigningKey` rows that pass their check
  (`KilnCMS.Provenance.StoredKeys`), and from the two retired lists, which take
  an ML-DSA-65 public PEM as well as an RSA one. While a key is mounted no
  stored one is published as active, whether or not the mounted one can be
  used: it is the one that signs, or nothing does. They have lookups of their
  own: `additional/0`, and `manifest_verifier/2`, which takes the algorithm
  too. `current/0`, `retired/0` and `verifier/1` are RSA only, because history
  anchors, checkpoints and version signatures are: to `verifier/1` an ML-DSA-65
  key's id is one it doesn't know. Revocation covers both kinds.

  Entries that can't be resolved are logged and skipped: one unreadable path
  must not take down verification for the keys that *are* readable.

  ## Revoking a key you no longer trust

  Neither route above can remove a *retired* registration, and the key
  `/setup` generated is trusted as retired once a mounted key replaces it
  (`stored_but_replaced/0`). Revocation is the explicit way to stop trusting
  one: list its `key_id` in `:revoked_key_ids`, or in
  `KILN_PROVENANCE_REVOKED_KEY_IDS` (comma- or whitespace-separated, parsed by
  `KilnCMS.Provenance.parse_revoked_key_ids!/1` into `:revoked_key_ids_env`).

      config :kiln_cms, KilnCMS.Provenance,
        revoked_key_ids: ["sha256:4f1c…"]

  The two are a union, like the retired lists: nothing un-revokes a key but
  removing it from both. A revoked key:

    * never verifies: `verifier/1` answers `{:error, {:revoked_key_id, id}}`,
      distinct from `{:unknown_key_id, id}`, whether it is the active key or a
      retired one;
    * is never published: `retired/0` and `additional/0` leave it out, and
      `current/0` answers
      the same error when the active key is the revoked one;
    * never signs: `KilnCMS.Provenance.Signer` and
      `KilnCMS.Provenance.MlDsaKey` refuse it.

  An id is `sha256:` and 64 hex digits, as `key_id/1` gives it; case,
  surrounding space and the `sha256:` prefix itself are optional. A malformed
  one refuses to boot (`validate_revoked!/0`) rather than being read as
  revoking nothing. Revocation is read from config on every call and never
  cached, so it holds inside a `with_cache/1` scope too.

  ## Resolution is not cached across time, only within a scope

  A resolution reads and PEM-decodes every configured key. A standing cache
  keyed on the config would go stale exactly when an operator rotates a key's
  *contents* at a path the config already points at — the one moment the audit
  trail must not silently keep trusting the old key. So there is no such cache.

  What there is, is `with_cache/1`: a caller that resolves the registry many
  times in a tight loop over one consistent view of the config wraps that loop,
  and `current/0`, `retired/0` and `additional/0` resolve **once** inside it,
  reusing the result for the rest of the block. The cache lives in the process dictionary and dies
  with the block (`try/after`), so it cannot outlast the work it was scoped to —
  a fresh `mix kiln.audit.verify` run, or a single governance request, each
  re-reads from disk. Content rotated between runs is picked up on the next one,
  no restart needed; content rotated *mid-run* is not, which is the correct
  granularity for a sweep that is meant to judge one snapshot.

  Without `with_cache/1`, resolution is uncached exactly as before — every
  `verify/2` re-reads, which is what keeps a long-lived server fresh. The two
  loops where the per-document cost and the per-document warning actually bit
  (#643) opt in; nothing else changes.
  """
  require Logger

  alias KilnCMS.Keys
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.StoredKeys

  @cache_key __MODULE__.Cache

  @doc """
  Resolve `current/0`, `retired/0` and `additional/0` at most once each for the
  duration of `fun`, reusing the result within it (#643).

  For a batch that verifies many signatures against one config snapshot — the
  `mix kiln.audit.verify` sweep, a governance trail render — this collapses N
  file reads and PEM parses (and N repeats of any unreadable-entry warning) to
  one. Outside such a batch, leave resolution uncached so a running server
  always reflects the current key material.

  Nesting reuses the outer scope's cache rather than starting a new one, so it
  is safe to wrap a batch whose callees also wrap.
  """
  @spec with_cache((-> result)) :: result when result: var
  def with_cache(fun) when is_function(fun, 0) do
    if Process.get(@cache_key) do
      # Already inside a scope — do not start a nested one, or the inner
      # `after` would tear down the outer scope's cache early.
      fun.()
    else
      Process.put(@cache_key, %{})

      try do
        fun.()
      after
        Process.delete(@cache_key)
      end
    end
  end

  # Memoize `key`'s resolution for the lifetime of the enclosing `with_cache/1`
  # block. With no such block the value is computed every call, unchanged from
  # before #643. `store?` decides whether a computed value is worth caching —
  # `current/0` caches only successes, so a transient read glitch on the first
  # document of a sweep is retried rather than relabelling every current-key
  # signature `:unverifiable` for the whole run.
  #
  # The map is read again after `compute.()`, which may itself resolve another
  # cached value: written to the snapshot from before, that one would be lost.
  @doc false
  # Public for `KilnCMS.Provenance.MlDsaKey`, which resolves in the same scope.
  def cached(key, compute, store? \\ fn _ -> true end) do
    case Process.get(@cache_key) do
      nil ->
        compute.()

      %{^key => value} ->
        value

      _not_yet ->
        value = compute.()

        if store?.(value),
          do: Process.put(@cache_key, Map.put(Process.get(@cache_key), key, value))

        value
    end
  end

  defp ok?({:ok, _}), do: true
  defp ok?(_), do: false

  @typedoc "A key that can verify signatures, and the fingerprint naming it."
  @type entry :: %{
          key_id: String.t(),
          public_key: tuple(),
          pem: binary(),
          der_b64: String.t()
        }

  @typedoc "An ML-DSA-65 key that can verify manifests. `alg` is as a manifest names it."
  @type additional_entry :: %{
          key_id: String.t(),
          alg: String.t(),
          status: :active | :retired,
          public_key: Signing.public(),
          pem: binary(),
          der_b64: String.t()
        }

  @doc """
  The active signing key's public half, or the error that stopped it from
  resolving.
  """
  @spec current() :: {:ok, entry()} | {:error, term()}
  def current do
    with {:ok, %{key_id: key_id}} = resolved <- resolve_current(),
         :ok <- check_revoked(key_id),
         do: resolved
  end

  # The active key whatever its revocation, which `current/0` applies on top.
  # Cached unfiltered, so the revoked list is read fresh on every call.
  defp resolve_current do
    cached(
      :current,
      fn ->
        with {:ok, pem} <- Keys.fetch(:provenance),
             {:ok, private_key} <- Keys.rsa_private_key(pem) do
          {:ok, describe({:rsa, Keys.rsa_public_key(private_key)})}
        end
      end,
      &ok?/1
    )
  end

  @doc """
  Every configured retired key, in config order: `:retired_keys` first, then
  the paths in `:retired_key_files` (what `KILN_PROVENANCE_RETIRED_KEY_FILES`
  sets). The two are a **union** — the env route adds verification keys and
  can never remove one configured in source, because a rotation losing a key it
  used to hold is the failure this whole registry exists to prevent.

  Unresolvable entries are logged and omitted rather than raising. Revoked keys
  (`revoked/0`) are left out.
  """
  @spec retired() :: [entry()]
  def retired do
    revoked = revoked()
    Enum.reject(resolve_retired(), &MapSet.member?(revoked, &1.key_id))
  end

  # Every retired registration, revoked ones included. Cached unfiltered, like
  # `resolve_current/0`.
  defp resolve_retired do
    cached(:retired, fn ->
      for({:rsa, _key} = public <- configured_retired(), do: describe(public))
      |> Kernel.++(stored_but_replaced())
      # The same key can legitimately be registered both ways for a deploy or two
      # while an operator moves a retired key out of source config and into the
      # env var. Publishing it twice on /api/provenance/public-key would just tell
      # consumers we hold a key we don't.
      |> Enum.uniq_by(& &1.key_id)
    end)
  end

  # The public half of every key in the two retired lists, of either type.
  defp configured_retired do
    cached(:configured_retired, fn ->
      config = Application.get_env(:kiln_cms, KilnCMS.Provenance, [])

      from(config, :retired_keys)
      |> Kernel.++(from(config, :retired_key_files))
      |> Enum.flat_map(fn {from, source} -> resolve(from, source) end)
    end)
  end

  defp from(config, key), do: Enum.map(Keyword.get(config, key, []), &{key, &1})

  # The key `/setup` generated (#1929), once a mounted key has replaced it as
  # the signer: everything it signed keeps verifying with no registration step,
  # because the instance still holds it. While it is still the active key it is
  # `current/0`'s, not a retired one.
  defp stored_but_replaced do
    with {:ok, pem} <- KilnCMS.Provenance.stored_key(),
         {:ok, private_key} <- Keys.rsa_private_key(pem) do
      stored = describe({:rsa, Keys.rsa_public_key(private_key)})

      case resolve_current() do
        {:ok, %{key_id: key_id}} when key_id == stored.key_id -> []
        _replaced_or_none -> [stored]
      end
    else
      _none -> []
    end
  end

  @doc """
  Every ML-DSA-65 key that can verify a manifest: the active one first (the
  mounted one, or else the stored one), then the other stored ones, then those
  in the two retired lists. Revoked keys are left out, and a stored row that
  fails its check was never in. Nor is a mounted key that can't be read.

  Without the stored ones when their table can't be read, or the mounted one
  when it can't be; `read_additional/0` tells that apart from there being none.
  """
  @spec additional() :: [additional_entry()]
  def additional, do: read_additional() |> elem(1)

  @doc "`additional/0`, as `:incomplete` when a stored or mounted key could not be read."
  @spec read_additional() :: {:ok | :incomplete, [additional_entry()]}
  def read_additional do
    revoked = revoked()
    {read, keys} = resolve_additional()
    {read, Enum.reject(keys, &MapSet.member?(revoked, &1.key_id))}
  end

  # Revoked ones included, like `resolve_retired/0`.
  defp resolve_additional do
    # Only a read that worked is kept, for the reason `current/0`'s is.
    {read, stored} =
      case cached(:stored_additional, &StoredKeys.load/0, &ok?/1) do
        {:ok, keys} -> {:ok, Enum.map(keys, &describe_additional(&1.public, &1.status))}
        {:error, :unavailable} -> {:incomplete, []}
      end

    {read, mounted, stored} =
      case MlDsaKey.mounted() do
        nil ->
          {read, [], stored}

        {:ok, %{private_key: key}} ->
          {read, [describe_additional(key.public, :active)], retire(stored)}

        {:error, _unusable} ->
          {:incomplete, [], retire(stored)}
      end

    configured =
      for {:mldsa65, _key} = public <- configured_retired(),
          do: describe_additional(public, :retired)

    # The same key can be there more than once (stored, and also registered by
    # its public half, or mounted). It is published once, as the first of them.
    {read, Enum.uniq_by(mounted ++ stored ++ configured, & &1.key_id)}
  end

  defp retire(entries), do: Enum.map(entries, &%{&1 | status: :retired})

  @doc """
  The public key for a manifest's signature by algorithm `alg` and key
  `key_id`, with the errors `verifier/1` gives. A key id of the other
  algorithm's is an unknown one. `{:error, :keys_unavailable}` when the stored
  keys or the mounted ML-DSA-65 one could not be read and it is none of the
  others: it may well be ours. `{:error, :ml_dsa_unavailable}` when that is
  because this runtime can't use the mounted one.
  """
  @spec manifest_verifier(String.t(), String.t()) :: {:ok, Signing.public()} | {:error, term()}
  def manifest_verifier("rsa-sha256", key_id) when is_binary(key_id) do
    with {:ok, public_key} <- verifier(key_id), do: {:ok, {:rsa, public_key}}
  end

  def manifest_verifier(alg, key_id) when is_binary(alg) and is_binary(key_id) do
    with :ok <- check_revoked(key_id) do
      {read, keys} = read_additional()

      case {Enum.find(keys, &(&1.key_id == key_id and &1.alg == alg)), read} do
        {%{public_key: public_key}, _read} -> {:ok, public_key}
        {nil, :ok} -> {:error, {:unknown_key_id, key_id}}
        {nil, :incomplete} -> {:error, unread_reason()}
      end
    end
  end

  # A mounted key this runtime can't derive is one it couldn't check a signature
  # by either, which is not a key that went missing.
  defp unread_reason do
    if MlDsaKey.mounted() == {:error, :unsupported},
      do: :ml_dsa_unavailable,
      else: :keys_unavailable
  end

  @doc """
  The public key that should verify a signature bearing `key_id`.

  `nil` means "whatever is signing today" (used when signing, and by callers
  with no recorded key_id). A `key_id` that matches neither the active key nor
  a retired one is `{:error, {:unknown_key_id, key_id}}` — deliberately
  distinct from a signature that fails against a key we *do* hold, which is
  evidence of tampering. A revoked `key_id` is `{:error, {:revoked_key_id, id}}`
  whichever key it names.
  """
  @spec verifier(String.t() | nil) :: {:ok, tuple()} | {:error, term()}
  def verifier(nil) do
    with {:ok, entry} <- current(), do: {:ok, entry.public_key}
  end

  def verifier(key_id) when is_binary(key_id) do
    with :ok <- check_revoked(key_id), do: registered_verifier(key_id)
  end

  defp registered_verifier(key_id) do
    case current() do
      {:ok, %{key_id: ^key_id, public_key: public_key}} ->
        {:ok, public_key}

      # Either the active key is a different one (a rotation) or it can't be
      # resolved at all; both fall through to the retired registry.
      _current ->
        case Enum.find(retired(), &(&1.key_id == key_id)) do
          %{public_key: public_key} -> {:ok, public_key}
          nil -> {:error, {:unknown_key_id, key_id}}
        end
    end
  end

  @doc """
  The revoked key ids, normalized (`sha256:<hex>`): the union of the source
  `:revoked_key_ids` and `:revoked_key_ids_env`, which
  `KILN_PROVENANCE_REVOKED_KEY_IDS` sets. Read from config on every call.

  A malformed entry is skipped here: it cannot equal any key's id, so skipping
  it trusts nothing more. `validate_revoked!/0` refuses it at boot.
  """
  @spec revoked() :: MapSet.t(String.t())
  def revoked do
    revoked_entries()
    |> Enum.flat_map(fn entry ->
      case normalize_key_id(entry) do
        {:ok, key_id} -> [key_id]
        :error -> []
      end
    end)
    |> MapSet.new()
  end

  @doc "`:ok`, or `{:error, {:revoked_key_id, id}}` when `key_id` is revoked."
  @spec check_revoked(String.t()) :: :ok | {:error, {:revoked_key_id, String.t()}}
  def check_revoked(key_id) when is_binary(key_id) do
    with {:ok, normalized} <- normalize_key_id(key_id),
         true <- MapSet.member?(revoked(), normalized) do
      {:error, {:revoked_key_id, normalized}}
    else
      _not_revoked -> :ok
    end
  end

  @doc """
  A key id as `revoked/0` holds it: trimmed, lowercased, with the `sha256:`
  prefix added when it was left off. `:error` unless what remains is 64 hex
  digits.
  """
  @spec normalize_key_id(term()) :: {:ok, String.t()} | :error
  def normalize_key_id(value) when is_binary(value) do
    hex =
      case value |> String.trim() |> String.downcase() do
        "sha256:" <> hex -> hex
        hex -> hex
      end

    if String.match?(hex, ~r/\A[0-9a-f]{64}\z/), do: {:ok, "sha256:" <> hex}, else: :error
  end

  def normalize_key_id(_other), do: :error

  @doc """
  Raise unless every configured revoked key id is well formed. Called at boot,
  so a typo refuses to start the node instead of quietly revoking nothing.
  """
  @spec validate_revoked!() :: :ok
  def validate_revoked! do
    # Counted, not echoed: whatever was put here by mistake must not reach the
    # boot log.
    case Enum.count(revoked_entries(), &(normalize_key_id(&1) == :error)) do
      0 ->
        :ok

      malformed ->
        which =
          if malformed == 1,
            do: "1 entry that is not a key id",
            else: "#{malformed} entries that are not key ids"

        raise ArgumentError,
              "KilnCMS.Provenance :revoked_key_ids has #{which}. A key id is " <>
                "\"sha256:\" and 64 hex digits, as /api/provenance/public-key lists it."
    end
  end

  @doc """
  The boot report on revocation, as `{source, message}` pairs for
  `KilnCMS.Config.Report.warn/2`: the active key is revoked, so nothing signs;
  and each revoked id that names none of this instance's keys (the active one,
  a retired one, the one `/setup` generated, or an ML-DSA-65 one), most often a
  typo. Reported
  once at boot; KeyRegistry itself logs nothing about revocation per call.
  """
  @spec revocation_report() :: [{String.t(), String.t()}]
  def revocation_report do
    revoked = revoked()

    if MapSet.size(revoked) == 0,
      do: [],
      else: with_cache(fn -> revocation_report(revoked) end)
  end

  defp revocation_report(revoked) do
    active =
      case resolve_current() do
        {:ok, %{key_id: key_id}} -> key_id
        {:error, _none} -> nil
      end

    {read, additional} = resolve_additional()
    others = Enum.map(resolve_retired() ++ additional, & &1.key_id)

    active_report(active, revoked) ++
      unmatched_report(revoked, MapSet.new([active | others]), read)
  end

  # The RSA key. `KilnCMS.Provenance.MlDsaKey.boot_report/0` has the other.
  defp active_report(active, revoked) do
    if MapSet.member?(revoked, active) do
      [
        {"provenance_active_key_revoked",
         "The provenance signing key #{active} is revoked, so nothing is signed. " <>
           "Mount a new key with KILN_PROVENANCE_KEY_FILE."}
      ]
    else
      []
    end
  end

  # Said even with a key unread: a typo leaves a key trusted that was
  # meant to be revoked.
  defp unmatched_report(revoked, known, read) do
    unread =
      if read == :incomplete,
        do: " Not every ML-DSA-65 key could be read just now, so it may be one of those.",
        else: ""

    for key_id <- Enum.sort(MapSet.to_list(revoked)), not MapSet.member?(known, key_id) do
      {"provenance_revoked_key_unmatched",
       "The revoked provenance key id #{key_id} names none of this instance's keys. " <>
         "Unless it is a key you have since unmounted, check it for a typo " <>
         "(KILN_PROVENANCE_REVOKED_KEY_IDS or :revoked_key_ids)." <> unread}
    end
  end

  defp revoked_entries do
    config = Application.get_env(:kiln_cms, KilnCMS.Provenance, [])
    List.wrap(config[:revoked_key_ids]) ++ List.wrap(config[:revoked_key_ids_env])
  end

  @doc """
  The stable fingerprint naming a key: `sha256:<hex>` over its
  SubjectPublicKeyInfo DER. Two deployments holding the same key agree on it.
  """
  @spec key_id(String.t()) :: String.t()
  def key_id(der_b64) when is_binary(der_b64) do
    digest = der_b64 |> Base.decode64!() |> then(&:crypto.hash(:sha256, &1))
    "sha256:" <> Base.encode16(digest, case: :lower)
  end

  defp describe({:rsa, public_key}) do
    der_b64 = Keys.rsa_public_key_der_b64(public_key)

    %{
      key_id: key_id(der_b64),
      public_key: public_key,
      pem: Keys.rsa_public_key_pem(public_key),
      der_b64: der_b64
    }
  end

  defp describe_additional(public, status) do
    der_b64 = Signing.spki_b64(public)

    %{
      key_id: key_id(der_b64),
      alg: Signing.alg(public),
      status: status,
      public_key: public,
      pem: Signing.public_to_pem(public),
      der_b64: der_b64
    }
  end

  # A `:retired_key_files` entry is a bare path. Widening it to the provider
  # tuple here rather than at the call site keeps anything that ISN'T a path
  # flowing through `fetch_source/1`'s catch-all — wrapping unconditionally
  # made a non-binary entry raise out of `retired/0` (File.read on a tuple),
  # taking down verification for every key, which is the opposite of the
  # log-and-skip contract above.
  defp resolve(:retired_key_files, path) when is_binary(path),
    do: resolve(:retired_key_files, {:file, %{"path" => path}})

  # A config entry is a provider tuple or the PEM itself. `from` names the
  # config key it came from, so the warning points at the thing to go fix —
  # a path from KILN_PROVENANCE_RETIRED_KEY_FILES is not in :retired_keys.
  defp resolve(from, source) do
    with {:ok, pem} <- fetch_source(source),
         {:ok, public} <- public_from_pem(pem) do
      [public]
    else
      {:error, reason} ->
        Logger.warning(
          "Skipping unreadable #{inspect(from)} entry (#{source_shape(source)}): " <>
            Keys.describe_error(reason)
        )

        []
    end
  end

  # RSA first and by its own parser, so every file read before ML-DSA-65 keys
  # existed is read the same way. The second one's reason is reported: it knows
  # both types.
  defp public_from_pem(pem) do
    with {:error, rsa_reason} <- rsa_from_pem(pem) do
      case Signing.public_from_pem(pem) do
        {:ok, {:mldsa65, _key} = public} -> {:ok, public}
        {:ok, {:rsa, _key}} -> {:error, rsa_reason}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp rsa_from_pem(pem) do
    with {:ok, public_key} <- Keys.rsa_public_key_from_pem(pem), do: {:ok, {:rsa, public_key}}
  end

  # Names the entry without printing it: an inline entry is the key material
  # itself, which must not reach the log. The reason already names the path or
  # variable when there is one.
  defp source_shape(pem) when is_binary(pem), do: "an inline PEM"

  defp source_shape({provider, _config}) when is_atom(provider),
    do: "a #{inspect(provider)} source"

  defp source_shape(_other), do: "an entry of unsupported shape"

  defp fetch_source(pem) when is_binary(pem), do: {:ok, pem}

  defp fetch_source({provider, config}) do
    if provider in Keys.provider_names() do
      Keys.provider!(provider).fetch(config)
    else
      {:error, {:invalid_key_source, provider}}
    end
  end

  defp fetch_source(other), do: {:error, {:invalid_key_source, other}}
end
