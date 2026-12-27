#!/usr/bin/env bash
#
# stamp_manifest.sh — set a release manifest's clock to the moment of
# publishing (ADR 0121).
#
#   scripts/release/stamp_manifest.sh MANIFEST.json > stamped.json
#
# `mix kiln.release.manifest` builds the manifest in `release.yml`'s first
# job, so a release whose manifest cannot be built fails before anyone is
# asked to approve it. The image is published later, after the approval, and
# that wait can be hours. `auto_apply.not_before` is a delay counted from the
# release: left as built, the time spent waiting for approval would come out
# of it, and a release approved seven hours late would spread at once.
#
# So this moves `released_at` to now and `auto_apply.not_before` by the same
# amount, keeping the delay the release declared. Nothing else changes.
#
# NOW_EPOCH overrides the clock (seconds since 1970), for the test.
#
set -euo pipefail

if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
  echo "usage: $0 MANIFEST.json" >&2
  exit 2
fi

now="${NOW_EPOCH:-$(date -u +%s)}"

case "$now" in
  '' | *[!0-9]*)
    echo "$0: NOW_EPOCH must be a whole number of seconds, got: $now" >&2
    exit 2
    ;;
esac

jq --argjson now "$now" '
  (.released_at | fromdateiso8601) as $built
  | .released_at = ($now | todateiso8601)
  | if .auto_apply then
      .auto_apply.not_before =
        ((.auto_apply.not_before | fromdateiso8601) - $built + $now | todateiso8601)
    else . end
' "$1"
