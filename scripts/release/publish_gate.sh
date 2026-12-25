#!/usr/bin/env bash
# Decides whether release.yml may publish the image (#3908).
#
#   REF=refs/tags/v1.2.3 EVENT=push AUDIT_RESULT=success OVERRIDE="" \
#     scripts/release/publish_gate.sh
#
# REF           the full ref (`github.ref`)
# EVENT         `push` or `workflow_dispatch` (`github.event_name`)
# AUDIT_RESULT  the dependency audit job's result (`needs.audit.result`)
# OVERRIDE      why to publish although the audit failed, from the dispatch
#               form's `audit_override`
#
# Publishes (exit 0) when REF is a release tag and either the audit succeeded,
# or a person started the run by hand and gave a reason. Anything else exits 1.
# A pushed tag can never carry an override: OVERRIDE is ignored unless the
# event is a dispatch.
#
# The reason goes to stdout, for the run's summary, on one line and with
# backticks replaced, so it stays inside its code span. Why it refused goes to
# stderr. Plain bash 3.2, so the test runs anywhere.
set -euo pipefail

ref="${REF:-}"
event="${EVENT:-}"
audit="${AUDIT_RESULT:-}"

release_re='^refs/tags/v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$'
if ! [[ "$ref" =~ $release_re ]]; then
  echo "::error::'$ref' is not a release tag (vX.Y.Z or vX.Y.Z-rc.N). Give one as --ref." >&2
  exit 1
fi

reason="$(printf '%s' "${OVERRIDE:-}" | tr '\r\n\t`' "   '" | sed 's/^ *//; s/ *$//')"

if [ "$audit" = success ]; then
  echo "The dependency audit passed."
  # Started by hand although nothing was red: still say why.
  if [ "$event" = workflow_dispatch ] && [ -n "$reason" ]; then
    echo "Run by hand. Reason given: \`$reason\`"
  fi
  exit 0
fi

if [ "$event" = workflow_dispatch ] && [ -n "$reason" ]; then
  echo "**Published although the dependency audit ended as \"$audit\".** Reason given: \`$reason\`"
  exit 0
fi

tag="${ref#refs/tags/}"
{
  echo "::error::The dependency audit ended as \"$audit\", so no image is published for $tag."
  echo "If a download failed, re-run all jobs. If an advisory has a fix, take it and cut a new release."
  echo "To publish anyway, on purpose: gh workflow run release.yml --ref $tag -f audit_override=\"why\""
} >&2
exit 1
