defmodule KilnCMS.Crypto.Capabilities do
  @moduledoc """
  What this node's cryptography can do against a quantum computer (#3818).

  Reads `:crypto`, `:ssl` and `:ssh` and nothing else: no network call, no
  database, no settings. It reports four things:

    * the OpenSSL version that OTP's crypto NIF is running against;
    * the post-quantum algorithms `:crypto` offers: ML-KEM (FIPS 203) for key
      encapsulation, ML-DSA (FIPS 204) and SLH-DSA (FIPS 205) for signatures;
    * the TLS groups `:ssl` offers by default, and whether the hybrid
      `x25519mlkem768` is among them;
    * the SSH key exchanges `:ssh` offers by default, and whether the hybrid
      `mlkem768x25519-sha256` is among them.

  ## Why the build matters, not the code

  Kiln sets none of these. OTP 29 offers the hybrid TLS group and SSH key
  exchange first by default, but only when its crypto NIF was **compiled**
  against an OpenSSL with ML-KEM (3.5 or later). A release built on an older
  OpenSSL leaves ML-KEM out for good, even when the library it later runs
  against has it. That is what the release image did until #3817. So this
  module is how a node says what it actually does, and
  `KilnCMS.Security.Posture.Checks.PostQuantum` and the boot log are where it
  says so.

  The defaults are what every connection Kiln opens uses unless it passes its
  own groups or key exchanges. Those options come from `KilnCMS.Crypto.TLS`
  (#3821), whose default profile passes none; only the probes in
  `KilnCMS.Crypto.Check` set their own.
  """

  @hybrid_tls_group :x25519mlkem768
  @hybrid_ssh_kex :"mlkem768x25519-sha256"

  @enforce_keys [:openssl, :kems, :signatures, :tls_groups, :ssh_kex]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          openssl: String.t() | nil,
          kems: [atom()],
          signatures: [atom()],
          tls_groups: [atom()],
          ssh_kex: [atom()]
        }

  @doc "The hybrid TLS 1.3 group that counts as post-quantum key exchange."
  @spec hybrid_tls_group() :: atom()
  def hybrid_tls_group, do: @hybrid_tls_group

  @doc "The hybrid SSH key exchange that counts as post-quantum."
  @spec hybrid_ssh_kex() :: atom()
  def hybrid_ssh_kex, do: @hybrid_ssh_kex

  @doc "Read this node's capabilities."
  @spec report() :: t()
  def report do
    supports = :crypto.supports()

    %__MODULE__{
      openssl: openssl_version(),
      kems: Keyword.get(supports, :kems, []),
      signatures:
        supports |> Keyword.get(:public_keys, []) |> Enum.filter(&post_quantum_signature?/1),
      tls_groups: tls_groups(),
      ssh_kex: ssh_kex()
    }
  end

  @doc "Whether `:crypto` offers ML-KEM-768, the parameter set the hybrids use."
  @spec ml_kem?(t()) :: boolean()
  def ml_kem?(%__MODULE__{kems: kems}), do: :mlkem768 in kems

  @doc "Whether `:crypto` offers ML-DSA at any security level."
  @spec ml_dsa?(t()) :: boolean()
  def ml_dsa?(%__MODULE__{signatures: signatures}),
    do: Enum.any?(signatures, &(&1 in [:mldsa44, :mldsa65, :mldsa87]))

  @doc "Whether `:crypto` offers ML-DSA-65, which operator SSO can verify (#4002)."
  @spec ml_dsa_65?(t()) :: boolean()
  def ml_dsa_65?(%__MODULE__{signatures: signatures}), do: :mldsa65 in signatures

  @doc "Whether `:ssl` offers the hybrid group by default."
  @spec hybrid_tls?(t()) :: boolean()
  def hybrid_tls?(%__MODULE__{tls_groups: groups}), do: @hybrid_tls_group in groups

  @doc "Whether `:ssh` offers the hybrid key exchange by default."
  @spec hybrid_ssh?(t()) :: boolean()
  def hybrid_ssh?(%__MODULE__{ssh_kex: kex}), do: @hybrid_ssh_kex in kex

  @doc """
  Whether every connection this node opens offers a post-quantum key
  exchange: ML-KEM, the hybrid TLS group and the hybrid SSH key exchange.
  Offering is not negotiating: the other side has to support it too.
  """
  @spec post_quantum_key_exchange?(t()) :: boolean()
  def post_quantum_key_exchange?(%__MODULE__{} = caps),
    do: ml_kem?(caps) and hybrid_tls?(caps) and hybrid_ssh?(caps)

  @doc "One line for the boot log."
  @spec summary(t()) :: String.t()
  def summary(%__MODULE__{} = caps) do
    "#{caps.openssl || "OpenSSL version unknown"}; " <>
      "ML-KEM #{yes_no(ml_kem?(caps))}, ML-DSA #{yes_no(ml_dsa?(caps))}; " <>
      "hybrid TLS group #{@hybrid_tls_group} #{offered(hybrid_tls?(caps))}; " <>
      "hybrid SSH key exchange #{@hybrid_ssh_kex} #{offered(hybrid_ssh?(caps))}"
  end

  defp yes_no(true), do: "yes"
  defp yes_no(false), do: "no"

  defp offered(true), do: "offered"
  defp offered(false), do: "not offered"

  defp post_quantum_signature?(algorithm) do
    name = Atom.to_string(algorithm)
    String.starts_with?(name, "mldsa") or String.starts_with?(name, "slh_dsa")
  end

  defp openssl_version do
    case :crypto.info_lib() do
      [{_name, _number, version} | _] when is_binary(version) -> version
      _ -> nil
    end
  end

  defp tls_groups do
    :ssl.groups(:default)
  rescue
    _ -> []
  end

  # `:ssh` is in the release (`extra_applications`), but its algorithm table
  # needs the module loaded, not the application started.
  defp ssh_kex do
    :ssh.default_algorithms() |> Keyword.get(:kex, [])
  rescue
    _ -> []
  end
end
