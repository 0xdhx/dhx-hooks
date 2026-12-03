#!/usr/bin/env bash
# dhx-upstream-approval-record.sh — PostToolUse hook (AskUserQuestion matcher)
# Patterns: HP-009, HP-090, HP-116
#
# Turns the operator's answer to a /dhx:upstream approval question into the record
# the upstream writers require before they send anything. The question's text is
# `Approve packet sha256:<64 hex> <packet path>`; the record comes from the tool's
# own result, never from the agent that asked. The sibling
# dhx-upstream-approval-record.py does the work and holds the contract.
#
# Silent always, exit 0 always. Fail-open here means "record nothing": the writer
# refuses without a record, so it is the fail-closed side.
set -uo pipefail

INPUT=$(cat)
[[ -z "$INPUT" ]] && exit 0

SELF=$(readlink -f "${BASH_SOURCE[0]}")
ANALYZER="${SELF%.sh}.py"
[[ -f "$ANALYZER" ]] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

python3 -B "$ANALYZER" <<<"$INPUT"
exit 0
