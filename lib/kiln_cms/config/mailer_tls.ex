defmodule KilnCMS.Config.MailerTLS do
  @moduledoc """
  Spots mailer TLS options that Erlang refuses before it connects (#4074).

  Kiln sets `middlebox_comp_mode: false` on the operator's SMTP relay
  (`config/runtime/prod/mailer.exs`, #4053). The option belongs to TLS 1.3, and
  Erlang refuses it, whatever its value, when TLS 1.3 is not among the
  `versions`. A deployment that forced TLS 1.2 in `config/project.exs` ends up
  with both, because the two option lists are merged. Every send then fails
  as `tls_failed`, which names neither option.

  `KilnCMS.Application` logs `boot_warning/1` at boot. It only warns: which of
  the two options the operator meant is not Kiln's to guess.
  """

  @doc """
  A warning when `mailer`, the `KilnCMS.Mailer` configuration, can't open a TLS
  connection because of its own options, or `nil`.

  The message names the options and never their values.

      iex> KilnCMS.Config.MailerTLS.boot_warning(adapter: Swoosh.Adapters.Local)
      nil
  """
  @spec boot_warning(keyword()) :: String.t() | nil
  def boot_warning(mailer \\ Application.get_env(:kiln_cms, KilnCMS.Mailer, [])) do
    options = mailer[:tls_options] || []

    if mailer[:adapter] == Swoosh.Adapters.SMTP and mailer[:tls] != :never and
         Keyword.has_key?(options, :middlebox_comp_mode) and without_tls13?(options[:versions]) do
      "The mailer's TLS options (config :kiln_cms, KilnCMS.Mailer) set `versions` " <>
        "without TLS 1.3 next to `middlebox_comp_mode`, which Kiln sets on the relay " <>
        "connection. Erlang refuses the two together, so every email sent with STARTTLS fails " <>
        "with tls_failed. In config/project.exs, remove `versions`, or add " <>
        ":\"tlsv1.3\" to it, then rebuild. " <>
        "See docs/direct-email-delivery.md#mail-fails-with-tls_failed."
    end
  end

  # Unset means Erlang's defaults, which include TLS 1.3 unless the node
  # narrows them for every connection (`config :ssl, protocol_version:`).
  defp without_tls13?(nil), do: false
  defp without_tls13?(versions), do: :"tlsv1.3" not in List.wrap(versions)
end
