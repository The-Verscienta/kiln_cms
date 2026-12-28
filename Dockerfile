# Multi-stage build for a KilnCMS OTP release.
# Includes libvips in the runtime image for on-the-fly image processing.

# These restate `.tool-versions`, which is the source of truth — Docker cannot
# read a file to default an ARG, so this is the one place the versions have to
# be duplicated. `mix kiln.toolchain.check` (in `precommit` and CI) fails when
# they drift from it or from mix.exs's `elixir:` requirement. Change versions in
# `.tool-versions` first, then mirror them here.
#
# The previous 1.18.4 could not satisfy mix.exs's `~> 1.19` (raised in #573,
# which missed this file). Note where that surfaces — `mix deps.get` and
# `mix deps.compile` do *not* check the requirement, only compiling this project
# does. So the build ran the whole expensive dep compile and then died at
# `mix compile` below, which is both the slowest way to find out and late enough
# to look like a compile error rather than a version mismatch.
#
# The release image runs exactly the toolchain the test suite and dialyzer ran
# against in CI — never "the newest available". `DEBIAN_VERSION` is only the
# builder's base: it has to be a date `hexpm/elixir` publishes for this exact
# Elixir/OTP pair (check Docker Hub), which is why it moves with them.
#
# The builder is trixie, the same suite as the runner, because OTP's crypto NIF
# decides what it supports when it is COMPILED (#3817). Built against
# bookworm's OpenSSL 3.0, `:crypto.supports(:kems)` is `[]`, `:ssl` offers no
# `x25519mlkem768` and `:ssh` no `mlkem768x25519-sha256`, even though the
# trixie runner's OpenSSL 3.5 could do all three. So every connection the
# release opened (Postgres, S3, webhooks, SMTP, SFTP backups) fell back to a
# classical key exchange. Built on trixie, OTP 29 offers the hybrid ones first
# by default. The runner stage asserts this against the shipped release; see
# docs/plans/2026-12-11-post-quantum-cryptography.md.
ARG ELIXIR_VERSION=1.20.5
ARG OTP_VERSION=29.2.1
ARG DEBIAN_VERSION=trixie-20261218-slim

# Node builds the assets (`npm ci`, then esbuild/tailwind). It also restates
# `.tool-versions` (`nodejs`), which CI's setup-node reads, and the toolchain
# check holds the two together. It used to be Debian's `apt install nodejs`,
# which on bookworm is Node 18, past end of life and four majors behind what
# CI built the same assets with. The `node` stage below is only a source of
# the binary: its codename has to match the builder's (trixie), since the
# binary is linked against that glibc and libstdc++.
ARG NODE_VERSION=22.23.5

# The runner is Debian trixie. Until #3817 it was the one stage on trixie, a
# suite newer than the bookworm builder, for PDF metadata stripping (#807):
# `qpdf --remove-info --remove-metadata` landed in qpdf 11.10, bookworm ships
# 11.3.0, and `KilnCMS.DocumentProcessor` refuses a PDF it cannot strip.
# Trixie ships 12.2.0. Builder and runner are now the same suite, so the
# glibc the release was linked against is the one it runs on. The one thing
# ERTS needs from the runner is `libtinfo.so.6`, which `libncurses6` provides.
#
# The dated tag is NOT what keeps the shipped packages current. Debian's
# security fixes land in trixie-security daily; the dated tag is only the base
# they upgrade from. Two things below do the work: the runner's first RUN
# upgrades everything the base already ships (`apt-get install` alone leaves an
# installed `libssl3t64` or `ca-certificates` at the base's version), and the
# release workflow rebuilds this stage without the layer cache
# (`no-cache-filters: runner`), since a cached apt layer replays whatever the
# mirror served the first time it ran — which is how v1.6.0-rc.1 shipped 87
# fixable Debian findings (curl, expat, libvips, librsvg, libheif, …) that a
# fresh build has none of. Bump the date anyway when a new one is out: it keeps
# the upgrade small and the base's own vulnerability count honest.
ARG RUNNER_DEBIAN_VERSION=trixie-20261218-slim

ARG BUILDER_IMAGE="hexpm/elixir:${ELIXIR_VERSION}-erlang-${OTP_VERSION}-debian-${DEBIAN_VERSION}"
ARG RUNNER_IMAGE="debian:${RUNNER_DEBIAN_VERSION}"

