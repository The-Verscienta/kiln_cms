# Strict tenancy (#419) is a COMPILE-TIME switch. The strict CI leg
# (KILN_STRICT_TEST=true, or 1/yes/on) compiles fail-closed and runs ONLY the
# @moduletag :strict_tenancy smoke suite — the main suite predates strict and
# calls interfaces tenant-less, so it only runs against the fail-open build.
#
# Parsed by the same standalone snippet config/test.exs uses (#646) — this
# `require_file` is idempotent, so it's safe whether or not that one already
# ran in this VM. Duplicating the *raw* `== "1"` comparison here (rather than
# sharing it) is exactly how this var ended up with two independent readings
# that could silently disagree.
Code.require_file(Path.expand("../config/strict_test_flag.exs", __DIR__))

# The ML-KEM tests (#2224, #3824) skip on an OTP whose crypto NIF was built
# against OpenSSL older than 3.5, as CI's own is. The `ml_kem` CI job runs them
# on the release image's builder, and sets KILN_REQUIRE_ML_KEM=1 so a builder
# that lost ML-KEM fails the run instead of skipping its way to green (#3851).
if System.get_env("KILN_REQUIRE_ML_KEM") in ~w(1 true yes on) and
     not KilnCMS.Backups.Crypt.available?() do
  raise "KILN_REQUIRE_ML_KEM is set, but this OTP's :crypto has no ML-KEM-768 " <>
          "(#{inspect(:crypto.info_lib())}): the ML-KEM tests would skip"
end

# The same for ML-DSA-65, which operator SSO verifies ID tokens with (#4002):
# tests that sign or check a real signature are tagged `:ml_dsa` and excluded
# where `:crypto` can't, and the `ml_kem` job sets KILN_REQUIRE_ML_DSA=1. What
# needs no signature (the boot check, a refused key or header) is untagged.
ml_dsa_exclusion =
  cond do
    KilnCMS.Crypto.Capabilities.ml_dsa_65?(KilnCMS.Crypto.Capabilities.report()) ->
      []

    System.get_env("KILN_REQUIRE_ML_DSA") in ~w(1 true yes on) ->
      raise "KILN_REQUIRE_ML_DSA is set, but this OTP's :crypto has no ML-DSA-65 " <>
              "(#{inspect(:crypto.info_lib())}): the :ml_dsa tests would be excluded"

    true ->
      IO.puts(:stderr, "note: excluding :ml_dsa tests — this OTP's :crypto has no ML-DSA-65")
      [:ml_dsa]
  end

# The relay that leaves out TLS 1.3's middlebox message (#4053) is `openssl
# s_server -no_middlebox` on loopback (`KilnCMS.Test.NoMiddleboxTLSServer`).
# `:no_middlebox_server` tests need that binary; `:no_middlebox_hybrid` ones
# also need it, and this OTP, to offer x25519mlkem768. The `ml_kem` job has
# both, so there KILN_REQUIRE_ML_KEM fails the run instead of excluding them.
no_middlebox_exclusion =
  cond do
    KilnCMS.Test.NoMiddleboxTLSServer.hybrid?() and
        KilnCMS.Crypto.Capabilities.post_quantum_key_exchange?(
          KilnCMS.Crypto.Capabilities.report()
        ) ->
      []

    System.get_env("KILN_REQUIRE_ML_KEM") in ~w(1 true yes on) ->
      raise "KILN_REQUIRE_ML_KEM is set, but there is no `openssl` binary whose s_server " <>
              "offers -no_middlebox and X25519MLKEM768: the :no_middlebox_hybrid tests " <>
              "would be excluded"

    KilnCMS.Test.NoMiddleboxTLSServer.available?() ->
      IO.puts(
        :stderr,
        "note: excluding :no_middlebox_hybrid tests — this OTP or the openssl binary " <>
          "can't offer x25519mlkem768"
      )

      [:no_middlebox_hybrid]

    true ->
      IO.puts(
        :stderr,
        "note: excluding :no_middlebox_server and :no_middlebox_hybrid tests — needs an " <>
          "openssl binary whose s_server has -no_middlebox"
      )

      [:no_middlebox_server, :no_middlebox_hybrid]
  end

