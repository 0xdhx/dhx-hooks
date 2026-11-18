#!/usr/bin/env bash
# probe-report-rehearsal-result.sh
#
# Behavioural probe for scripts/report-rehearsal-result.sh — the script the
# `publish-mirror` workflow's `report` job runs to carry the weekly rehearsal's result
# to a healthchecks.io check.
#
# INVARIANT: a red result must reach the check and a green one must not read as red —
# and a run that owes nothing must send nothing. Concretely:
#   - the schedule's first attempt on main reports success as success and anything
#     else (failure, cancelled) as failure;
#   - a run a person starts (manual dispatch, or any rerun) reports success only, so a
#     proven fix clears the alarm and a test failure never pages;
#   - a side branch never touches the check;
#   - when a ping is owed and the URL is missing or is not a healthchecks.io ping URL,
#     the script FAILS rather than passing without sending;
#   - the URL reaches curl on stdin, never as an argument.
#
# WHY IT MATTERS: three scheduled rehearsals failed unread (2026-11-02, 11-09, 11-16).
# A reporter whose mapping drifts (a red sent as green, or nothing sent while exiting 0)
# restores that silence with the workflow still looking wired.
#
# HOW: the decision table is read through the script's own `--plan` mode. The send path
# runs for real against a recording stand-in for curl placed first on PATH in a mktemp
# dir, so no network is touched and the config curl would have read is captured.
#
# Backs: docs/decisions.md 2026-11-17 rehearsal-reader row.
#
# Run: bash tests/probes/probe-report-rehearsal-result.sh
#
# SAFE_FOR_LIVE: yes   (reads one repo script; writes only inside its own mktemp dir;
#                       no network — curl is a recording stand-in on a private PATH.)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="${DHX_PROBE_REPORT_SCRIPT:-$REPO/scripts/report-rehearsal-result.sh}"

PASSED=0
FAILED=0

_assert() { # $1 label, $2 expected, $3 actual
  if [[ "$2" == "$3" ]]; then
    echo "OK   $1"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL $1 (expected [$2], got [$3])"
    FAILED=$((FAILED + 1))
  fi
}

_assert "[1] the reporting script exists" "yes" \
  "$([[ -f "$SCRIPT" ]] && echo yes || echo no)"
if [[ ! -f "$SCRIPT" ]]; then
  echo "---"
  echo "$PASSED passed, $((FAILED + 1)) failed (script missing — remaining checks skipped)"
  exit 1
fi

T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d produced no directory"; exit 1; }
trap 'rm -rf "$T"' EXIT

# --- The decision table --------------------------------------------------------
plan() { bash "$SCRIPT" --plan "$@" 2>&1; }

_assert "[2] schedule, first attempt, success -> success" "success" "$(plan refs/heads/main schedule 1 success)"
_assert "[3] schedule, first attempt, failure -> fail" "fail" "$(plan refs/heads/main schedule 1 failure)"
_assert "[4] schedule, first attempt, cancelled -> fail" "fail" "$(plan refs/heads/main schedule 1 cancelled)"
_assert "[5] manual run, failure -> none (a person's red run never pages)" "none" "$(plan refs/heads/main workflow_dispatch 1 failure)"
_assert "[6] manual run, success -> success (a proven fix clears the alarm)" "success" "$(plan refs/heads/main workflow_dispatch 1 success)"
_assert "[7] rerun of a scheduled run, failure -> none" "none" "$(plan refs/heads/main schedule 2 failure)"
_assert "[8] rerun of a scheduled run, success -> success" "success" "$(plan refs/heads/main schedule 2 success)"
_assert "[9] side branch, manual success -> none (cannot clear the real alarm)" "none" "$(plan refs/heads/side workflow_dispatch 1 success)"
_assert "[10] side branch, any failure -> none" "none" "$(plan refs/heads/side schedule 1 failure)"

# --- The send path, against a recording stand-in for curl -----------------------
mkdir -p "$T/bin"
cat > "$T/bin/curl" <<'STUB'
#!/usr/bin/env bash
# Records what curl was asked to do. Exit status comes from $STUB_CURL_RC.
printf '%s\n' "$*" > "$STUB_DIR/argv"
cat > "$STUB_DIR/stdin"
exit "${STUB_CURL_RC:-0}"
STUB
chmod +x "$T/bin/curl"

GOOD_URL="https://hc-ping.com/01234567-89ab-cdef-0123-456789abcdef"