FROM node:${NODE_VERSION}-trixie-slim AS node

# ---- rclone: the in-app backup's off-site copy (#2482) ----
# With `BACKUP_RCLONE_REMOTE` set, an in-app backup copies each file with
# `rclone copy`, and an image without rclone fails that backup (#2482), so
# the official image ships it. Upstream's release zip, not Debian's package:
# trixie's is years behind rclone's backend fixes, and this pins an exact
# version for the same reason the toolchain above is pinned.
#
# Verified by its SHA-256, pinned here: the build fails if the download is
# not byte-for-byte the file below. The digest was taken from upstream's
# `SHA256SUMS`, whose PGP signature checks against rclone's release key
# (FBF737ECE9F8AB18604BD2AC93935E02FF3B54FA, https://rclone.org/KEYS). To
# bump: take the new version's `linux-amd64.zip` line from
# https://downloads.rclone.org/v<version>/SHA256SUMS (the `linux-arm64.zip`
# line too), after `gpg --verify SHA256SUMS` with that key. The published
# image is amd64 only (release.yml `platforms:`), but an operator's own
# build on an arm64 host gets the arm64 binary; any other architecture fails
# the build here rather than shipping an rclone that cannot run.
#
# Cost: the binary is a static Go build of about 82 MiB, which the runner
# copies in alone; the zip and unzip stay in this stage.
#
# The ARGs are KILN_-prefixed on purpose: rclone reads every `RCLONE_*`
# environment variable as a flag, and a build ARG is in the environment of
# the RUN below, so `RCLONE_VERSION=1.75.2` became `--version=1.75.2` and
# `rclone version` refused it.
FROM debian:${RUNNER_DEBIAN_VERSION} AS rclone
ARG TARGETARCH
ARG KILN_RCLONE_VERSION=1.76.0
ARG KILN_RCLONE_SHA256_AMD64=b00f00b3266c3764413afe599d3ec316f6f43b3e0ea8a0bc1d186d2133e46df7
ARG KILN_RCLONE_SHA256_ARM64=ee169016675e23a69d77240565133ff7dbc9b33d16fa8f7053d4af39f1eaeb78
RUN set -eu; \
  arch="${TARGETARCH:-$(dpkg --print-architecture)}"; \
  case "$arch" in \
    amd64) sha="$KILN_RCLONE_SHA256_AMD64" ;; \
    arm64) sha="$KILN_RCLONE_SHA256_ARM64" ;; \
    *) echo "no pinned rclone for architecture $arch" >&2; exit 1 ;; \
  esac; \
  apt-get update -y \
  && apt-get install -y --no-install-recommends ca-certificates curl unzip \
  && curl -fsSLo /tmp/rclone.zip \
     "https://downloads.rclone.org/v${KILN_RCLONE_VERSION}/rclone-v${KILN_RCLONE_VERSION}-linux-${arch}.zip" \
  && echo "${sha}  /tmp/rclone.zip" | sha256sum -c - \
  && unzip -j /tmp/rclone.zip "rclone-v${KILN_RCLONE_VERSION}-linux-${arch}/rclone" -d /usr/local/bin \
  && chmod 0755 /usr/local/bin/rclone \
  && /usr/local/bin/rclone version

# ---- Build stage ----
FROM ${BUILDER_IMAGE} AS builder

# build-essential/git for native deps, libvips for image processing.
RUN apt-get update -y \
  && apt-get install -y build-essential git libvips-dev \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

# Node and npm, to install the JS deps (TipTap) that esbuild bundles into
# app.js. npm ships inside node_modules; its bin is a symlink in the node
# image, which COPY would flatten, so it is relinked here.
COPY --from=node /usr/local/bin/node /usr/local/bin/node
COPY --from=node /usr/local/lib/node_modules /usr/local/lib/node_modules
RUN ln -s ../lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
  && node --version && npm --version

WORKDIR /app