# In-app backups (#484) really shell out to pg_dump/pg_restore — a mocked
# backup proves nothing, since the whole premise is that the file it writes is
# one `scripts/restore.sh` can restore. Where the client tools are missing (or
# older than the server, which makes pg_dump refuse outright) those tests are
# EXCLUDED rather than wrapped in a conditional: an excluded test is reported
# in the run summary, whereas `if tools_available? do … end` turns a machine
# with no pg_dump into a green run that asserted nothing.
pg_tools_exclusion =
  if KilnCMS.Backups.availability() == :ok do
    []
  else
    IO.puts(
      :stderr,
      "note: excluding :pg_tools tests — pg_dump/pg_restore unavailable " <>
        "(#{inspect(KilnCMS.Backups.availability())})"
    )

    [:pg_tools]
  end

# The backup connection strings checked against libpq's own parser
# (`KilnCMS.Test.Libpq`, #2831, #2833): python3 with libpq, through ctypes.
# Excluded on a machine without them, like :pg_tools. Never under CI: a runner
# that lost python3 or libpq must fail these tests, not skip them green.
libpq_exclusion =
  cond do
    KilnCMS.Test.Libpq.available?() ->
      []

    System.get_env("CI") not in [nil, ""] ->
      IO.puts(:stderr, "note: CI is set, so the :libpq tests run (and fail) without libpq")
      []

    true ->
      IO.puts(:stderr, "note: excluding :libpq tests — needs python3 and libpq (pg_config)")
      [:libpq]
  end

# PDF metadata stripping (#807) really shells out to qpdf, for the same reason
# the backup tests really shell out to pg_dump: the claim under test is that
# an uploaded PDF comes back with no `/Info` and no XMP, and only qpdf's actual
# output can show that. Excluded rather than conditionally skipped, on the
# reasoning above — and note `available?/0` checks the *capability*, so a host
# carrying qpdf older than 11.10 excludes these too rather than failing them.
qpdf_exclusion =
  if KilnCMS.DocumentProcessor.available?() do
    []
  else
    IO.puts(
      :stderr,
      "note: excluding :qpdf tests — no qpdf with --remove-info/--remove-metadata " <>
        "(needs qpdf >= 11.10; PDF uploads are refused without it)"
    )

    [:qpdf]
  end

# A/V metadata stripping (#820), on the same reasoning again: the claim is that
# an uploaded MP4 comes back with no GPS and no device model, and only ffmpeg's
# actual output shows that. `ffprobe` is needed to *read* the result back, so
# both binaries gate this tag even though `strip_metadata/2` itself needs only
# ffmpeg.
#
# This one is worth the extra sentence: the first cut of #820 wrapped these in
# `if AVProcessor.available?() do :ok else … end`, which made the whole feature
# a green no-op on every machine that HAD ffmpeg — the exact shape the pg_dump
# comment above warns about, and it went in anyway.
ffmpeg_exclusion =
  if KilnCMS.AVProcessor.available?() do
    []
  else
    IO.puts(
      :stderr,
      "note: excluding :ffmpeg tests — needs ffmpeg and ffprobe on PATH " <>
        "(A/V uploads are stored unstripped without ffmpeg)"
    )

    [:ffmpeg]
  end

# The mirror image: the tests that pin what happens WITHOUT ffmpeg can only run
# where there is none. Between the two tags, one of the pair always runs, and
# neither ever passes by asserting nothing.
#
# Gated on ffmpeg ALONE, not `available?/0`. `strip_metadata/2` branches on
# ffmpeg only, so on a host carrying ffmpeg but no ffprobe these tests would
# otherwise run and fail: the strip actually shells out and reports "could not
# remux" rather than the "no ffmpeg" answer they assert.
no_ffmpeg_exclusion =
  if System.find_executable("ffmpeg"), do: [:no_ffmpeg], else: []

