defmodule KilnCMS.Crypto.Strict do
  @moduledoc """
  What `KILN_CRYPTO_PROFILE=pq_required` (#3822) checks at boot, beside the
  options `KilnCMS.Crypto.TLS` sets on each connection.

  - `check_boot!/1` refuses to boot on a runtime that can't offer the
    hybrids: every strict link would then fail, and a strict profile that
    quietly ran classical would be worse than none.
  - `gaps/0` names what the profile does not cover on this node, for a boot
    warning: Postgres or the SMTP relay without TLS (allowed, for a private
    network), and `MAIL_MODE=direct`, whose recipients' servers stay on
    `pq_preferred`.
  """

  alias KilnCMS.Crypto.Capabilities

  @doc """
  Raises unless `caps` offer ML-KEM, the hybrid TLS group and the hybrid SSH
  key exchange.
  """
  @spec check_boot!(Capabilities.t()) :: :ok
  def check_boot!(%Capabilities{} = caps) do
    if Capabilities.post_quantum_key_exchange?(caps) do
      :ok
    else
      raise """
      KILN_CRYPTO_PROFILE=pq_required, but this runtime can't offer hybrid post-quantum \
      key exchange (#{Capabilities.summary(caps)}). Every connection the profile restricts \
      would fail. Run a release built on an OTP compiled against OpenSSL 3.5 or later (the \
      official image is), or unset KILN_CRYPTO_PROFILE. See \
      docs/security-posture.md#post-quantum-key-exchange.
      """
    end
  end

  @doc """
  What `pq_required` leaves open on this node, one sentence each, read from
  the Repo's and the mailer's config.
  """
  @spec gaps(keyword(), keyword()) :: [String.t()]
  def gaps(
        repo \\ KilnCMS.Repo.config(),
        mailer \\ Application.get_env(:kiln_cms, KilnCMS.Mailer, [])
      ) do
    [database_gap(repo), mail_gap(mailer)] |> Enum.reject(&is_nil/1)
  end

  defp database_gap(repo) do
    if Keyword.get(repo, :ssl, false) == false,
      do:
        "KILN_CRYPTO_PROFILE=pq_required, but the Postgres connection is not encrypted " <>
          "(DATABASE_SSL=false or ?ssl=false). That is only safe on a private network; " <>
          "otherwise set DATABASE_SSL=true."
  end

  defp mail_gap(mailer) do
    case {Keyword.get(mailer, :adapter), Keyword.get(mailer, :tls)} do
      {KilnCMS.Mailer.DirectMX, _tls} ->
        "KILN_CRYPTO_PROFILE=pq_required does not cover MAIL_MODE=direct: each " <>
          "recipient's mail server decides the key exchange, and most offer only " <>
          "classical. Send through a relay (MAIL_MODE=smtp) that supports hybrid key " <>
          "exchange to cover outbound mail."

      {Swoosh.Adapters.SMTP, :never} ->
        "KILN_CRYPTO_PROFILE=pq_required, but SMTP_TLS=false sends mail to the relay " <>
          "unencrypted. That is only safe on a private network; otherwise set SMTP_TLS=true."

      _covered ->
        nil
    end
  end
end
