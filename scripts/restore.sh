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
#                                        # RESTORE_DATABASE_URL, hold its staff
#                                        # accounts and check both, without
#                                        # restoring anything
#
# `db` and `end-access` need RESTORE_KEEP_ADMIN=<an admin's email> (or
# RESTORE_KEEP_ACCOUNTS=1); see "Holding staff accounts" below.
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
#   RESTORE_KEEP_ADMIN    `db` and `end-access` (required, unless
#                         RESTORE_KEEP_ACCOUNTS=1) and `drill` (optional): the
#                         email of the one admin whose account is NOT held. It
#                         must name exactly one account in the restored
#                         database whose standing role is admin (a temporary
#                         grant does not count), that is not erased and that
#                         was not already held in the backup. Printable
#                         ASCII, at most 254 bytes, exactly one @, no space,
#                         quote or backslash. It reaches psql only through its
#                         environment (KILN_RESTORE_KEEP_ADMIN, read with
#                         `\getenv` into :'keep' by SQL sent on stdin): never
#                         in any command line, never inside SQL text, and it
#                         is never printed. Needs psql 15 or later; an older
#                         one is refused before anything changes
#   RESTORE_KEEP_ACCOUNTS=1  `db`, `drill` and `end-access`: hold no account.
#                         Only `1` is accepted, and not together with
#                         RESTORE_KEEP_ADMIN. For a routine restore only: no
#                         break-in, and no access removed since the backup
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
# Encrypted backups (#3824): a dump, archive or part whose name ends in `.age`
# (`kiln-db-<stamp>.dump.age`, `kiln-media-<stamp>[.partNN].tar.gz.age`) is
# decrypted with the private key in RESTORE_IDENTITY_FILE (a file), or else the
# backup node's own BACKUP_ENCRYPTION_KEY_FILE or BACKUP_ENCRYPTION_KEY. It
# needs age 1.3 or later on PATH, which is checked before the target is read.
# Its sidecar, when one is beside it, is checked over the encrypted bytes; then
# each file is decrypted once into nothing, which authenticates every byte of
# it, before anything reads its contents. A wrong key or a damaged file stops
# there. The restore then streams the decrypted bytes into pg_restore or tar:
# no decrypted copy is ever written to disk, and the key never appears in a
# command line or in this script's output. With no key set, an encrypted file
# is refused before anything is read or restored, and the refusal says how to
# give one. A media set mixing `.age` and plaintext files is refused.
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
# every pending invitation is expired. So is what a one-button upgrade
# stores: every credential of the updater is revoked, and every upgrade
# request that has not ended is marked expired, so a restore brings back
# neither a credential revoked since the backup nor a request cancelled
# since. Rows are kept; nothing is deleted. Each of the five tables
# (public.tokens, public.api_keys, public.invitations,
# public.updater_credentials, public.upgrade_requests) is ended in a
# transaction of its own; a dump from before a table existed has none, and
# there is then nothing to end. Then the staff accounts are held (below),
# and a separate check, on new connections, confirms that none of the stored
# access is live and that every staff account but the kept admin is held.
#
# Holding staff accounts. Unless RESTORE_KEEP_ACCOUNTS=1, `db`, `drill` and
# `end-access` hold every staff account except the one RESTORE_KEEP_ADMIN
# names, in one transaction of its own, after the five above (a failed hold
# never undoes them): the account's password hash is replaced with the
# sentinel `!kiln-restore-held:<UTC time>`, which is no bcrypt hash, so no
# password matches it on any release, and its passkeys are deleted. Second
# factors, roles, memberships, SSO links and every other column are kept, and
# no schema is created. An account is staff when its own role, or a temporary
# grant that has not expired, is admin or editor; when an active membership's
# role or live grant is admin or editor; or when it holds a read audience that
# no billing tier claims (on an active membership, or the legacy column of an
# account without memberships). Erased accounts are not staff, and an account
# already held in the backup stays held. Columns a dump from an older release
# lacks are left out of that rule. The transaction itself refuses to hold
# anything unless the kept admin is exactly one row. Kiln refuses a held
# account at every sign-in until an administrator approves it in the console
# (/editor/accounts); an older release refuses only its password and
# passkeys, so never serve a held database with one. `end-access` holds every
# staff account again, including any approved since the restore. `drill`
# holds too, with or without RESTORE_KEEP_ADMIN.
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
# Success is exit 0 AND one of these exact lines on stdout, printed only once
# the check has passed (and, for `drill`, its sanity checks):
#   KILN_RESTORE_ACCESS_STATUS=ended-held-and-checked
#       old access ended, staff accounts held, both checked
#   KILN_RESTORE_ACCESS_STATUS=ended-and-checked-accounts-kept
#       old access ended and checked; RESTORE_KEEP_ACCOUNTS=1, nothing held
# The earlier value `ended-and-checked` is retired and never printed.
# Automation that compares the whole line fails closed until it is updated,
# but one that matches a prefix still takes `ended-and-checked-accounts-kept`
# (a restore that held nothing) for success: compare the exact line, and tell
# the two values apart.
# Exit codes:
#   0  restored (or, for `end-access`, ended); old access ended and checked,
#      and the accounts held unless RESTORE_KEEP_ACCOUNTS=1
#   1  refused, or interrupted by a signal, before any change: nothing was
#      restored or ended
#   2  old access ended and checked, but the restore reported errors (or a
#      drill sanity check failed): do not serve the database
#   3  old access MAY STILL WORK, or accounts may not be held: the cleanup,
#      the hold or their check failed or did not run. Do not serve the
#      database; run `end-access`
#   4  old access ended and checked, but the status line could not be written
#   5  old access ended and checked, but RESTORE_KEEP_ADMIN names no usable
#      standing admin in the restored database, so NO account was held: old
#      passwords and passkeys still work. Do not serve the database; run
#      `end-access` with RESTORE_KEEP_ADMIN naming an admin in it, or
#      restore again. Nothing was held, so a typo never locks out the admin
#      you meant
#   128+N  interrupted by signal N after the load (or, for `end-access`, the
#      cleanup) had started, and the cleanup, the hold and the check still
#      ran and passed. For `db` and `drill` the restore is incomplete
# When several apply, 3 wins, then 5, then 128+N, then 2.
# Status messages are best-effort: closed or broken output never stops the
# cleanup or the check. No line of pg_restore's or psql's error output is
# printed, only how many there were, since an error can quote a row of the
# dump. The account hold prints counts only: no email, the kept admin's
# included, and no other row.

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

# none → pending (the load may have brought old access back) → ended |
# unsafe | no_keeper (ended and checked, but nothing held: exit 5)
ACCESS_STATE=none
SIGNALED=""
LOAD_RC=0
ACCESS_OK=0

# The account hold, from parse_account_env: HOLD=1 holds every staff account
# but the kept admin, HOLD=0 is RESTORE_KEEP_ACCOUNTS=1. KEEP_ADMIN is the
# kept admin's address, empty in a drill without one. HOLD_STATE is what the
# hold did: "" (not run), held, no_keeper (nothing held: no usable kept
# admin) or failed.
HOLD=1
KEEP_ADMIN=""
HOLD_STATE=""
KEEPER_REASON=""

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
#   * once the check has passed: exit 128+N, or 5 when no account was held
#     for want of the kept admin.
on_signal() {
  case "$ACCESS_STATE" in
    pending) [ -n "$SIGNALED" ] || SIGNALED="$1" ;;
    ended)
      say_both "" "Interrupted (signal $1) after old access was ended and checked."
      exit $((128 + $1))
      ;;
    unsafe) exit 3 ;;
    no_keeper) exit 5 ;;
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
  # The accounts are in a shape the hold cannot use: end-access would refuse
  # the same way, so it is not the way out.
  if [ "$HOLD" = 1 ] && [ "$ACCT_SHAPE_BAD" = 1 ]; then
    say_both "" \
      "################################################################" \
      "# OLD ACCESS MAY STILL WORK. DO NOT SERVE THIS DATABASE." \
      "# Its account tables are not in a shape this script can hold" \
      "# (see the error above), so no account was held: staff passwords" \
      "# and passkeys from the backup still work. end-access would refuse" \
      "# for the same reason. Keep every Kiln server stopped, make sure no" \
      "# pg_restore is still running, then end the stored access without" \
      "# holding accounts:" \
      "#   RESTORE_KEEP_ACCOUNTS=1 $0 end-access" \
      "# and review every account by hand before serving the database." \
      "################################################################"
    return 0
  fi
  if [ "$HOLD" = 1 ]; then
    say_both "" \
      "################################################################" \
      "# OLD ACCESS MAY STILL WORK. DO NOT SERVE THIS DATABASE." \
      "# Stored sessions, sign-in links, API keys or invitations from the" \
      "# backup (or from before the restore) may still be usable, and" \
      "# staff accounts may not be held: their passwords and passkeys" \
      "# from the backup may still work. Keep every Kiln server stopped," \
      "# make sure no pg_restore is still running, then run:" \
      "#   RESTORE_KEEP_ADMIN=<an admin's email> $0 end-access" \
      "################################################################"
    return 0
  fi
  say_both "" \
    "################################################################" \
    "# OLD ACCESS MAY STILL WORK. DO NOT SERVE THIS DATABASE." \
    "# Stored sessions, sign-in links, API keys or invitations from the" \
    "# backup (or from before the restore) may still be usable. Keep" \
    "# every Kiln server stopped, make sure no pg_restore is still" \
    "# running, then run: $0 end-access" \
    "################################################################"
}

