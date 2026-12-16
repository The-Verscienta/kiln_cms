defmodule KilnCMS.Test.AgeStub do
  @moduledoc """
  A stand-in `age` and `age-keygen` for tests of the backup scripts (#3824),
  so the decrypting paths run where no age 1.3 or later is installed (CI).

  Its "encryption" is no cipher at all: a file is a header line naming the
  recipient, the plaintext, then a trailer line. What it keeps from the real
  tool is what the scripts depend on: `age -d` refuses a key whose recipient
  the header doesn't name ("no identity matched any of the recipients"), and
  a file with no trailer (cut short) or no header (damaged); it reads its
  identity from the `-i` file once, so a process substitution works; it
  writes everything at once and dies of SIGPIPE when its reader stops early;
  `-o /dev/null` and `--` behave as in age. `age-keygen -pq` prints
  `identity/0`, and `-y` maps an identity to its recipient.

  With `STUB_AGE_COUNTER` (a file) set, each `age -d` of a named file is
  counted, and the one numbered `STUB_AGE_FAIL_ON` writes half the
  plaintext and fails, as a file changed after it was checked would.
  An identity file with no `AGE-SECRET-KEY-PQ-1` line is refused as
  unreadable, as age refuses a malformed key.

  `install!/2` with `old: true` installs an age that predates post-quantum
  keys (`age-keygen -pq` is an unknown flag), and `log:` a file each `age`
  call appends its argv to, so a test can show the key was never in one.

  `real_age/0` says whether a real age 1.3 or later is on `PATH`, for tests
  that run the real tool.
  """

  @identity "AGE-SECRET-KEY-PQ-1KILNTESTKEY"
  @other "AGE-SECRET-KEY-PQ-1SOMEOTHERKEY"

  @doc "The identity `age-keygen -pq` prints."
  @spec identity() :: String.t()
  def identity, do: @identity

  @doc "An identity no test file is encrypted to."
  @spec other_identity() :: String.t()
  def other_identity, do: @other

  @doc "The recipient of `identity`, as `age-keygen -y` prints it."
  @spec recipient(String.t()) :: String.t()
  def recipient(identity \\ @identity) do
    "AGE-SECRET-KEY-PQ-1" <> rest = identity
    "age1pq1" <> String.downcase(rest)
  end

  @doc "The key id Kiln records for `identity` (`KilnCMS.Backups.Crypt.key_id/1`)."
  @spec key_id(String.t()) :: String.t()
  def key_id(identity \\ @identity),
    do: "sha256:" <> Base.encode16(:crypto.hash(:sha256, recipient(identity)), case: :lower)

  @doc "`plaintext`, \"encrypted\" by the stub to `recipient`."
  @spec seal(binary(), String.t()) :: binary()
  def seal(plaintext, recipient \\ recipient()),
    do: "FAKEAGE " <> recipient <> "\n" <> plaintext <> "FAKEEND\n"

  @doc "Writes the stubs into `bin`. Options: `old: true`, `log: path`."
  @spec install!(Path.t(), keyword()) :: :ok
  def install!(bin, opts \\ []) do
    write!(Path.join(bin, "age"), age_script(opts[:log]))
    write!(Path.join(bin, "age-keygen"), keygen_script(opts[:old] == true))
  end

  @doc """
  The path of a real age 1.3 or later (one that makes post-quantum keys), or
  nil.
  """
  @spec real_age() :: Path.t() | nil
  def real_age do
    with age when is_binary(age) <- System.find_executable("age"),
         keygen when is_binary(keygen) <- System.find_executable("age-keygen"),
         {_out, 0} <- System.cmd(keygen, ["-pq"], stderr_to_stdout: true) do
      age
    else
      _ -> nil
    end
  end

  defp write!(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o755)
  end

  defp keygen_script(true) do
    """
    #!/bin/sh
    echo 'flag provided but not defined: -pq' >&2
    exit 1
    """
  end

  defp keygen_script(false) do
    ~S"""
    #!/usr/bin/env bash
    set -u
    if [ "${1:-}" = "-pq" ]; then
      echo "# created: 2026-12-16T00:00:00Z"
      echo "# public key: age1pq1kilntestkey"
      echo "AGE-SECRET-KEY-PQ-1KILNTESTKEY"
      exit 0
    fi
    [ "${1:-}" = "-y" ] || { echo "age-keygen stub: unsupported $*" >&2; exit 2; }
    src="${2:--}"
    if [ "$src" = "-" ]; then text="$(cat)"; else text="$(cat -- "$src")"; fi
    found=1
    while IFS= read -r line; do
      case "$line" in
        AGE-SECRET-KEY-PQ-1*)
          printf 'age1pq1%s\n' "$(printf '%s' "${line#AGE-SECRET-KEY-PQ-1}" | tr '[:upper:]' '[:lower:]')"
          found=0
          ;;
      esac
    done <<<"$text"
    exit "$found"
    """
  end

  defp age_script(log) do
    log_line =
      if log,
        do: ~s({ printf 'age'; printf '|%s' "$@"; echo; } >> '#{log}'),
        else: ":"

    ~S"""
    #!/usr/bin/env bash
    set -u
    __LOG__
    mode="" identity="" out="" recipient="" file=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --version) echo "v1.4.0-stub"; exit 0 ;;
        -d) mode=d ;;
        -i) identity="$2"; shift ;;
        -o) out="$2"; shift ;;
        -r) recipient="$2"; mode=e; shift ;;
        --) shift; file="${1:-}"; break ;;
        *) file="$1" ;;
      esac
      shift
    done
    work="$(mktemp "${TMPDIR:-/tmp}/age-stub.XXXXXX")"
    trap 'rm -f -- "$work"' EXIT
    if [ -n "$file" ]; then cat -- "$file" >"$work"; else cat >"$work"; fi
    emit() { if [ -n "$out" ]; then cat >"$out"; else cat; fi; }
    if [ "$mode" = e ]; then
      { printf 'FAKEAGE %s\n' "$recipient"; cat -- "$work"; printf 'FAKEEND\n'; } | emit
      exit 0
    fi
    keys="$(cat -- "$identity")"
    case "$keys" in
      *AGE-SECRET-KEY-PQ-1*) ;;
      *) echo "age: error: reading \"$identity\": malformed secret key: unknown type" >&2; exit 1 ;;
    esac
    header="$(head -n 1 -- "$work")"
    case "$header" in
      "FAKEAGE "*) ;;
      *) echo "age: error: failed to read header: parsing age header: unexpected intro" >&2
         echo "age: report unexpected or unhelpful errors at https://filippo.io/age/report" >&2
         exit 1 ;;
    esac
    matched=1
    while IFS= read -r line; do
      case "$line" in
        AGE-SECRET-KEY-PQ-1*)
          r="age1pq1$(printf '%s' "${line#AGE-SECRET-KEY-PQ-1}" | tr '[:upper:]' '[:lower:]')"
          [ "FAKEAGE $r" = "$header" ] && matched=0
          ;;
      esac
    done <<<"$keys"
    if [ "$matched" != 0 ]; then
      echo "age: error: no identity matched any of the recipients" >&2
      echo "age: report unexpected or unhelpful errors at https://filippo.io/age/report" >&2
      exit 1
    fi
    if [ "$(tail -c 8 -- "$work")" != "FAKEEND" ]; then
      echo "age: error: failed to decrypt and authenticate payload chunk" >&2
      exit 1
    fi
    size="$(wc -c <"$work" | tr -d ' ')"
    skip=$(( ${#header} + 1 ))
    if [ -n "$file" ] && [ -n "${STUB_AGE_COUNTER:-}" ]; then
      n=$(( $(cat -- "$STUB_AGE_COUNTER" 2>/dev/null || echo 0) + 1 ))
      echo "$n" >"$STUB_AGE_COUNTER"
      if [ "$n" = "${STUB_AGE_FAIL_ON:-0}" ]; then
        tail -c +$((skip + 1)) -- "$work" | head -c $(((size - skip - 8) / 2)) | emit
        echo "age: error: failed to decrypt and authenticate payload chunk" >&2
        exit 1
      fi
    fi
    tail -c +$((skip + 1)) -- "$work" | head -c $((size - skip - 8)) | emit
    """
    |> String.replace("__LOG__", log_line)
  end
end
