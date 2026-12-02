#!/usr/bin/env bash
#
# restore.sh — restore Kiln backups made by scripts/backup.sh.
# See docs/backups.md for the full runbook (env vars, SECRET_KEY_BASE caveat).
#
#   ./scripts/restore.sh db <dump>       # pg_restore into RESTORE_DATABASE_URL,
#                                        # then end its old access and check it
#   ./scripts/restore.sh media <archive>... # extract into RESTORE_MEDIA_DIR
#   ./scripts/restore.sh drill <dump>    # the same restore into a throwaway DB
#                                        # + sanity checks
#   ./scripts/restore.sh end-access      # end the stored access in
#                                        # RESTORE_DATABASE_URL and check it,
#                                        # without restoring anything
#
# Environment:
#   RESTORE_DATABASE_URL  target database (required for `db`/`drill`/
#                         `end-access`): postgres://, postgresql:// or
#                         ecto://; the password reaches pg_restore/psql
#                         through PGPASSWORD only, never their argv (see
#                         pg_conn_split). A key=value string with a password
#                         is refused; one without a password must name its
#                         database with dbname=. Put `sslmode=require` (or
#                         verify-full) in it to require TLS. Every connection
#                         is made with --no-password: a password the URL,
#                         PGPASSWORD or ~/.pgpass does not supply is an error,
#                         never a prompt
#   RESTORE_MEDIA_DIR     target uploads root (required for `media`)
#   RESTORE_CONFIRM=yes   `db`: skip the interactive confirmation (for scripted
#                         restores). Never accepted by `end-access`
#   RESTORE_REQUIRE_CHECKSUM=1  `db`, `drill` and `media`: abort when no
#                         checksum sidecar is found (default: warn loudly on
#                         stderr and continue)
#   RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1  `media`: restore a .partNN set that
#                         has no sidecar (refused by default: every complete
#                         part set has one, so a set without it is most likely
#                         what a killed run left behind)
#
# `media` takes any of:
#   * one legacy archive           kiln-media-<stamp>.tar.gz (a single-part
#                                  backup, from backup.sh or the app)
#   * any ONE part of a set        kiln-media-<stamp>.partNN.tar.gz (backup.sh
#                                  and the app both split media into parts) —
#                                  the other parts with the same stamp in the
#                                  same directory are discovered
#   * several explicit paths       (e.g. a shell glob) — taken as the whole set
#   * a stamp prefix               /backups/media/kiln-media-<stamp>
# Parts are ordered by their NUMBER (never by name), must be contiguous from
# 01 with no duplicate, and must share one stamp. Checksums are verified
# BEFORE anything is extracted, from the sidecar kiln-media-<stamp>.sha256
# next to the parts (`sha256sum -c`, or `shasum -a 256 -c` on macOS). Every
# part is also listed first, and the restore aborts if any member has an
# absolute path or a `..` component, or is a symlink/hardlink whose target is
# absolute or contains `..` (so even a harmless `d/x -> ../y` link is refused;
# restore such a set by hand). Nothing is extracted unless every check passed.
# The manifest is not consulted: the sidecar is the supported record. A set
# with a `kiln-media-<stamp>.*.partial` beside it (backup.sh's in-progress
# marker, or a part still being written, untagged or tagged by the app as
# `<name>.<job>-<attempt>.partial`) is refused: it is being written, or its
# run was killed. A legacy single archive without a sidecar (backups from
# before checksums) is restored with a warning, as before.
#
# `db` and `drill` verify the dump against its sidecar kiln-db-<stamp>.sha256
# next to it (#2877) before anything else: before the confirmation prompt,
# createdb and pg_restore. The sidecar must list exactly the dump; a mismatch,
# or a sidecar that is malformed or names another file, refuses the restore. A
# dump with no sidecar (one from before checksums, or not named
# kiln-db-<stamp>.dump) is restored with a warning, unless
# RESTORE_REQUIRE_CHECKSUM=1.
#
# `db` is destructive on the target (--clean drops existing objects first) —
# it refuses to run without confirmation. `drill` expects a throwaway target
# (the database name must contain "drill", "staging", "scratch", or "tmp")
# and never needs confirmation.
#
# Ending stored access. `db` and `drill` load the dump with one ordinary
# pg_restore, then ALWAYS end the stored access in the target, whatever
# pg_restore returned: every session, remember-me, password-reset, magic-link
# and other sign-in token is marked revoked, every API key is revoked, and
# every pending invitation is expired. Rows are kept; nothing is deleted. Each
# of the three tables (public.tokens, public.api_keys, public.invitations) is
# ended in a transaction of its own. A separate check, on new connections,
# then confirms that none of them is live. Passwords, passkeys, second
# factors, roles and other account data from the backup are NOT changed:
# review them before the site is reopened (docs/backups.md).
#
# Before anything is changed, the dump is listed and the target is connected
# to, and the database the server reports must be the one the URL names. If
# any of that fails, nothing was restored or ended. From the moment the load
# starts until the check passes, the database must not be served: the loaded
# tables hold the backup's stored access until the cleanup ends it. Restore into
# a new database that no Kiln server can reach, and point Kiln at it only
# once this script has succeeded; for a restore in place, stop every Kiln
# server and worker first.
#
# `end-access` runs the same cleanup and check on its own: for a restore made
# another way (a snapshot, a plain pg_restore, an older copy of this script)
# or one that was interrupted. It ends ALL current access, including any
# issued since the restore, and asks for the exact phrase
# `END ALL ACCESS IN <database>` on stdin. It refuses while a pg_restore is
# connected to the database. It checks access, not whether the data is
# complete.
#
# Success is exit 0 AND this exact line on stdout, printed only once the
# check has passed (and, for `drill`, its sanity checks):
#   KILN_RESTORE_ACCESS_STATUS=ended-and-checked
# Exit codes:
#   0  restored (or, for `end-access`, ended); old access ended and checked
#   1  refused, or interrupted by a signal, before any change: nothing was
#      restored or ended
#   2  old access ended and checked, but the restore reported errors (or a
#      drill sanity check failed): do not serve the database
#   3  old access MAY STILL WORK: the cleanup or its check failed or did not
#      run. Do not serve the database; run `end-access`
#   4  old access ended and checked, but the status line could not be written
#   128+N  interrupted by signal N after the load (or, for `end-access`, the
#      cleanup) had started, and the cleanup and its check still ran and
#      passed. For `db` and `drill` the restore is incomplete. When they did
#      not pass, the exit is 3 instead
# Status messages are best-effort: closed or broken output never stops the
# cleanup or the check. No line of pg_restore's or psql's error output is
# printed, only how many there were, since an error can quote a row of the
# dump.

# A closed stdout or stderr is reopened on /dev/null before anything else, so
# no file or connection this script opens later can land on descriptor 1 or
# 2 and receive output meant for the terminal. A descriptor is open when it
# can be duplicated: `3>&1` fails on a closed one (`>&1` onto itself does
# not). A stdout that was closed means the final status line cannot be
# delivered (exit 4).
STDOUT_LOST=0
if ! { : 3>&1; } 2>/dev/null; then
  exec 1>/dev/null
  STDOUT_LOST=1
fi
# Not `2>/dev/null` here: that would open descriptor 2 before the probe ran.
# A failed probe's own message goes to the closed descriptor, so nowhere.
if ! { : 3>&2; }; then exec 2>/dev/null; fi

set -euo pipefail
# An exported CDPATH makes `cd dir` print the directory it chose, which
# `$(cd -- … && pwd -P)` would then capture as part of the path.
unset CDPATH

# none → pending (the load may have brought old access back) → ended | unsafe
ACCESS_STATE=none
SIGNALED=""
LOAD_RC=0
ACCESS_OK=0