# Exit 5: the stored access was ended and checked, but no account was held.
accounts_not_held() {
  say_both "" \
    "################################################################" \
    "# NO ACCOUNT WAS HELD. DO NOT SERVE THIS DATABASE." \
    "# Sessions, sign-in links, API keys and invitations were ended and" \
    "# checked, but RESTORE_KEEP_ADMIN names no usable standing admin" \
    "# in ${TARGET_DB}: ${KEEPER_REASON}." \
    "# Old passwords and passkeys from the backup still work. Run:" \
    "#   RESTORE_KEEP_ADMIN=<an admin in this database> $0 end-access" \
    "# or restore again." \
    "################################################################"
}

# RESTORE_KEEP_ACCOUNTS=1: printed before the confirmation and at the end.
accounts_kept_banner() {
  say_both "" \
    "################################################################" \
    "# ACCOUNTS NOT HELD (RESTORE_KEEP_ACCOUNTS=1): passwords, passkeys," \
    "# roles and memberships from the backup work as they did. Use this" \
    "# only for a routine restore: no break-in and no access removed" \
    "# since the backup." \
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


# $1 = a URL as pg_conn_split leaves it. Sets PG_URI_PATH (the database part,
# still percent-encoded; empty without one), PG_URI_HAS_QUERY and
# PG_URI_QUERY, splitting where libpq does (conninfo_uri_parse_options in
# fe-connect.c): the userinfo ends at the first `@` before the first `/`
# (brackets or not), then each comma-separated host runs to the first `:`,
# `/`, `?` or `,`, or, when it starts with `[`, to the closing `]` whatever
# lies between (`[/tmp]` is a socket directory, and its `/` is not the
# path's); a `:port` after it runs to the first `/`, `?` or `,`; and the path
# runs to the first `?`. Sets PG_URI_ERROR, and leaves the path and query
# empty, on a `[` host libpq refuses: no closing `]`, nothing inside, or
# anything after it but `:`, `/`, `?`, `,` or the end.
# shellcheck disable=SC2034 # PG_URI_ERROR: staging.sh reads it, and this copy stays identical to its
pg_uri_parts() {
  local rest="${1#*://}" userinfo host
  PG_URI_PATH=""
  PG_URI_HAS_QUERY=0
  PG_URI_QUERY=""
  PG_URI_ERROR=""
  userinfo="${rest%%[@/]*}"
  if [ "${rest:${#userinfo}:1}" = "@" ]; then
    rest="${rest:$((${#userinfo} + 1))}"
  fi
  while :; do
    case "$rest" in
      \[*)
        host="${rest%%]*}"
        if [ "$host" = "$rest" ] || [ "$host" = "[" ]; then
          PG_URI_ERROR=1
          return 0
        fi
        rest="${rest:$((${#host} + 1))}"
        case "$rest" in
          "" | [/?,:]*) ;;
          *)
            PG_URI_ERROR=1
            return 0
            ;;
        esac
        ;;
      *)
        host="${rest%%[/?,:]*}"
        rest="${rest:${#host}}"
        ;;
    esac
    case "$rest" in
      :*)
        host="${rest%%[/?,]*}"
        rest="${rest:${#host}}"
        ;;
    esac
    case "$rest" in
      ,*) rest="${rest:1}" ;;
      *) break ;;
    esac
  done
  case "$rest" in
    /*)
      rest="${rest:1}"
      PG_URI_PATH="${rest%%\?*}"
      rest="${rest:${#PG_URI_PATH}}"
      ;;
  esac
  case "$rest" in
    \?*)
      PG_URI_HAS_QUERY=1
      PG_URI_QUERY="${rest:1}"
      ;;
  esac
}

# $1 = a URL as pg_conn_split leaves it, $2 = a database. Prints the URL with
# `dbname=$2` appended to its query: libpq takes the last dbname it is given,
# so createdb and dropdb connect to $2 on the URL's server, as its user, with
# its TLS settings. No `&` goes before it when the query is empty or already
# ends with one: libpq refuses the empty parameter `&&` would make.
maintenance_url() {
  pg_uri_parts "$1"
  if [ "$PG_URI_HAS_QUERY" = 0 ]; then
    printf '%s' "$1?dbname=$2"
  else
    case "$PG_URI_QUERY" in
      "" | *"&") printf '%s' "$1dbname=$2" ;;
      *) printf '%s' "$1&dbname=$2" ;;
    esac
  fi
}

# $1 = a database. Prints what createdb and dropdb get as --maintenance-db,
# so that they reach $1 on the server RESTORE_DATABASE_URL names, not libpq's
# default one (#3329): a URL through maintenance_url; a key=value string with
# ` dbname=$1` after it (libpq takes the last dbname there too); a bare
# database name, which means libpq's default server already, as $1 alone.
# Built from PG_CONN_URL, which never holds the password.
target_maintenance_db() {
  case "$PG_CONN_URL" in
    postgres://* | postgresql://*) maintenance_url "$PG_CONN_URL" "$1" ;;
    *=*) printf '%s' "$PG_CONN_URL dbname=$1" ;;
    *) printf '%s' "$1" ;;
  esac
}

# $1 = createdb or dropdb, then the tool's options. Runs the tool on
# TARGET_DB, on the target's server, through its postgres database, then
# template1 if that fails (dropdb's own fallback, which an explicit
# --maintenance-db turns off), as staging.sh's pg_admin does. The password
# reaches it through PGPASSWORD only, and nothing it prints is shown.
target_admin() {
  local tool="$1" db
  shift
  for db in postgres template1; do
    # shellcheck disable=SC2030,SC2031 # PGPASSWORD is meant for this subshell only
    if (
      if [ "$PG_CONN_HAS_PASSWORD" = 1 ]; then export PGPASSWORD="$PG_CONN_PASSWORD"; fi
      "$tool" ${1+"$@"} --maintenance-db="$(target_maintenance_db "$db")" -- "$TARGET_DB" >/dev/null 2>&1
    ); then
      return 0
    fi
  done
  return 1
}

# $1 = a word. Prints it in single quotes, for a command the operator is
# told to run.
shell_quote() {
  printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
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

# The account SQL, which may read the kept admin's address. The SQL goes to
# psql on stdin (`-f -`), and the address never reaches argv or SQL text: it
# is exported as KILN_RESTORE_KEEP_ADMIN, in the subshell of that one psql
# only, and the script's first line, `\getenv keep KILN_RESTORE_KEEP_ADMIN`
# (psql 15 or later, checked up front by check_psql_version), makes it the
# psql variable `keep`, which the SQL reads as :'keep' (psql quotes it as a
# literal). psql interpolates variables only in what it reads, not in `-c`
# text. A drill without a kept admin exports nothing and reads nothing.
keep_tool() {
  (
    # shellcheck disable=SC2030,SC2031 # meant for this subshell only
    if [ -n "$KEEP_ADMIN" ]; then export KILN_RESTORE_KEEP_ADMIN="$KEEP_ADMIN"; fi
    pg_tool "$@"
  )
}

# $1 = SQL. Sets KEEP_SQL to it, after the \getenv line when there is an
# address to read.
keep_sql() {
  KEEP_SQL="$1"
  if [ -n "$KEEP_ADMIN" ]; then
    KEEP_SQL="\\getenv keep KILN_RESTORE_KEEP_ADMIN"$'\n'"$1"
  fi
}

# $1 = SQL. Output discarded, errors sanitized.
run_sql_keep() {
  local rc=0
  keep_sql "$1"
  keep_tool "${PSQL[@]}" -f - <<<"$KEEP_SQL" 2>&1 >/dev/null |
    sanitize_errors || rc=${PIPESTATUS[0]}
  return "$rc"
}

# As run_sql_keep, but prints what the SQL returns; call it only inside $(…).
query_sql_keep() {
  local rc
  keep_sql "$1"
  {
    keep_tool "${PSQL[@]}" -f - <<<"$KEEP_SQL" 2>&1 1>&5 | sanitize_errors
    rc=${PIPESTATUS[0]}
  } 5>&1
  return "$rc"
}

# \getenv needs psql 15 or later. Refuses (exit 1, before any change) when a
# kept admin is to be looked up and the psql on PATH is older, or does not
# say which it is.
check_psql_version() {
  local out major re='^psql \(PostgreSQL\) ([0-9]+)'
  [ "$HOLD" = 1 ] && [ -n "$KEEP_ADMIN" ] || return 0
  out="$(psql --version 2>/dev/null)" || out=""
  if ! [[ "$out" =~ $re ]]; then
    die "could not tell which psql is installed (psql --version); RESTORE_KEEP_ADMIN needs psql 15 or later — ${NOTHING_CHANGED}"
  fi
  major="${BASH_REMATCH[1]}"
  [ "$major" -ge 15 ] ||
    die "psql ${major} is too old: RESTORE_KEEP_ADMIN needs psql 15 or later (for \\getenv) — ${NOTHING_CHANGED}"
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
SQL_UPDATER_LIVE="revoked_at IS NULL"
# Every request not in a state that has ended: pending and claimed today,
# and any state a later release adds.
SQL_UPGRADES_LIVE="state NOT IN ('cancelled', 'expired', 'closed')"
SQL_END_TOKENS="${SQL_BEGIN} LOCK TABLE public.tokens IN SHARE ROW EXCLUSIVE MODE; UPDATE public.tokens SET purpose = 'revocation' WHERE ${SQL_TOKENS_LIVE}; COMMIT;"
SQL_END_KEYS="${SQL_BEGIN} LOCK TABLE public.api_keys IN SHARE ROW EXCLUSIVE MODE; UPDATE public.api_keys SET revoked_at = ${SQL_NOW} WHERE ${SQL_KEYS_LIVE}; COMMIT;"
SQL_END_INVITES="${SQL_BEGIN} LOCK TABLE public.invitations IN SHARE ROW EXCLUSIVE MODE; UPDATE public.invitations SET expires_at = ${SQL_NOW} - interval '1 day' WHERE ${SQL_INVITES_LIVE}; COMMIT;"
SQL_END_UPDATER="${SQL_BEGIN} LOCK TABLE public.updater_credentials IN SHARE ROW EXCLUSIVE MODE; UPDATE public.updater_credentials SET revoked_at = ${SQL_NOW} WHERE ${SQL_UPDATER_LIVE}; COMMIT;"
SQL_END_UPGRADES="${SQL_BEGIN} LOCK TABLE public.upgrade_requests IN SHARE ROW EXCLUSIVE MODE; UPDATE public.upgrade_requests SET state = 'expired' WHERE ${SQL_UPGRADES_LIVE}; COMMIT;"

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
sql_relkind SQL_K_UPDATER updater_credentials
sql_relkind SQL_K_UPGRADES upgrade_requests
sql_column SQL_C_TOKENS tokens purpose "$SQL_TEXT_TYPES"
sql_column SQL_C_KEYS api_keys revoked_at "$SQL_TS_TYPE"
sql_column SQL_C_INVITES invitations expires_at "$SQL_TS_TYPE"
sql_column SQL_C_UPDATER updater_credentials revoked_at "$SQL_TS_TYPE"
sql_column SQL_C_UPGRADES upgrade_requests state "$SQL_TEXT_TYPES"
SQL_INVENTORY="/* kiln-restore:inventory */ ${SQL_SESSION} SELECT 'tokens=' || ${SQL_K_TOKENS} || ' api_keys=' || ${SQL_K_KEYS} || ' invitations=' || ${SQL_K_INVITES} || ' migrations=' || ${SQL_K_MIGRATIONS} || ' tokens.purpose=' || ${SQL_C_TOKENS} || ' api_keys.revoked_at=' || ${SQL_C_KEYS} || ' invitations.expires_at=' || ${SQL_C_INVITES} || ' updater_credentials=' || ${SQL_K_UPDATER} || ' upgrade_requests=' || ${SQL_K_UPGRADES} || ' updater_credentials.revoked_at=' || ${SQL_C_UPDATER} || ' upgrade_requests.state=' || ${SQL_C_UPGRADES};"
INVENTORY_RE='^tokens=([a-z-]) api_keys=([a-z-]) invitations=([a-z-]) migrations=([a-z-]) tokens\.purpose=(ok|bad|-) api_keys\.revoked_at=(ok|bad|-) invitations\.expires_at=(ok|bad|-) updater_credentials=([a-z-]) upgrade_requests=([a-z-]) updater_credentials\.revoked_at=(ok|bad|-) upgrade_requests\.state=(ok|bad|-)$'