# Lift `:httpc`'s response-header limit for the build, and only the build.
# OTP 29.1.1 (inets 9.8) gave `:httpc` a default `max_header_size` of 10240
# bytes that can only be raised per request, and GitHub's release-download
# redirects now send ~10.7 KB of headers (a 9 KB Content-Security-Policy).
# Every Mix tool that fetches a GitHub release asset through `:httpc` and
# doesn't pass the option then fails with `{:header_too_long, {:max, 10240}}`:
# tailwind's binary, and the precompiled NIFs of y_ex, lazy_html and vix. No
# release of those tools passes it yet. The escript rebuilds `httpc` from its
# beam's debug_info (this image ships no OTP source) with the default set to
# `nolimit`, as OTP 29.0 behaved, and fails the build if it can't find that
# default. The stock beam is restored before `mix release` below, so the
# release carries an unmodified OTP.
COPY rel/docker/httpc_header_limit.escript /opt/httpc_header_limit.escript
RUN set -eu; \
  beam="$(erl -noshell -eval 'io:format("~s", [code:which(httpc)]), halt().')"; \
  mkdir -p /opt/httpc-stock && cp "$beam" /opt/httpc-stock/httpc.beam; \
  escript /opt/httpc_header_limit.escript

# Retry a release-asset download that failed (#2462). The same downloads as
# above, from GitHub's release CDN: tailwind's binary, and the precompiled
# NIFs of y_ex, lazy_html, vix and tokenizers (plus esbuild's binary, from the
# npm registry). Each tool retries about three times within seconds, which a
# 504 window outlasts, and the image build then fails on an outage rather than
# on the change. The wrapper re-runs the step after 15, 30, 60 and 120 s, but
# only when its output carries a download error, so a compile error still
# fails at once. A download that can never succeed (a 403, or a 404 after a
# lock bump) is retried too, so it fails about 4 minutes later than before. A
# retry only redoes what failed: `mix deps.compile` and the installers are
# incremental.
# Tune it with the KILN_FETCH_ATTEMPTS and KILN_FETCH_BACKOFF build args,
# declared just before the first step it wraps (#2805). Removed with the httpc
# patch below.
COPY rel/docker/retry_download.sh /opt/retry_download.sh

RUN mix local.hex --force && mix local.rebar --force

ENV MIX_ENV="prod"

# The ML stack (Bumblebee/Nx/EXLA) is opt-in (#1321): `--build-arg KILN_ML=1`
# builds it into the image; left empty the release is the lean tree and semantic
# search degrades as it does in any build without the stack.
ARG KILN_ML=""
ENV KILN_ML=${KILN_ML}

COPY mix.exs mix.lock ./
# mix.exs requires config/ml_flag.exs (which requires strict_test_flag.exs) to
# decide its dep list (#1321), and config/project_deps_hook.exs to add an
# overlay's own dependencies (#1967), so all three have to be in the image
# before the first `mix` command that loads the project.
#
# The overlay's dependency list and its lock, `config/project_deps.exs` and
# `config/project.lock`, come along when the build context has them. The
# bracket globs are what make them optional: COPY fails on a missing file, but
# a glob that matches nothing is skipped as long as another source matches.
# Without them, `deps.get` would never see the overlay's dependencies, or would
# resolve them from scratch instead of from the overlay's lock.
COPY config/ml_flag.exs config/strict_test_flag.exs config/project_deps_hook.exs \
  config/project_dep[s].exs config/project.loc[k] config/
# The plugin SDK is a `path:` dependency of the core (#1909), so `deps.get`
# needs its source. Only the package itself: `sdk/fixtures/` is a test-only
# dependency that a prod `deps.get` never reads.
COPY sdk/kiln_plugin sdk/kiln_plugin
# `--check-locked`: the image is built from the lock it was given, never from
# versions resolved during the build (#3910). An overlay that lists its own
# dependencies but ships no lock for them has none to hold to: mix.exs seeds
# `config/project.lock` from `mix.lock` as it loads, and this step adds the
# overlay's entries. So that one case resolves, as it always has. Commit
# `config/project.lock` to pin it. The test runs before `mix` does, because
# loading mix.exs is what creates the file.
RUN if [ -f config/project_deps.exs ] && [ ! -f config/project.lock ]; then \
  echo "config/project.lock is missing: resolving the overlay's dependencies now"; \
  mix deps.get --only $MIX_ENV; \
  else \
  mix deps.get --only $MIX_ENV --check-locked; \
  fi

