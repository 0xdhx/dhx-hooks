# probe-budget.sh — a probe's declared time budget, sourced by scripts/run-probes.sh (the hermetic
# tier) and scripts/audit-probe-fixtures.sh (the fixture audit). One parser, so a declaration means
# the same thing to both and a malformed one is an error in both (2026-12-12; the parser moved here
# from run-probes.sh unchanged but for the default argument).
#
# A probe declares `SUITE_TIMEOUT: <seconds>` in a `# ` or `// ` header comment (the first match).
#
# probe_budget <file> [default] — prints the declared seconds; <default> (30 when not given) when
# there is no declaration; or MALFORMED:<raw> with status 1 for anything but an integer 1-900.
# Fixture probes that copy run-probes.sh or the audit into a sandbox tree copy this file beside it
# (scripts/lib/), or seed it through tests/probes/lib/gate-fixture-libs.sh.
probe_budget() {
  local file="$1" def="${2:-30}" raw
  raw=$(grep -m1 -oE '^(# |// )SUITE_TIMEOUT: *[^ ]*' "$file" 2>/dev/null | sed -E 's|^(# \|// )SUITE_TIMEOUT: *||')
  if [ -z "$raw" ]; then echo "$def"; return 0; fi
  case "$raw" in
    ''|*[!0-9]*) echo "MALFORMED:$raw"; return 1 ;;
  esac
  if [ "$raw" -lt 1 ] || [ "$raw" -gt 900 ]; then echo "MALFORMED:$raw"; return 1; fi
  echo "$raw"
}
