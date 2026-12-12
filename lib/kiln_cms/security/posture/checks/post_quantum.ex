defmodule KilnCMS.Security.Posture.Checks.PostQuantum do
  @moduledoc """
  `core.post_quantum` (#3818): whether the connections this installation
  opens offer a post-quantum key exchange. That covers Postgres, object
  storage, webhooks, mail, single sign-on and SFTP backups.

  Reads `KilnCMS.Crypto.Capabilities` (`:crypto`, `:ssl`, `:ssh`; nothing on
  the network). It passes when ML-KEM is available and both the hybrid TLS
  group (`x25519mlkem768`) and the hybrid SSH key exchange
  (`mlkem768x25519-sha256`) are offered by default. Anything less is
  **Review**, not **Fix now**: classical key exchange is still today's
  standard, but traffic recorded now can be decrypted once a quantum computer
  can break it ("harvest now, decrypt later"). That matters most for health
  and other long-lived sensitive data.

  It says what this node *offers*. Whether a connection negotiates the hybrid
  depends on the other side too, and inbound HTTPS is decided by whatever
  terminates TLS in front of Kiln. Neither can be read without a network
  call, so neither is here. Shown on every build: a developer's OTP can lack
  ML-KEM just as a release can.

  `assess/1` judges a `KilnCMS.Crypto.Capabilities` struct, so a test can set
  each capability without rebuilding OTP.
  """
  use Kiln.Security.Check
  use Gettext, backend: KilnCMSWeb.Gettext

  alias KilnCMS.Crypto.Capabilities
  alias KilnCMS.Security.Posture

  @impl Kiln.Security.Check
  def id, do: "core.post_quantum"

  @impl Kiln.Security.Check
  def title, do: gettext("Post-quantum key exchange")

  @impl Kiln.Security.Check
  def description,
    do:
      gettext(
        "Without it, encrypted traffic recorded today can be decrypted once quantum computers can break today's key exchange."
      )

  @impl Kiln.Security.Check
  def scope, do: :deployment

  @impl Kiln.Security.Check
  def run(_context), do: assess(Capabilities.report())

  @doc false
  # The judgement, apart from where the capabilities come from (see the
  # moduledoc).
  @spec assess(Capabilities.t()) :: Kiln.Security.Check.Result.t()
  def assess(%Capabilities{} = caps) do
    ml_kem? = Capabilities.ml_kem?(caps)
    tls? = Capabilities.hybrid_tls?(caps)
    ssh? = Capabilities.hybrid_ssh?(caps)

    problems =
      [
        {ml_kem?,
         gettext(
           "This build's crypto has no ML-KEM (it runs on %{openssl}). OTP has to be compiled against OpenSSL 3.5 or later.",
           openssl: caps.openssl || gettext("an unknown OpenSSL")
         )},
        {tls?,
         gettext("TLS connections do not offer the hybrid group %{group}.",
           group: Capabilities.hybrid_tls_group()
         )},
        {ssh?,
         gettext("SSH connections (SFTP backups) do not offer the hybrid key exchange %{kex}.",
           kex: Capabilities.hybrid_ssh_kex()
         )}
      ]
      |> Enum.reject(&elem(&1, 0))
      |> Enum.map(&elem(&1, 1))

    opts = [
      details: problems,
      docs_url: Posture.docs_url("post-quantum-key-exchange"),
      facts: %{
        openssl: caps.openssl,
        ml_kem: ml_kem?,
        ml_dsa: Capabilities.ml_dsa?(caps),
        hybrid_tls: tls?,
        hybrid_ssh: ssh?
      }
    ]

    if problems == [],
      do:
        pass(
          gettext(
            "Connections this installation opens offer hybrid post-quantum key exchange (ML-KEM with X25519)."
          ),
          opts
        ),
      else:
        warn(
          gettext("Connections this installation opens use classical key exchange only."),
          opts
        )
  end
end
