#!/bin/sh
# Turn retry_download.sh's warnings in an image build log into GitHub
# annotations (#2805).
#
#   docker buildx history logs >build.log 2>&1
#   sh rel/docker/fetch_warnings.sh build.log
#
# retry_download.sh prints "::warning::retry_download.sh: ..." each time a
# download fails, and in a runner job (#2804) that line is an annotation.
# Inside `docker build` it is not: BuildKit prefixes every line a step prints
# (`#23 12.3 ::warning::...`), and GitHub reads a workflow command only at the
# start of a line, so a retried download showed only in the raw log. This
# finds the marker anywhere in a line, drops the prefix, and prints the
# warning again at the start of a line.
#
# A step that fails is logged twice (once as it runs, once in BuildKit's error
# summary), so each warning is printed once, in the order it first appears.
# `%` is escaped and carriage returns dropped, as GitHub's workflow commands
# need. Reads standard input when no file is given. Exits 0 once the log is
# read, with or without a match, and 2 when the file cannot be read.
set -eu

log="${1:--}"

if [ "$log" != "-" ] && [ ! -r "$log" ]; then
  echo "fetch_warnings.sh: cannot read $log" >&2
  exit 2
fi

# POSIX sh has no pipefail: grep's "no match" (1) is lost in the pipeline,
# which is what we want, and the file was checked above.
grep -F -- '::warning::retry_download.sh:' "$log" \
  | tr -d '\r' \
  | sed -e 's/^.*::warning::retry_download\.sh:/retry_download.sh:/' -e 's/%/%25/g' \
  | awk '!seen[$0]++ { print "::warning title=Image build retried a download::" $0 }'