# Reads the target's five tables on a new connection. Sets HAS_TOKENS,
# HAS_KEYS, HAS_INVITES, HAS_UPDATER and HAS_UPGRADES to `yes` (a table its
# cleanup can end), `no` (not there: nothing stored to end) or `bad` (there,
# but not in a shape the cleanup can safely update), and HAS_MIGRATIONS to
# yes/no. Returns 1 when the tables cannot be read at all.
read_inventory() {
  local out
  HAS_TOKENS=bad
  HAS_KEYS=bad
  HAS_INVITES=bad
  HAS_UPDATER=bad
  HAS_UPGRADES=bad
  HAS_MIGRATIONS=no
  if ! out="$(query_sql "$SQL_INVENTORY")"; then return 1; fi
  [[ "$out" =~ $INVENTORY_RE ]] || return 1
  local k_tokens="${BASH_REMATCH[1]}" k_keys="${BASH_REMATCH[2]}"
  local k_invites="${BASH_REMATCH[3]}" k_migrations="${BASH_REMATCH[4]}"
  local c_tokens="${BASH_REMATCH[5]}" c_keys="${BASH_REMATCH[6]}"
  local c_invites="${BASH_REMATCH[7]}"
  local k_updater="${BASH_REMATCH[8]}" k_upgrades="${BASH_REMATCH[9]}"
  local c_updater="${BASH_REMATCH[10]}" c_upgrades="${BASH_REMATCH[11]}"
  table_state HAS_TOKENS "$k_tokens" "$c_tokens"
  table_state HAS_KEYS "$k_keys" "$c_keys"
  table_state HAS_INVITES "$k_invites" "$c_invites"
  table_state HAS_UPDATER "$k_updater" "$c_updater"
  table_state HAS_UPGRADES "$k_upgrades" "$c_upgrades"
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

# --- Holding staff accounts ----------------------------------------------------
#
# The rule for who is staff repeats, in SQL, what the app decides in
# KilnCMS.Accounts.Scoping and RoleGrant (the tier on the user, its live
# grant, an active membership's tier or live grant, and read audiences no
# billing tier claims, as KilnCMS.Billing.Entitlements defines "claimed"). Two
# tests keep them in step: test/kiln_cms/accounts/restore_hold_coverage_test.exs
# classifies every attribute of the account resources and fails until a new
# one that grants access is named here, and test/scripts/restore_hold_test.exs
# runs this SQL against old, mid and current schemas. Scopes, field grants and
# custom roles only narrow a tier, so they are not part of the rule.
#
# Every fragment is fixed text, chosen by which columns the restored database
# has (read_account_inventory): nothing from the database or the environment
# is put into it. The kept admin's address reaches it only as :'keep'.

# Held = the password hash starts with this. The app's
# KilnCMS.Accounts.RestoreHold has the same prefix (a test pins the two).
HOLD_PREFIX='!kiln-restore-held:'

# $1 = variable to set, $2 = table, $3 = column, $4 = a condition on its type
# (a.atttypid). As sql_column: `ok`, `bad`, or `-` when there is no column.
sql_column_where() {
  printf -v "$1" '%s' "coalesce((SELECT CASE WHEN $4 THEN 'ok' ELSE 'bad' END FROM pg_catalog.pg_attribute a WHERE a.attrelid = pg_catalog.to_regclass('public.$2') AND a.attname = '$3' AND a.attnum > 0 AND NOT a.attisdropped), '-')"
}

ACCT_UUID="a.atttypid = 'pg_catalog.uuid'::pg_catalog.regtype"
ACCT_TEXT="a.atttypid IN (${SQL_TEXT_TYPES})"
ACCT_TEXTS="a.atttypid IN ('pg_catalog._text'::pg_catalog.regtype, 'pg_catalog._varchar'::pg_catalog.regtype)"
ACCT_TS="a.atttypid = ${SQL_TS_TYPE}"
# citext lives in whichever schema its extension was created in.
ACCT_EMAIL="(${ACCT_TEXT} OR EXISTS (SELECT 1 FROM pg_catalog.pg_type t WHERE t.oid = a.atttypid AND t.typname = 'citext'))"

SQL_ACCOUNTS=""
ACCT_RE=""
ACCT_VARS=""
# $1 = label, $2 = variable it is read into, $3 = table, $4 = column (none:
# the table's relkind), $5 = the condition on the column's type.
acct_field() {
  local af_frag af_sep=""
  if [ -z "${4:-}" ]; then
    sql_relkind af_frag "$3"
  else
    sql_column_where af_frag "$3" "$4" "$5"
  fi
  if [ -n "$SQL_ACCOUNTS" ]; then
    af_sep=" || ' ' || "
    ACCT_RE+=" "
    ACCT_VARS+=" "
  fi
  SQL_ACCOUNTS+="${af_sep}'$1=' || ${af_frag}"
  ACCT_RE+="${1//./[.]}=([a-z-]+)"
  ACCT_VARS+="$2"
}

acct_field users A_USERS users
acct_field users.id A_U_ID users id "$ACCT_UUID"
acct_field users.email A_U_EMAIL users email "$ACCT_EMAIL"
acct_field users.hashed_password A_U_HASH users hashed_password "$ACCT_TEXT"
acct_field users.role A_U_ROLE users role "$ACCT_TEXT"
acct_field users.granted_role A_U_GRANT users granted_role "$ACCT_TEXT"
acct_field users.granted_role_expires_at A_U_GRANT_EXP users granted_role_expires_at "$ACCT_TS"
acct_field users.audiences A_U_AUD users audiences "$ACCT_TEXTS"
acct_field users.anonymized_at A_U_ANON users anonymized_at "$ACCT_TS"
acct_field org_memberships A_M org_memberships
acct_field org_memberships.user_id A_M_USER org_memberships user_id "$ACCT_UUID"
acct_field org_memberships.role A_M_ROLE org_memberships role "$ACCT_TEXT"
acct_field org_memberships.granted_role A_M_GRANT org_memberships granted_role "$ACCT_TEXT"
acct_field org_memberships.granted_role_expires_at A_M_GRANT_EXP org_memberships granted_role_expires_at "$ACCT_TS"
acct_field org_memberships.audiences A_M_AUD org_memberships audiences "$ACCT_TEXTS"
acct_field org_memberships.status A_M_STATUS org_memberships status "$ACCT_TEXT"
acct_field passkeys A_P passkeys
acct_field passkeys.user_id A_P_USER passkeys user_id "$ACCT_UUID"
acct_field billing_membership_tiers A_B billing_membership_tiers
acct_field billing_membership_tiers.audience A_B_AUD billing_membership_tiers audience "$ACCT_TEXT"
# Whether schema_migrations records the migration that created `passkeys`:
# then a missing table is damage, not a dump from before passkeys. Read only
# when schema_migrations is a table (read_inventory's HAS_MIGRATIONS), since
# naming a missing table fails the whole query.
PASSKEYS_MIGRATION=20260719171435
SQL_ACCOUNTS_MIG="' passkeys_migration=' || (SELECT pg_catalog.count(*) FROM public.schema_migrations WHERE version = ${PASSKEYS_MIGRATION})::text"
SQL_ACCOUNTS_NO_MIG="' passkeys_migration=-'"
ACCT_RE="^${ACCT_RE} passkeys_migration=([0-9]+|-)\$"
ACCT_VARS+=" A_P_MIG"
# Set by read_account_inventory: what it read (`-` until then), and what that
# means for the rule (yes/no).
A_USERS=- A_U_ID=- A_U_EMAIL=- A_U_HASH=- A_U_ROLE=- A_U_GRANT=- A_U_GRANT_EXP=-
A_U_AUD=- A_U_ANON=- A_M=- A_M_USER=- A_M_ROLE=- A_M_GRANT=- A_M_GRANT_EXP=-
A_M_AUD=- A_M_STATUS=- A_P=- A_P_USER=- A_B=- A_B_AUD=- A_P_MIG=-
# 1 once the account tables were read and found in a shape the hold cannot
# use: `end-access` would refuse the same way (access_may_still_work says so).
ACCT_SHAPE_BAD=0
U_GRANT=no U_GRANT_EXP=no U_AUD=no U_ANON=no
M=no M_GRANT=no M_GRANT_EXP=no M_AUD=no M_STATUS=no P=no B=no
ACCT_HELD="" ACCT_STAFF="" ACCT_KEEPER=""

# $1 = relkind, $2 = the table's name, $3 = variable set to yes/no.
acct_table() {
  case "$1" in
    r | p) printf -v "$3" '%s' yes ;;
    -) printf -v "$3" '%s' no ;;
    *)
      warn "error: $2 is not a table this script can safely update"
      return 1
      ;;
  esac
}