COPY config/config.exs config/${MIX_ENV}.exs config/

# The retry wrapper's knobs, as build args (#2805):
#   --build-arg KILN_FETCH_ATTEMPTS=3   attempts in all (default 5)
#   --build-arg KILN_FETCH_BACKOFF=10   first wait in seconds, doubling (default 15)
# No value here: an ARG that is not passed is not set in a RUN's environment,
# so the script's own defaults apply and stay in one place. Declared in this
# stage, after everything that does not run the wrapper, because every RUN
# below an ARG sees it and rebuilds when its value changes; a stage's ARGs
# never reach the runner stage, so the runtime image carries neither.
ARG KILN_FETCH_ATTEMPTS
ARG KILN_FETCH_BACKOFF
# Cap the BEAM to 2 schedulers *for the build only* (inline, so it never reaches
# the runtime image). Compiling the full dep set cold — the Ash ecosystem plus
# the Nx/Axon/Bumblebee ML stack — is the peak-RAM moment of the build, and the
# small build host OOM-kills `mix deps.compile` (exit 255, no error). Fewer
# schedulers = fewer modules compiled at once = lower peak RAM.
#
# The scheduler cap alone wasn't enough: `mix deps.compile` uses one long-lived
# BEAM and keeps every compiled dep loaded so later deps can use their macros.
# The ML stack (nx/axon/tokenizers/bumblebee) compiles early but stays resident,
# so by the time the Ash/Phoenix web stack compiles at the end, the whole world
# is co-resident and RAM peaks — which is where the OOM hit (after ash_phoenix).
#
# Split the compile: build the ML/Nx stack in its own RUN (a separate BEAM that
# frees that memory when it exits), then compile the rest. Nothing in the
# Ash/Phoenix stack has a compile-time dependency on the ML stack, so the second
# (heavy) pass never reloads it — the peak-RAM final compile is much lighter.
# Any ML dep not named here still compiles in the second pass; it just costs a
# bit of the benefit, so this list is safe to keep loosely in sync.
#
# `mix deps.compile <list>` only compiles exactly the apps named — it does
# NOT transitively pull in an unlisted compile-time dependency the way a bare
# `mix deps.compile` would. Two ML deps have such a dependency and must be
# listed explicitly even though they're not in the curated set above:
#   - rustler_precompiled: tokenizers/native.ex does `use RustlerPrecompiled`.
#   - unzip: bumblebee/conversion/pytorch_loader.ex pattern-matches
#     `%Unzip.Entry{}`, which needs the struct's definition at compile time.
# (Verified against bumblebee's source: `Unzip.Entry` is its only external
# struct usage; other unlisted deps like jason/castore are only
# called as plain functions, which just warn under this scheme — see the
# Jason warnings on `safetensors` below — not hard-fail.)
#
# Only when the stack is in the tree: without KILN_ML, mix.exs leaves these deps
# out and `mix deps.compile <name>` on an absent dep is an error.
RUN if [ -d deps/bumblebee ]; then \
  ERL_FLAGS="+S 2:2" sh /opt/retry_download.sh mix deps.compile \
  complex nx nx_image nx_signal polaris axon safetensors unpickler \
  rustler_precompiled unzip tokenizers bumblebee; \
  fi
# OTP 29 deprecated `catch Expr` and variables exported out of a subexpression,
# and warns on every use — several Erlang deps (yamerl, gproc, gen_smtp,
# chatterbox) still have both, and gproc calls the deprecated `lists:zf/2`.
# These are the compiler's own suppression options, which the warnings
# themselves point to; ERL_COMPILER_OPTIONS applies them to every `.erl` this
# step compiles, which is only third-party code — the app's own sources compile
# in a later RUN without it, so they still warn.
RUN ERL_FLAGS="+S 2:2" \
  ERL_COMPILER_OPTIONS='[nowarn_deprecated_catch,nowarn_export_var_subexpr,{nowarn_deprecated_function,[{lists,zf,2}]}]' \
  sh /opt/retry_download.sh mix deps.compile

# Fetch the tailwind and esbuild binaries here, in their own retried step,
# rather than inside `mix assets.deploy` below. This layer caches with the deps
# above, so the download happens again only when mix.lock or the config changes,
# and a 504 on it is retried (#2462). `--if-missing` skips a binary already at
# the configured version; `mix assets.deploy` then finds both in `_build`.
RUN sh /opt/retry_download.sh mix tailwind.install --if-missing \
  && sh /opt/retry_download.sh mix esbuild.install --if-missing

