defmodule Mix.Tasks.Kiln.OrgDomains do
  @shortdoc "Find organizations whose custom domain is stored with capitals, and downcase them"

  @moduledoc """
  List the organizations whose stored `custom_domain` has capitals or a
  trailing dot (#3281), so tenant resolution, which downcases the request
  host, never matches it. New writes are normalized; this is the data side
  for rows stored before.

  ```
  mix kiln.org_domains          # report only
  mix kiln.org_domains --fix    # downcase the ones that clash with no other org
  ```

  `--fix` normalizes each domain no other org's domain normalizes to, logs
  each change, and prints the report again. Such a domain never resolved, so
  nothing that worked stops working. Clashing rows are listed for the operator.
  See `KilnCMS.Accounts.CustomDomainAudit`.

  Exits non-zero while anything is left, so it can gate an upgrade script.

  In a release (no Mix): `bin/kiln_cms eval 'KilnCMS.Release.org_domains()'`,
  or `KilnCMS.Release.org_domains(fix: true)`.
  """
  use Mix.Task

  @requirements ["app.start"]

  @switches [fix: :boolean]

  @impl Mix.Task
  def run(argv) do
    {opts, _positional} = OptionParser.parse!(argv, strict: @switches)

    case KilnCMS.Accounts.CustomDomainAudit.run_and_report(opts, fn line ->
           Mix.shell().info(line)
         end) do
      :ok -> :ok
      {:error, message} -> Mix.raise(message)
    end
  end
end
