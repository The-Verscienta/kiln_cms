#!/usr/bin/env bash
#
# withdrawal.sh — the statement that withdraws a release from automatic
# application (ADR 0121).
#
#   scripts/release/withdrawal.sh VERSION REASON > withdrawal.json
#
# `.github/workflows/withdraw-release.yml` attests the output to the release
# image's digest. An updater that finds a signed withdrawal for a digest does
# not apply that release unattended. It changes nothing for a site that
# already runs the release, and nothing for an admin who presses the button
# knowingly: it stops the spread.
#
# VERSION is a final release, `1.19.1`. REASON is one line a platform admin
# will read. Both are passed to jq as data, never interpolated into a filter.
#
# NOW_EPOCH overrides the clock (seconds since 1970), for the test.
#
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 VERSION REASON" >&2
  exit 2
fi

version="$1"
reason="$2"

if ! [[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
  echo "$0: VERSION must be a final release like 1.19.1, got: $version" >&2
  exit 2
fi

case "$reason" in
  *$'\n'* | *$'\r'*)
    echo "$0: REASON must be one line" >&2
    exit 2
    ;;
esac

trimmed="${reason#"${reason%%[![:space:]]*}"}"

if [ -z "$trimmed" ] || [ "${#reason}" -gt 300 ]; then
  echo "$0: REASON must be 1 to 300 characters" >&2
  exit 2
fi

now="${NOW_EPOCH:-$(date -u +%s)}"

case "$now" in
  '' | *[!0-9]*)
    echo "$0: NOW_EPOCH must be a whole number of seconds, got: $now" >&2
    exit 2
    ;;
esac

jq -n --arg version "$version" --arg reason "$reason" --argjson now "$now" '{
  schema: 1,
  version: $version,
  withdrawn_at: ($now | todateiso8601),
  scope: "auto_apply",
  reason: $reason
}'
