#!/usr/bin/env bash
# Checks the committed lockfiles against the published security advisories
# (#3908, #3910).
#
#   scripts/ci/audit_dependencies.sh --all             every lockfile in git
#   scripts/ci/audit_dependencies.sh --shipped         what the release image runs
#   scripts/ci/audit_dependencies.sh --all --list      only print the lockfiles
#
# `--all` takes its list from `git ls-files`, so a new lockfile is audited
# from the commit that adds it. It includes npm's dev dependencies: the ones in
# clients/js build the package we publish. `--shipped` is the root mix.lock and
# assets/ without dev dependencies; release.yml publishes no image while it
# fails.
#
# A mix.lock gets three checks:
#   mix deps.get --check-locked   what is audited is what the lock says
#   mix deps.audit                mirego's mirror of the advisory database
#   mix hex.audit                 the advisories and retirements Hex serves
# Two databases, because the first one lagged: on 2026-09-18 the mirror carried
# none of the 89 advisories (six CRITICAL, all in ash_authentication) that Hex
# listed against the v0.9.0 lock. An advisory with no fixed release yet is
# acknowledged in the mix.exs next to that lock (`hex: [ignore_advisories: …]`)
# for hex.audit, and with `--ignore-advisory-ids` below for deps.audit.
#
# A package-lock.json gets `npm audit` for high and critical advisories. It
# reads the lock alone, so nothing is installed. npm has no way to acknowledge
# an advisory: outside `--shipped` a red one is only a report.
#
# Every check runs before the script fails, so one bad lock does not hide
# another. A check that could not run (no network, registry down) fails too: an
# audit that looked at nothing must not read as a pass.
#
# With AUDIT_OUT=DIR set, it also writes DIR/findings.txt (a line per failed
# check, with the advisory ids it named) and DIR/report.txt (their output).
# scripts/ci/report_dependency_audit.sh turns those into an issue.
#
# AUDIT_RETRY_DELAY is the first wait, in seconds, before a failed download is
# tried again (default 15; three attempts, doubling).
set -uo pipefail

usage() {
  echo "usage: $0 --all|--shipped [--list]" >&2
  exit 2
}

scope=""
list=false
for arg in "$@"; do
  case "$arg" in
    --all | --shipped) scope="${arg#--}" ;;
    --list) list=true ;;
    *) usage ;;
  esac
done
[ -n "$scope" ] || usage

root="$(git rev-parse --show-toplevel)" || exit 2
cd "$root" || exit 2

locks() {
  if [ "$scope" = shipped ]; then
    printf '%s\n' mix.lock assets/package-lock.json
  else
    # The root mix.lock first: every `mix deps.audit` below runs in the root
    # project, whose dependencies that lock's check downloads. In git's order a
    # clients/ lock comes before it, and with no cached deps/ its audit fails.
    git ls-files -- ':(glob)**/mix.lock' ':(glob)**/package-lock.json' |
      awk '$0 == "mix.lock" { print; next } { rest = rest $0 ORS } END { printf "%s", rest }'
  fi
}

lockfiles="$(locks)" || exit 2
if [ -z "$lockfiles" ]; then
  echo "::error::No lockfile found, so there is nothing to audit." >&2
  exit 2
fi

if [ "$list" = true ]; then
  printf '%s\n' "$lockfiles"
  exit 0
fi

out="${AUDIT_OUT:-$(mktemp -d)}"
mkdir -p "$out" || exit 2
: >"$out/findings.txt"
: >"$out/report.txt"
failed=0
log="$(mktemp)"
trap 'rm -f "$log"' EXIT

# Prints what a check named, on one line: advisory ids, and the package lines
# hex.audit prints ("  plug 1.20.5 - …"), which is all a retirement has.
named() {
  {
    grep -oE 'GHSA(-[0-9a-z]{4}){3}|(EEF-)?CVE-[0-9]{4}-[0-9]+' "$log"
    sed -nE 's/^ +([a-z0-9_]+ [0-9][^ ]*) - .*/\1/p' "$log"
  } | LC_ALL=C sort -u | paste -sd, - | sed 's/,/, /g'
}

# check DIR COMMAND...: runs COMMAND in DIR and records a failure.
check() {
  local dir=$1 name found
  shift
  name="$dir: $*"
  echo "::group::$name"
  if (cd "$dir" && "$@") >"$log" 2>&1; then
    cat "$log"
    echo "::endgroup::"
    return 0
  fi
  cat "$log"
  echo "::endgroup::"
  echo "::error::$name failed"
  failed=$((failed + 1))
  found="$(named)"
  echo "$name${found:+ ($found)}" >>"$out/findings.txt"
  {
    echo "== $name"
    cat "$log"
    echo
  } >>"$out/report.txt"
  return 1
}

# retry COMMAND...: for the downloads only. An audit's own failure is an answer.
retry() {
  local delay="${AUDIT_RETRY_DELAY:-15}" attempt
  for attempt in 1 2 3; do
    "$@" && return 0
    [ "$attempt" -eq 3 ] && return 1
    echo "Attempt $attempt of 3 failed; retrying in ${delay}s"
    sleep "$delay"
    delay=$((delay * 2))
  done
}

# mix_audit clones the advisory database at run time and ignores the exit
# status of its own git commands (MixAudit.Repo.synchronize/0). When that clone
# fails it has zero advisories, reports "No vulnerabilities found" and exits 0.
# So fetch the database here, where it can fail, and refuse an empty one.
fetch_advisories() {
  local db="$HOME/.local/share/elixir-security-advisories-mirego" count
  # A clone that died halfway would make the next attempt fail on the path.
  [ -d "$db/.git" ] || {
    rm -rf "$db"
    git clone --quiet https://github.com/mirego/elixir-security-advisories.git "$db" || return 1
  }
  count=$(find "$db/packages" -name '*.yml' | wc -l)
  echo "Advisory database: $((count)) advisories"
  [ "$count" -gt 0 ]
}

check . retry fetch_advisories

while IFS= read -r lock; do
  dir="$(dirname "$lock")"
  case "$lock" in
    *mix.lock)
      check "$dir" retry mix deps.get --check-locked
      # mix_audit is a dependency of the root project only; it reads any lock.
      check . mix deps.audit --path "$dir"
      check "$dir" mix hex.audit
      ;;
    *)
      if [ "$scope" = shipped ]; then
        check "$dir" npm audit --package-lock-only --audit-level=high --omit=dev
      else
        check "$dir" npm audit --package-lock-only --audit-level=high
      fi
      ;;
  esac
done <<<"$lockfiles"

if [ "$failed" -gt 0 ]; then
  echo
  echo "$failed check(s) failed:"
  cat "$out/findings.txt"
  exit 1
fi
echo "Every lockfile is clean."