trap 'on_exit' EXIT

# Status output. The shell itself never writes to stdout or stderr: every
# message is printed by a subshell, and a write that fails (a closed
# terminal, `| head -1`, a reader that went away) ends only that subshell.
# bash 3.2 can otherwise keep the text of a failed write buffered and add it
# to the next command substitution or pipe it starts, which here could be a
# check's captured result.
say() { (printf '%s\n' "$@" 2>/dev/null) || true; }
warn() { (printf '%s\n' "$@" 1>&2 2>/dev/null) || true; }
say_both() {
  say "$@"
  warn "$@"
}

die() {
  warn "error: $*"
  exit 1
}

require() {
  [ -n "${!1:-}" ] || die "$1 is required"
}

# What a refusal before any change says: set per command.
NOTHING_CHANGED="nothing was restored or ended"

# Every catchable signal that would end the script is trapped from the start
# of `db`, `drill` and `end-access`, so its exit code always says what is
# true:
#   * before anything changed: exit 1;
#   * once the load or the cleanup has started: the signal is recorded, the
#     running tool is waited for, and the cleanup and its check still run.
#     A second signal can still interrupt the tool doing the cleanup; the
#     exit code then says access may still work (3);
#   * once the check has passed: exit 128+N.
on_signal() {
  case "$ACCESS_STATE" in
    pending) [ -n "$SIGNALED" ] || SIGNALED="$1" ;;
    ended)
      say_both "" "Interrupted (signal $1) after old access was ended and checked."
      exit $((128 + $1))
      ;;
    unsafe) exit 3 ;;
    *)
      warn "error: interrupted (signal $1) — ${NOTHING_CHANGED}"
      exit 1
      ;;
  esac
}

trap_signals() {
  local name
  for name in HUP INT QUIT PIPE ALRM TERM USR1 USR2 XCPU XFSZ VTALRM PROF; do
    # shellcheck disable=SC2064 # the number is meant to be fixed now
    trap "on_signal $(kill -l "$name")" "$name"
  done
}

begin_pending() {
  ACCESS_STATE=pending
  say_both "" \
    "################################################################" \
    "# DO NOT SERVE THIS DATABASE. Wait for this script to finish and" \
    "# report that its access check passed." \
    "################################################################"
}

on_exit() {
  local rc=$?
  cleanup_tmp
  if [ "$ACCESS_STATE" = pending ]; then
    ACCESS_STATE=unsafe
    access_may_still_work
    rc=3
  fi
  exit "$rc"
}

access_may_still_work() {
  say_both "" \
    "################################################################" \
    "# OLD ACCESS MAY STILL WORK. DO NOT SERVE THIS DATABASE." \
    "# Stored sessions, sign-in links, API keys or invitations from the" \
    "# backup (or from before the restore) may still be usable. Keep" \
    "# every Kiln server stopped, make sure no pg_restore is still" \
    "# running, then run: $0 end-access" \
    "################################################################"
}

# Keep the database password out of pg_dump/pg_restore/psql's argv (#2726) and
# give libpq a URI it reads as one (#2719), as KilnCMS.Backups.PgUrl.split/1
# does for the app. Keep the copies of pg_conn_decode and pg_conn_split in
# scripts/backup.sh, scripts/restore.sh and scripts/staging.sh identical (a
# test compares them): each script must run alone, so none of them sources a
# shared file.
#
# $1 = percent-encoded text. Sets PG_CONN_DECODED: each valid `%HH` but `%00`
# decoded, anything else, `+` included, as written.
pg_conn_decode() {
  local s="$1" out="" hh
  # `printf -v … %b`, never `$(printf …)`: a substitution drops trailing
  # newlines. Literal backslashes are doubled first so `%b` reads only the
  # `\xHH` escapes made here (a bare `\c` would cut the text short).
  s="${s//\\/\\\\}"
  while :; do
    case "$s" in
      *%*) ;;
      *) break ;;
    esac
    out+="${s%%\%*}"
    s="${s#*\%}"
    hh="${s:0:2}"
    case "$hh" in
      00) out+="%" ;;
      [0123456789ABCDEFabcdef][0123456789ABCDEFabcdef])
        out+="\\x${hh}"
        s="${s:2}"
        ;;
      *) out+="%" ;;
    esac
  done
  out+="$s"
  # Not with an empty argument: bash 3.2 then assigns the output of the
  # previous `printf -v` instead of "".
  PG_CONN_DECODED=""
  if [ -n "$out" ]; then printf -v PG_CONN_DECODED '%b' "$out"; fi
}