# $1 = column state, $2 = its name: a column the hold cannot do without.
acct_need() {
  [ "$1" = ok ] && return 0
  warn "error: $2 is missing or not of the type this script expects"
  return 1
}

# $1 = column state, $2 = its name, $3 = variable set to yes/no. A column the
# rule leaves out when it is missing, but never reads in a type it does not
# expect.
acct_may() {
  case "$1" in
    ok) printf -v "$3" '%s' yes ;;
    -) printf -v "$3" '%s' no ;;
    *)
      warn "error: $2 is not of the type this script expects"
      return 1
      ;;
  esac
}

# Reads which account tables and columns the target has, on a new connection,
# and builds the SQL for them (build_account_sql). Returns 1, saying why, when
# the accounts cannot be held: no users table, a column the hold needs is
# missing, or any column it would read has another type (ACCT_SHAPE_BAD=1
# then). Call it after read_inventory, which says whether schema_migrations
# can be read.
read_account_inventory() {
  local out var i=1 sql mig="$SQL_ACCOUNTS_NO_MIG"
  [ "$HAS_MIGRATIONS" != yes ] || mig="$SQL_ACCOUNTS_MIG"
  sql="/* kiln-restore:accounts */ ${SQL_SESSION} SELECT ${SQL_ACCOUNTS} || ${mig};"
  if ! out="$(query_sql "$sql")"; then
    warn "error: could not read the target's account tables"
    return 1
  fi
  if ! [[ "$out" =~ $ACCT_RE ]]; then
    warn "error: reading the target's account tables returned an unexpected result"
    return 1
  fi
  for var in $ACCT_VARS; do
    printf -v "$var" '%s' "${BASH_REMATCH[$i]}"
    i=$((i + 1))
  done
  if ! account_shape_usable; then
    ACCT_SHAPE_BAD=1
    return 1
  fi
  build_account_sql
  return 0
}

# Whether the tables read_account_inventory found are ones the hold can use,
# saying why not. Sets the yes/no flags build_account_sql reads.
account_shape_usable() {
  case "$A_USERS" in
    r | p) ;;
    -)
      warn "error: public.users is missing: this does not look like a Kiln database"
      return 1
      ;;
    *)
      warn "error: public.users is not a table this script can safely update"
      return 1
      ;;
  esac
  acct_need "$A_U_ID" users.id || return 1
  acct_need "$A_U_EMAIL" users.email || return 1
  acct_need "$A_U_HASH" users.hashed_password || return 1
  acct_need "$A_U_ROLE" users.role || return 1
  acct_may "$A_U_GRANT" users.granted_role U_GRANT || return 1
  acct_may "$A_U_GRANT_EXP" users.granted_role_expires_at U_GRANT_EXP || return 1
  acct_may "$A_U_AUD" users.audiences U_AUD || return 1
  acct_may "$A_U_ANON" users.anonymized_at U_ANON || return 1
  acct_table "$A_M" public.org_memberships M || return 1
  M_GRANT=no
  M_GRANT_EXP=no
  M_AUD=no
  M_STATUS=no
  if [ "$M" = yes ]; then
    acct_need "$A_M_USER" org_memberships.user_id || return 1
    acct_need "$A_M_ROLE" org_memberships.role || return 1
    acct_may "$A_M_GRANT" org_memberships.granted_role M_GRANT || return 1
    acct_may "$A_M_GRANT_EXP" org_memberships.granted_role_expires_at M_GRANT_EXP || return 1
    acct_may "$A_M_AUD" org_memberships.audiences M_AUD || return 1
    acct_may "$A_M_STATUS" org_memberships.status M_STATUS || return 1
  fi
  acct_table "$A_P" public.passkeys P || return 1
  if [ "$P" = yes ]; then acct_need "$A_P_USER" passkeys.user_id || return 1; fi
  # Absent is fine only in a dump from before passkeys: a database whose
  # migrations created the table and lost it may hold passkeys elsewhere.
  case "$P:$A_P_MIG" in
    no:- | no:0) ;;
    no:*)
      warn "error: public.passkeys is missing, but schema_migrations records the migration that created it (${PASSKEYS_MIGRATION})"
      return 1
      ;;
  esac
  acct_table "$A_B" public.billing_membership_tiers B || return 1
  if [ "$B" = yes ]; then acct_need "$A_B_AUD" billing_membership_tiers.audience || return 1; fi
  return 0
}

# $1 = variable to set, $2 = an array of audiences: true when it holds one
# that grants read access: any audience but `public` that no billing tier, in
# any org, claims. Without the billing table every audience but `public`
# counts.
sql_unclaimed_audience() {
  local ua_claimed=""
  if [ "$B" = yes ]; then
    ua_claimed=" AND NOT EXISTS (SELECT 1 FROM public.billing_membership_tiers t WHERE t.audience::text = a.audience::text)"
  fi
  # `public` is what everyone reads (KilnCMS.CMS.Audiences.gated/0 leaves it
  # out): holding it grants nothing.
  printf -v "$1" '%s' "EXISTS (SELECT 1 FROM pg_catalog.unnest($2) AS a(audience) WHERE a.audience IS NOT NULL AND a.audience::text <> 'public'${ua_claimed})"
}

# $1 = variable to set, $2 = the row's alias, $3 = whether it has
# granted_role, $4 = whether it has granted_role_expires_at. A tier that is
# admin or editor, by its role or by a grant that has not expired (any such
# grant when the dump has no expiry column).
# Locals of this and the other `printf -v` helpers are prefixed: one named
# like the caller's variable would take the value instead.
sql_staff_tier() {
  local st_tier="$2.role::text IN ('admin', 'editor')" st_grant
  if [ "$3" = yes ]; then
    st_grant="$2.granted_role::text IN ('admin', 'editor')"
    [ "$4" = no ] || st_grant+=" AND $2.granted_role_expires_at > ${SQL_NOW}"
    st_tier+=" OR (${st_grant})"
  fi
  printf -v "$1" '%s' "$st_tier"
}

# Sets ACCT_HELD, ACCT_STAFF and ACCT_KEEPER, conditions on a row `u` of
# public.users, from the flags read_account_inventory set.
build_account_sql() {
  local tier m_cond aud anon=""
  ACCT_HELD="coalesce(pg_catalog.starts_with(u.hashed_password::text, '${HOLD_PREFIX}'), false)"
  sql_staff_tier tier u "$U_GRANT" "$U_GRANT_EXP"
  ACCT_STAFF="$tier"
  if [ "$M" = yes ]; then
    sql_staff_tier m_cond m "$M_GRANT" "$M_GRANT_EXP"
    if [ "$M_AUD" = yes ]; then
      sql_unclaimed_audience aud m.audiences
      m_cond+=" OR ${aud}"
    fi
    # A registration awaiting approval, or rejected, grants nothing.
    if [ "$M_STATUS" = yes ]; then
      ACCT_STAFF+=" OR EXISTS (SELECT 1 FROM public.org_memberships m WHERE m.user_id = u.id AND m.status::text = 'active' AND (${m_cond}))"
    else
      ACCT_STAFF+=" OR EXISTS (SELECT 1 FROM public.org_memberships m WHERE m.user_id = u.id AND (${m_cond}))"
    fi
  fi
  # The legacy column counts only on an account with no membership, which the
  # app moves onto one after each deploy; before memberships it was live.
  if [ "$U_AUD" = yes ]; then
    sql_unclaimed_audience aud u.audiences
    if [ "$M" = yes ]; then
      aud+=" AND NOT EXISTS (SELECT 1 FROM public.org_memberships m WHERE m.user_id = u.id)"
    fi
    ACCT_STAFF+=" OR (${aud})"
  fi
  ACCT_STAFF="(${ACCT_STAFF})"
  # An erased account reads and writes nothing.
  if [ "$U_ANON" = yes ]; then
    anon=" AND u.anonymized_at IS NULL"
    ACCT_STAFF="(u.anonymized_at IS NULL AND ${ACCT_STAFF})"
  fi
  if [ -n "$KEEP_ADMIN" ]; then
    # coalesce: a NULL in the row must make it "not the kept admin", never
    # NULL, which `NOT` would keep NULL and so leave a staff row unheld.
    ACCT_KEEPER="coalesce(pg_catalog.lower(u.email::text) = pg_catalog.lower(:'keep'::text) AND u.role::text = 'admin'${anon} AND NOT ${ACCT_HELD}, false)"
  else
    ACCT_KEEPER="false"
  fi
}

