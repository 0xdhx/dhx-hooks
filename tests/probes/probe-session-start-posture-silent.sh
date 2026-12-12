#!/usr/bin/env bash
# probe-session-start-posture-silent.sh — the REAL SessionStart dispatcher no longer prints the posture
# alarms (GSD secret-guard watch, key coverage, global-file coverage), on a machine where all three
# checks would alarm; the global-file audit still runs there for its pre-filter file write.
# Backs docs/decisions.md 2026-11-21 posture-timer row (design note § 4a rows 6, 21, 22; § 5 F3): those
# alarms go to the hub from the hourly timer (scripts/dhx-posture-watch.sh, probe-posture-watch.sh).
#
# THE FIXTURE MACHINE (a fixture HOME bound into the sandbox): a settings file that registers no GSD
# secret guard and carries no deny or Edit-ask rule, an SSH key pair whose private half no layer covers,
# and no global-instructions canon. CONTROL [C1]-[C3] runs each check directly in the same sandbox and env
# and requires its alarm text, so "the dispatcher printed none" cannot pass on a fixture that provokes
# nothing.
#
# WHAT IT RUNS. `dhx-plugin/plugins/dhx/hooks/session-start.sh` from THIS tree, inside bwrap with `/`
# read-only, a tmpfs /tmp, no network, its own pid namespace — the harness of
# probe-session-start-byte-identity.sh: the dispatcher's hardcoded /home/dhx/.claude/hooks/<x> children
# resolve into the delivered tree's dhx/ (scripts/lib/dhx-delivery.sh dd_live_root), and this tree's
# dhx/ and scripts/ are bind-mounted over that tree's two dirs, so a lane tests its own children. The
# fixture HOME and the dispatcher's cache root are host dirs bound read-write, so the run's timing
# samples and the audit's names file can be read afterwards.
#
# A missing or unusable bwrap is a FAIL, not a SKIP: this probe has nothing else to run.
#
# Run: bash tests/probes/probe-session-start-posture-silent.sh
#
# SAFE_FOR_LIVE: yes   (every run is inside bwrap with `/` read-only, a fresh tmpfs /tmp, no network;
#                       the env is `env -i` from an allowlist; the only writable host paths are two
#                       dirs under one mktemp root, removed on exit; a child writing a hardcoded live
#                       path fails with EROFS instead of landing)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (1 sandboxed dispatcher run + 3 single-check runs, ~3 s)
# SUITE_TIMEOUT: 90
set -uo pipefail
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T40=$(probe_scaled 40)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
LIVE_ROOT=/home/dhx/repos/hooks
if source "$REPO/scripts/lib/dhx-delivery.sh" 2>/dev/null; then
  LIVE_ROOT=$(readlink -f "$(dd_live_root /home/dhx/repos/hooks)") || LIVE_ROOT=/home/dhx/repos/hooks
fi
LIVE_DHX=$LIVE_ROOT/dhx
LIVE_SCRIPTS=$LIVE_ROOT/scripts
PASS=0; FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-ss-posture-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d under ${TMPDIR:-/tmp}"; exit 1; }
trap 'rm -rf "$T"' EXIT

# The tmpfs over /tmp would hide this tree when it lives under /tmp (a clone in $TMPDIR); re-binding
# it read-only at its own path restores the view a run from anywhere else gets through `/`, nothing more.
BW=(bwrap --unshare-net --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp
    --ro-bind "$REPO" "$REPO")
if ! command -v bwrap >/dev/null 2>&1 || ! "${BW[@]}" true 2>/dev/null; then
  fail "capability: bwrap cannot build the read-only / no-network sandbox with the flags every run uses" \
       "this probe runs nothing without it, so it is a FAIL, not a SKIP"
  finish
fi
[ -d "$LIVE_DHX" ] && [ -d "$LIVE_SCRIPTS" ] \
  || { echo "FAIL fixture setup: the delivered tree $LIVE_ROOT has no dhx/ or scripts/"; exit 1; }

# ── The fixture machine ──
mkdir -p "$T/home/.claude" "$T/home/.ssh" "$T/cache" "$T/watch" "$T/norepos" \
  || { echo "FAIL fixture setup: fixture dirs under $T"; exit 1; }
jq -n '{permissions: {deny: [], ask: []}, hooks: {PreToolUse: [{matcher: "Write",
  hooks: [{type: "command", command: "bash other.sh"}]}]}}' > "$T/home/.claude/settings.json" \
  && printf 'not-a-key\n' > "$T/home/.ssh/fixture_key" && printf 'ssh-ed25519 AAAA fixture\n' > "$T/home/.ssh/fixture_key.pub" \
  && : > "$T/home/.ssh/config" \
  && printf '{"ssh_configs":["~/.ssh/config"],"extra_key_basenames":[]}\n' > "$T/home/keyguard.json" \
  || { echo "FAIL fixture setup: fixture HOME files"; exit 1; }

