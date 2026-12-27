defmodule KilnCMS.Test.RestoreStubs do
  @moduledoc """
  A `psql` stand-in for tests of `scripts/restore.sh` that stub the client
  tools on `PATH`.

  It answers the script's own queries the way a healthy, restored Kiln
  database would: the database the URL names, every table present, no live
  access left, the kept admin found once, every staff account held. It logs
  one line per call like the other stubs (`psql`, the `PGPASSWORD` it was
  given or `-`, then each argument), with the SQL after `-c` replaced by a
  short name, since SQL is full of `|`. SQL the script sends on stdin
  (`-f -`, the account hold) is named the same way, as one more field at the
  end of the line, and appended whole to `<log>.sql`.

  `STUB_PSQL_DB` overrides the database it reports, `STUB_PSQL_FAIL` names a
  query (`connect`, `inventory`, `check`, `end:tokens`, `end:api_keys`,
  `end:invitations`, `end:updater_credentials`, `end:upgrade_requests`,
  `accounts`, `keeper`, `hold`) that fails, and
  `STUB_PSQL_CHECK`, `STUB_PSQL_ACCOUNTS` and `STUB_PSQL_KEEPER` replace the
  result of the check, the account inventory and the kept admin's lookup.
  `STUB_PSQL_UPGRADES=absent` answers as a database from before one-button
  upgrades does: no `updater_credentials` and no `upgrade_requests`.
  The lookup reports the length of the `KILN_RESTORE_KEEP_ADMIN` it was
  given, as the real SQL does after `\\getenv`. `psql --version` answers
  `STUB_PSQL_VERSION` (default 18.1) and is not logged.
  """

  @accounts Enum.join(
              ~w(users=r users.id=ok users.email=ok users.hashed_password=ok users.role=ok
                 users.granted_role=ok users.granted_role_expires_at=ok users.audiences=ok
                 users.anonymized_at=ok org_memberships=r org_memberships.user_id=ok
                 org_memberships.role=ok org_memberships.granted_role=ok
                 org_memberships.granted_role_expires_at=ok org_memberships.audiences=ok
                 org_memberships.status=ok passkeys=r passkeys.user_id=ok
                 billing_membership_tiers=r billing_membership_tiers.audience=ok
                 passkeys_migration=1),
              " "
            )

  @doc "What the account inventory returns for a current-shape database."
  @spec accounts() :: String.t()
  def accounts, do: @accounts

  @doc "The stub's script body, logging to `log`."
  @spec psql(Path.t()) :: String.t()
  def psql(log) do
    ~S"""
    #!/bin/sh
    if [ "$1" = "--version" ]; then
      echo "psql (PostgreSQL) ${STUB_PSQL_VERSION:-18.1}"
      exit 0
    fi
    sql=""
    url=""
    prev=""
    keep=""
    stdin=0
    line="psql|${PGPASSWORD--}"
    name_of() {
      case "$1" in
        *kiln-restore:inventory*) echo "<inventory>" ;;
        *kiln-restore:accounts*) echo "<accounts>" ;;
        *kiln-restore:keeper*) echo "<keeper>" ;;
        *kiln-restore:hold*) echo "<hold>" ;;
        *kiln-restore:check*) echo "<check>" ;;
        *pg_stat_activity*) echo "<sessions>" ;;
        *current_database*) echo "<current_database>" ;;
        *"UPDATE public.tokens"*) echo "<end:tokens>" ;;
        *"UPDATE public.api_keys"*) echo "<end:api_keys>" ;;
        *"UPDATE public.invitations"*) echo "<end:invitations>" ;;
        *"UPDATE public.updater_credentials"*) echo "<end:updater_credentials>" ;;
        *"UPDATE public.upgrade_requests"*) echo "<end:upgrade_requests>" ;;
        *) printf '%s\n' "$1" ;;
      esac
    }
    for a in "$@"; do
      if [ "$prev" = "-c" ]; then
        sql="$a"
        a="$(name_of "$a")"
      fi
      if [ "$prev" = "-f" ] && [ "$a" = "-" ]; then stdin=1; fi
      case "$a" in
        --dbname=*) url="${a#--dbname=}" ;;
      esac
      line="$line|$a"
      prev="$a"
    done
    if [ "$stdin" = 1 ]; then
      sql="$(cat)"
      line="$line|$(name_of "$sql")"
      # One line per call: the \getenv line and the SQL, joined.
      printf '%s' "$sql" | tr '\n' ' ' >> "@log@.sql"
      echo >> "@log@.sql"
      # What psql's \getenv would read.
      case "$sql" in
        *"\getenv keep KILN_RESTORE_KEEP_ADMIN"*) keep="${KILN_RESTORE_KEEP_ADMIN-}" ;;
      esac
    fi
    echo "$line" >> "@log@"
    name="${url##*/}"
    name="${name%%\?*}"
    fail() { [ "${STUB_PSQL_FAIL:-}" = "$1" ] && { echo "psql: error: stub refused $1" >&2; exit 2; }; return 0; }
    # The upgrade tables: there and clean, or (STUB_PSQL_UPGRADES=absent) not there.
    up_inventory="updater_credentials=r upgrade_requests=r updater_credentials.revoked_at=ok upgrade_requests.state=ok"
    up_check="updater_credentials=0 upgrade_requests=0"
    if [ "${STUB_PSQL_UPGRADES:-}" = absent ]; then
      up_inventory="updater_credentials=- upgrade_requests=- updater_credentials.revoked_at=- upgrade_requests.state=-"
      up_check="updater_credentials=absent upgrade_requests=absent"
    fi
    case "$sql" in
      *kiln-restore:inventory*)
        fail inventory
        echo "tokens=r api_keys=r invitations=r migrations=r tokens.purpose=ok api_keys.revoked_at=ok invitations.expires_at=ok $up_inventory" ;;
      *kiln-restore:accounts*)
        fail accounts
        echo "${STUB_PSQL_ACCOUNTS:-@accounts@}" ;;
      *kiln-restore:keeper*)
        fail keeper
        echo "${STUB_PSQL_KEEPER:-keep_bytes=${#keep} addr=1 keeper=1}" ;;
      *kiln-restore:hold*) fail hold ;;
      *kiln-restore:check*unheld_staff*)
        fail check
        pk=0
        case "$sql" in *"held_passkeys=absent"*) pk=absent ;; esac
        k=1
        case "$sql" in *"keeper=none"*) k=none ;; esac
        echo "${STUB_PSQL_CHECK:-tokens=0 api_keys=0 invitations=0 $up_check migration=1 unheld_staff=0 held_passkeys=$pk keeper=$k held=2}" ;;
      *kiln-restore:check*)
        fail check
        echo "${STUB_PSQL_CHECK:-tokens=0 api_keys=0 invitations=0 $up_check migration=1}" ;;
      *pg_stat_activity*) echo 0 ;;
      *current_database*)
        fail connect
        echo "${STUB_PSQL_DB:-$name}" ;;
      *"UPDATE public.tokens"*) fail end:tokens ;;
      *"UPDATE public.api_keys"*) fail end:api_keys ;;
      *"UPDATE public.invitations"*) fail end:invitations ;;
      *"UPDATE public.updater_credentials"*) fail end:updater_credentials ;;
      *"UPDATE public.upgrade_requests"*) fail end:upgrade_requests ;;
      "") echo 3 ;;
      *) echo 3 ;;
    esac
    """
    |> String.replace("@log@", log)
    |> String.replace("@accounts@", @accounts)
  end
end