# Looks the kept admin up on a new connection. Returns 0 when exactly one
# account is a usable standing admin, 1 when none is (KEEPER_REASON says
# why, without the address), and 2 when the lookup could not run, or the
# address did not reach the server intact.
check_keeper() {
  local out LC_ALL=C
  local re='^keep_bytes=([0-9]+) addr=([0-9]+) keeper=([0-9]+)$'
  local sql="/* kiln-restore:keeper */ ${SQL_SESSION} SELECT 'keep_bytes=' || pg_catalog.octet_length(:'keep'::text)::text || ' addr=' || (SELECT pg_catalog.count(*) FROM public.users u WHERE pg_catalog.lower(u.email::text) = pg_catalog.lower(:'keep'::text))::text || ' keeper=' || (SELECT pg_catalog.count(*) FROM public.users u WHERE ${ACCT_KEEPER})::text;"
  KEEPER_REASON=""
  if ! out="$(query_sql_keep "$sql")"; then
    warn "error: could not look up the admin RESTORE_KEEP_ADMIN names"
    return 2
  fi
  if ! [[ "$out" =~ $re ]]; then
    warn "error: looking up the admin RESTORE_KEEP_ADMIN names returned an unexpected result"
    return 2
  fi
  if [ "${BASH_REMATCH[1]}" != "${#KEEP_ADMIN}" ]; then
    warn "error: the address in RESTORE_KEEP_ADMIN did not reach the server intact (psql's \\getenv found no value)"
    return 2
  fi
  case "${BASH_REMATCH[2]}:${BASH_REMATCH[3]}" in
    *:1) return 0 ;;
    0:*) KEEPER_REASON="no account has that address" ;;
    *:0) KEEPER_REASON="the account with that address is not a standing admin, is erased, or was already held in the backup" ;;
    *) KEEPER_REASON="more than one account matches that address" ;;
  esac
  return 1
}

# Holds every staff account but the kept admin, in one transaction of its own:
# the password hash becomes the sentinel and the held accounts' passkeys are
# deleted. Accounts already held keep their sentinel. With a kept admin, the
# transaction first makes sure it is still exactly one row, and aborts with a
# division by zero otherwise (the count is a subquery, so the planner cannot
# fold it into a constant). Sets HOLD_STATE.
hold_accounts() {
  local sql rc=0
  say "==> Holding staff accounts (every one but the kept admin)"
  if ! read_account_inventory; then
    warn "error: no account was held"
    HOLD_STATE=failed
    return 0
  fi
  if [ -n "$KEEP_ADMIN" ]; then
    check_keeper || rc=$?
    case "$rc" in
      0) ;;
      1)
        warn "error: RESTORE_KEEP_ADMIN names no usable standing admin in ${TARGET_DB}: ${KEEPER_REASON}. No account was held."
        HOLD_STATE=no_keeper
        return 0
        ;;
      *)
        warn "error: no account was held"
        HOLD_STATE=failed
        return 0
        ;;
    esac
  fi
  sql="/* kiln-restore:hold */ ${SQL_SESSION} ${SQL_BEGIN} LOCK TABLE public.users IN SHARE ROW EXCLUSIVE MODE;"
  [ "$M" = no ] || sql+=" LOCK TABLE public.org_memberships IN SHARE MODE;"
  [ "$B" = no ] || sql+=" LOCK TABLE public.billing_membership_tiers IN SHARE MODE;"
  [ "$P" = no ] || sql+=" LOCK TABLE public.passkeys IN SHARE ROW EXCLUSIVE MODE;"
  if [ -n "$KEEP_ADMIN" ]; then
    sql+=" SELECT 1 / (SELECT CASE WHEN pg_catalog.count(*) = 1 THEN 1 ELSE 0 END FROM public.users u WHERE ${ACCT_KEEPER});"
  fi
  sql+=" UPDATE public.users u SET hashed_password = '${HOLD_PREFIX}' || pg_catalog.to_char(${SQL_NOW}, 'YYYYMMDD\"T\"HH24MISS\"Z\"') WHERE ${ACCT_STAFF} AND NOT ${ACCT_KEEPER} AND NOT ${ACCT_HELD};"
  [ "$P" = no ] || sql+=" DELETE FROM public.passkeys p USING public.users u WHERE p.user_id = u.id AND ${ACCT_HELD};"
  sql+=" COMMIT;"
  if run_sql_keep "$sql"; then
    say "    held: staff accounts' passwords and passkeys"
    HOLD_STATE=held
  else
    warn "error: could not hold the staff accounts; none was held"
    HOLD_STATE=failed
  fi
  return 0
}

# Ends stored access in every table that can safely be updated, each in its
# own transaction, and tries all five even when one fails. Returns 0 only if
# every table Kiln needs was there in a usable shape and every update
# committed.
end_access() {
  local ok=0
  if ! read_inventory; then
    warn "error: could not read the target's tokens, api_keys, invitations, updater_credentials and upgrade_requests tables"
    return 1
  fi
  end_table tokens "$HAS_TOKENS" "$SQL_END_TOKENS" || ok=1
  end_table api_keys "$HAS_KEYS" "$SQL_END_KEYS" || ok=1
  end_table invitations "$HAS_INVITES" "$SQL_END_INVITES" || ok=1
  end_table updater_credentials "$HAS_UPDATER" "$SQL_END_UPDATER" || ok=1
  end_table upgrade_requests "$HAS_UPGRADES" "$SQL_END_UPGRADES" || ok=1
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
  local sql out expected held_re
  if ! read_inventory; then
    warn "error: the access check could not read the target's tables"
    return 1
  fi
  if [ "$HAS_TOKENS" != yes ] || [ "$HAS_MIGRATIONS" != yes ] ||
    [ "$HAS_KEYS" = bad ] || [ "$HAS_INVITES" = bad ] ||
    [ "$HAS_UPDATER" = bad ] || [ "$HAS_UPGRADES" = bad ]; then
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
  if [ "$HAS_UPDATER" = yes ]; then
    sql+=" || ' updater_credentials=' || (SELECT pg_catalog.count(*) FROM public.updater_credentials WHERE ${SQL_UPDATER_LIVE})::text"
    expected+=" updater_credentials=0"
  else
    sql+=" || ' updater_credentials=absent'"
    expected+=" updater_credentials=absent"
  fi
  if [ "$HAS_UPGRADES" = yes ]; then
    sql+=" || ' upgrade_requests=' || (SELECT pg_catalog.count(*) FROM public.upgrade_requests WHERE ${SQL_UPGRADES_LIVE})::text"
    expected+=" upgrade_requests=0"
  else
    sql+=" || ' upgrade_requests=absent'"
    expected+=" upgrade_requests=absent"
  fi
  sql+=" || ' migration=' || (SELECT pg_catalog.count(*) FROM public.schema_migrations WHERE version = 20260621222514)::text"
  expected+=" migration=1"
  # Once accounts were held, the check also reads them again, from a fresh
  # inventory: no staff account but the kept admin is left unheld, no held
  # account has a passkey, and the kept admin is still exactly one usable
  # standing admin. `held=` is a count of every held account, printed apart.
  if [ "$HOLD_STATE" = held ]; then
    if ! read_account_inventory; then
      warn "error: the access check could not read the target's account tables"
      return 1
    fi
    sql+=" || ' unheld_staff=' || (SELECT pg_catalog.count(*) FROM public.users u WHERE ${ACCT_STAFF} AND NOT ${ACCT_KEEPER} AND NOT ${ACCT_HELD})::text"
    expected+=" unheld_staff=0"
    if [ "$P" = yes ]; then
      sql+=" || ' held_passkeys=' || (SELECT pg_catalog.count(*) FROM public.passkeys p JOIN public.users u ON u.id = p.user_id WHERE ${ACCT_HELD})::text"
      expected+=" held_passkeys=0"
    else
      sql+=" || ' held_passkeys=absent'"
      expected+=" held_passkeys=absent"
    fi
    if [ -n "$KEEP_ADMIN" ]; then
      sql+=" || ' keeper=' || (SELECT pg_catalog.count(*) FROM public.users u WHERE ${ACCT_KEEPER})::text"
      expected+=" keeper=1"
    else
      sql+=" || ' keeper=none'"
      expected+=" keeper=none"
    fi
    sql+=" || ' held=' || (SELECT pg_catalog.count(*) FROM public.users u WHERE ${ACCT_HELD})::text;"
    if ! out="$(query_sql_keep "$sql")"; then
      warn "error: the access check could not run"
      return 1
    fi
    held_re="^${expected} held=([0-9]+)\$"
  else
    sql+=";"
    if ! out="$(query_sql "$sql")"; then
      warn "error: the access check could not run"
      return 1
    fi
    held_re="^${expected}\$"
  fi
  if ! [[ "$out" =~ $held_re ]]; then
    case "$out" in
      "tokens="*) warn "error: the access check found live access or unheld accounts: ${out}" ;;
      *) warn "error: the access check returned an unexpected result" ;;
    esac
    return 1
  fi
  say "    checked: ${expected}"
  if [ "$HOLD_STATE" = held ]; then say "    held: ${BASH_REMATCH[1]} accounts"; fi
  return 0
}

