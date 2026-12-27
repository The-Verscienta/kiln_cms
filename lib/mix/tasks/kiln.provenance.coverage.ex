defmodule Mix.Tasks.Kiln.Provenance.Coverage do
  @shortdoc "Share of published artifacts carrying a verifiable provenance manifest"
  @moduledoc """
  Prints the number provenance-on-by-default has to move (#1929): of the
  published documents' fired artifacts, how many carry a stored manifest this
  instance can verify.

      mix kiln.provenance.coverage
      mix kiln.provenance.coverage --org <org-id>

  On a release, the same numbers over rpc:

      /app/bin/kiln_cms rpc "IO.inspect(KilnCMS.Provenance.coverage(nil, key_ids: :manifest))"

  "Both signatures" is how many of them have an RSA and an ML-DSA-65 signature
  this instance can check, so would still verify with
  `KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES` on. Turn that on once it equals the
  published artifacts. "Verifiable" follows the setting as it is now.

  Artifacts fired before 1.7, or while no signing key resolved, are unsigned
  until they are fired again: `mix kiln.refire_all` signs them all. The same
  numbers are emitted every five minutes as `kiln_cms.provenance.coverage.*`
  telemetry. That counts from a column a rollback can leave out of date; this
  task reads the manifests themselves.
  """
  use Mix.Task

  @requirements ["app.start"]

  @impl Mix.Task
  def run(args) do
    {opts, _argv} = OptionParser.parse!(args, strict: [org: :string])

    %{total: total, signed: signed, verifiable: verifiable, both_signed: both, share: share} =
      KilnCMS.Provenance.coverage(opts[:org], key_ids: :manifest)

    Mix.shell().info("""
    Published artifacts: #{total}
    Signed:              #{signed}
    Verifiable:          #{verifiable}
    Both signatures:     #{both}
    Share verifiable:    #{:erlang.float_to_binary(share * 100, decimals: 1)}%\
    """)
  end
end
