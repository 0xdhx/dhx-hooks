#!/usr/bin/env bash
# report-rehearsal-result.sh
#
# Reports the weekly mirror rehearsal's result to a healthchecks.io check, so that a
# red or missing rehearsal reaches a person instead of sitting unread in Actions.
#
# WHY THIS EXISTS. The `publish-mirror` workflow's scheduled rehearsal failed on
# 2026-11-02, 11-09 and 11-16 and nobody saw it for fifteen days: the workflow's
# header called the weekly run a detector, and nothing read its conclusion. A check
# that alarms on a received failure AND on silence is the fleet's existing answer to
# that shape (cross-repo `docs/patterns/2026-08-07-solo-dev-watchdog-placement.md`),
# because it also catches the run that never starts.
#
# WHAT IT SENDS, AND WHEN. Decided 2026-11-17 (docs/decisions.md, same date):
#
#   ref is not refs/heads/main                -> nothing   (a side branch never touches the check)
#   schedule, attempt 1, result success       -> success ping
#   schedule, attempt 1, any other result     -> failure ping (alarms at run end)
#   any other run (manual, or a rerun), success -> success ping (a proven fix clears the alarm)
#   any other run, any other result           -> nothing   (a person's red run never pages)
#
# The schedule's own first attempt is the only run that may report red. A run a person
# starts reports green only: without that, a check left red after a fixed failure stays
# red, and healthchecks.io does not alert again while a check stays down, so the next
# Monday's different failure would be silent.
#
# KNOWN GAP, accepted. A person's green run landing between the cron time and that
# week's delayed scheduled run satisfies the check's deadline; if the scheduled run
# then never starts, that week's miss is not alarmed.
#
# THE URL IS A BEARER CAPABILITY: anyone holding it can mark the check green or red.
# It arrives in the environment (MIRROR_REHEARSAL_HC_URL), never as an argument, and
# reaches curl on stdin (`-K -`), so it appears in no process table and no log line.
# It must be a healthchecks.io ping URL and nothing else: the pattern below pins the
# whole value, so no other host, scheme, query or curl option can ride in on it.
#
# USAGE
#   MIRROR_REHEARSAL_HC_URL=... report-rehearsal-result.sh <ref> <event> <attempt> <result>
#   report-rehearsal-result.sh --plan <ref> <event> <attempt> <result>
#       prints the decision (success | fail | none) and exits 0; sends nothing and
#       needs no URL. tests/probes/probe-report-rehearsal-result.sh drives this.
#
# EXIT CODES
#   0  sent, or nothing was owed
#   1  a ping was owed and the URL is missing or malformed, or delivery failed
#   2  usage
#
# Reference: docs/scripts-reference.md § report-rehearsal-result.sh

set -uo pipefail

PLAN_ONLY=0
if [[ "${1:-}" == "--plan" ]]; then
  PLAN_ONLY=1
  shift
fi

if [[ $# -ne 4 ]]; then
  echo "usage: report-rehearsal-result.sh [--plan] <ref> <event> <attempt> <result>" >&2
  exit 2
fi

REF="$1"
EVENT="$2"
ATTEMPT="$3"
RESULT="$4"

decide() {
  if [[ "$REF" != "refs/heads/main" ]]; then
    echo none
    return
  fi
  if [[ "$EVENT" == "schedule" && "$ATTEMPT" == "1" ]]; then
    if [[ "$RESULT" == "success" ]]; then echo success; else echo fail; fi
    return
  fi
  if [[ "$RESULT" == "success" ]]; then echo success; else echo none; fi
}

ACTION="$(decide)"

if [[ "$PLAN_ONLY" -eq 1 ]]; then
  echo "$ACTION"
  exit 0
fi

echo "report-rehearsal-result: ref=$REF event=$EVENT attempt=$ATTEMPT result=$RESULT -> $ACTION"

if [[ "$ACTION" == "none" ]]; then
  echo "report-rehearsal-result: nothing owed for this run; the check is left alone."
  exit 0
fi

URL="${MIRROR_REHEARSAL_HC_URL:-}"
if [[ -z "$URL" ]]; then
  echo "REFUSE: a $ACTION ping is owed and MIRROR_REHEARSAL_HC_URL is not set." >&2
  echo "        Failing here is deliberate: a reporter that passes without sending" >&2
  echo "        is the silence this script exists to end." >&2
  exit 1
fi

# The whole value, not a prefix: host, then a UUID, or a ping key and a slug.
HC_URL_RE='^https://hc-ping\.com/([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|[A-Za-z0-9_-]{16,64}/[a-z0-9_-]{1,64})$'
if [[ ! "$URL" =~ $HC_URL_RE ]]; then
  echo "REFUSE: MIRROR_REHEARSAL_HC_URL is not a healthchecks.io ping URL (value not shown)." >&2
  exit 1
fi

if [[ "$ACTION" == "fail" ]]; then
  URL="$URL/fail"
fi

if printf 'url = "%s"\n' "$URL" | curl -fsS -m 10 --retry 3 -o /dev/null -K -; then
  echo "report-rehearsal-result: $ACTION ping delivered."
  exit 0
fi

echo "FAIL: the $ACTION ping was not delivered (curl exited non-zero)." >&2
exit 1