# Ends access, holds the staff accounts (unless RESTORE_KEEP_ACCOUNTS=1),
# then checks both on new connections. Sets ACCESS_OK=1 only when all of it
# succeeded, or when the hold was skipped for want of a kept admin
# (HOLD_STATE=no_keeper, exit 5) and the rest succeeded.
end_and_check_access() {
  local ended=0
  ACCESS_OK=0
  HOLD_STATE=""
  say "==> Ending stored access (sessions, sign-in links, API keys, invitations, updater credentials, upgrade requests)"
  end_access || ended=1
  if [ "$HOLD" = 1 ]; then hold_accounts; fi
  say "==> Checking that none is left"
  if check_access && [ "$ended" = 0 ] && [ "$HOLD_STATE" != failed ]; then ACCESS_OK=1; fi
}

# Prints the success line, or exits 4 when it cannot be written: automation
# that sees exit 0 must also be able to see the line.
print_access_status() {
  local status="ended-held-and-checked"
  [ "$HOLD" = 1 ] || status="ended-and-checked-accounts-kept"
  if [ "$STDOUT_LOST" = 0 ] &&
    (printf '%s\n' "KILN_RESTORE_ACCESS_STATUS=${status}" 2>/dev/null); then
    return 0
  fi
  warn "error: old access was ended and checked, but this script's status line could not be written"
  exit 4
}

# After the cleanup, the hold and the check: exits 3 when old access may
# still work or the accounts may not be held, then 5 when nothing was held
# for want of the kept admin. Otherwise sets ACCESS_STATE=ended and returns.
finish_access() {
  if [ "$ACCESS_OK" != 1 ]; then
    ACCESS_STATE=unsafe
    access_may_still_work
    exit 3
  fi
  if [ "$HOLD_STATE" = no_keeper ]; then
    ACCESS_STATE=no_keeper
    accounts_not_held
    exit 5
  fi
  ACCESS_STATE=ended
}

# Sets the final state after a restore's cleanup, hold and check, and exits on
# every outcome but success: 3, then 5, then 128+N, then 2.
finish_restore() {
  finish_access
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
  local rc=0 st
  if [ "$ENCRYPTED_DUMP" = 1 ]; then
    age_decrypt -- "$1" 2>/dev/null | drained pg_restore --list 2>&1 >/dev/null | sanitize_errors || {
      st=("${PIPESTATUS[@]}")
      rc="${st[1]}"
      [ "${st[0]}" = 0 ] || rc=1
    }
  else
    pg_restore --list "$1" 2>&1 >/dev/null | sanitize_errors || rc=${PIPESTATUS[0]}
  fi
  [ "$rc" = 0 ] || die "pg_restore cannot read $(basename -- "$1") — nothing was restored or ended"
}

confirm() {
  local reply=""
  if [ "$HOLD" = 0 ]; then accounts_kept_banner; fi
  if [ "${RESTORE_CONFIRM:-}" != "yes" ]; then
    warn "About to RESTORE OVER database '${TARGET_DB}' — existing objects will be dropped." \
      "Every session, sign-in link, API key and invitation in it will then be ended, even if" \
      "the restore reports errors. Stop every Kiln server and worker using it first."
    if [ "$HOLD" = 1 ]; then
      warn "Every staff account in it except the admin RESTORE_KEEP_ADMIN names will then be" \
        "held: its password stops working and its passkeys are deleted until an" \
        "administrator approves it. Roles, memberships and second factors are kept."
    fi
    warn "Type the database name to continue: "
    read -r reply || true
    [ "$reply" = "$TARGET_DB" ] || die "confirmation did not match — nothing was restored or ended"
  fi
}

# $1 = dump file. The load, then the cleanup and the check, whatever the load
# returned. createdb is best-effort (target may exist / role may lack
# CREATEDB), on the target's own server; the connection check after it is
# what must pass.
do_restore() {
  local dump="$1"
  target_admin createdb --no-password || say "    (createdb skipped — assuming ${TARGET_DB} exists)"
  preflight_connect

  begin_pending
  say "==> pg_restore $(basename "$dump") → ${TARGET_DB}"
  # --clean --if-exists: idempotent over a previous restore. --no-owner /
  # --no-privileges mirrors how the dump was taken.
  LOAD_RC=0
  if [ "$ENCRYPTED_DUMP" = 1 ]; then
    # The decrypted bytes go straight into pg_restore: none reach the disk.
    local st
    age_decrypt -- "$dump" 2>/dev/null |
      pg_tool pg_restore --no-owner --no-privileges --clean --if-exists --no-password \
        --dbname="$PG_CONN_URL" 2>&1 >/dev/null | sanitize_errors || {
      st=("${PIPESTATUS[@]}")
      LOAD_RC="${st[1]}"
      if [ "${st[0]}" != 0 ]; then
        warn "age stopped part way through decrypting $(basename -- "$dump") (exit ${st[0]}), so pg_restore got only part of it: did the file change since it was checked?"
        [ "$LOAD_RC" != 0 ] || LOAD_RC=1
      fi
    }
  else
    pg_tool pg_restore --no-owner --no-privileges --clean --if-exists --no-password \
      --dbname="$PG_CONN_URL" "$dump" 2>&1 >/dev/null | sanitize_errors || LOAD_RC=${PIPESTATUS[0]}
  fi
  if [ "$LOAD_RC" = 0 ]; then say "    done."; fi
  end_and_check_access
}

# $1 = an address. Compared byte by byte (LC_ALL=C), so a character outside
# printable ASCII is refused, whatever the locale.
valid_keep_address() {
  local LC_ALL=C
  [ "${#1}" -le 254 ] || return 1
  case "$1" in
    *[!!-~]* | *[\'\"\\]* | *@*@*) return 1 ;;
    ?*@?*) return 0 ;;
  esac
  return 1
}

# $1 = the command. Reads RESTORE_KEEP_ADMIN and RESTORE_KEEP_ACCOUNTS before
# anything is changed, and refuses (exit 1) on a value it cannot use. Never
# prints the address, even a refused one.
parse_account_env() {
  local keep="${RESTORE_KEEP_ADMIN:-}" opt="${RESTORE_KEEP_ACCOUNTS:-}"
  if [ -n "$opt" ]; then
    [ "$opt" = 1 ] || die "RESTORE_KEEP_ACCOUNTS accepts only 1 — ${NOTHING_CHANGED}"
    [ -z "$keep" ] ||
      die "RESTORE_KEEP_ADMIN and RESTORE_KEEP_ACCOUNTS=1 contradict each other: set one of them — ${NOTHING_CHANGED}"
    HOLD=0
    return 0
  fi
  HOLD=1
  if [ -z "$keep" ]; then
    [ "$1" = drill ] && return 0
    die "RESTORE_KEEP_ADMIN is required: the email of an admin in the restored database, whose account stays usable while every other staff account is held. Or set RESTORE_KEEP_ACCOUNTS=1 to hold none, for a routine restore only (docs/backups.md) — ${NOTHING_CHANGED}"
  fi
  valid_keep_address "$keep" ||
    die "RESTORE_KEEP_ADMIN is not an address this script accepts: printable ASCII, at most 254 bytes, exactly one @, no space, quote or backslash — ${NOTHING_CHANGED}"
  KEEP_ADMIN="$keep"
}

# Common to db, drill and end-access ($1): the URL, split and named, and the
# account variables.
setup_target() {
  trap_signals
  require RESTORE_DATABASE_URL
  pg_conn_split "$RESTORE_DATABASE_URL"
  [ -z "$PG_CONN_ERROR" ] || die "RESTORE_DATABASE_URL $PG_CONN_ERROR"
  target_db_name "$RESTORE_DATABASE_URL"
  parse_account_env "$1"
  check_psql_version
  psql_args
}