# $1 = a DATABASE_URL. Sets PG_CONN_URL (what goes in argv), PG_CONN_PASSWORD
# and PG_CONN_HAS_PASSWORD (1 when PG_CONN_PASSWORD is to be exported as
# PGPASSWORD, in a subshell around the one command that needs it),
# PG_CONN_DISPLAY_URL and PG_CONN_ERROR:
#   - `ecto://` (any case) becomes `postgres://`, and a `postgres://` or
#     `postgresql://` scheme is lower-cased (libpq reads only those as URIs);
#   - Ecto's own query parameters are translated for libpq (#2833), keys and
#     values compared percent-decoded: `ssl=false` becomes `sslmode=disable`,
#     `pool_size`, `timeout` and `idle_interval` are dropped (and a `?` left
#     with nothing after it); everything else is kept as written;
#   - the userinfo password and every query `password` parameter (the key is
#     decoded first, as libpq does: `pass%77ord=` is one) are removed and
#     decoded. The query one wins, as in libpq. The userinfo ends where libpq
#     ends it (fe-connect.c): at the first `@` before the first `/`, so a `?`
#     or `#` before that `@` is part of the password; the password runs from
#     the first `:` in it;
#   - with no non-empty password and nothing to translate the URL is left as
#     written, so an inherited PGPASSWORD or ~/.pgpass still applies.
# PG_CONN_DISPLAY_URL is the URL without its password but with the query NOT
# translated: the one to print, or to hand the app as its DATABASE_URL (Ecto
# reads `ssl=false` and `pool_size` itself).
# A string that is not a postgres:// or postgresql:// URI is refused (#2831)
# when it holds a `password=` or `sslpassword=` keyword (at the start, or
# after whitespace or a closing quote, in any case: libpq refuses another
# case by name, but only once the value is already in argv; keywords cannot
# be quoted, and a match inside a quoted value only refuses more) or
# `://`: PG_CONN_ERROR says why, PG_CONN_URL is empty, and the caller dies
# with it. A passwordless `key=value` conninfo or a bare database name is
# left unchanged.
# A URI whose query carries `sslpassword` (the key decoded as libpq decodes
# it, in any case) is refused the same way (#3049): libpq has no environment
# variable for a client key's passphrase, so it cannot be moved out of argv
# like the password. So is a query key that is another spelling of
# `password` (`PASSWORD=`, `Password=`): libpq doesn't read it, so it can't
# be moved, and left alone its value would sit in argv.
pg_conn_split() {
  local url="$1" rest userinfo="" has_userinfo=0 host user="" pw="" has_pw=0
  local query="" has_query=0 q seg key val kept="" sep="" shown="" ssep=""
  local qpw="" has_qpw=0 has_sslpw=0 has_pwcase=0
  # In a variable: bash 3.2 reads a quoted right-hand side of `=~` literally.
  # Bracketed letters, not nocasematch: the match is case-insensitive
  # without changing the caller's shell options.
  local secret_kw="(^|[[:space:]'])([Ss][Ss][Ll])?[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd][[:space:]]*="
  PG_CONN_URL="$url"
  PG_CONN_DISPLAY_URL="$url"
  PG_CONN_PASSWORD=""
  PG_CONN_HAS_PASSWORD=0
  PG_CONN_ERROR=""

  case "$url" in
    [Ee][Cc][Tt][Oo]://*) url="postgres://${url:7}" ;;
    [Pp][Oo][Ss][Tt][Gg][Rr][Ee][Ss]://*) url="postgres://${url:11}" ;;
    [Pp][Oo][Ss][Tt][Gg][Rr][Ee][Ss][Qq][Ll]://*) url="postgresql://${url:13}" ;;
  esac
  PG_CONN_URL="$url"
  PG_CONN_DISPLAY_URL="$url"
  case "$url" in
    postgres://* | postgresql://*) ;;
    *)
      if [[ "$url" == *://* || "$url" =~ $secret_kw ]]; then
        PG_CONN_URL=""
        PG_CONN_DISPLAY_URL=""
        PG_CONN_ERROR="is not a postgres:// URL and holds a password or another URL, which would sit in the command line of pg_dump, pg_restore and psql for every process on the host to read. Write it as a postgres:// URL, password included (postgres:///database?host=/socket/dir for a Unix socket), or put the password in PGPASSWORD or ~/.pgpass."
      fi
      return 0
      ;;
  esac

  rest="${url#*://}"
  userinfo="${rest%%[@/]*}"
  host="$rest"
  if [ "${rest:${#userinfo}:1}" = "@" ]; then
    has_userinfo=1
    host="${rest:$((${#userinfo} + 1))}"
    user="$userinfo"
    case "$userinfo" in
      *:*)
        user="${userinfo%%:*}"
        pw="${userinfo#*:}"
        has_pw=1
        ;;
    esac
  fi

  # From here `host` is the hosts and the path, up to the query.
  case "$host" in
    *\?*)
      query="${host#*\?}"
      host="${host%%\?*}"
      has_query=1
      ;;
  esac
  if [ "$has_query" = 1 ]; then
    q="$query"
    while :; do
      seg="${q%%&*}"
      key=""
      val=""
      case "$seg" in
        *=*)
          pg_conn_decode "${seg%%=*}"
          key="$PG_CONN_DECODED"
          pg_conn_decode "${seg#*=}"
          val="$PG_CONN_DECODED"
          ;;
      esac
      case "$key" in
        [Ss][Ss][Ll][Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]) has_sslpw=1 ;;
        password)
          qpw="${seg#*=}"
          has_qpw=1
          ;;
        [Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]) has_pwcase=1 ;;
        *)
          shown="${shown}${ssep}${seg}"
          ssep="&"
          case "$key" in
            pool_size | timeout | idle_interval) ;;
            ssl)
              if [ "$val" = "false" ]; then
                kept="${kept}${sep}sslmode=disable"
              else
                kept="${kept}${sep}${seg}"
              fi
              sep="&"
              ;;
            *)
              kept="${kept}${sep}${seg}"
              sep="&"
              ;;
          esac
          ;;
      esac
      [ "$seg" = "$q" ] && break
      q="${q#*&}"
    done
  fi
  if [ "$has_sslpw" = 1 ]; then
    PG_CONN_URL=""
    PG_CONN_DISPLAY_URL=""
    PG_CONN_ERROR="carries sslpassword, the passphrase of an encrypted client key, which would sit in the command line of pg_dump, pg_restore and psql for every process on the host to read (libpq has no environment variable for it). Use a client key file that is not encrypted, readable only by its owner (chmod 0600), or decrypt the one you have (openssl pkey -in client.key -out client.key.plain), and drop sslpassword from the URL."
    return 0
  fi
  if [ "$has_pwcase" = 1 ]; then
    PG_CONN_URL=""
    PG_CONN_DISPLAY_URL=""
    PG_CONN_ERROR="carries PASSWORD (or another spelling of password) in its query, which libpq does not read and which would sit in the tools' command line; write it as lower-case password, which Kiln moves out of the command line, or drop it."
    return 0
  fi

  if [ "$has_qpw" = 0 ] && { [ "$has_pw" = 0 ] || [ -z "$pw" ]; }; then
    # No password to move: only a translated query changes the URL, and the
    # userinfo stays as written.
    if [ "$has_query" = 1 ] && [ "$kept" != "$query" ]; then
      PG_CONN_URL="${url%%://*}://"
      [ "$has_userinfo" = 1 ] && PG_CONN_URL+="${userinfo}@"
      PG_CONN_URL+="${host}"
      [ -n "$kept" ] && PG_CONN_URL+="?${kept}"
    fi
    return 0
  fi
  [ "$has_qpw" = 1 ] && pw="$qpw"

  PG_CONN_URL="${url%%://*}://"
  [ "$has_userinfo" = 1 ] && PG_CONN_URL+="${user}@"
  PG_CONN_URL+="${host}"
  PG_CONN_DISPLAY_URL="$PG_CONN_URL"
  [ -n "$kept" ] && PG_CONN_URL+="?${kept}"
  [ -n "$shown" ] && PG_CONN_DISPLAY_URL+="?${shown}"

  pg_conn_decode "$pw"
  PG_CONN_PASSWORD="$PG_CONN_DECODED"
  [ -n "$PG_CONN_PASSWORD" ] && PG_CONN_HAS_PASSWORD=1
  return 0
}

# $1 = RESTORE_DATABASE_URL. Sets TARGET_DB to the database libpq will
# connect to, decoded, or dies when that cannot be told from the string alone:
#   * a postgres:// URL: the path, or a `dbname` query parameter (both must
#     agree when both are given);
#   * a key=value string: its one unquoted `dbname=` value;
#   * a bare database name: itself.
# The preflight then compares it with what the server reports.
target_db_name() {
  local url="$1" rest host path="" query="" q seg key qdb="" nq=0
  local kv_db="(^|[[:space:]])dbname[[:space:]]*=[[:space:]]*([^[:space:]']+)([[:space:]]|$)"
  TARGET_DB=""
  case "$url" in
    [Pp][Oo][Ss][Tt][Gg][Rr][Ee][Ss]://* | [Pp][Oo][Ss][Tt][Gg][Rr][Ee][Ss][Qq][Ll]://* | [Ee][Cc][Tt][Oo]://*)
      rest="${url#*://}"
      host="${rest%%[@/]*}"
      if [ "${rest:${#host}:1}" = "@" ]; then rest="${rest:$((${#host} + 1))}"; fi
      case "$rest" in
        *\?*)
          query="${rest#*\?}"
          rest="${rest%%\?*}"
          ;;
      esac
      case "$rest" in
        */*) path="${rest#*/}" ;;
      esac
      pg_conn_decode "$path"
      path="$PG_CONN_DECODED"
      if [ -n "$query" ]; then
        q="$query"
        while :; do
          seg="${q%%&*}"
          case "$seg" in
            *=*)
              pg_conn_decode "${seg%%=*}"
              key="$PG_CONN_DECODED"
              if [ "$key" = dbname ]; then
                pg_conn_decode "${seg#*=}"
                qdb="$PG_CONN_DECODED"
                nq=$((nq + 1))
              fi
              ;;
          esac
          [ "$seg" = "$q" ] && break
          q="${q#*&}"
        done
      fi
      [ "$nq" -le 1 ] || die "RESTORE_DATABASE_URL names its database more than once — nothing was restored or ended"
      if [ "$nq" = 1 ]; then
        [ -z "$path" ] || [ "$path" = "$qdb" ] ||
          die "RESTORE_DATABASE_URL names two databases ('${path}' and dbname='${qdb}') — nothing was restored or ended"
        TARGET_DB="$qdb"
      else
        TARGET_DB="$path"
      fi
      ;;
    *=*)
      if [[ "$url" =~ $kv_db ]]; then TARGET_DB="${BASH_REMATCH[2]}"; fi
      case "${url#*dbname}" in
        *dbname*) TARGET_DB="" ;;
      esac
      ;;
    *)
      case "$url" in
        *[[:space:]]*) ;;
        *) TARGET_DB="$url" ;;
      esac
      ;;
  esac
  case "$TARGET_DB" in
    "" | *=* | *://* | *[[:cntrl:]]*)
      die "cannot tell which database RESTORE_DATABASE_URL names: give it as postgres://host/<database> (or with one unquoted dbname=<database>) — nothing was restored or ended"
      ;;
  esac
}