# The embedding-threshold calibration (#1086). Excluded unconditionally rather
# than gated on a capability, unlike everything above: it downloads a model from
# Hugging Face and spends minutes compiling and running it, which is not a thing
# to do on every `mix test` or on every CI run.
#
# Nothing is left unasserted by excluding it. It is the *generator* of
# `KilnCMS.TagSuggestionCorpus`'s recorded distances, and the assertions that
# pin the shipped ceiling against those numbers run always, in the same file.
# Re-measure with:
#
#     mix test --include calibration test/kiln_cms/search/tag_suggestion_calibration_test.exs
calibration_exclusion = [:calibration]

# Tests that take an ACCESS EXCLUSIVE lock on a table the whole suite shares —
# today, the one that drops `pages.search_vector` to prove a half-migrated
# content type can no longer take the site's whole search down (#295).
#
# The lock is held until the sandbox transaction rolls back, and while it is
# pending EVERY other connection's query on that table queues behind it: one
# such test overlapping anything else touching `pages` stalls the pool and
# hangs the run. `async: false` is not enough, because processes outliving an
# earlier async test still hold connections of their own.
#
# So they run in their own pass, alone, and CI runs that pass explicitly:
#
#     mix test --only table_lock
table_lock_exclusion = [:table_lock]

# The Swift emitter's compile-and-decode smoke test really runs `swiftc`, on
# the same reasoning as pg_dump and qpdf above: only the compiler can say the
# generated file is Swift, and only a real decode can say it reads a fired
# artifact. Excluded, not skipped, where there is no toolchain — Xcode or the
# Swift toolchain on macOS, `swift` on the GitHub ubuntu images, or
# https://www.swift.org/install/ anywhere else.
swiftc_exclusion =
  if System.find_executable("swiftc") do
    []
  else
    IO.puts(:stderr, "note: excluding :swiftc tests — no swiftc on PATH")
    [:swiftc]
  end

# The Kotlin emitter's twin of the above. `kotlinc` bundles the
# kotlinx.serialization compiler plugin but not its runtime, so the test also
# needs `KOTLINX_SERIALIZATION_CLASSPATH` naming the core and json jars (see
# `KilnCMS.SchemaExport.KotlinCompileTest`); without all three it is excluded.
# CI's `kotlin-models.yml` workflow provides all three and runs the tag on its own.
kotlinc_exclusion =
  if System.find_executable("kotlinc") && System.find_executable("kotlin") &&
       System.get_env("KOTLINX_SERIALIZATION_CLASSPATH") not in [nil, ""] do
    []
  else
    IO.puts(
      :stderr,
      "note: excluding :kotlinc tests — needs kotlinc and kotlin on PATH and KOTLINX_SERIALIZATION_CLASSPATH"
    )

    [:kotlinc]
  end

# The backup scale runs (#2218): multi-GB sparse files through the checksum and
# archive pipeline to prove memory stays bounded. They take a minute or more and
# write gigabytes of (sparse) scratch space, so they are excluded by default:
#
#     mix test --include backup_scale test/kiln_cms/backups
#
# The always-on tests in the same files prove the same property on a ~1 GiB
# sparse file; this tag is the 3 GiB run recorded in the PR.
backup_scale_exclusion = [:backup_scale]

# Latency measurements, not assertions about behavior: the failed-sign-in
# tally's concurrent-writer benchmark (#2639). They print numbers for a PR to
# record, and timings vary with the host, so they run only when asked:
#
#     mix test --only benchmark test/kiln_cms/accounts/throttle_store_sharded_benchmark_test.exs
benchmark_exclusion = [:benchmark]