cmd_db() {
  if [ -f "${1:-}" ]; then prepare_encrypted_dump "$1"; fi
  setup_target db
  local dump="${1:-}"
  [ -n "$dump" ] || die "usage: $0 db <dump-file>"
  [ -f "$dump" ] || die "no such file: $dump"
  verify_dump "$dump"
  if [ "$ENCRYPTED_DUMP" = 1 ]; then authenticate_encrypted "$dump" "nothing was restored"; fi
  preflight_dump "$dump"
  confirm
  do_restore "$dump"
  finish_restore
  if [ "$HOLD" = 1 ]; then
    say "" \
      "==> Restore complete: the stored access it brought back has been ended, and" \
      "    every staff account but the admin RESTORE_KEEP_ADMIN names is held." \
      "    Before serving from this database:" \
      "    * serve it only with this release of Kiln or a later one: an older" \
      "      release refuses a held account's password and passkeys but not its" \
      "      sign-in links or SSO (docs/backups.md)" \
      "    * sign in as the kept admin and approve the held accounts you trust" \
      "      (/editor/accounts): each is emailed a link to set a new password;" \
      "      roles, memberships and second factors came back from the backup"
  else
    say "" \
      "==> Restore complete, and the stored access it brought back has been ended." \
      "    Before serving from this database:" \
      "    * review the accounts it restored: passwords, passkeys, second factors," \
      "      roles and memberships came back from the backup unchanged"
  fi
  say "    * boot with the SAME SECRET_KEY_BASE the backup was taken under —" \
    "      database-stored keys (e.g. the DKIM private key) are encrypted with a" \
    "      key derived from it and are unrecoverable under a new one" \
    "    * run migrations if the code is newer than the dump (bin/migrate)" \
    "    * restore/point media storage (restore.sh media, or the S3 bucket)" \
    "    * issue new API keys and resend invitations where they are still wanted" \
    "    See docs/backups.md → \"Restore runbook\"."
  [ "$HOLD" = 1 ] || accounts_kept_banner
  print_access_status
}

# Ends the stored access in the target without restoring anything: for a
# restore made another way, or one that stopped before its check passed.
cmd_end_access() {
  NOTHING_CHANGED="nothing was ended"
  setup_target end-access
  local got active counts reply="" phrase krc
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
    counts="tables: tokens=${HAS_TOKENS} api_keys=${HAS_KEYS} invitations=${HAS_INVITES} updater_credentials=${HAS_UPDATER} upgrade_requests=${HAS_UPGRADES}"
  else
    counts="the tables could not be read"
  fi
  # The kept admin is looked up before the prompt: with no usable one,
  # nothing is ended or held.
  if [ "$HOLD" = 1 ]; then
    read_account_inventory ||
      die "the accounts in ${TARGET_DB} cannot be held (see above): set RESTORE_KEEP_ACCOUNTS=1 to end the stored access without holding them — nothing was ended"
    krc=0
    check_keeper || krc=$?
    case "$krc" in
      0) ;;
      1) die "RESTORE_KEEP_ADMIN names no usable standing admin in ${TARGET_DB}: ${KEEPER_REASON} — nothing was ended" ;;
      *) die "could not look up the admin RESTORE_KEEP_ADMIN names — nothing was ended" ;;
    esac
  fi
  phrase="END ALL ACCESS IN ${TARGET_DB}"
  warn "This ends ALL stored access in database '${TARGET_DB}' (${counts}):" \
    "every session, sign-in link and remember-me token, every API key, every" \
    "pending invitation, every credential of the updater and every open upgrade" \
    "request, including any issued since it was restored."
  if [ "$HOLD" = 1 ]; then
    warn "It also holds every staff account but the admin RESTORE_KEEP_ADMIN names," \
      "including any approved since the restore: their passwords stop working and" \
      "their passkeys are deleted until an administrator approves them. Roles," \
      "memberships and second factors are not changed."
  else
    accounts_kept_banner
    warn "Passwords, passkeys and roles are not changed."
  fi
  warn "Stop every Kiln server using it first, and check that no pg_restore is" \
    "still running (this script can't see them all)." \
    "Type ${phrase} to continue: "
  read -r reply || true
  [ "$reply" = "$phrase" ] || die "confirmation did not match — nothing was ended"

  ACCESS_STATE=pending
  end_and_check_access
  finish_access
  if [ -n "$SIGNALED" ]; then
    say_both "" "Interrupted (signal ${SIGNALED}). Old access was ended and checked."
    exit $((128 + SIGNALED))
  fi
  if [ "$HOLD" = 1 ]; then
    say "" "==> Old access ended, and every staff account but the kept admin held; both" \
      "    checked. This checks access only, not whether the data is complete." \
      "    Approve the held accounts you trust in /editor/accounts before reopening;" \
      "    running end-access again holds every staff account again (docs/backups.md)."
  else
    say "" "==> Old access ended and checked. This checks access only, not whether the" \
      "    data is complete; review the accounts before reopening (docs/backups.md)."
    accounts_kept_banner
  fi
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

db_name_re='^kiln-db-([0-9]{8}-[0-9]{6})\.dump(\.age)?$'

# An encrypted backup file is its plaintext name with `.age` appended (#3824).
# In a variable: bash 3.2 reads a quoted right-hand side of `=~` literally.
age_suffix_re='\.age$'

# Refuse encrypted files $3... (#3824) when no key is set (find_identity):
# one line per file with the command that decrypts it, then one on
# what to run next. $1 = the sidecar that was checked just now (empty: none was
# beside them), $2 = what to add to that line (may be empty). Exits 1.
refuse_encrypted() {
  local sidecar="$1" extra="$2" f name what="file" was="was" it="It" lead
  shift 2
  if [ "$#" -ne 1 ]; then
    what="files"
    was="were"
    it="The set"
  fi
  for f in "$@"; do
    name="$(basename -- "$f")"
    warn "${f} is encrypted (age), and no key is set to decrypt it. Set RESTORE_IDENTITY_FILE to the file holding its private key (AGE-SECRET-KEY-PQ-1…) and run this again, or decrypt it into another directory first: age -d -i <key file> -o <dir>/${name%.age} ${f}"
  done
  if [ -n "$sidecar" ]; then
    lead="Its sidecar ${sidecar} lists the encrypted ${what}, which ${was} checked just now"
  else
    lead="${it} has no sidecar"
  fi
  warn "${lead}. If you decrypt by hand, run restore.sh on the decrypted ${what} (from <dir>, which has no sidecar; it warns that there is no checksum, and RESTORE_REQUIRE_CHECKSUM=1 refuses it)${extra}."
  exit 1
}

# `db` and `drill` given an encrypted dump ($1): checked against its sidecar
# when one is beside it (verify_dump, which dies on a mismatch), then refused,
# before the target is read or anything is restored. Any other dump returns.
refuse_encrypted_dump() {
  local dir base sidecar=""
  [[ "$1" =~ $age_suffix_re ]] || return 0
  dir="$(cd -- "$(dirname -- "$1")" && pwd -P)"
  base="$(basename -- "$1")"
  if [[ "$base" =~ $db_name_re ]]; then
    sidecar="kiln-db-${BASH_REMATCH[1]}.sha256"
    if [ -e "${dir}/${sidecar}" ] || [ -L "${dir}/${sidecar}" ]; then
      verify_dump "$1"
    else
      sidecar=""
    fi
  fi
  refuse_encrypted "$sidecar" " — nothing was restored" "$1"
}

# --- decrypting (#3824) ------------------------------------------------------
# Where the private key comes from: RESTORE_IDENTITY_FILE, else the backup
# node's own BACKUP_ENCRYPTION_KEY_FILE or BACKUP_ENCRYPTION_KEY (key mode).
# Only age reads it: identity_text hands it over through a pipe (the printf
# builtin for the value form), so it is never in a command line, never in this
# script's output and never written to disk. Returns 1 when no key is set;
# dies when one is set but unusable. $1 = what to add to an error.
IDENTITY_SOURCE=""
IDENTITY_FILE=""
# $1 is set and not only whitespace (a blank key variable counts as unset,
# as the app treats it).
nonblank() { [ -n "${1//[[:space:]]/}" ]; }
find_identity() {
  local file
  if nonblank "${RESTORE_IDENTITY_FILE:-}"; then
    IDENTITY_SOURCE=RESTORE_IDENTITY_FILE
    file="$RESTORE_IDENTITY_FILE"
  elif nonblank "${BACKUP_ENCRYPTION_KEY_FILE:-}" && nonblank "${BACKUP_ENCRYPTION_KEY:-}"; then
    die "both BACKUP_ENCRYPTION_KEY and BACKUP_ENCRYPTION_KEY_FILE are set: unset one, or set RESTORE_IDENTITY_FILE — $1"
  elif nonblank "${BACKUP_ENCRYPTION_KEY_FILE:-}"; then
    IDENTITY_SOURCE=BACKUP_ENCRYPTION_KEY_FILE
    file="$BACKUP_ENCRYPTION_KEY_FILE"
  elif nonblank "${BACKUP_ENCRYPTION_KEY:-}"; then
    IDENTITY_SOURCE=BACKUP_ENCRYPTION_KEY
    return 0
  else
    return 1
  fi
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    die "${IDENTITY_SOURCE} does not name a readable file — $1"
  fi
  IDENTITY_FILE="$file"
}

# The key, each line trimmed as the app trims it (a stray space or CR would
# otherwise make age refuse a key the node boots with). Only ever piped.
identity_text() {
  if [ "$IDENTITY_SOURCE" = BACKUP_ENCRYPTION_KEY ]; then
    printf '%s\n' "$BACKUP_ENCRYPTION_KEY"
  else
    cat -- "$IDENTITY_FILE"
  fi | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
}

# The key ids of the key in use (sha256: + the SHA-256 of its public
# recipient, as Kiln records them), comma-separated; for error messages.
identity_key_ids() {
  local r ids=""
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    ids="${ids:+${ids}, }sha256:$(printf '%s' "$r" | sha256_hex)"
  done < <(identity_text | age-keygen -y 2>/dev/null || true)
  printf '%s' "${ids:-unknown}"
}

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | cut -d' ' -f1
  else
    shasum -a 256 | cut -d' ' -f1
  fi
}

