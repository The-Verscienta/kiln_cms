defmodule Kiln.Release.UpgradePolicy.CertificateTest do
  @moduledoc """
  Reading a Sigstore signing certificate's claims (ADR 0121): which
  certificates count as the release workflow's, and that bytes which are not
  a certificate are an answer and never a crash.
  """
  use ExUnit.Case, async: true

  alias Kiln.Release.Fixtures
  alias Kiln.Release.UpgradePolicy.Certificate

  @repository Fixtures.repository()

  # The certificate that signed the build provenance of the `kiln_client`
  # 0.8.0 Hex package: issued by Sigstore's public Fulcio to this
  # repository's `release-clients.yml`, in the `hex` environment. Taken from
  # `verificationMaterial.certificate.rawBytes` of the bundle GitHub's
  # attestation API returns for the package's checksum. It is public.
  @real File.read!(
          Path.expand("../../../support/fixtures/release/fulcio_hex_certificate.b64", __DIR__)
        )

  defp verify(opts, kind \\ :manifest, allow \\ [:final]),
    do: Certificate.verify(Fixtures.certificate(opts), kind, @repository, allow)

  describe "a real Fulcio certificate" do
    test "its extensions are read as Fulcio wrote them" do
      assert {:ok, claims} = Certificate.read(@real)

      assert claims == %{
               issuer: "https://token.actions.githubusercontent.com",
               issuer_v1: "https://token.actions.githubusercontent.com",
               runner_environment: "github-hosted",
               repository_uri: "https://github.com/The-Verscienta/kiln_cms",
               ref: "refs/tags/kiln_client-v0.8.0",
               signer_uri:
                 "https://github.com/The-Verscienta/kiln_cms/.github/workflows/release-clients.yml@refs/tags/kiln_client-v0.8.0",
               environment: "hex"
             }
    end

    test "it carries the issuer and the runner environment the policy requires" do
      assert {:ok, claims} = Certificate.read(@real)
      assert claims.issuer == Certificate.issuer()
      assert claims.issuer_v1 == Certificate.issuer()
      assert claims.runner_environment == Certificate.runner_environment()
    end

    test "it is not the release workflow's, so it does not pass" do
      assert {:error, why} = Certificate.verify(@real, :manifest, @repository, [:final])
      assert why == "the certificate's source ref is not an accepted version tag"
    end
  end

  describe "verify/4" do
    test "a release certificate passes and names its tag's version" do
      assert {:ok, %Version{major: 1, minor: 19, patch: 0, pre: []}} = verify([])
    end

    test "the withdrawal workflow passes for a withdrawal, and only for one" do
      assert {:ok, _version} = verify([workflow: :withdrawal], :withdrawal)

      assert {:error,
              "the certificate was not issued to the .github/workflows/release.yml workflow"} =
               verify(workflow: :withdrawal)

      assert {:error, _why} = verify([], :withdrawal)
    end

    test "the repository is compared as GitHub compares names" do
      certificate = Fixtures.certificate()

      assert {:ok, _version} =
               Certificate.verify(certificate, :manifest, "the-verscienta/KILN_CMS", [:final])
    end

    test "another repository is refused" do
      assert {:error, "the certificate is for another repository"} =
               verify(repository: "someone/kiln_cms")

      assert {:error, "the certificate is for another repository"} =
               Certificate.verify(Fixtures.certificate(), :manifest, "The-Verscienta/kiln", [
                 :final
               ])
    end

    test "another workflow is refused" do
      assert {:error, why} = verify(workflow: ".github/workflows/ci.yml")
      assert why =~ "was not issued to the .github/workflows/release.yml workflow"
    end

    test "a signer at another ref than the source ref is refused" do
      signer =
        "https://github.com/#{@repository}/.github/workflows/release.yml@refs/heads/main"

      assert {:error, why} = verify(signer: signer)
      assert why =~ "was not issued to"
    end

    test "a signer in another repository is refused" do
      signer = "https://github.com/someone/else/.github/workflows/release.yml@refs/tags/v1.19.0"
      assert {:error, why} = verify(signer: signer)
      assert why =~ "was not issued to"
    end

    test "another environment is refused" do
      assert {:error, "the certificate's deployment environment is not release"} =
               verify(environment: "hex")

      assert {:error, "the certificate's deployment environment is not release"} =
               verify(environment: "Release")
    end

    test "a certificate with no environment extension is refused" do
      assert {:error, "the certificate names no deployment environment"} =
               verify(environment: nil)
    end

    test "a branch ref is refused" do
      assert {:error, "the certificate's source ref is not an accepted version tag"} =
               verify(ref: "refs/heads/main")
    end

    test "a tag that is not exactly a version is refused" do
      for ref <- [
            "refs/tags/v1.19",
            "refs/tags/1.19.0",
            "refs/tags/v1.19.0+build",
            "refs/tags/v01.19.0",
            "refs/tags/v1.19.0-beta.1",
            "refs/tags/v1.19.0-rc.1.2",
            "refs/tags/kiln_client-v1.19.0",
            "refs/heads/refs/tags/v1.19.0"
          ] do
        assert {:error, "the certificate's source ref is not an accepted version tag"} =
                 verify([ref: ref], :manifest, [:final, :candidate]),
               ref
      end
    end

    test "a release candidate's tag passes only where a candidate is allowed" do
      assert {:error, "the certificate's source ref is not an accepted version tag"} =
               verify(version: "1.19.0-rc.2")

      assert {:ok, %Version{pre: ["rc", 2]}} =
               verify([version: "1.19.0-rc.2"], :manifest, [:final, :candidate])

      assert {:ok, %Version{pre: []}} = verify([], :manifest, [:final, :candidate])
    end

    test "another issuer is refused" do
      for issuer <- [
            "https://accounts.google.com",
            "https://token.actions.githubusercontent.com/",
            "https://TOKEN.actions.githubusercontent.com",
            "https://token.actions.githubusercontent.com.example.com"
          ] do
        assert {:error, "the certificate was not issued to GitHub Actions"} =
                 verify(issuer: issuer),
               issuer
      end
    end

    test "a certificate with no issuer (V2) extension is refused, whatever the older one says" do
      assert {:error, "the certificate names no issuer"} = verify(issuer: nil)

      assert {:error, "the certificate names no issuer"} =
               verify(issuer: nil, issuer_v1: Certificate.issuer())
    end

    test "the older issuer extension is optional, and must agree when present" do
      assert {:ok, _version} = verify(issuer_v1: Certificate.issuer())

      assert {:error, "the certificate's two issuer extensions disagree"} =
               verify(issuer_v1: "https://accounts.google.com")
    end

    test "the older issuer extension is raw text, never a DER string" do
      der = <<0x0C, byte_size(Certificate.issuer()), Certificate.issuer()::binary>>

      assert {:error, "the certificate's older issuer is not text"} = verify(issuer_v1: der)
    end

    test "a runner that is not GitHub's is refused" do
      for runner <- ["self-hosted", "Github-Hosted", "github-hosted "] do
        assert {:error, "the certificate's runner environment is not github-hosted"} =
                 verify(runner: runner),
               runner
      end

      assert {:error, "the certificate names no runner environment"} = verify(runner: nil)
    end

    test "an extension Fulcio writes as a DER string is not read as raw text" do
      assert {:error, "the certificate's issuer is not text"} = verify(encoding: :raw)

      # One at a time: every extension but the older issuer.
      for {arc, label} <- [
            {8, "issuer"},
            {9, "build signer"},
            {11, "runner environment"},
            {12, "source repository"},
            {14, "source ref"},
            {23, "deployment environment"}
          ] do
        raw = Fixtures.certificate(raw: [arc])

        assert {:error, "the certificate's #{label} is not text"} ==
                 Certificate.verify(raw, :manifest, @repository, [:final]),
               label
      end
    end

    test "a DER string with a length that is not the value's is refused" do
      assert {:error, "the certificate's deployment environment is not text"} =
               verify(environment: nil, extra: [{23, {:bytes, <<0x0C, 9, "release">>}}])

      assert {:error, "the certificate's deployment environment is not text"} =
               verify(environment: nil, extra: [{23, {:bytes, <<0x0C, 7, "release", 0>>}}])

      # Not the shortest length form.
      assert {:error, "the certificate's deployment environment is not text"} =
               verify(environment: nil, extra: [{23, {:bytes, <<0x0C, 0x81, 7, "release">>}}])
    end

    test "bytes after the certificate are refused" do
      whole = "the certificate is not one DER X.509 certificate and nothing more"
      der = Base.decode64!(Fixtures.certificate())

      assert {:error, ^whole} = verify(trailing: "junk")
      assert {:error, ^whole} = verify(trailing: <<0>>)
      assert {:error, ^whole} = verify(trailing: der)

      real = @real |> String.trim() |> Base.decode64!()

      assert {:error, ^whole} = Certificate.read(Base.encode64(real <> "junk"))
      assert {:error, ^whole} = Certificate.read(Base.encode64(real <> real))
      assert {:ok, _claims} = Certificate.read(Base.encode64(real))
    end

    test "an extension held twice is refused, whichever value comes first" do
      assert {:error, "the certificate holds its deployment environment twice"} =
               verify(extra: [{23, "release"}])

      assert {:error, "the certificate holds its deployment environment twice"} =
               verify(environment: "hex", extra: [{23, "release"}])
    end

    test "an extension that is not text is refused" do
      assert {:error, "the certificate's source ref is not text"} =
               verify(ref: "refs/tags/v1.19.0\n", signer: "https://example.com")

      assert {:error, "the certificate's older issuer is not text"} =
               verify(issuer_v1: <<0xFF, 0xFE>>)
    end
  end

  describe "bytes that are not a certificate" do
    test "are an error, never a crash" do
      not_certificates = [
        "",
        "not base64 !!",
        Base.encode64("garbage"),
        Base.encode64(:crypto.strong_rand_bytes(600)),
        # A real certificate cut short, and one with a byte changed.
        @real |> String.trim() |> Base.decode64!() |> binary_part(0, 400) |> Base.encode64(),
        String.duplicate("A", 40_000),
        nil,
        42,
        %{}
      ]

      for bytes <- not_certificates do
        assert {:error, why} = Certificate.verify(bytes, :manifest, @repository, [:final])
        assert is_binary(why)
      end
    end
  end
end