# The exhaustive referrer-suppression search (#3123): thresholds 2-20, four to
# six categories, totals to 40, 30 and 20. Slow, so it runs only when asked:
#
#     mix test --only slow_sweep test/kiln_cms/analytics/referrer_suppression_test.exs
slow_sweep_exclusion = [:slow_sweep]

# Not tests: rewrite the schema-export fixture and goldens, and the SwiftUI
# reader example's models. Run them with `--only regenerate_schema_goldens` /
# `--only regenerate_swiftui_models` (see their moduledocs).
regenerate_exclusion = [:regenerate_schema_goldens, :regenerate_swiftui_models]

# Tests whose expected value is the core registry itself: the schema goldens
# describe every compiled block and field type, so a project overlay that adds
# its own plugin or content domain changes the document and can never match
# them. Everywhere else the suite is meant to pass under an overlay, so this is
# excluded only when one is compiled in, and says so.
core_registry_exclusion =
  if Kiln.Plugins.all() -- [KilnCMS.FixturePlugin, KilnDepFixture.Plugin] == [] and
       Application.get_env(:kiln_cms, :content_domains, [KilnCMS.CMS]) == [KilnCMS.CMS] do
    []
  else
    IO.puts(
      :stderr,
      "note: excluding :core_registry tests — a project overlay's plugins or content " <>
        "domains are compiled in, and the schema goldens describe the core registry"
    )

    [:core_registry]
  end

if KilnCMS.Config.StrictTestFlag.strict?(System.get_env("KILN_STRICT_TEST")) do
  ExUnit.start(include: [strict_tenancy: true], exclude: [:test])
else
  ExUnit.start(
    exclude:
      [strict_tenancy: true] ++
        ml_dsa_exclusion ++
        no_middlebox_exclusion ++
        pg_tools_exclusion ++
        libpq_exclusion ++
        qpdf_exclusion ++
        ffmpeg_exclusion ++
        no_ffmpeg_exclusion ++
        calibration_exclusion ++
        table_lock_exclusion ++
        swiftc_exclusion ++
        kotlinc_exclusion ++
        regenerate_exclusion ++
        backup_scale_exclusion ++
        benchmark_exclusion ++ slow_sweep_exclusion ++ core_registry_exclusion
  )
end

Ecto.Adapters.SQL.Sandbox.mode(KilnCMS.Repo, :manual)

# When a checkout is dropped from a sandbox connection's queue, write the
# process HOLDING that connection to stderr: its pid, stacktrace, checkout
# stack and `$callers` (#2535). The dropped read only names itself, and the
# holder is what a flake like #2535's 503 needs. No cost until a checkout
# times out. See `KilnCMS.Test.CheckoutHolderLog`.
:ok = KilnCMS.Test.CheckoutHolderLog.attach(KilnCMS.Repo)

# Load every migration-created type (citext, vector, Oban's job state, …) into
# Postgrex's shared type cache now, from this one process, so no async test is
# the first to touch one. On a fresh database a first touch mid-run races the
# other tests and fails with "type `X` can not be handled" (#1796). See
# `KilnCMS.Test.TypeCache`.
KilnCMS.Test.TypeCache.warm!(KilnCMS.Repo)

# `KilnCMS.Backups.DestinationCapRaceTest` commits its rows outside the
# sandbox and deletes them on exit. A run killed while it runs leaves them
# in this partition's database, where every backup test of the next run sees
# them, through any sandbox, until that module runs again (#3514).
Ecto.Adapters.SQL.Sandbox.unboxed_run(
  KilnCMS.Repo,
  &KilnCMS.Test.BackupDestinations.delete_committed_race_rows!/0
)

# The table behind the crawler-verification DNS stub (#2254), owned by a
# process that lives as long as the run so every test and lookup task can
# plant and read answers.
KilnCMS.Test.StubCrawlerResolver.start()
KilnCMS.Test.PublicAddress.start()