STDIN='{"session_id":"probe-posture-silent","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-work","hook_event_name":"SessionStart","source":"startup"}'
# sandboxed <out> <cmd…> — runs cmd in the sandbox with the fixture env; prints its rc
sandboxed() {
  local out=$1; shift
  printf '%s' "$STDIN" | timeout "$_T40" "${BW[@]}" \
    --ro-bind "$REPO/dhx" "$LIVE_DHX" --ro-bind "$REPO/scripts" "$LIVE_SCRIPTS" \
    --bind "$T/home" /tmp/probe-home --bind "$T/cache" /tmp/probe-cache --ro-bind "$T/watch" /tmp/probe-watch \
    --dir /tmp/probe-work --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_WATCH_DIR=/tmp/probe-watch DHX_WATCH_HEALTH_CACHE=/tmp/probe-home/no-health-cache.json \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 \
      DHX_KEY_GUARD_CONFIG=/tmp/probe-home/keyguard.json DHX_SECRET_AUDIT_ROOT=/tmp/norepos \
      "$@" > "$out" 2> "$out.err"
  echo $?
}

# ── CONTROL: each check, run directly here, alarms on this machine ──
sandboxed "$T/c1.out" bash "$LIVE_DHX/dhx-gsd-secret-guard-watch.sh" >/dev/null
if grep -q '^GSD secret-read guard: ABSENT' "$T/c1.out" 2>/dev/null; then
  ok "[C1] CONTROL: the guard watch, run directly in this sandbox, alarms (ABSENT)"
else fail "[C1] CONTROL: the guard watch alarms on the fixture" "stdout: $(head -c 300 "$T/c1.out") err: $(head -c 200 "$T/c1.out.err")"; fi
sandboxed "$T/c2.out" bash "$LIVE_DHX/dhx-key-coverage-audit.sh" >/dev/null
if grep -q '⚠ key-coverage: 1 SSH private key not fully protected' "$T/c2.out" 2>/dev/null; then
  ok "[C2] CONTROL: the key-coverage audit, run directly, alarms (fixture_key uncovered)"
else fail "[C2] CONTROL: the key-coverage audit alarms on the fixture" "stdout: $(head -c 300 "$T/c2.out")"; fi
sandboxed "$T/c3.out" python3 -B "$REPO/dhx/dhx-global-claude-md-write-ask.py" --audit >/dev/null
if grep -q '^⚠ global-instructions guard: ' "$T/c3.out" 2>/dev/null; then
  ok "[C3] CONTROL: the global-file audit without --quiet alarms (no canon, no Edit ask rules)"
else fail "[C3] CONTROL: the global-file audit alarms on the fixture" "stdout: $(head -c 300 "$T/c3.out") err: $(head -c 200 "$T/c3.out.err")"; fi
rm -f "$T/home/.cache/dhx/hooks/global-instructions-names"
[ ! -e "$T/home/.cache/dhx/hooks/global-instructions-names" ] || { echo "FAIL fixture setup: could not clear the names file"; exit 1; }

# ── The dispatcher on the same machine ──
rc=$(sandboxed "$T/d.out" bash "$DISPATCHER")  # mkdir-gate: prints the run's rc, never a path
TM="$T/cache/session-start-timing"
if [ "$rc" = 0 ] && [ -s "$TM/drift-dark.log" ]; then
  ok "[1] the dispatcher exits 0 and ran to its last child (drift-dark timing sample written)"
else
  fail "[1] the dispatcher ran to its last child" "rc=$rc samples: $(ls "$TM" 2>/dev/null | tr '\n' ' ') err: $(head -c 300 "$T/d.out.err")"
  fail "[2]-[5] not judged: an absence over a dispatcher that did not run would pass vacuously"
  finish
fi
ALARM_RE='GSD secret-read guard|key-coverage:|secret-coverage:|global-instructions guard:'
hits=$(grep -cE "$ALARM_RE" < <(cat "$T/d.out" "$T/d.out.err" 2>/dev/null))
if [ "${hits:-x}" = 0 ]; then
  ok "[2] neither its stdout nor its stderr carries any of the three alarms"
else fail "[2] the dispatcher prints no posture alarm" "$(grep -hE "$ALARM_RE" "$T/d.out" "$T/d.out.err" | head -3)"; fi
if [ ! -e "$TM/gsd-guard-watch.log" ] && [ ! -e "$TM/key-coverage.log" ]; then
  ok "[3] the gsd-guard-watch and key-coverage children no longer run (no timing sample for either)"
else fail "[3] the moved children no longer run" "samples: $(ls "$TM" | tr '\n' ' ')"; fi
if [ -s "$TM/global-canon-coverage.log" ] && [ -e "$T/home/.cache/dhx/hooks/global-instructions-names" ]; then
  ok "[4] global-canon-coverage still runs at session start and writes the pre-filter names file"
else fail "[4] global-canon-coverage still writes the names file" "sample: $(ls "$TM" | tr '\n' ' ') names: $(ls "$T/home/.cache/dhx/hooks/" 2>/dev/null)"; fi
if ! grep -q 'session-start child global-canon-coverage failed' "$T/d.out"; then
  ok "[5] ...without tripping the child-failure surface (the quiet audit exits 0)"
else fail "[5] global-canon-coverage did not fail" "$(grep 'global-canon-coverage' "$T/d.out")"; fi

finish