COPY priv priv
COPY lib lib
# `projects/` is a compiled source path (see mix.exs elixirc_paths) — project
# subprojects layered on the core. Without this COPY the release builds green
# and boots, then 500s on the first request that touches a project domain.
COPY projects projects
COPY assets assets

# Activate a project overlay at build time (docker build --build-arg
# PROJECT=<name>): the subproject's project.exs becomes config/project.exs
# (compile-time domain/plugin registration — must precede `mix compile`), and
# its priv/ (migrations, resource snapshots) merges into the core priv/ so
# boot-time migrate and ash.codegen see the overlay schema. Empty (the
# default) leaves the core project-agnostic, exactly as before.
ARG PROJECT=""
RUN if [ -n "$PROJECT" ]; then \
  test -f "projects/$PROJECT/project.exs" \
  || { echo "unknown project overlay: $PROJECT"; exit 1; }; \
  cp "projects/$PROJECT/project.exs" config/project.exs; \
  if [ -d "projects/$PROJECT/priv" ]; then cp -R "projects/$PROJECT/priv/." priv/; fi; \
  fi

# Install JS dependencies (TipTap, etc.) before bundling. `--no-update-notifier`
# and `--no-fund` drop npm's "new major version" and "looking for funding"
# notices: the image pins its own Node/npm, so neither is actionable here.
RUN npm --prefix assets ci --no-update-notifier --no-fund

# Compile first so Phoenix generates the colocated JS/CSS manifest
# (_build/$MIX_ENV/phoenix-colocated/...) that assets/css/app.css and
# assets/js/app.js import; otherwise tailwind/esbuild can't resolve it.
# Same 2-scheduler cap for the app compile (Ash resources are also memory-heavy).
# Two schedulers make dozens of files cross the default 10s "it's taking more
# than 10s" notice, which is a dev-time diagnostic, not news on a build host.
RUN ERL_FLAGS="+S 2:2" mix compile --long-compilation-threshold 600
RUN mix assets.deploy

# `config/runtime/` holds the per-concern fragments runtime.exs imports (#1322).
# Both halves are required: this puts them in the build context, and the
# `:steps` hook in mix.exs copies them next to runtime.exs inside the assembled
# release. Drop either and the image builds fine and fails on first boot.
COPY config/runtime.exs config/
COPY config/runtime config/runtime
COPY rel rel

# Package application source so Sentry can show code context around stack frames
# in error reports (config :sentry, enable_source_code_context: true). Must run
# after `lib` is present and before the release is assembled.
RUN mix sentry.package_source_code

# Put back the stock `httpc` patched in above: nothing downloads from here
# on, and the release copies OTP's apps into the image. The download retry
# wrapper goes with it, for the same reason.
RUN set -eu; \
  beam="$(erl -noshell -eval 'io:format("~s", [code:which(httpc)]), halt().')"; \
  cp /opt/httpc-stock/httpc.beam "$beam"; \
  rm -rf /opt/httpc-stock /opt/httpc_header_limit.escript /opt/retry_download.sh

RUN mix release

# Assert the API routers actually ship. `mix release` embeds only modules
# recorded in the compile manifest; a beam present on disk without a manifest
# entry is pruned as an orphan, and the embedded-mode release then boots fine
# until the first /api/json or /gql request raises UndefinedFunctionError.
# Build-time probes can't catch this (they run with lazy code loading), so
# check what actually ships: the assembled release's .app :modules list.
RUN elixir -e ' \
  app = \
    Path.wildcard("_build/prod/rel/kiln_cms/lib/kiln_cms-*/ebin/kiln_cms.app") \
    |> List.first() || raise("release .app not found"); \
  {:ok, [{:application, :kiln_cms, props}]} = :file.consult(String.to_charlist(app)); \
  mods = Keyword.get(props, :modules, []); \
  for m <- [KilnCMSWeb.AshJsonApiRouter, KilnCMSWeb.GraphqlSchema], m not in mods do \
    raise("#{inspect(m)} missing from release .app :modules — the release would 500 on its API surface") \
  end; \
  IO.puts("release wiring verified: API routers present in .app :modules")'

