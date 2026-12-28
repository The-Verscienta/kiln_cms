defmodule Kiln.Release.Fixtures do
  @moduledoc """
  Signed-looking inputs for `Kiln.Release.UpgradePolicy`'s tests: signing
  certificates that carry Fulcio's extensions, release manifests from the
  real builder, withdrawals, and whole `decide` inputs.

  The certificates are self-signed with a throwaway key. Nothing verifies
  them, and the policy never does either: the updater's shell runs `cosign`
  first. They exist so the policy reads the same DER a Sigstore bundle
  holds.
  """

  alias Kiln.Release.Manifest

  @repository "The-Verscienta/kiln_cms"
  @fulcio [1, 3, 6, 1, 4, 1, 57_264, 1]
  @issuer "https://token.actions.githubusercontent.com"
  @ecdsa_with_sha256 {1, 2, 840, 10_045, 4, 3, 2}
  @ec_public_key {1, 2, 840, 10_045, 2, 1}

  @doc "The repository the fixtures are signed for."
  def repository, do: @repository

  @doc """
  A base64 DER certificate. Options, each with the passing value as default:

    * `:repository` — `"owner/name"`;
    * `:workflow` — `:manifest`, `:withdrawal`, or a path;
    * `:ref` — the source ref, or `:version` to name a tag `refs/tags/v…`;
    * `:environment` — the deployment environment, or nil for no extension;
    * `:issuer` — the OIDC issuer (V2), or nil for no extension;
    * `:issuer_v1` — the older, raw issuer extension, or nil for none (the
      default: Fulcio still writes it, and the policy does not need it);
    * `:runner` — the runner environment, or nil for no extension;
    * `:signer` — the whole build signer URI, to break it;
    * `:encoding` — `:der` (Fulcio's UTF8String) or `:raw`, for every
      extension but the older issuer, which is always raw;
    * `:raw` — the arcs to write as raw text when the rest are DER;
    * `:extra` — `{arc, text}` pairs appended, to repeat an extension, or
      `{arc, {:bytes, value}}` for a value written as given;
    * `:trailing` — bytes appended after the certificate's DER.
  """
  def certificate(opts \\ []) do
    repository = Keyword.get(opts, :repository, @repository)
    ref = Keyword.get(opts, :ref, "refs/tags/v#{Keyword.get(opts, :version, "1.19.0")}")
    uri = "https://github.com/#{repository}"
    signer = Keyword.get(opts, :signer, "#{uri}/#{workflow(opts[:workflow])}@#{ref}")
    encoding = Keyword.get(opts, :encoding, :der)

    claims =
      [
        {1, Keyword.get(opts, :issuer_v1)},
        {8, Keyword.get(opts, :issuer, @issuer)},
        {9, signer},
        {11, Keyword.get(opts, :runner, "github-hosted")},
        {12, uri},
        {14, ref},
        {23, Keyword.get(opts, :environment, "release")}
      ] ++ Keyword.get(opts, :extra, [])

    extensions =
      for {arc, text} <- claims, text != nil do
        encoding = if arc == 1 or arc in Keyword.get(opts, :raw, []), do: :raw, else: encoding
        {:Extension, List.to_tuple(@fulcio ++ [arc]), false, encode(text, encoding)}
      end

    Base.encode64(sign(extensions) <> Keyword.get(opts, :trailing, ""))
  end

  defp workflow(nil), do: workflow(:manifest)
  defp workflow(:manifest), do: ".github/workflows/release.yml"
  defp workflow(:withdrawal), do: ".github/workflows/withdraw-release.yml"
  defp workflow(path) when is_binary(path), do: path

  defp encode({:bytes, value}, _encoding), do: value
  defp encode(text, :raw), do: text
  defp encode(text, :der) when byte_size(text) < 0x80, do: <<0x0C, byte_size(text), text::binary>>

  defp encode(text, :der) when byte_size(text) < 0x100,
    do: <<0x0C, 0x81, byte_size(text), text::binary>>

  defp encode(text, :der), do: <<0x0C, 0x82, byte_size(text)::16, text::binary>>

  defp sign(extensions) do
    {:ECPrivateKey, _version, _private, parameters, public, _attributes} = key = key()
    name = {:rdnSequence, [[{:AttributeTypeAndValue, {2, 5, 4, 3}, {:utf8String, "fixture"}}]]}

    :public_key.pkix_sign(
      {:OTPTBSCertificate, :v3, 1, {:SignatureAlgorithm, @ecdsa_with_sha256, :asn1_NOVALUE}, name,
       {:Validity, {:utcTime, ~c"260101000000Z"}, {:utcTime, ~c"360101000000Z"}}, name,
       {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, @ec_public_key, parameters},
        {:ECPoint, public}}, :asn1_NOVALUE, :asn1_NOVALUE, extensions},
      key
    )
  end

  # One key per VM: generating one per certificate would dominate the tests.
  defp key do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        key = :public_key.generate_key({:namedCurve, :secp256r1})
        :persistent_term.put(__MODULE__, key)
        key

      key ->
        key
    end
  end

  @doc """
  The manifest `Kiln.Release.Manifest.build/2` emits for `version`, given
  what `rel/release_manifest.exs` would declare (a map of version to
  declarations). Options: `:released_at`, `:security` (a `### Security`
  section in the changelog, default false).
  """
  def manifest(version, declarations \\ %{}, opts \\ []) do
    parsed = Version.parse!(version)
    final = to_string(%Version{parsed | pre: []})

    declarations =
      if parsed.patch == 0,
        do: Map.put_new(declarations, final, %{operator_action: []}),
        else: declarations

    heading = if parsed.pre == [], do: "## [#{version}] - 2027-01-06", else: "## [Unreleased]"
    section = if Keyword.get(opts, :security, false), do: "### Security", else: "### Fixed"

    {:ok, manifest} =
      Manifest.build("v" <> version,
        changelog: "# Changelog\n\n#{heading}\n\n#{section}\n\n- **A change.**\n",
        declarations: declarations,
        released_at: Keyword.get(opts, :released_at, ~U[2027-01-06 14:00:00Z])
      )

    # What the updater reads is the JSON, so what the tests read is too.
    manifest |> Manifest.encode!() |> Jason.decode!()
  end

  @doc "A manifest attestation for `version`: the built manifest and a passing certificate."
  def attested(version, declarations \\ %{}, opts \\ []) do
    {certificate, opts} = Keyword.pop(opts, :certificate, [])

    %{
      "predicate" => manifest(version, declarations, opts),
      "certificate" => certificate(Keyword.put_new(certificate, :version, version))
    }
  end

  @doc "A withdrawal attestation, as `scripts/release/withdrawal.sh` writes the statement."
  def withdrawal(version, opts \\ []) do
    {certificate, overrides} = Keyword.pop(opts, :certificate, [])

    predicate =
      Map.merge(
        %{
          "schema" => 1,
          "version" => version,
          "withdrawn_at" => "2027-01-07T09:00:00Z",
          "scope" => "auto_apply",
          "reason" => "Breaks sign-in on sites with SSO"
        },
        Map.new(overrides, fn {key, value} -> {Atom.to_string(key), value} end)
      )

    %{
      "predicate" => predicate,
      "certificate" =>
        certificate(
          certificate
          |> Keyword.put_new(:version, version)
          |> Keyword.put_new(:workflow, :withdrawal)
        )
    }
  end

  @doc """
  The input checked in as `rel/overlays/share/upgrade-policy/selftest.json`,
  which the image build feeds to `bin/upgrade-policy decide` to prove the
  command runs in the release with an empty environment. A button press from
  1.19.0 to 1.19.1 in a repository that does not exist, so the answer is
  `apply` and the file is of no use against a real one.

  Each call signs with this VM's throwaway key, so the text differs from the
  file's. To write the file again:

      MIX_ENV=test mix run --no-start -e \
        'File.write!("rel/overlays/share/upgrade-policy/selftest.json", Kiln.Release.Fixtures.selftest())'
  """
  def selftest do
    repository = "example/selftest"
    signed = fn version -> [certificate: [repository: repository, version: version]] end

    # The notes address is not checked against anything, and a fixture has
    # no business naming a real repository.
    notes = fn attestation, version ->
      put_in(
        attestation,
        ["predicate", "notes_url"],
        "https://kiln.example/releases/tag/v#{version}"
      )
    end

    running = "1.19.0" |> attested(%{}, signed.("1.19.0")) |> notes.("1.19.0")

    candidate =
      "1.19.1"
      |> attested(
        %{"1.19.1" => %{auto_apply: true, rollback_to: ">= 1.19.0 and < 1.19.1"}},
        [security: true] ++ signed.("1.19.1")
      )
      |> notes.("1.19.1")

    running
    |> decide_input(candidate)
    |> put_in(["settings", "repository"], repository)
    |> Jason.encode!(pretty: true)
    |> Kernel.<>("\n")
  end

  @doc """
  A whole `decide` input: `running` and `candidate` are attestations (or
  lists of them). `overrides` is merged over the top level, string keys.
  """
  def decide_input(running, candidate, overrides \\ %{}) do
    candidate_version = List.wrap(candidate) |> List.first() |> get_in(["predicate", "version"])

    Map.merge(
      %{
        "version" => 1,
        "settings" => %{"repository" => @repository, "auto_patches" => true},
        "now" => "2027-01-08T12:00:00Z",
        "trigger" => "button",
        "target_version" => candidate_version,
        "running" => %{"attestations" => List.wrap(running)},
        "candidate" => %{
          "version" => candidate_version,
          "attestations" => List.wrap(candidate),
          "withdrawals" => []
        }
      },
      overrides
    )
  end
end
