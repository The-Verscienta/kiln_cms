defmodule KilnCMS.Crypto.CapabilitiesTest do
  @moduledoc """
  `KilnCMS.Crypto.Capabilities` (#3818): reads `:crypto`, `:ssl` and `:ssh`,
  and judges a struct. The live read is checked against OTP's own answers
  rather than a fixed expectation, because CI's OTP and a developer's need
  not have the same OpenSSL; the predicates are checked on built structs.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Crypto.Capabilities

  @full %Capabilities{
    openssl: "OpenSSL 3.5.7 9 Jun 2026",
    kems: [:mlkem512, :mlkem768, :mlkem1024],
    signatures: [:mldsa44, :mldsa65, :mldsa87, :slh_dsa_shake_128s],
    tls_groups: [:x25519mlkem768, :x25519, :secp256r1],
    ssh_kex: [:"mlkem768x25519-sha256", :"curve25519-sha256"]
  }

  @classical %Capabilities{
    openssl: "OpenSSL 3.0.22 25 Aug 2026",
    kems: [],
    signatures: [],
    tls_groups: [:x25519, :secp256r1],
    ssh_kex: [:"curve25519-sha256"]
  }

  test "report/0 restates what OTP itself says" do
    caps = Capabilities.report()

    assert caps.kems == Keyword.get(:crypto.supports(), :kems, [])
    assert caps.tls_groups == :ssl.groups(:default)
    assert caps.ssh_kex == Keyword.fetch!(:ssh.default_algorithms(), :kex)
    assert [{_, _, version} | _] = :crypto.info_lib()
    assert caps.openssl == version

    for algorithm <- caps.signatures do
      assert String.starts_with?(Atom.to_string(algorithm), ["mldsa", "slh_dsa"])
    end
  end

  test "a build with ML-KEM offering both hybrids has post-quantum key exchange" do
    assert Capabilities.ml_kem?(@full)
    assert Capabilities.ml_dsa?(@full)
    assert Capabilities.hybrid_tls?(@full)
    assert Capabilities.hybrid_ssh?(@full)
    assert Capabilities.post_quantum_key_exchange?(@full)
  end

  test "a classical build has none of it" do
    refute Capabilities.ml_kem?(@classical)
    refute Capabilities.ml_dsa?(@classical)
    refute Capabilities.hybrid_tls?(@classical)
    refute Capabilities.hybrid_ssh?(@classical)
    refute Capabilities.post_quantum_key_exchange?(@classical)
  end

  test "ml_dsa_65?/1 asks for that parameter set, not any ML-DSA" do
    assert Capabilities.ml_dsa_65?(@full)
    refute Capabilities.ml_dsa_65?(@classical)
    refute Capabilities.ml_dsa_65?(%{@full | signatures: [:mldsa44, :mldsa87]})
  end

  test "any one piece missing means no post-quantum key exchange" do
    for caps <- [
          %{@full | kems: [:mlkem512]},
          %{@full | tls_groups: [:x25519]},
          %{@full | ssh_kex: [:"curve25519-sha256"]}
        ] do
      refute Capabilities.post_quantum_key_exchange?(caps)
    end
  end

  test "summary/1 names the OpenSSL and every capability" do
    assert Capabilities.summary(@full) ==
             "OpenSSL 3.5.7 9 Jun 2026; ML-KEM yes, ML-DSA yes; " <>
               "hybrid TLS group x25519mlkem768 offered; " <>
               "hybrid SSH key exchange mlkem768x25519-sha256 offered"

    assert Capabilities.summary(%{@classical | openssl: nil}) ==
             "OpenSSL version unknown; ML-KEM no, ML-DSA no; " <>
               "hybrid TLS group x25519mlkem768 not offered; " <>
               "hybrid SSH key exchange mlkem768x25519-sha256 not offered"
  end
end