# ---- Runtime stage ----
# Named so release.yml can rebuild it uncached (`no-cache-filters: runner`); it
# is still the last stage, so a plain `docker build` targets it as before.
FROM ${RUNNER_IMAGE} AS runner

# curl is here for the HEALTHCHECK below — it probes the HTTP endpoint, which
# is the only thing that proves this container is actually serving (#647).
# postgresql-client ships `pg_dump`/`pg_restore` for in-app backups (#484).
# Without it the "Backup now" button has nothing to call and
# `KilnCMS.Backups.availability/0` reports `:no_pg_dump` — the console says so
# rather than failing at the point of use.
#
# The client's MAJOR VERSION MUST BE AT LEAST THE SERVER'S. `pg_dump` refuses
# to run against a newer server ("aborting because of server version
# mismatch") but dumps any older one back to 9.2, so this pin tracks the
# NEWEST Postgres a supported deployment runs: 18, which Railway's pgvector
# template ships (#3529). Since #2228 a failed dump stops the deploy's boot,
# so a client older than the server is a deploy blocker, not just a disabled
# Backup button. Debian's own `postgresql-client` metapackage would float to
# whatever the base image's suite carries, which is precisely how this breaks
# silently on a base-image bump; `postgresql-client-18` is explicit. See
# docs/backups.md.
# Base packages FIRST, including curl/ca-certificates/gnupg — the pgdg step
# below needs all three, and a `-slim` Debian ships none of them. (An earlier
# revision fetched the signing key with curl three lines before installing
# curl. Nothing caught it at the time because CI did not build this image; the
# `image` job added in #600 now does, so this class fails on the PR.)
# `qpdf` strips `/Info` and XMP from uploaded PDFs (#807). It is NOT optional
# the way ffmpeg is: `KilnCMS.DocumentProcessor` refuses a PDF it cannot strip,
# because a privacy control that silently doesn't apply is worse than none.
#
# Three package names differ from bookworm's (the runner's suite before #807)
# and every one of them is a build break, not a warning: `libncurses5` does not exist in trixie (ERTS wants
# `libtinfo.so.6`, which `libncurses6` provides), and the 64-bit `time_t`
# transition renamed `libvips42` to `libvips42t64`.
#
# `apt-get upgrade` first: the base image's own packages (libssl3t64, liblzma5,
# ca-certificates, …) are as old as its dated tag, and installing new packages
# does not move them. See RUNNER_DEBIAN_VERSION above.
RUN apt-get update -y \
  && apt-get upgrade -y --no-install-recommends \
  && apt-get install -y --no-install-recommends \
     libstdc++6 openssl libncurses6 locales ca-certificates libvips42t64 curl gnupg qpdf \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*