# age 1.3 or later: a round trip through a throwaway post-quantum key, which an
# older age (Debian 13's apt package is 1.2) cannot make. $1 = what to add to
# an error.
AGE_CHECKED=0
require_age() {
  local k r out=""
  [ "$AGE_CHECKED" = 0 ] || return 0
  if ! command -v age >/dev/null 2>&1 || ! command -v age-keygen >/dev/null 2>&1; then
    die "age is not installed: decrypting a backup needs age 1.3 or later and age-keygen on PATH (docs/backups.md, \"Restoring an encrypted backup\") — $1"
  fi
  if k="$(age-keygen -pq 2>/dev/null)" && r="$(printf '%s\n' "$k" | age-keygen -y 2>/dev/null)"; then
    out="$(printf ok | age -r "$r" 2>/dev/null | age -d -i <(printf '%s\n' "$k") 2>/dev/null)" || out=""
  fi
  [ "$out" = ok ] ||
    die "this age ($(age --version 2>/dev/null || echo "version unknown")) cannot read post-quantum keys: decrypting a backup needs age 1.3 or later (docs/backups.md, \"Restoring an encrypted backup\") — $1"
  AGE_CHECKED=1
}

# age -d with the key, for file $1 and any options before it. Once loading has
# started a hangup no longer stops it, as pg_tool does for pg_restore: either
# end of the pipe dying would cut the restore short.
age_decrypt() {
  (
    if [ "$ACCESS_STATE" = pending ]; then trap '' HUP; fi
    exec age -d -i <(identity_text) "$@"
  )
}

# Runs "$@" on stdin, then reads the rest of stdin into nothing: a reader that
# stops early (pg_restore --list reads only the table of contents) must not
# leave age to die of SIGPIPE, or a good file would fail and, with age's status
# ignored, a truncated one would pass.
drained() {
  local s=0
  "$@" || s=$?
  cat >/dev/null
  return "$s"
}

# Decrypts $1 into nothing: every chunk is authenticated and the end is
# checked, so a wrong key, a damaged file or a truncated one stops here, before
# anything reads its contents. $2 = what to add to an error.
authenticate_encrypted() {
  local err name why
  name="$(basename -- "$1")"
  say "==> Decrypting ${name} to check it (key from ${IDENTITY_SOURCE})"
  if ! err="$(age_decrypt -o /dev/null -- "$1" 2>&1)"; then
    case "$err" in
      *"no identity matched"*)
        why="it was encrypted to another key (this one's key id is $(identity_key_ids)), or its header is damaged"
        ;;
      *'reading "/dev/fd'* | *"malformed secret key"* | *"unknown identity type"* | *"no identities"* | *"no secret keys"*)
        why="the key in ${IDENTITY_SOURCE} could not be read: it must hold an age post-quantum identity (AGE-SECRET-KEY-PQ-1…)"
        ;;
      *) why="the file is damaged or cut short" ;;
    esac
    err="$(printf '%s\n' "$err" | sed -n 's/^age: error: //p' | head -n 1)"
    die "could not decrypt ${name}: ${why} (age: ${err:-failed}) — $2"
  fi
}

# db and drill given an encrypted dump ($1): refused, as before, when no key is
# set; otherwise age is checked now, before the target is read.
ENCRYPTED_DUMP=0
prepare_encrypted_dump() {
  [[ "$1" =~ $age_suffix_re ]] || return 0
  find_identity "nothing was restored" || refuse_encrypted_dump "$1"
  require_age "nothing was restored"
  ENCRYPTED_DUMP=1
}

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
MEDIA_ENCRYPTED=0
unsafe_members() {
  if [ "$MEDIA_ENCRYPTED" = 1 ]; then
    age_decrypt -- "$1" 2>/dev/null | drained tar -tzf - >"$LIST_TMP" || return 2
    age_decrypt -- "$1" 2>/dev/null | drained tar -tvzf - >"${LIST_TMP}.v" || return 2
  else
    tar -tzf "$1" >"$LIST_TMP" || return 2
    tar -tvzf "$1" >"${LIST_TMP}.v" || return 2
  fi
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

media_name_re='^kiln-media-([0-9]{8}-[0-9]{6})(\.part([0-9]{2,}))?\.tar\.gz(\.age)?$'
# What follows a stamp prefix in a set's file name.
media_rest_re='^(\.part[0-9]{2,})?\.tar\.gz(\.age)?$'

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
        if [[ "$rest" =~ $media_rest_re ]]; then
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

  # --- one set is all encrypted (`.age`, #3824) or none ---
  local plain=0 encrypted=0
  while IFS= read -r name; do
    if [[ "$name" =~ $age_suffix_re ]]; then encrypted=1; else plain=1; fi
  done <<<"$MEDIA_NAMES"
  if [ "$plain" = 1 ] && [ "$encrypted" = 1 ]; then
    die "refusing to mix encrypted (.age) and plaintext archives in one set — nothing was extracted"
  fi

  # --- order numerically, then require 01..N with no gap and no duplicate ---
  local sorted
  if [ "$kind" = parts ]; then
    sorted="$(printf '%s\n' "$MEDIA_NAMES" |
      sed -E 's/^kiln-media-[0-9]{8}-[0-9]{6}\.part([0-9]+)\.tar\.gz(\.age)?$/\1 &/' |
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

  # --- an encrypted set needs a key (or is refused below) ---
  local have_key=0
  if [ "$encrypted" = 1 ] && find_identity "nothing was extracted"; then
    have_key=1
  fi

  # --- checksums, before anything is extracted ---
  local sidecar="" sidecar_path checked=""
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
    checked="$sidecar"
  elif [ "$encrypted" = 0 ] || [ "$have_key" = 1 ]; then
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

  # --- an encrypted set with no key: checked against its sidecar above, never read ---
  if [ "$encrypted" = 1 ] && [ "$have_key" = 0 ]; then
    local extra="" files=()
    if [ "$kind" = parts ]; then
      extra="; a part set restored that way also needs RESTORE_ALLOW_PARTS_WITHOUT_CHECKSUM=1"
    fi
    while IFS= read -r name; do
      files+=("${MEDIA_DIR_SRC}/${name}")
    done <<<"$sorted"
    refuse_encrypted "$checked" "${extra} — nothing was extracted" "${files[@]}"
  fi

  # --- an encrypted set: every part authenticated before any is read ---
  if [ "$encrypted" = 1 ]; then
    require_age "nothing was extracted"
    MEDIA_ENCRYPTED=1
    while IFS= read -r name; do
      authenticate_encrypted "${MEDIA_DIR_SRC}/${name}" "nothing was extracted"
    done <<<"$sorted"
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
    if [ "$MEDIA_ENCRYPTED" = 1 ]; then
      age_decrypt -- "${MEDIA_DIR_SRC}/${name}" 2>/dev/null | drained tar -xzf - -C "$RESTORE_MEDIA_DIR" ||
        die "decrypting or extracting ${name} failed part way — ${RESTORE_MEDIA_DIR} may hold part of this set"
    else
      tar -xzf "${MEDIA_DIR_SRC}/${name}" -C "$RESTORE_MEDIA_DIR"
    fi
  done <<<"$sorted"
  echo "    done."
}

cmd_drill() {
  if [ -f "${1:-}" ]; then prepare_encrypted_dump "$1"; fi
  setup_target drill
  local dump="${1:-}"
  [ -n "$dump" ] || die "usage: $0 drill <dump-file>"
  [ -f "$dump" ] || die "no such file: $dump"

  # In any case, as staging.sh reads its own markers.
  local lower
  lower="$(printf '%s' "$TARGET_DB" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    *drill* | *staging* | *scratch* | *tmp*) ;;
    *) die "drill target '${TARGET_DB}' must look throwaway (contain drill/staging/scratch/tmp, in any case) — never drill against production" ;;
  esac

  verify_dump "$dump"
  if [ "$ENCRYPTED_DUMP" = 1 ]; then authenticate_encrypted "$dump" "nothing was restored"; fi
  preflight_dump "$dump"
  if [ "$HOLD" = 0 ]; then accounts_kept_banner; fi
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
    "    keys, invitations) was ended on purpose, as in a real restore."
  if [ "$HOLD" = 1 ]; then
    say "    Its staff accounts were held too, as in a real restore."
  fi
  # The drop names the drill's own server, as createdb reached it (#3329).
  local drop_db
  drop_db="$(shell_quote "$(target_maintenance_db postgres)")"
  say "    * To poke at it with a real instance, scrub it first (it holds prod PII):" \
    "        STAGING_DATABASE_URL=\"${PG_CONN_DISPLAY_URL}\" ./scripts/staging.sh scrub" \
    "      (password not shown: put it back in the URL, or export PGPASSWORD)" \
    "    * Tear down when done, on the server RESTORE_DATABASE_URL names:" \
    "        dropdb --maintenance-db=${drop_db} -- $(shell_quote "$TARGET_DB")" \
    "      (password not shown: export PGPASSWORD)" \
    "    Record the drill (date, backup file, outcome) per docs/backups.md."
  [ "$HOLD" = 1 ] || accounts_kept_banner
  print_access_status
}

case "${1:-}" in
  db) shift; cmd_db "$@" ;;
  media) shift; cmd_media "$@" ;;
  drill) shift; cmd_drill "$@" ;;
  end-access) shift; cmd_end_access "$@" ;;
  *) die "usage: $0 {db|drill} <dump> | media <archive|part|stamp-prefix>... | end-access (db and end-access need RESTORE_KEEP_ADMIN=<an admin's email> or RESTORE_KEEP_ACCOUNTS=1)" ;;
esac