# Runs a client tool against the target: the password reaches it through
# PGPASSWORD only, in this subshell (#2726), and once loading has started a
# hangup (a closed terminal) no longer stops it half way. The tool still gets
# the default action for every other signal.
pg_tool() {
  (
    # shellcheck disable=SC2030,SC2031 # PGPASSWORD is meant for this subshell only
    if [ "$PG_CONN_HAS_PASSWORD" = 1 ]; then export PGPASSWORD="$PG_CONN_PASSWORD"; fi
    if [ "$ACCESS_STATE" = pending ]; then trap '' HUP; fi
    exec "$@"
  )
}

# Reads a tool's error output and prints none of it: a server's error can
# quote a row of the dump, and a value with a newline in it can make any
# later line look like a message of its own, so no line can be trusted to be
# free of row data. Only how many lines there were is printed. It never stops
# reading, so a tool writing errors is never blocked or killed because
# output was lost.
sanitize_errors() {
  trap '' PIPE HUP INT TERM QUIT USR1 USR2 ALRM XCPU XFSZ VTALRM PROF
  local line n=0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
  done
  if [ "$n" -gt 0 ]; then
    printf '%s\n' "    (${n} lines of error output not shown: they can quote rows of the dump)" \
      1>&2 2>/dev/null || true
  fi
}

psql_args() {
  PSQL=(psql -X --no-password -q -At -v ON_ERROR_STOP=1 --dbname="$PG_CONN_URL")
}

# $1 = SQL. Runs it on a new connection; output discarded, errors sanitized.
run_sql() {
  local rc=0
  pg_tool "${PSQL[@]}" -c "$1" 2>&1 >/dev/null | sanitize_errors || rc=${PIPESTATUS[0]}
  return "$rc"
}

# $1 = SQL. Runs it on a new connection and prints what it returns; call it
# only inside $(…). Errors go to stderr, sanitized, never into the result.
query_sql() {
  local rc
  {
    pg_tool "${PSQL[@]}" -c "$1" 2>&1 1>&5 | sanitize_errors
    rc=${PIPESTATUS[0]}
  } 5>&1
  return "$rc"
}

# The SQL that ends stored access and checks it. Fixed text: nothing from the
# database or the environment is ever put into it. Each table is ended in its
# own READ COMMITTED transaction, so a failure on one cannot undo another,
# and its lock is a statement of its own, so the UPDATE's snapshot is taken
# after the lock is granted and sees every row committed while it waited.
# Times are UTC, as Kiln stores them.
SQL_SESSION="SET search_path = pg_catalog, pg_temp; SET row_security = off; SET statement_timeout = 0;"
SQL_BEGIN="BEGIN ISOLATION LEVEL READ COMMITTED READ WRITE; SET LOCAL search_path = pg_catalog, pg_temp; SET LOCAL lock_timeout = '60s'; SET LOCAL statement_timeout = 0; SET LOCAL idle_in_transaction_session_timeout = 0; SET LOCAL row_security = off;"
SQL_NOW="(pg_catalog.statement_timestamp() AT TIME ZONE 'utc')"
SQL_TOKENS_LIVE="purpose IS NULL OR purpose NOT IN ('revocation', 'pending_sign_in')"
SQL_KEYS_LIVE="revoked_at IS NULL"
SQL_INVITES_LIVE="expires_at > ${SQL_NOW} - interval '1 hour'"
SQL_END_TOKENS="${SQL_BEGIN} LOCK TABLE public.tokens IN SHARE ROW EXCLUSIVE MODE; UPDATE public.tokens SET purpose = 'revocation' WHERE ${SQL_TOKENS_LIVE}; COMMIT;"
SQL_END_KEYS="${SQL_BEGIN} LOCK TABLE public.api_keys IN SHARE ROW EXCLUSIVE MODE; UPDATE public.api_keys SET revoked_at = ${SQL_NOW} WHERE ${SQL_KEYS_LIVE}; COMMIT;"
SQL_END_INVITES="${SQL_BEGIN} LOCK TABLE public.invitations IN SHARE ROW EXCLUSIVE MODE; UPDATE public.invitations SET expires_at = ${SQL_NOW} - interval '1 day' WHERE ${SQL_INVITES_LIVE}; COMMIT;"

# $1 = variable to set, $2 = table. The table's relkind (cast to text: it is
# a "char"), or `-` when there is none.
sql_relkind() {
  printf -v "$1" '%s' "coalesce((SELECT c.relkind::text FROM pg_catalog.pg_class c WHERE c.oid = pg_catalog.to_regclass('public.$2')), '-')"
}

# $1 = variable to set, $2 = table, $3 = column, $4 = the types it may have.
sql_column() {
  printf -v "$1" '%s' "coalesce((SELECT CASE WHEN a.atttypid IN ($4) THEN 'ok' ELSE 'bad' END FROM pg_catalog.pg_attribute a WHERE a.attrelid = pg_catalog.to_regclass('public.$2') AND a.attname = '$3' AND a.attnum > 0 AND NOT a.attisdropped), '-')"
}

SQL_TEXT_TYPES="'pg_catalog.text'::pg_catalog.regtype, 'pg_catalog.varchar'::pg_catalog.regtype"
SQL_TS_TYPE="'pg_catalog.timestamp'::pg_catalog.regtype"
sql_relkind SQL_K_TOKENS tokens
sql_relkind SQL_K_KEYS api_keys
sql_relkind SQL_K_INVITES invitations
sql_relkind SQL_K_MIGRATIONS schema_migrations
sql_column SQL_C_TOKENS tokens purpose "$SQL_TEXT_TYPES"
sql_column SQL_C_KEYS api_keys revoked_at "$SQL_TS_TYPE"
sql_column SQL_C_INVITES invitations expires_at "$SQL_TS_TYPE"
SQL_INVENTORY="/* kiln-restore:inventory */ ${SQL_SESSION} SELECT 'tokens=' || ${SQL_K_TOKENS} || ' api_keys=' || ${SQL_K_KEYS} || ' invitations=' || ${SQL_K_INVITES} || ' migrations=' || ${SQL_K_MIGRATIONS} || ' tokens.purpose=' || ${SQL_C_TOKENS} || ' api_keys.revoked_at=' || ${SQL_C_KEYS} || ' invitations.expires_at=' || ${SQL_C_INVITES};"
INVENTORY_RE='^tokens=([a-z-]) api_keys=([a-z-]) invitations=([a-z-]) migrations=([a-z-]) tokens\.purpose=(ok|bad|-) api_keys\.revoked_at=(ok|bad|-) invitations\.expires_at=(ok|bad|-)$'

