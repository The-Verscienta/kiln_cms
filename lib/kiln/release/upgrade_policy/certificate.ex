defmodule Kiln.Release.UpgradePolicy.Certificate do
  @moduledoc """
  Reads the claims `Kiln.Release.UpgradePolicy` requires from the Sigstore
  (Fulcio) certificate that signed an attestation. Internal.

  The certificate is the base64 DER in a Sigstore bundle's
  `verificationMaterial.certificate.rawBytes`. It is decoded offline with
  `:public_key`, and these of Fulcio's extensions are read
  ([Fulcio's OID directory](https://github.com/sigstore/fulcio/blob/main/docs/oid-info.md)):

  | OID | Fulcio's name | Example |
  | --- | --- | --- |
  | `1.3.6.1.4.1.57264.1.1` | Issuer (the older form) | `https://token.actions.githubusercontent.com` |
  | `1.3.6.1.4.1.57264.1.8` | Issuer (V2) | `https://token.actions.githubusercontent.com` |
  | `1.3.6.1.4.1.57264.1.9` | Build Signer URI | `https://github.com/owner/name/.github/workflows/release.yml@refs/tags/v1.19.1` |
  | `1.3.6.1.4.1.57264.1.11` | Runner Environment | `github-hosted` |
  | `1.3.6.1.4.1.57264.1.12` | Source Repository URI | `https://github.com/owner/name` |
  | `1.3.6.1.4.1.57264.1.14` | Source Repository Ref | `refs/tags/v1.19.1` |
  | `1.3.6.1.4.1.57264.1.23` | Deployment Environment | `release` |

  Fulcio writes `.1.8` and every later extension as a DER-encoded UTF8String,
  and one that is anything else is not read as text: the certificate fails.
  The older Issuer, `.1.1`, is the one read here that Fulcio writes as raw
  text with no DER around it. The bytes must be one certificate and nothing
  more: bytes after its end fail it.

  ## What this does not do

  **It does not verify the certificate.** Not its signature, not its chain to
  Fulcio's root, not its validity period, not the transparency log entry, and
  not that it signed the predicate it came with. The updater's shell does all
  of that with `cosign` before it calls the policy. Given a certificate that
  was never verified, this module reads whatever its author wrote.

  ## When a certificate passes

  `verify/4` answers `{:ok, version}` when all of these hold:

    * the issuer (V2) is GitHub Actions',
      `https://token.actions.githubusercontent.com`, and the older issuer
      extension, when the certificate has one, says the same;
    * the runner environment is `github-hosted`: a self-hosted runner is a
      machine GitHub does not vouch for;
    * the source repository is `https://github.com/<repository>`, compared
      without regard to case, as GitHub compares names;
    * the build signer is that repository's workflow for the kind of
      statement, at the certificate's own source ref:
      `.github/workflows/release.yml` for a manifest,
      `.github/workflows/withdraw-release.yml` for a withdrawal;
    * the source ref is a version tag: `refs/tags/vX.Y.Z`, or
      `refs/tags/vX.Y.Z-rc.N` where the caller allows a release candidate;
    * the deployment environment is `release`.

  `version` is the one the tag names. The environment is the claim a tag
  pusher cannot give themselves: its protection rules live in the
  repository's settings and not in the workflow file (ADR 0121).
  """

  require Record

  Record.defrecordp(
    :certificate,
    :Certificate,
    Record.extract(:Certificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :tbs_certificate,
    :TBSCertificate,
    Record.extract(:TBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :extension,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  # The last arc under Fulcio's `1.3.6.1.4.1.57264.1`.
  # `.1` is the one Fulcio writes as raw text; the rest are DER UTF8Strings.
  @claims %{
    1 => {:issuer_v1, :raw},
    8 => {:issuer, :der},
    9 => {:signer_uri, :der},
    11 => {:runner_environment, :der},
    12 => {:repository_uri, :der},
    14 => {:ref, :der},
    23 => {:environment, :der}
  }

  @workflows %{
    manifest: ".github/workflows/release.yml",
    withdrawal: ".github/workflows/withdraw-release.yml"
  }

  @environment "release"
  @issuer "https://token.actions.githubusercontent.com"
  @runner_environment "github-hosted"
  @host "https://github.com/"

  # A Fulcio certificate is about 2.5 kB of base64. Anything far larger is
  # not one, and is not handed to the decoder.
  @max_encoded_bytes 32_768

  @number "(?:0|[1-9][0-9]*)"
  @final_ref Regex.compile!("\\Arefs/tags/v(#{@number}\\.#{@number}\\.#{@number})\\z")
  @candidate_ref Regex.compile!(
                   "\\Arefs/tags/v(#{@number}\\.#{@number}\\.#{@number}-rc\\.#{@number})\\z"
                 )

  @typedoc "The claims, each nil when the certificate has no such extension."
  @type claims :: %{
          issuer: String.t() | nil,
          issuer_v1: String.t() | nil,
          runner_environment: String.t() | nil,
          signer_uri: String.t() | nil,
          repository_uri: String.t() | nil,
          ref: String.t() | nil,
          environment: String.t() | nil
        }

  @typedoc "Which statement the certificate signed."
  @type kind :: :manifest | :withdrawal

  @doc "The workflow path a certificate of `kind` must name."
  @spec workflow(kind()) :: String.t()
  def workflow(kind), do: Map.fetch!(@workflows, kind)

  @doc "The deployment environment every certificate must name."
  @spec environment() :: String.t()
  def environment, do: @environment

  @doc "The OIDC issuer every certificate must name: GitHub Actions'."
  @spec issuer() :: String.t()
  def issuer, do: @issuer

  @doc "The runner environment every certificate must name."
  @spec runner_environment() :: String.t()
  def runner_environment, do: @runner_environment

  @doc """
  Reads the claims from a base64 DER certificate: `{:ok, claims}`, or
  `{:error, why}` with one plain sentence when it is not one certificate and
  nothing more, holds an extension twice, or holds one that is not the text
  Fulcio writes.
  """
  @spec read(term()) :: {:ok, claims()} | {:error, String.t()}
  def read(encoded) when is_binary(encoded) and byte_size(encoded) <= @max_encoded_bytes do
    with {:ok, der} <- decode64(encoded),
         :ok <- whole(der),
         {:ok, extensions} <- extensions(der) do
      claims(extensions)
    end
  end

  def read(_other), do: {:error, "the certificate is not base64 text of a plausible size"}

  @doc """
  Whether a certificate passes for `kind` in `repository` (`"owner/name"`):
  `{:ok, version}` with the version its tag names, or `{:error, why}`.

  `allow` lists the tags accepted: `:final` (`vX.Y.Z`) and `:candidate`
  (`vX.Y.Z-rc.N`). See the moduledoc for the conditions.
  """
  @spec verify(term(), kind(), String.t(), [:final | :candidate]) ::
          {:ok, Version.t()} | {:error, String.t()}
  def verify(encoded, kind, repository, allow)
      when kind in [:manifest, :withdrawal] and is_binary(repository) and is_list(allow) do
    with {:ok, claims} <- read(encoded),
         :ok <- issuer(claims),
         :ok <- runner(claims),
         :ok <- repository(claims, repository),
         {:ok, version} <- tagged_version(claims, allow),
         :ok <- signer(claims, kind),
         :ok <- deployment(claims) do
      {:ok, version}
    end
  end

  ## Decoding

  defp decode64(encoded) do
    case Base.decode64(String.trim(encoded)) do
      {:ok, der} when der != "" -> {:ok, der}
      _ -> {:error, "the certificate is not base64"}
    end
  end

  # A certificate is one DER SEQUENCE. Its length must account for every
  # byte: the decoder below is not relied on to notice what follows it.
  defp whole(<<0x30, rest::binary>>) do
    case der_length(rest) do
      {length, body} when byte_size(body) == length -> :ok
      _ -> {:error, "the certificate is not one DER X.509 certificate and nothing more"}
    end
  end

  defp whole(_der), do: {:error, "the certificate is not a DER X.509 certificate"}

  # `:public_key` raises, exits or throws on bytes that are not a
  # certificate, depending on where the ASN.1 decoder gives up. The bytes
  # come from a registry, so every one of those is an answer, not a crash.
  defp extensions(der) do
    case :public_key.pkix_decode_cert(der, :plain) do
      certificate(tbsCertificate: tbs_certificate(extensions: extensions))
      when is_list(extensions) ->
        {:ok, extensions}

      _no_extensions ->
        {:ok, []}
    end
  rescue
    _error -> {:error, "the certificate is not a DER X.509 certificate"}
  catch
    _kind, _reason -> {:error, "the certificate is not a DER X.509 certificate"}
  end

  defp claims(extensions) do
    empty = Map.new(@claims, fn {_arc, {name, _encoding}} -> {name, nil} end)

    Enum.reduce_while(extensions, {:ok, empty}, fn entry, {:ok, acc} ->
      case claim(entry) do
        :skip -> {:cont, {:ok, acc}}
        {name, read} -> put_claim(acc, name, read)
      end
    end)
  end

  defp put_claim(acc, name, _read) when :erlang.map_get(name, acc) != nil,
    do: {:halt, {:error, "the certificate holds its #{label(name)} twice"}}

  defp put_claim(_acc, name, :error),
    do: {:halt, {:error, "the certificate's #{label(name)} is not text"}}

  defp put_claim(acc, name, {:ok, value}), do: {:cont, {:ok, Map.put(acc, name, value)}}

  # Fulcio's prefix and one more arc, for the extensions read here.
  defp claim(extension(extnID: oid, extnValue: value)) when is_tuple(oid) do
    case Tuple.to_list(oid) do
      [1, 3, 6, 1, 4, 1, 57_264, 1, arc] when is_map_key(@claims, arc) ->
        {name, encoding} = Map.fetch!(@claims, arc)
        {name, text(value, encoding)}

      _other ->
        :skip
    end
  end

  defp claim(_other), do: :skip

  # A DER UTF8String (tag 0x0C) that spans the whole value, and nothing
  # else. Raw text is read only for the extension Fulcio writes that way.
  defp text(<<0x0C, rest::binary>>, :der) do
    case der_length(rest) do
      {length, body} when byte_size(body) == length -> plain(body)
      _ -> :error
    end
  end

  defp text(raw, :raw) when is_binary(raw), do: plain(raw)
  defp text(_other, _encoding), do: :error

  # DER lengths: the shortest form only.
  defp der_length(<<0::1, length::7, body::binary>>), do: {length, body}
  defp der_length(<<0x81, length, body::binary>>) when length >= 0x80, do: {length, body}
  defp der_length(<<0x82, length::16, body::binary>>) when length > 0xFF, do: {length, body}
  defp der_length(_other), do: :error

  defp plain(text) do
    if String.valid?(text) and not String.match?(text, ~r/[\x00-\x1f\x7f]/),
      do: {:ok, text},
      else: :error
  end

  ## The conditions

  defp issuer(%{issuer: nil}), do: {:error, "the certificate names no issuer"}

  defp issuer(%{issuer: @issuer, issuer_v1: older}) when older in [nil, @issuer], do: :ok

  defp issuer(%{issuer: @issuer}),
    do: {:error, "the certificate's two issuer extensions disagree"}

  defp issuer(_claims), do: {:error, "the certificate was not issued to GitHub Actions"}

  defp runner(%{runner_environment: nil}),
    do: {:error, "the certificate names no runner environment"}

  defp runner(%{runner_environment: @runner_environment}), do: :ok

  defp runner(_claims),
    do: {:error, "the certificate's runner environment is not #{@runner_environment}"}

  defp repository(%{repository_uri: nil}, _repository),
    do: {:error, "the certificate names no source repository"}

  defp repository(%{repository_uri: uri}, repository) do
    if String.downcase(uri, :ascii) == String.downcase(@host <> repository, :ascii),
      do: :ok,
      else: {:error, "the certificate is for another repository"}
  end

  defp tagged_version(%{ref: nil}, _allow), do: {:error, "the certificate names no source ref"}

  defp tagged_version(%{ref: ref}, allow) do
    patterns =
      Enum.flat_map(allow, fn
        :final -> [@final_ref]
        :candidate -> [@candidate_ref]
        _other -> []
      end)

    with [_whole, text] <- Enum.find_value(patterns, &Regex.run(&1, ref)),
         {:ok, version} <- Version.parse(text) do
      {:ok, version}
    else
      _ -> {:error, "the certificate's source ref is not an accepted version tag"}
    end
  end

  defp signer(%{signer_uri: nil}, _kind), do: {:error, "the certificate names no build signer"}

  defp signer(%{signer_uri: signer, repository_uri: repository, ref: ref}, kind) do
    if signer == "#{repository}/#{workflow(kind)}@#{ref}",
      do: :ok,
      else: {:error, "the certificate was not issued to the #{workflow(kind)} workflow"}
  end

  defp deployment(%{environment: nil}),
    do: {:error, "the certificate names no deployment environment"}

  defp deployment(%{environment: @environment}), do: :ok

  defp deployment(_claims),
    do: {:error, "the certificate's deployment environment is not #{@environment}"}

  defp label(:issuer), do: "issuer"
  defp label(:issuer_v1), do: "older issuer"
  defp label(:runner_environment), do: "runner environment"
  defp label(:signer_uri), do: "build signer"
  defp label(:repository_uri), do: "source repository"
  defp label(:ref), do: "source ref"
  defp label(:environment), do: "deployment environment"
end