# stdin is /dev/null on purpose: the stand-in reads its stdin to capture curl's config,
# and a script that stopped piping the URL would otherwise leave it waiting on the
# caller's stdin forever instead of failing [11]-[13] (seen on a mutant, 2026-11-17).
send() { # $1 url ('' = unset), $2 curl rc, then ref event attempt result
  local url="$1" rc="$2"
  shift 2
  rm -f "$T/argv" "$T/stdin"
  if [[ -n "$url" ]]; then
    PATH="$T/bin:$PATH" STUB_DIR="$T" STUB_CURL_RC="$rc" MIRROR_REHEARSAL_HC_URL="$url" \
      bash "$SCRIPT" "$@" > "$T/out" 2>&1 < /dev/null
  else
    env -u MIRROR_REHEARSAL_HC_URL PATH="$T/bin:$PATH" STUB_DIR="$T" STUB_CURL_RC="$rc" \
      bash "$SCRIPT" "$@" > "$T/out" 2>&1 < /dev/null
  fi
  SEND_RC=$?
}
sent() { [[ -f "$T/stdin" ]] && cat "$T/stdin" || echo "<nothing sent>"; }

send "$GOOD_URL" 0 refs/heads/main schedule 1 failure
_assert "[11] a scheduled red sends the failure endpoint and exits 0" "0|url = \"$GOOD_URL/fail\"" "$SEND_RC|$(sent)"

send "$GOOD_URL" 0 refs/heads/main schedule 1 success
_assert "[12] a scheduled green sends the bare URL and exits 0" "0|url = \"$GOOD_URL\"" "$SEND_RC|$(sent)"

_assert "[13] the URL never appears in curl's arguments (it travels on stdin)" "0" \
  "$(grep -c 'hc-ping' "$T/argv" 2>/dev/null | tr -d ' ')"
# Liveness for [13]: the stand-in did record an argument line to search.
_assert "[14] ...and the stand-in recorded the arguments it searched" "yes" \
  "$(grep -qF -- '-K -' "$T/argv" 2>/dev/null && echo yes || echo no)"

send "$GOOD_URL" 0 refs/heads/main workflow_dispatch 1 failure
_assert "[15] a person's red run sends nothing and exits 0" "0|<nothing sent>" "$SEND_RC|$(sent)"

send "$GOOD_URL" 0 refs/heads/side workflow_dispatch 1 success
_assert "[16] a side-branch green sends nothing and exits 0" "0|<nothing sent>" "$SEND_RC|$(sent)"

send "" 0 refs/heads/main schedule 1 failure
_assert "[17] a ping owed with no URL set FAILS and sends nothing" "1|<nothing sent>" "$SEND_RC|$(sent)"

send "" 0 refs/heads/main workflow_dispatch 1 failure
_assert "[18] nothing owed with no URL set still exits 0" "0|<nothing sent>" "$SEND_RC|$(sent)"

send 'https://hc-ping.com/01234567-89ab-cdef-0123-456789abcdef" -o "/tmp/x' 0 refs/heads/main schedule 1 failure
_assert "[19] a URL carrying a quote and a curl option is refused, nothing sent" "1|<nothing sent>" "$SEND_RC|$(sent)"

send "https://example.com/01234567-89ab-cdef-0123-456789abcdef" 0 refs/heads/main schedule 1 failure
_assert "[20] a URL on another host is refused, nothing sent" "1|<nothing sent>" "$SEND_RC|$(sent)"

send "$GOOD_URL?x=1" 0 refs/heads/main schedule 1 success
_assert "[21] a URL with a query string is refused, nothing sent" "1|<nothing sent>" "$SEND_RC|$(sent)"

send "$GOOD_URL" 22 refs/heads/main schedule 1 failure
_assert "[22] a failed delivery exits 1 (the job goes red, never silently green)" "1" "$SEND_RC"

send "$GOOD_URL" 0 refs/heads/main schedule 1 failure
_assert "[23] the URL is never printed to the log" "0" \
  "$(grep -c 'hc-ping' "$T/out" | tr -d ' ')"
# Liveness for [23]: the log it searched is the real run's output.
_assert "[24] ...and the log it searched holds the run's own summary line" "yes" \
  "$(grep -qF 'fail ping delivered' "$T/out" && echo yes || echo no)"

echo "---"
echo "$PASSED passed, $FAILED failed"
[[ "$FAILED" -eq 0 ]] || exit 1
exit 0
