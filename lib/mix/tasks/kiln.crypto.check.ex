defmodule Mix.Tasks.Kiln.Crypto.Check do
  @moduledoc """
  Tests each link that carries health data for a hybrid post-quantum key
  exchange (#3820): the site's edge, Postgres, the SMTP relay and each
  enabled SFTP backup destination. See `KilnCMS.Crypto.Check` for what each
  probe does and what it leaves out.

      mix kiln.crypto.check
      mix kiln.crypto.check --site cms.example.com
      mix kiln.crypto.check --timeout 20

  On a release, without Mix:

      bin/kiln_cms eval 'KilnCMS.Release.crypto_check()'

  Prints a table and one fix per failure, and exits non-zero when any link
  fails or can't be reached. Keep the output as evidence before go-live.

  ## Options

    * `--site HOST[:PORT]`: the public host to test, when the configured URL
      isn't the one visitors reach (443 by default);
    * `--timeout SECONDS`: the bound on each probe, 10 by default.
  """
  @shortdoc "Tests the edge, Postgres, SMTP and SFTP for post-quantum key exchange"

  use Mix.Task

  @switches [site: :string, timeout: :integer]

  @impl Mix.Task
  def run(argv) do
    {opts, _positional} = OptionParser.parse!(argv, strict: @switches)
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started([:ssl, :ssh])

    opts =
      Enum.flat_map(opts, fn
        {:timeout, seconds} -> [timeout: :timer.seconds(seconds)]
        other -> [other]
      end)

    case KilnCMS.Release.run_crypto_check(opts, fn line -> Mix.shell().info(line) end) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end
  end
end