# `set -o pipefail` so a truncated download can't produce an empty keyring
# that rides through to apt-get update. HTTPS for the repo as well as the key:
# apt verifies the signature either way, but cleartext leaks which packages
# this host installs and permits a downgrade to an older signed Release.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
RUN curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
     | gpg --dearmor -o /usr/share/keyrings/postgresql.gpg \
  && echo "deb [signed-by=/usr/share/keyrings/postgresql.gpg] https://apt.postgresql.org/pub/repos/apt trixie-pgdg main" \
     > /etc/apt/sources.list.d/pgdg.list \
  && apt-get update -y \
  && apt-get install -y --no-install-recommends postgresql-client-18 \
  && apt-get purge -y gnupg && apt-get autoremove -y \
  && apt-get clean && rm -f /var/lib/apt/lists/*_*
SHELL ["/bin/sh", "-c"]

# Pinned and checksum-verified in the `rclone` stage above (#2482).
COPY --from=rclone /usr/local/bin/rclone /usr/local/bin/rclone

RUN sed -i '/en_US.UTF-8/s/^# //g' /etc/locale.gen && locale-gen
ENV LANG=en_US.UTF-8 LANGUAGE=en_US:en LC_ALL=en_US.UTF-8

# Block libvips' unfuzzed (untrusted) loaders from the moment libvips starts.
# KilnCMS.Application also blocks them at boot, which is what the tests prove;
# this covers anything that opens an image before the application starts.
ENV VIPS_BLOCK_UNTRUSTED=1

WORKDIR /app
# /var/backups/kiln is the default BACKUP_DIR (config/runtime.exs); owning it
# here means a fresh named volume mounted there inherits `nobody` and the
# in-app Backups page can write without a manual chown. /app/media is the
# KILN_MEDIA_ROOT the one-click templates mount a volume at (#1529), owned for
# the same reason. It is not the default — unset, media stays in priv/uploads.
# A platform volume that mounts root-owned regardless is named at boot by
# KilnCMS.Application's media check; see docs/deploy-platforms.md.
RUN mkdir -p /var/backups/kiln /app/media && chown nobody /app /var/backups/kiln /app/media

ENV MIX_ENV="prod"

COPY --from=builder --chown=nobody:root /app/_build/${MIX_ENV}/rel/kiln_cms ./

# Assert the shipped release offers post-quantum key exchange (#3817): ML-KEM
# in `:crypto`, the hybrid `x25519mlkem768` among `:ssl`'s default groups and
# `mlkem768x25519-sha256` among `:ssh`'s default key exchanges. And ML-DSA-65 in
# `:crypto`, for OIDC_ID_TOKEN_ALG=ML-DSA-65 (#4002). Run with the
# release's own ERTS against this stage's libssl, which is the pair production
# runs; the builder's answer could differ. A builder moved back to an OpenSSL
# older than 3.5 compiles ML-KEM out of OTP's crypto, and nothing else would
# notice: every connection would quietly fall back to classical key exchange.
# `start_clean` boots kernel and stdlib only, so Kiln's runtime config is never
# read. It may log an `ESOCK WARNING` about `libsctp.so.1`: socket's SCTP
# support is optional and unused, and the warning is harmless. See
# docs/plans/2026-12-11-post-quantum-cryptography.md.
RUN set -eu; \
  boot="$(ls /app/releases/*/start_clean.boot)"; \
  /app/erts-*/bin/erl -noshell -boot "${boot%.boot}" -boot_var RELEASE_LIB /app/lib \
    -pa /app/lib/*/ebin -eval ' \
      Kems = proplists:get_value(kems, crypto:supports(), []), \
      Tls = lists:member(x25519mlkem768, ssl:groups(default)), \
      Ssh = lists:member('"'"'mlkem768x25519-sha256'"'"', \
                         proplists:get_value(kex, ssh:default_algorithms(), [])), \
      Dsa = lists:member(mldsa65, proplists:get_value(public_keys, crypto:supports(), [])), \
      [{_, _, OpenSSL} | _] = crypto:info_lib(), \
      case {lists:member(mlkem768, Kems), Tls, Ssh, Dsa} of \
        {true, true, true, true} -> \
          io:format("post-quantum key exchange verified on ~s; ML-DSA-65 available~n", \
            [OpenSSL]), \
          halt(0); \
        Missing -> \
          io:format(standard_error, \
            "post-quantum support missing on ~s: " \
            "{ml_kem, hybrid_tls, hybrid_ssh, ml_dsa_65} = ~p~n", \
            [OpenSSL, Missing]), \
          halt(1) \
      end.'

# Assert the upgrade policy's command runs in this release with nothing: no
# environment, so no DATABASE_URL, SECRET_KEY_BASE or TOKEN_SIGNING_SECRET
# (ADR 0121). An updater runs `bin/upgrade-policy` from the image a site
# already runs, with no network and none of the site's secrets, and the
# release that ships it is the oldest one an updater can start from. So a
# command that only works beside a configured node must fail the build, not
# the first upgrade. The input ships with the release
# (`rel/overlays/share/upgrade-policy/selftest.json`): a button press between
# two versions of a repository that does not exist, to which the answer is
# `apply` and exit 0. Its certificates are signed by a throwaway key; the
# policy reads claims and verifies no signature, which is the updater's job.
# The answer must also be the whole of standard output, one JSON object: the
# `ESOCK WARNING` the step above prints there goes to standard error here.
RUN set -eu; \
  answer="$(env -i /app/bin/upgrade-policy decide < /app/share/upgrade-policy/selftest.json)"; \
  case "$answer" in \
    '{'*'"decision":"apply"'*'}') echo "upgrade policy command verified: $answer" ;; \
    *) echo "bin/upgrade-policy did not apply its self-test input: $answer" >&2; exit 1 ;; \
  esac