# Reads the target's three tables on a new connection. Sets HAS_TOKENS,
# HAS_KEYS and HAS_INVITES to `yes` (a table its cleanup can end), `no` (not
# there: nothing stored to end) or `bad` (there, but not in a shape the
# cleanup can safely update), and HAS_MIGRATIONS to yes/no. Returns 1 when
# the tables cannot be read at all.
read_inventory() {
  local out
  HAS_TOKENS=bad
  HAS_KEYS=bad
  HAS_INVITES=bad
  HAS_MIGRATIONS=no
  if ! out="$(query_sql "$SQL_INVENTORY")"; then return 1; fi
  [[ "$out" =~ $INVENTORY_RE ]] || return 1
  local k_tokens="${BASH_REMATCH[1]}" k_keys="${BASH_REMATCH[2]}"
  local k_invites="${BASH_REMATCH[3]}" k_migrations="${BASH_REMATCH[4]}"
  local c_tokens="${BASH_REMATCH[5]}" c_keys="${BASH_REMATCH[6]}"
  local c_invites="${BASH_REMATCH[7]}"
  table_state HAS_TOKENS "$k_tokens" "$c_tokens"
  table_state HAS_KEYS "$k_keys" "$c_keys"
  table_state HAS_INVITES "$k_invites" "$c_invites"
  case "$k_migrations" in
    r | p) HAS_MIGRATIONS=yes ;;
  esac
  return 0
}

# $1 = variable to set, $2 = relkind (`-` when missing), $3 = the cleanup
# column's state.
table_state() {
  case "$2:$3" in
    -:*) printf -v "$1" '%s' no ;;
    r:ok | p:ok) printf -v "$1" '%s' yes ;;
    *) printf -v "$1" '%s' bad ;;
  esac
}

# Ends stored access in every table that can safely be updated, each in its
# own transaction, and tries all three even when one fails. Returns 0 only if
# every table Kiln needs was there in a usable shape and every update
# committed.
end_access() {
  local ok=0
  if ! read_inventory; then
    warn "error: could not read the target's tokens, api_keys and invitations tables"
    return 1
  fi
  end_table tokens "$HAS_TOKENS" "$SQL_END_TOKENS" || ok=1
  end_table api_keys "$HAS_KEYS" "$SQL_END_KEYS" || ok=1
  end_table invitations "$HAS_INVITES" "$SQL_END_INVITES" || ok=1
  if [ "$HAS_TOKENS" = no ]; then
    warn "error: public.tokens is missing: this does not look like a Kiln database"
    ok=1
  fi
  return "$ok"
}

# $1 = table, $2 = its state, $3 = its SQL.
end_table() {
  case "$2" in
    yes)
      if run_sql "$3"; then
        say "    ended: public.$1"
        return 0
      fi
      warn "error: could not end the access stored in public.$1"
      return 1
      ;;
    no)
      say "    absent: public.$1 (nothing stored to end)"
      return 0
      ;;
    *)
      warn "error: public.$1 is not a table this script can safely update"
      return 1
      ;;
  esac
}

# The separate check, on new connections: every table Kiln needs is there,
# its migration is recorded, and nothing in them is live. Prints the counts
# (never a row) and returns 0 only on the exact expected result.
check_access() {
  local sql out expected
  if ! read_inventory; then
    warn "error: the access check could not read the target's tables"
    return 1
  fi
  if [ "$HAS_TOKENS" != yes ] || [ "$HAS_MIGRATIONS" != yes ] ||
    [ "$HAS_KEYS" = bad ] || [ "$HAS_INVITES" = bad ]; then
    warn "error: the access check found tables missing or in an unexpected shape"
    return 1
  fi
  sql="/* kiln-restore:check */ ${SQL_SESSION} SELECT 'tokens=' || (SELECT pg_catalog.count(*) FROM public.tokens WHERE ${SQL_TOKENS_LIVE})::text"
  expected="tokens=0"
  if [ "$HAS_KEYS" = yes ]; then
    sql+=" || ' api_keys=' || (SELECT pg_catalog.count(*) FROM public.api_keys WHERE ${SQL_KEYS_LIVE})::text"
    expected+=" api_keys=0"
  else
    sql+=" || ' api_keys=absent'"
    expected+=" api_keys=absent"
  fi
  if [ "$HAS_INVITES" = yes ]; then
    sql+=" || ' invitations=' || (SELECT pg_catalog.count(*) FROM public.invitations WHERE ${SQL_INVITES_LIVE})::text"
    expected+=" invitations=0"
  else
    sql+=" || ' invitations=absent'"
    expected+=" invitations=absent"
  fi
  sql+=" || ' migration=' || (SELECT pg_catalog.count(*) FROM public.schema_migrations WHERE version = 20260621222514)::text;"
  expected+=" migration=1"
  if ! out="$(query_sql "$sql")"; then
    warn "error: the access check could not run"
    return 1
  fi
  if [ "$out" != "$expected" ]; then
    case "$out" in
      "tokens="*) warn "error: the access check found live access: ${out}" ;;
      *) warn "error: the access check returned an unexpected result" ;;
    esac
    return 1
  fi
  say "    checked: ${out}"
  return 0
}

# Ends access, then checks it on new connections. Sets ACCESS_OK=1 only when
# both succeeded.
end_and_check_access() {
  local ended=0
  ACCESS_OK=0
  say "==> Ending stored access (sessions, sign-in links, API keys, invitations)"
  end_access || ended=1
  say "==> Checking that none is left"
  if check_access && [ "$ended" = 0 ]; then ACCESS_OK=1; fi
}

# Prints the success line, or exits 4 when it cannot be written: automation
# that sees exit 0 must also be able to see the line.
print_access_status() {
  if [ "$STDOUT_LOST" = 0 ] &&
    (printf '%s\n' "KILN_RESTORE_ACCESS_STATUS=ended-and-checked" 2>/dev/null); then
    return 0
  fi
  warn "error: old access was ended and checked, but this script's status line could not be written"
  exit 4
}

# Sets the final state after a restore's cleanup and check, and exits on
# every outcome but success. "May still work" (3) takes priority over all.
finish_restore() {
  if [ "$ACCESS_OK" != 1 ]; then
    ACCESS_STATE=unsafe
    access_may_still_work
    exit 3
  fi
  ACCESS_STATE=ended
  if [ -n "$SIGNALED" ]; then
    say_both "" "Interrupted (signal ${SIGNALED}). Old access was ended and checked, but the" \
      "restore is incomplete. Do not serve this database: restore again into a new one."
    exit $((128 + SIGNALED))
  fi
  if [ "$LOAD_RC" != 0 ]; then
    say_both "" "pg_restore reported errors (exit ${LOAD_RC}). Old access was ended and checked," \
      "but data may be missing. Do not serve this database; restore again into a new," \
      "empty database. The errors are not shown (see docs/backups.md, exit codes)."
    exit 2
  fi
}

# Everything that can be checked before the target changes: the URL, the
# database it names, the dump's table of contents, and a connection that
# reaches exactly that database. A failure here has changed nothing.
preflight_connect() {
  local got
  if ! got="$(query_sql "SELECT pg_catalog.current_database()")"; then
    die "could not connect to ${PG_CONN_DISPLAY_URL:-the target} with --no-password: put the password in RESTORE_DATABASE_URL, PGPASSWORD or ~/.pgpass — nothing was restored or ended"
  fi
  [ "$got" = "$TARGET_DB" ] ||
    die "RESTORE_DATABASE_URL names '${TARGET_DB}' but the server connected to another database — nothing was restored or ended"
}

preflight_dump() {
  local rc=0
  pg_restore --list "$1" 2>&1 >/dev/null | sanitize_errors || rc=${PIPESTATUS[0]}
  [ "$rc" = 0 ] || die "pg_restore cannot read $(basename -- "$1") — nothing was restored or ended"
}

confirm() {
  local reply=""
  if [ "${RESTORE_CONFIRM:-}" != "yes" ]; then
    warn "About to RESTORE OVER database '${TARGET_DB}' — existing objects will be dropped." \
      "Every session, sign-in link, API key and invitation in it will then be ended, even if" \
      "the restore reports errors. Stop every Kiln server and worker using it first."
    warn "Type the database name to continue: "
    read -r reply || true
    [ "$reply" = "$TARGET_DB" ] || die "confirmation did not match — nothing was restored or ended"
  fi
}

