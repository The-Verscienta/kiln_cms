#!/usr/bin/env bash
# Fails unless every `test` shard 1..COUNT left its success marker (#2525).
#
#   scripts/ci/check_shard_markers.sh DIR COUNT [RUN_ID]
#
# Each shard of ci.yml's `test` matrix uploads a `shard-ok-N` artifact as its
# last step, and only when every step before it succeeded. `ci` downloads them
# into DIR and runs this check.
#
# Why `needs.test.result` is not enough: GitHub has dropped whole matrix jobs
# from a run (run 42673799478 never created shards 2 and 4). A job that never
# existed is not `failure`, `cancelled` or `skipped`, so the matrix's combined
# result stayed `success`, and the run went red only because the coverage
# merge counted four files instead of six. The markers do not depend on
# coverage at all, so the check still holds if that job is ever skipped or its
# completeness check relaxed.
#
# A job that was never created is not recreated by "Re-run failed jobs"
# (`gh run rerun --failed`); only a re-run of the whole workflow is.
#
# Prints a GitHub `::error::` line naming every missing shard and exits 1, or
# prints one line and exits 0. bash 3.2 compatible.
set -euo pipefail

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "usage: $0 DIR COUNT [RUN_ID]" >&2
  exit 2
fi

dir=$1
count=$2
run_id=${3:-<run id>}

case "$count" in
  '' | *[!0-9]* | 0)
    echo "::error::COUNT must be a positive integer, got '$count'" >&2
    exit 2
    ;;
esac

missing=""
n=1
while [ "$n" -le "$count" ]; do
  if [ ! -f "$dir/shard-ok-$n" ]; then
    missing="$missing $n"
  fi
  n=$((n + 1))
done

if [ -n "$missing" ]; then
  list=$(echo "$missing" | sed 's/^ //; s/ /, /g')
  echo "::error::Test shard(s) $list of $count did not report success. A shard that failed is red above; one missing from the job list was never scheduled by GitHub, and the suite has not run in full. Re-run the WHOLE workflow (\`gh run rerun $run_id\`): \"Re-run failed jobs\" (\`--failed\`) cannot recreate a job that never existed."
  exit 1
fi

echo "All $count test shards reported success."
