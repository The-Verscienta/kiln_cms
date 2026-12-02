defmodule KilnCMS.Test.RestoreStubs do
  @moduledoc """
  A `psql` stand-in for tests of `scripts/restore.sh` that stub the client
  tools on `PATH`.

  It answers the script's own queries the way a healthy, restored Kiln
  database would: the database the URL names, every table present, no live
  access left. It logs one line per call like the other stubs (`psql`, the
  `PGPASSWORD` it was given or `-`, then each argument), with the SQL after
  `-c` replaced by a short name, since SQL is full of `|`.

  `STUB_PSQL_DB` overrides the database it reports, `STUB_PSQL_FAIL` names a
  query (`connect`, `inventory`, `check`, `end:tokens`, `end:api_keys`,
  `end:invitations`) that fails, and `STUB_PSQL_CHECK` replaces the check's
  result.
  """

  @doc "The stub's script body, logging to `log`."
  @spec psql(Path.t()) :: String.t()
  def psql(log) do
    ~S"""
    #!/bin/sh
    sql=""
    url=""
    prev=""
    line="psql|${PGPASSWORD--}"
    for a in "$@"; do
      if [ "$prev" = "-c" ]; then
        sql="$a"
        case "$a" in
          *kiln-restore:inventory*) a="<inventory>" ;;
          *kiln-restore:check*) a="<check>" ;;
          *pg_stat_activity*) a="<sessions>" ;;
          *current_database*) a="<current_database>" ;;
          *"UPDATE public.tokens"*) a="<end:tokens>" ;;
          *"UPDATE public.api_keys"*) a="<end:api_keys>" ;;
          *"UPDATE public.invitations"*) a="<end:invitations>" ;;
        esac
      fi
      case "$a" in
        --dbname=*) url="${a#--dbname=}" ;;
      esac
      line="$line|$a"
      prev="$a"
    done
    echo "$line" >> "@log@"
    name="${url##*/}"
    name="${name%%\?*}"
    fail() { [ "${STUB_PSQL_FAIL:-}" = "$1" ] && { echo "psql: error: stub refused $1" >&2; exit 2; }; return 0; }
    case "$sql" in
      *kiln-restore:inventory*)
        fail inventory
        echo "tokens=r api_keys=r invitations=r migrations=r tokens.purpose=ok api_keys.revoked_at=ok invitations.expires_at=ok" ;;
      *kiln-restore:check*)
        fail check
        echo "${STUB_PSQL_CHECK:-tokens=0 api_keys=0 invitations=0 migration=1}" ;;
      *pg_stat_activity*) echo 0 ;;
      *current_database*)
        fail connect
        echo "${STUB_PSQL_DB:-$name}" ;;
      *"UPDATE public.tokens"*) fail end:tokens ;;
      *"UPDATE public.api_keys"*) fail end:api_keys ;;
      *"UPDATE public.invitations"*) fail end:invitations ;;
      "") echo 3 ;;
      *) echo 3 ;;
    esac
    """
    |> String.replace("@log@", log)
  end
end
