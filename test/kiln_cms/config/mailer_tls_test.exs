defmodule KilnCMS.Config.MailerTLSTest do
  @moduledoc """
  The boot warning for mailer TLS options Erlang refuses (#4074).
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Config.MailerTLS

  doctest MailerTLS

  @broken [versions: [:"tlsv1.2"], middlebox_comp_mode: false]

  defp mailer(tls_options, overrides \\ []) do
    Keyword.merge(
      [adapter: Swoosh.Adapters.SMTP, tls: :always, tls_options: tls_options],
      overrides
    )
  end

  # The premise, asked of OTP itself: it checks the options before it
  # connects, so nothing listens on the port.
  defp otp_refuses?(tls_options) do
    {:ok, _} = Application.ensure_all_started(:ssl)
    options = Keyword.put_new(tls_options, :verify, :verify_none)

    case :ssl.connect(~c"127.0.0.1", 1, options, 1_000) do
      {:error, {:options, :incompatible, _options}} -> true
      {:error, reason} when is_atom(reason) -> false
    end
  end

  test "warns on a TLS 1.2 override that still carries the flag, true or false" do
    for flag <- [false, true] do
      options = [versions: [:"tlsv1.2"], middlebox_comp_mode: flag]

      assert otp_refuses?(options)
      message = MailerTLS.boot_warning(mailer(options))
      assert message =~ "`versions`"
      assert message =~ "`middlebox_comp_mode`"
      assert message =~ "tls_failed"
      assert message =~ "config/project.exs"
    end
  end

  test "warns under every setting that may use STARTTLS" do
    for tls <- [:always, :if_available, nil] do
      assert MailerTLS.boot_warning(mailer(@broken, tls: tls))
    end
  end

  test "never repeats the options' values" do
    options = @broken ++ [password: ~c"hunter2", keyfile: "/run/secrets/relay.key"]
    message = MailerTLS.boot_warning(mailer(options))

    refute message =~ "hunter2"
    refute message =~ "/run/secrets"
  end

  test "is silent for options OTP accepts" do
    for options <- [
          [middlebox_comp_mode: false],
          [versions: [:"tlsv1.3"], middlebox_comp_mode: false],
          [versions: [:"tlsv1.2", :"tlsv1.3"], middlebox_comp_mode: false],
          [versions: [:"tlsv1.2"]]
        ] do
      refute otp_refuses?(options)
      assert MailerTLS.boot_warning(mailer(options)) == nil
    end
  end

  test "is silent when the mailer doesn't use these options" do
    assert MailerTLS.boot_warning(mailer(@broken, tls: :never)) == nil
    assert MailerTLS.boot_warning(mailer(@broken, adapter: KilnCMS.Mailer.DirectMX)) == nil
    assert MailerTLS.boot_warning(mailer(nil)) == nil
    assert MailerTLS.boot_warning([]) == nil
  end

  test "is silent under test with the shipped config" do
    assert MailerTLS.boot_warning() == nil
  end
end