# Build stamp — how a running instance knows which Kiln it is (Kiln.Version).
# Both are optional: an image built without them still boots, it just can't
# report a SHA or build date on the admin update page. The release version
# itself comes from mix.exs and is already compiled in.
#
#   docker build --build-arg GIT_SHA="$(git rev-parse HEAD)" \
#                --build-arg BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)" .
#
# SOURCE_COMMIT is the fallback for the SHA: it is the build arg Coolify passes
# when the app's "Include Source Commit in Build" setting is on, so a Coolify
# Redeploy records its commit with nothing to update per deploy. An explicit
# GIT_SHA wins.
ARG GIT_SHA=""
ARG SOURCE_COMMIT=""
ARG BUILD_DATE=""
ENV KILN_GIT_SHA=${GIT_SHA:-${SOURCE_COMMIT}}
ENV KILN_BUILD_DATE=${BUILD_DATE}

LABEL org.opencontainers.image.title="KilnCMS" \
      org.opencontainers.image.source="https://github.com/The-Verscienta/kiln_cms" \
      org.opencontainers.image.revision=${GIT_SHA:-${SOURCE_COMMIT}} \
      org.opencontainers.image.created=${BUILD_DATE}

USER nobody

# Healthcheck asserts the container is SERVING HTTP, not merely that the BEAM is
# alive. `rpc 1 + 1` only proved the node was up, so a container booted with
# PHX_SERVER unset — running migrations, answering rpc, serving zero HTTP —
# reported healthy forever, to Docker, to Coolify, and to anything reading the
# container status (#647; the runtime.exs PHX_SERVER note describes the same
# hole).
#
# It probes `/live` (KilnCMSWeb.HealthController :live), NOT `/up`: this
# healthcheck is the RESTART signal wherever something acts on it (Swarm or an
# autoheal sidecar; plain Docker/Compose only mark the container unhealthy,
# and Kubernetes ignores it in favour of its own probes — point those at the
# same path), and `/up` returns 503 when the database is
# unreachable — restarting the app on a database outage it can't fix only
# restart-storms the replicas (#816). `/live` returns 200 iff the endpoint is
# serving, no database check; with the endpoint down the connection is refused.
# After boot it answers 503 until search has warmed up (KilnCMS.Search.Warmup,
# #2166), so Coolify does not swap onto a node whose first searches would
# stall. That latch only opens, and gives up within 90 s, inside the window
# below (60 s start period + 3 × 30 s retries).
# `curl -f` turns both a non-2xx and a refused connection into a non-zero exit —
# the unhealthy signal. Shell form so ${PORT} (default 4000, matching
# runtime.exs) is expanded. (`/up` / `/ready` remain the readiness signals a
# load balancer or monitor reads, where a DB-coupled 503 is what's wanted.)
#
# Probing 127.0.0.1 over http depends on config/prod.exs's `force_ssl` EXCLUDING
# host "127.0.0.1" — without that exclude, `Plug.SSL` answers a 301 to https,
# and `curl -f` treats a 3xx as success, so the check would pass without ever
# confirming /live's 200. Keep the two in sync.
#
# start-period is generous: migrations run in the boot CMD before HTTP is up,
# and a cold boot of the Ash + Nx/Axon/Bumblebee stack is not fast. Failures
# during this window don't count toward --retries, so a longer period only
# delays the first "healthy", it never causes a premature unhealthy.
HEALTHCHECK --interval=30s --timeout=5s --start-period=60s --retries=3 \
  CMD curl -fsS "http://127.0.0.1:${PORT:-4000}/live" || exit 1

# Run pending migrations (KilnCMS.Release.migrate — see rel/overlays/bin/migrate)
# before starting the server. Coolify's pre-deployment command hook only runs
# inside an already-running container, so it's a no-op on a fresh deploy target
# or after any build failure — this makes migrations run unconditionally on
# every boot instead. Ecto.Migrator takes a DB advisory lock, so this stays
# safe if this ever scales beyond a single replica.
CMD ["/bin/sh", "-c", "/app/bin/migrate && /app/bin/server"]
