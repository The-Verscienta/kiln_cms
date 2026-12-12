defmodule KilnCMS.Security.Posture.Checks.PostQuantumTest do
  @moduledoc """
  `core.post_quantum` (#3818): passes when this node offers hybrid key
  exchange over both TLS and SSH, and is **Review** (never **Fix now**)
  otherwise, naming each missing piece. `assess/1` is driven from built
  capability structs; `run/1` is only checked to judge the live report, since
  CI's OTP and a developer's need not share an OpenSSL.
  """
  use ExUnit.Case, async: true

  import KilnCMS.PostureFixtures, only: [context: 2]

  alias KilnCMS.Crypto.Capabilities
  alias KilnCMS.Security.Posture.Checks.PostQuantum

  @full %Capabilities{
    openssl: "OpenSSL 3.5.7 9 Jun 2026",
    kems: [:mlkem768],
    signatures: [:mldsa65],
    tls_groups: [:x25519mlkem768, :x25519],
    ssh_kex: [:"mlkem768x25519-sha256", :"curve25519-sha256"]
  }

  test "is a deployment check, registered with the core checks" do
    assert PostQuantum.scope() == :deployment
    assert PostQuantum in KilnCMS.Security.Posture.Registry.core()
  end

  test "run/1 judges this node's own capabilities, on any build" do
    for env <- [:test, :prod] do
      assert PostQuantum.run(context(nil, build_env: env)) ==
               PostQuantum.assess(Capabilities.report())
    end
  end

  test "a node offering both hybrids passes" do
    assert %{status: :pass, details: [], facts: facts} = PostQuantum.assess(@full)

    assert facts == %{
             openssl: "OpenSSL 3.5.7 9 Jun 2026",
             ml_kem: true,
             ml_dsa: true,
             hybrid_tls: true,
             hybrid_ssh: true
           }
  end

  test "a classical build is Review and names all three gaps" do
    classical = %Capabilities{
      openssl: "OpenSSL 3.0.22 25 Aug 2026",
      kems: [],
      signatures: [],
      tls_groups: [:x25519],
      ssh_kex: [:"curve25519-sha256"]
    }

    result = PostQuantum.assess(classical)

    assert result.status == :warn
    assert [ml_kem, tls, ssh] = result.details
    assert ml_kem =~ "ML-KEM"
    assert ml_kem =~ "OpenSSL 3.0.22"
    assert tls =~ "x25519mlkem768"
    assert ssh =~ "mlkem768x25519-sha256"
    assert result.facts.hybrid_tls == false
  end

  test "each piece missing on its own is Review and says which" do
    cases = [
      {%{@full | tls_groups: [:x25519]}, :hybrid_tls, "x25519mlkem768"},
      {%{@full | ssh_kex: [:"curve25519-sha256"]}, :hybrid_ssh, "mlkem768x25519-sha256"},
      {%{@full | kems: []}, :ml_kem, "ML-KEM"}
    ]

    for {caps, fact, word} <- cases do
      result = PostQuantum.assess(caps)
      assert result.status == :warn, "#{fact} missing still passed"
      assert result.facts[fact] == false
      assert [detail] = result.details
      assert detail =~ word
    end
  end
end