# $1 = dump file. The load, then the cleanup and the check, whatever the load
# returned. createdb is best-effort (target may exist / role may lack
# CREATEDB); the connection check after it is what must pass.
do_restore() {
  local dump="$1"
  createdb --no-password "$TARGET_DB" 2>/dev/null || say "    (createdb skipped — assuming ${TARGET_DB} exists)"
  preflight_connect

  begin_pending
  say "==> pg_restore $(basename "$dump") → ${TARGET_DB}"
  # --clean --if-exists: idempotent over a previous restore. --no-owner /
  # --no-privileges mirrors how the dump was taken.
  LOAD_RC=0
  pg_tool pg_restore --no-owner --no-privileges --clean --if-exists --no-password \
    --dbname="$PG_CONN_URL" "$dump" 2>&1 >/dev/null | sanitize_errors || LOAD_RC=${PIPESTATUS[0]}
  if [ "$LOAD_RC" = 0 ]; then say "    done."; fi
  end_and_check_access
}

# Common to db, drill and end-access: the URL, split and named.
setup_target() {
  trap_signals
  require RESTORE_DATABASE_URL
  pg_conn_split "$RESTORE_DATABASE_URL"
  [ -z "$PG_CONN_ERROR" ] || die "RESTORE_DATABASE_URL $PG_CONN_ERROR"
  target_db_name "$RESTORE_DATABASE_URL"
  psql_args
}

cmd_db() {
  setup_target
  local dump="${1:-}"
  [ -n "$dump" ] || die "usage: $0 db <dump-file>"
  [ -f "$dump" ] || die "no such file: $dump"
  verify_dump "$dump"
  preflight_dump "$dump"
  confirm
  do_restore "$dump"
  finish_restore
  say "" \
    "==> Restore complete, and the stored access it brought back has been ended." \
    "    Before serving from this database:" \
    "    * review the accounts it restored: passwords, passkeys, second factors," \
    "      roles and memberships came back from the backup unchanged" \
    "    * boot with the SAME SECRET_KEY_BASE the backup was taken under —" \
    "      database-stored keys (e.g. the DKIM private key) are encrypted with a" \
    "      key derived from it and are unrecoverable under a new one" \
    "    * run migrations if the code is newer than the dump (bin/migrate)" \
    "    * restore/point media storage (restore.sh media, or the S3 bucket)" \
    "    * issue new API keys and resend invitations where they are still wanted" \
    "    See docs/backups.md → \"Restore runbook\"."
  print_access_status
}

# Ends the stored access in the target without restoring anything: for a
# restore made another way, or one that stopped before its check passed.
cmd_end_access() {
  NOTHING_CHANGED="nothing was ended"
  setup_target
  local got active counts reply="" phrase
  if ! got="$(query_sql "SELECT pg_catalog.current_database()")"; then
    die "could not connect to ${PG_CONN_DISPLAY_URL:-the target} with --no-password: put the password in RESTORE_DATABASE_URL, PGPASSWORD or ~/.pgpass — nothing was ended"
  fi
  [ "$got" = "$TARGET_DB" ] ||
    die "RESTORE_DATABASE_URL names '${TARGET_DB}' but the server connected to another database — nothing was ended"
  if ! active="$(query_sql "SELECT pg_catalog.count(*) FROM pg_catalog.pg_stat_activity WHERE datname = pg_catalog.current_database() AND application_name = 'pg_restore' AND pid <> pg_catalog.pg_backend_pid()")"; then
    die "could not list the sessions connected to ${TARGET_DB} — nothing was ended"
  fi
  [ "$active" = 0 ] ||
    die "a pg_restore is still connected to ${TARGET_DB}: wait for it to finish (or stop it) first — nothing was ended"
  if read_inventory; then
    counts="tables: tokens=${HAS_TOKENS} api_keys=${HAS_KEYS} invitations=${HAS_INVITES}"
  else
    counts="the tables could not be read"
  fi
  phrase="END ALL ACCESS IN ${TARGET_DB}"
  warn "This ends ALL stored access in database '${TARGET_DB}' (${counts}):" \
    "every session, sign-in link and remember-me token, every API key and every" \
    "pending invitation, including any issued since it was restored. Passwords," \
    "passkeys and roles are not changed. Stop every Kiln server using it first," \
    "and check that no pg_restore is still running (this script can't see them all)." \
    "Type ${phrase} to continue: "
  read -r reply || true
  [ "$reply" = "$phrase" ] || die "confirmation did not match — nothing was ended"

  ACCESS_STATE=pending
  end_and_check_access
  if [ "$ACCESS_OK" != 1 ]; then
    ACCESS_STATE=unsafe
    access_may_still_work
    exit 3
  fi
  ACCESS_STATE=ended
  if [ -n "$SIGNALED" ]; then
    say_both "" "Interrupted (signal ${SIGNALED}). Old access was ended and checked."
    exit $((128 + SIGNALED))
  fi
  say "" "==> Old access ended and checked. This checks access only, not whether the" \
    "    data is complete; review the accounts before reopening (docs/backups.md)."
  print_access_status
}

# $1 = the sidecar expected, $2 = "media" (the default) or "db".
warn_no_checksum() {
  local what="media backup" files="archive(s)" are="are"
  if [ "${2:-media}" = db ]; then
    what="database dump"
    files="dump"
    are="is"
  fi
  warn "################################################################" \
    "# WARNING: no checksum found for this ${what}." \
    "# Expected ${1} next to the ${files}." \
    "# The ${files} ${are} NOT verified against corruption or tampering." \
    "################################################################"
}

db_name_re='^kiln-db-([0-9]{8}-[0-9]{6})\.dump$'

# Verify dump $1 against its sidecar kiln-db-<stamp>.sha256 in the same
# directory (#2877), as `media` verifies its parts: the sidecar must be well
# formed, list exactly this dump and nothing else, and match its bytes. Any
# failure dies before the caller touches a database. A dump with no sidecar,
# or not named kiln-db-<stamp>.dump (so there is no stamp to find one by),
# warns, or dies under RESTORE_REQUIRE_CHECKSUM=1.
#
# A symlink given as the dump is not resolved: the sidecar is looked for next
# to the link, under the link's name, so a link to a Kiln dump under another
# name has no stamp and takes the no-checksum path (warn, or refuse under
# RESTORE_REQUIRE_CHECKSUM=1), as any dump not named kiln-db-<stamp>.dump does.
verify_dump() {
  local dir base sidecar="" listed
  dir="$(cd -- "$(dirname -- "$1")" && pwd -P)"
  base="$(basename -- "$1")"
  if [[ "$base" =~ $db_name_re ]]; then
    sidecar="kiln-db-${BASH_REMATCH[1]}.sha256"
  fi
  if [ -n "$sidecar" ] && { [ -e "${dir}/${sidecar}" ] || [ -L "${dir}/${sidecar}" ]; }; then
    say "==> Verifying checksum from ${sidecar}"
    sidecar_well_formed "${dir}/${sidecar}" ||
      die "${sidecar} has a missing or malformed checksum line — nothing was restored"
    listed="$(sed -E 's/^[0-9a-fA-F]+ [ *]//' "${dir}/${sidecar}")"
    [ "$listed" = "$base" ] ||
      die "${sidecar} does not list exactly ${base} — nothing was restored"
    sha_check "$dir" "$sidecar" ||
      die "checksum verification FAILED for ${base} — nothing was restored"
  else
    warn_no_checksum "${sidecar:-a kiln-db-<stamp>.sha256 sidecar}" db
    if [ "${RESTORE_REQUIRE_CHECKSUM:-}" = "1" ]; then
      die "RESTORE_REQUIRE_CHECKSUM=1 and no checksum was found — nothing was restored"
    fi
  fi
}

