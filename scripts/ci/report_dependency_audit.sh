#!/usr/bin/env bash
# Keeps one open issue about the nightly dependency audit (#3908).
#
#   scripts/ci/report_dependency_audit.sh RESULT DIR
#
# RESULT is the audit job's result (`needs.audit.result`); DIR holds the
# findings.txt and report.txt that scripts/ci/audit_dependencies.sh wrote, if
# it got that far. Needs GH_TOKEN (issues: write), GH_REPO (owner/name) and
# RUN_URL.
#
#   not success, no open issue   opens one
#   not success, an open issue   updates its text, and comments only when the
#                                findings changed, so a known advisory does not
#                                send a notification every night
#   success, an open issue       comments and closes it
#
# The issue is found by its label, exact title and author through the issues
# list: GitHub's search lags, and a night's run could miss its own issue there
# and open a second one. The author is part of it because anyone can open an
# issue with that title.
#
# The audit's output holds text written by whoever published an advisory. It
# goes through files, never through the shell, and into a code block it cannot
# close, where a mention notifies nobody.
#
# bash 3.2 compatible.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 RESULT DIR" >&2
  exit 2
fi
: "${GH_REPO:?}" "${RUN_URL:?}"

result=$1
dir=$2
title="Nightly dependency audit is failing"
label="dependencies"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

number="$(gh api --paginate "repos/$GH_REPO/issues?state=open&labels=$label&per_page=100" \
  --jq ".[] | select(.pull_request == null and .title == \"$title\" and .user.login == \"github-actions[bot]\") | .number" |
  sort -n | sed -n 1p)"

comment() {
  gh api -X POST "repos/$GH_REPO/issues/$number/comments" -F "body=@$1" >/dev/null
}

if [ "$result" = success ]; then
  if [ -z "$number" ]; then
    echo "The audit is green and no issue is open."
    exit 0
  fi
  echo "The audit is green again: $RUN_URL" >"$work/comment.md"
  comment "$work/comment.md"
  gh api -X PATCH "repos/$GH_REPO/issues/$number" -f state=closed -f state_reason=completed >/dev/null
  echo "Closed #$number."
  exit 0
fi

# Drops colours and other control characters, turns backticks into quotes so no
# line can close the code block, and keeps the body under GitHub's 65,536
# characters. `head` comes first: at the end of the pipe it would leave the
# others writing to a closed pipe, which `pipefail` turns into a failure.
clean() {
  head -c "$2" "$1" | LC_ALL=C sed $'s/\033\\[[0-9;]*[A-Za-z]//g' |
    LC_ALL=C tr -d '\000-\010\013-\037\177' | LC_ALL=C tr '`' "'"
}

if [ -s "$dir/findings.txt" ]; then
  clean "$dir/findings.txt" 10000 >"$work/findings.txt"
else
  echo "The audit ended as \"$result\" without a result. See the run." >"$work/findings.txt"
fi
: >"$work/report.txt"
[ ! -s "$dir/report.txt" ] || clean "$dir/report.txt" 45000 >"$work/report.txt"

fingerprint="$(cksum <"$work/findings.txt" | tr ' ' '-')"
marker="<!-- audit-findings: $fingerprint -->"

{
  echo "$marker"
  echo "The nightly dependency audit fails on \`main\`. Last run: $RUN_URL"
  echo
  echo "Checks that failed, with the advisories they named:"
  echo
  echo '```text'
  cat "$work/findings.txt"
  echo
  echo '```'
  if [ -s "$work/report.txt" ]; then
    echo
    echo '<details><summary>Their output</summary>'
    echo
    echo '```text'
    cat "$work/report.txt"
    echo
    echo '```'
    echo
    echo '</details>'
  fi
  echo
  echo "Upgrade the dependency. If no fixed release exists, record why it does"
  echo "not matter here in the \`mix.exs\` next to that lock"
  echo "(\`hex: [ignore_advisories: …]\`). A finding in the root \`mix.lock\` or in the"
  echo "production dependencies of \`assets\` stops the next release: see"
  echo "\`docs/releasing.md\`. The nightly run updates this issue and closes it once"
  echo "the audit is green."
} >"$work/body.md"

if [ -z "$number" ]; then
  gh api -X POST "repos/$GH_REPO/issues" -f "title=$title" -f "labels[]=$label" -F "body=@$work/body.md" \
    --jq '"Opened #\(.number)."'
  exit 0
fi

gh api "repos/$GH_REPO/issues/$number" --jq .body >"$work/old.md"
gh api -X PATCH "repos/$GH_REPO/issues/$number" -F "body=@$work/body.md" >/dev/null

if grep -qF -- "$marker" "$work/old.md"; then
  echo "Updated #$number; the findings are the same."
else
  {
    echo "The findings changed: $RUN_URL"
    echo
    echo '```text'
    cat "$work/findings.txt"
    echo
    echo '```'
  } >"$work/comment.md"
  comment "$work/comment.md"
  echo "Updated #$number; the findings changed."
fi