# Scratch files for the pre-extraction listings; removed on exit.
LIST_TMP=""
cleanup_tmp() {
  [ -z "$LIST_TMP" ] || rm -f -- "$LIST_TMP" "${LIST_TMP}.v"
}

# Print one line per member of archive $1 that is unsafe to extract: an
# absolute path, a ".." path component, or a symlink/hardlink whose target is
# absolute or has a ".." component (a link pointing out of the tree, followed
# by a member written "through" it, escapes RESTORE_MEDIA_DIR even though
# every member NAME looks safe). tar strips a leading "/" and refuses ".." in
# names by default (we never pass -P), but the explicit pre-listing makes the
# refusal independent of which tar this is and happens before ANY part is
# touched.
#
# The listing is captured to a file FIRST and its exit status checked: piping
# `tar -t` into grep would discard tar's status, so a truncated or corrupt
# part would pass the pre-check and a partial extract would follow. Returns
# non-zero (printing nothing) when the archive cannot be listed.
#
# Links are read from `tar -tv` output, which both GNU tar and bsdtar print as
#   lrwxrwxrwx … name -> target          (symlink)
#   hrw-r--r-- … name link to target     (hardlink)
# Names are escaped by both tools, so a record is one line. Extracting into a
# staging directory to inspect the result instead would itself write through
# the hostile link, so the listing is the only safe place to check.
unsafe_members() {
  tar -tzf "$1" >"$LIST_TMP" || return 2
  tar -tvzf "$1" >"${LIST_TMP}.v" || return 2
  grep -E '^/|(^|/)\.\.(/|$)' "$LIST_TMP" || true
  unsafe_links "${LIST_TMP}.v"
}

unsafe_links() {
  local line rest piece
  while IFS= read -r line; do
    case "$line" in
      l*" -> "*) rest="${line#*" -> "}" ;;
      h*" link to "*) rest="${line#*" link to "}" ;;
      l* | h*)
        # A link record we cannot take apart is not one we can vouch for.
        echo "$line"
        continue
        ;;
      *) continue ;;
    esac
    # A name or target containing the separator makes the split ambiguous:
    # check every piece, which can only over-report.
    rest="${rest// -> /$'\n'}"
    rest="${rest// link to /$'\n'}"
    while IFS= read -r piece; do
      if [[ "$piece" == /* ]] || [[ "$piece" =~ (^|/)\.\.(/|$) ]]; then
        echo "$line"
        break
      fi
    done <<<"$rest"
  done <"$1"
}

media_name_re='^kiln-media-([0-9]{8}-[0-9]{6})(\.part([0-9]{2,}))?\.tar\.gz$'

# Resolve every operator-supplied argument into MEDIA_DIR_SRC (one directory)
# and MEDIA_NAMES (newline-separated base names). Nothing is globbed or
# word-split here: all expansions are quoted.
collect_media_arg() {
  local arg="$1" d b abs name rest found=0
  if [ -f "$arg" ]; then
    d="$(dirname -- "$arg")"
    b="$(basename -- "$arg")"
    abs="$(cd -- "$d" && pwd -P)"
    add_media_name "$abs" "$b"
    return 0
  fi
  # Not a file: a stamp prefix such as /backups/media/kiln-media-<stamp>.
  d="$(dirname -- "$arg")"
  b="$(basename -- "$arg")"
  [ -d "$d" ] || die "no such file or archive set: $arg"
  abs="$(cd -- "$d" && pwd -P)"
  while IFS= read -r name; do
    case "$name" in
      "$b"*)
        rest="${name#"$b"}"
        if [[ "$rest" =~ ^(\.part[0-9]{2,})?\.tar\.gz$ ]]; then
          add_media_name "$abs" "$name"
          found=1
        fi
        ;;
    esac
  done < <(ls -1 -- "$abs")
  [ "$found" -eq 1 ] || die "no such file or archive set: $arg"
}

add_media_name() {
  if [ -z "$MEDIA_DIR_SRC" ]; then
    MEDIA_DIR_SRC="$1"
  elif [ "$MEDIA_DIR_SRC" != "$1" ]; then
    die "media parts must all be in one directory (got ${MEDIA_DIR_SRC} and ${1})"
  fi
  if [ -z "$MEDIA_NAMES" ]; then
    MEDIA_NAMES="$2"
  else
    MEDIA_NAMES="${MEDIA_NAMES}"$'\n'"$2"
  fi
}

# A sidecar is `<64 hex>  <file name>` per line (what Checksum.write_sidecar
# writes). `sha256sum -c` / `shasum -c` SKIP lines they cannot parse and still
# exit 0 (Darwin's sha256sum has no --strict), so a truncated digest would
# verify nothing. Validate every line ourselves first.
sidecar_well_formed() {
  [ -s "$1" ] && ! grep -Evq '^[0-9a-fA-F]{64} [ *][^/]+$' "$1"
}

sha_check() {
  # $1 = directory, $2 = sidecar file name; verifies every line in it. The
  # tool's report is captured and then printed best-effort, so lost output
  # can never read as a failed checksum.
  local report rc=0
  sidecar_well_formed "$1/$2" || {
    warn "error: ${2} has a missing or malformed checksum line"
    return 1
  }
  if command -v sha256sum >/dev/null 2>&1; then
    report="$(cd -- "$1" && sha256sum -c -- "$2" 2>&1)" || rc=$?
  elif command -v shasum >/dev/null 2>&1; then
    report="$(cd -- "$1" && shasum -a 256 -c -- "$2" 2>&1)" || rc=$?
  else
    die "neither sha256sum nor shasum is installed — cannot verify ${2}"
  fi
  if [ "$rc" = 0 ]; then say "$report"; else warn "$report"; fi
  return "$rc"
}

cmd_media() {
  require RESTORE_MEDIA_DIR
  [ "$#" -ge 1 ] || die "usage: $0 media <archive|part|stamp-prefix> [more parts...]"
  MEDIA_DIR_SRC=""
  MEDIA_NAMES=""
  local arg name count stamp="" first_stamp="" kind="" foreign=0 only

  for arg in "$@"; do
    collect_media_arg "$arg"
  done

  # --- classify names: stamp, legacy vs part ---
  count=0
  while IFS= read -r name; do
    count=$((count + 1))
    if [[ "$name" =~ $media_name_re ]]; then
      stamp="${BASH_REMATCH[1]}"
      if [ -n "${BASH_REMATCH[3]}" ]; then
        [ -z "$kind" ] || [ "$kind" = parts ] || die "refusing to mix a single archive with parts of a set"
        kind=parts
      else
        [ -z "$kind" ] || [ "$kind" = legacy ] || die "refusing to mix a single archive with parts of a set"
        kind=legacy
      fi
      if [ -z "$first_stamp" ]; then
        first_stamp="$stamp"
      elif [ "$first_stamp" != "$stamp" ]; then
        die "refusing to mix stamps (${first_stamp} and ${stamp}) — pass one backup set"
      fi
    else
      foreign=1
    fi
  done <<<"$MEDIA_NAMES"

  if [ "$foreign" -eq 1 ]; then
    # An archive not named by Kiln: only a single one is accepted, with no
    # sibling discovery and no sidecar (there is no stamp to find it by).
    [ "$count" -eq 1 ] || die "unrecognised media archive name — expected kiln-media-<stamp>[.partNN].tar.gz"
    kind=foreign
  fi

  # One part given: discover the rest of its set.
  if [ "$kind" = parts ] && [ "$count" -eq 1 ]; then
    only=""
    while IFS= read -r name; do
      if [[ "$name" =~ $media_name_re ]] && [ "${BASH_REMATCH[1]}" = "$first_stamp" ] &&
        [ -n "${BASH_REMATCH[3]}" ]; then
        only="${only:+${only}$'\n'}${name}"
      fi
    done < <(ls -1 -- "$MEDIA_DIR_SRC")
    MEDIA_NAMES="$only"
  fi

  # --- order numerically, then require 01..N with no gap and no duplicate ---
  local sorted
  if [ "$kind" = parts ]; then
    sorted="$(printf '%s\n' "$MEDIA_NAMES" |
      sed -E 's/^kiln-media-[0-9]{8}-[0-9]{6}\.part([0-9]+)\.tar\.gz$/\1 &/' |
      sort -n | cut -d' ' -f2-)"
    local expected=1 n
    while IFS= read -r name; do
      [[ "$name" =~ $media_name_re ]]
      n=$((10#${BASH_REMATCH[3]}))
      if [ "$n" -eq $((expected - 1)) ]; then
        die "duplicate part$(printf '%02d' "$n") in the set for ${first_stamp} — nothing was extracted"
      elif [ "$n" -ne "$expected" ]; then
        die "missing part$(printf '%02d' "$expected") in the set for ${first_stamp} (found part$(printf '%02d' "$n")) — nothing was extracted"
      fi
      expected=$((expected + 1))
    done <<<"$sorted"
  else
    sorted="$MEDIA_NAMES"
    if [ "$count" -ne 1 ]; then
      die "duplicate archive in the set for ${first_stamp} — nothing was extracted"
    fi
  fi

  # --- an unfinished set: a run in progress, or one killed outright ---
  if [ "$kind" != foreign ]; then
    local f
    for f in "${MEDIA_DIR_SRC}/kiln-media-${first_stamp}".*.partial; do
      if [ -e "$f" ]; then
        die "$(basename -- "$f") is beside the set for ${first_stamp}: it is still being written, or the run that wrote it was interrupted — nothing was extracted"
      fi
    done
  fi

  # --- checksums, before anything is extracted ---
  local sidecar="" sidecar_path
  if [ "$kind" != foreign ]; then
    sidecar="kiln-media-${first_stamp}.sha256"
    sidecar_path="${MEDIA_DIR_SRC}/${sidecar}"
  fi
  if [ -n "$sidecar" ] && [ -f "$sidecar_path" ]; then
    echo "==> Verifying checksums from ${sidecar}"
    local listed
    listed="$(sed -E 's/^[0-9a-fA-F]+ [ *]//' "$sidecar_path")"
    # Every file the sidecar names must be in the set (catches a missing
    # LAST part, which contiguity alone cannot), and vice versa.
    while IFS= read -r name; do
      # A here-string, not a pipe: grep -q exits at the first match, and
      # under pipefail the writer's SIGPIPE would read as "not found" (#3109).
      grep -Fxq -- "$name" <<<"$sorted" ||
        die "${sidecar} lists ${name}, which is missing from the set — nothing was extracted"
    done <<<"$listed"
    while IFS= read -r name; do
      grep -Fxq -- "$name" <<<"$listed" ||
        die "${name} is not listed in ${sidecar} — nothing was extracted"
    done <<<"$sorted"
    sha_check "$MEDIA_DIR_SRC" "$sidecar" ||
      die "checksum verification FAILED — nothing was extracted"
  else
    warn_no_checksum "${sidecar:-a kiln-media-<stamp>.sha256 sidecar}"
    if [ "${RESTORE_REQUIRE_CHECKSUM:-}" = "1" ]; then
      die "RESTORE_REQUIRE_CHECKSUM=1 and no checksum was found — nothing was extracted"
    fi
    # Every part set is written with a sidecar (one part keeps the legacy
    # name), so parts without one are most likely the leftovers of a run
    # killed mid-set: restoring them would silently lack files.
    if [ "$kind" = parts ] && [ "${RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM:-}" != "1" ]; then
      die "the part set for ${first_stamp} has no sidecar, so it is probably incomplete (a run killed mid-set); set RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1 to restore these parts anyway — nothing was extracted"
    fi
  fi

  # --- extraction safety: list every part first ---
  local bad
  # Created here, not inside unsafe_members: that runs in a $(…) subshell, and
  # the EXIT trap must see the path.
  LIST_TMP="$(mktemp "${TMPDIR:-/tmp}/kiln-restore.XXXXXX")"
  while IFS= read -r name; do
    bad="$(unsafe_members "${MEDIA_DIR_SRC}/${name}")" ||
      die "unreadable archive: ${name} — nothing was extracted"
    if [ -n "$bad" ]; then
      echo "$bad" | head -5 >&2
      die "${name} contains an absolute or '..' path, or a link pointing outside the tree — refusing to extract (nothing was extracted)"
    fi
  done <<<"$sorted"

  # --- extract, in order ---
  mkdir -p "$RESTORE_MEDIA_DIR"
  local i=0 total
  total="$(printf '%s\n' "$sorted" | wc -l | tr -d ' ')"
  while IFS= read -r name; do
    i=$((i + 1))
    echo "==> [${i}/${total}] Extracting ${name} → ${RESTORE_MEDIA_DIR}"
    tar -xzf "${MEDIA_DIR_SRC}/${name}" -C "$RESTORE_MEDIA_DIR"
  done <<<"$sorted"
  echo "    done."
}

cmd_drill() {
  setup_target
  local dump="${1:-}"
  [ -n "$dump" ] || die "usage: $0 drill <dump-file>"
  [ -f "$dump" ] || die "no such file: $dump"

  case "$TARGET_DB" in
    *drill* | *staging* | *scratch* | *tmp*) ;;
    *) die "drill target '${TARGET_DB}' must look throwaway (contain drill/staging/scratch/tmp) — never drill against production" ;;
  esac

  verify_dump "$dump"
  preflight_dump "$dump"
  do_restore "$dump"
  finish_restore

  say "==> Sanity checks"
  local failed=0 t count
  for t in users pages posts media_items schema_migrations; do
    if ! count="$(pg_tool psql -X --no-password -Atc "select count(*) from ${t}" "$PG_CONN_URL" 2>/dev/null)"; then
      say "    FAIL ${t}: table missing"
      failed=1
      continue
    fi
    if [ "${count}" -gt 0 ]; then
      say "    ok   ${t}: ${count} rows"
    else
      say "    WARN ${t}: 0 rows"
    fi
  done
  if [ "$failed" -ne 0 ]; then
    say_both "drill FAILED — a core table is missing from the restore (old access was ended and checked)"
    exit 2
  fi

  say "" \
    "==> Drill restore looks sane. Its stored access (sessions, sign-in links, API" \
    "    keys, invitations) was ended on purpose, as in a real restore." \
    "    * To poke at it with a real instance, scrub it first (it holds prod PII):" \
    "        STAGING_DATABASE_URL=\"${PG_CONN_DISPLAY_URL}\" ./scripts/staging.sh scrub" \
    "      (password not shown: put it back in the URL, or export PGPASSWORD)" \
    "    * Tear down when done:" \
    "        dropdb ${TARGET_DB}" \
    "    Record the drill (date, backup file, outcome) per docs/backups.md."
  print_access_status
}

case "${1:-}" in
  db) shift; cmd_db "$@" ;;
  media) shift; cmd_media "$@" ;;
  drill) shift; cmd_drill "$@" ;;
  end-access) shift; cmd_end_access "$@" ;;
  *) die "usage: $0 {db|drill} <dump> | media <archive|part|stamp-prefix>... | end-access" ;;
esac
