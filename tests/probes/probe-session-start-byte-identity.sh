#!/usr/bin/env bash
# probe-session-start-byte-identity.sh — the REAL SessionStart dispatcher, run twice a simulated
# minute apart on identical state, must print byte-identical stdout (DEC-4, 2026-09-25).
#
# SAFE_FOR_LIVE: yes   (every dispatcher run is inside bwrap with `/` bound READ-ONLY, a fresh tmpfs
#                       over /tmp, no network, its own pid namespace; the only writable paths are
#                       that tmpfs, so a child writing a hardcoded live path fails with EROFS instead
#                       of landing; the probe's own fixtures live under one mktemp dir, removed on exit)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (4 sandboxed dispatcher runs, ~3 s)
# SUITE_TIMEOUT: 90
# CC-STDERR-EXEMPT: spawns no Claude Code child (the net matches this header's prose `claude -p`).
#   Measured 2026-09-25 over every child the dispatcher runs: only two can reach a CC binary, and
#   both exit first under this env. dhx-km-acceptance.sh takes CLAUDE_CODE_EXECPATH (not in the
#   `env -i` allowlist) or $HOME/.local/bin/claude (absent under the fake HOME) and stops at
#   `[[ -n "$bin" && -x "$bin" ]] || exit 0` before its setsid; DHX_KM_ACCEPTANCE_DISABLE=1 besides.
#   cc-check-update.js exits at its HOME != passwd-home gate before spawning its worker. And no
#   regex here reads a CC stream: the greps read dispatcher STDOUT for fixture strings, while a
#   settings-lint echo is stderr.
#
# WHY. Everything this dispatcher prints lands in the first API request, inside the cached prompt
# prefix (HP-068). A byte that varies per invocation re-creates the ~22k tail after it on every fresh
# session, so identical-prompt `claude -p` runs never share it. The watch digest's `polled 31m ago`
# did exactly that (backlog 2026-09-23 label-ticks brief). probe-watch-action-render.js (11) guards
# the digest alone; THIS probe guards every child at once, including ones added later.
#
# WHAT IT RUNS. `dhx-plugin/plugins/dhx/hooks/session-start.sh` from THIS tree. The dispatcher calls
# its children by the hardcoded paths /home/dhx/.claude/hooks/<x>, which are links into the
# DELIVERED tree's dhx/ (scripts/lib/dhx-delivery.sh dd_live_root: the deployed copy
# ~/.local/share/dhx-guards/current once delivery is cut over, else /home/dhx/repos/hooks; checked
# below, fixture FAIL otherwise). This tree's dhx/ and scripts/ are bind-mounted over that tree's two
# dirs inside the sandbox — its real <sha>/ dirs, since readlink -f lands there — so the primary and a
# worktree lane both test their own children. A deploy that swaps `current` mid-run would point the
# children past the bind; the window is the ~3 s of the four runs.
#
# STATE. Each run gets the same fresh state (a new tmpfs): HOME=/tmp/probe-home (fixed path, because
# cc-circuit-breakers' failure line names it), DHX_HOOKS_CACHE_DIR under the tmpfs (so the
# dispatcher's warn-once child-failure markers cannot make run 2 quieter than run 1), and a fixture
# DHX_WATCH_DIR holding a watchlist with three inbox rows (fresh, mid-cadence PR-ready, overdue), a
# fresh signals-view.json listing the ready row unheld, and NO outbox. The banner's history leg runs
# the REAL delta CLI (DHX_WATCH_HISTORY_CLI, cross-repo scripts/watch/dhx-watch-history.cjs, read
# through the read-only root): with no outbox it answers `missing`, prints nothing, writes nothing.
# The per-event delta block is edge-triggered — printed once, then the cursor advances — so it
# differs between real sessions by its PRESENCE; that is accepted (DEC-4 F2) and is not what this
# probe measures. The env is built with `env -i` from an allowlist: an inherited
# CLAUDE_CONFIG_DIR would point registry-heal and key-coverage at live settings, an inherited
# CLAUDE_CODE_EXECPATH would make km-acceptance detach a real CC run, and an inherited QW_CELL=1
# would silence the dispatcher and make this probe vacuous.
#
# CLOCK. "A minute apart" is simulated, not slept: PATH shims for `jq` and `date` pin every clock read
# they serve to DHX_PROBE_NOW — T0 for run 1, T0+61 for run 2 — so the verdict does not depend on how
# long a run takes. The jq shim prepends `def now: <N>;` to the filter (jq 1.7 lets a program shadow
# a builtin); the date shim adds `-d @<N>` when the call names no date of its own. NOT covered:
# bash's `printf '%(...)T'` / $EPOCHSECONDS, node's Date, python's time — a child that renders the
# clock through those escapes this probe (none of today's children print from them under this state).
#
# NEGATIVE CONTROL. The same pair with a sabotaged digest bind-mounted over the real one (the real
# digest plus one line printing `date` and jq `now`) must DIFFER and must carry the sabotage line —
# proof that the bind reaches the child the dispatcher runs and that both clock shims reach it. Without
# it, "identical" could mean "the shims never took effect and both runs happened in the same second".
#
# A missing or unusable bwrap is a FAIL, not a SKIP: this probe has nothing else to run, and a skip
# would count as green while checking nothing.
set -uo pipefail
# AC-2 (load brief): hang-guard timeouts whose expiry fails a cell scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T40=$(probe_scaled 40)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
LIVE_HOOKS=/home/dhx/.claude/hooks
LIVE_ROOT=/home/dhx/repos/hooks
if source "$REPO/scripts/lib/dhx-delivery.sh" 2>/dev/null; then
  LIVE_ROOT=$(readlink -f "$(dd_live_root /home/dhx/repos/hooks)") || LIVE_ROOT=/home/dhx/repos/hooks
fi
LIVE_DHX=$LIVE_ROOT/dhx
HISTORY_CLI="${DHX_PROBE_HISTORY_CLI:-/home/dhx/repos/cross-repo/scripts/watch/dhx-watch-history.cjs}"
LIVE_SCRIPTS=$LIVE_ROOT/scripts
PASS=0
FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
fail() { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-ss-byte-identity-XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d under ${TMPDIR:-/tmp}"; exit 1; }
trap 'rm -rf "$T"' EXIT

BW=(bwrap --unshare-net --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp)
if ! command -v bwrap >/dev/null 2>&1 || ! "${BW[@]}" true 2>/dev/null; then
  fail "capability: bwrap cannot build the read-only / no-network sandbox with the flags every run uses" \
       "this probe runs nothing without it, so it is a FAIL, not a SKIP"
  finish
fi

# ── Fixture: every hardcoded child path resolves into $LIVE_DHX (so the bind tests THIS tree) ──
mapfile -t CHILDREN < <(grep -oE "$LIVE_HOOKS/[A-Za-z0-9._-]+" "$DISPATCHER" | sort -u)
bad=""
for c in "${CHILDREN[@]}"; do
  r=$(readlink -f "$c" 2>/dev/null)
  case "$r" in "$LIVE_DHX"/*) [ -f "$REPO/dhx/${r#"$LIVE_DHX"/}" ] || bad+=" ${c##*/}(not-in-tree)" ;; *) bad+=" ${c##*/}(->${r:-unresolved})" ;; esac
done
if [ "${#CHILDREN[@]}" -lt 15 ] || [ -n "$bad" ]; then
  fail "fixture setup: dispatcher children resolve into $LIVE_DHX and exist in this tree (${#CHILDREN[@]} found)" "offenders:${bad:- none; fewer than 15 children parsed}"
  finish
fi
ok "fixture: all ${#CHILDREN[@]} hardcoded child paths resolve into $LIVE_DHX and exist in this tree"

# ── Fixture: watch dir (no digest.jsonl, see STATE) and clock shims ──
T0=$(date +%s)
iso() { date -u -d "@$(( T0 - $1 ))" +%Y-%m-%dT%H:%M:%S.123Z; }
mkdir -p "$T/watch" "$T/shim" || { echo "FAIL fixture setup: $T/watch, $T/shim"; exit 1; }
jq -n --arg fresh "$(iso 1800)" --arg mid "$(iso 11400)" --arg old "$(iso 108000)" '{schema_version: 1, items: [
  {id: "bi-fresh", url: "https://github.com/o/r/issues/1", tags: ["probe"], status: "active",
   action_state: "awaiting_us", snooze_until: null, cadence_hours: 24, last_seen_labels: ["bug"], last_checked_at: $fresh},
  {id: "bi-pr", url: "https://github.com/o/r/issues/2", tags: ["probe"], status: "active",
   action_state: "awaiting_them", pr_eligible: true, snooze_until: null, cadence_hours: 24, last_seen_labels: ["approved"], last_checked_at: $mid,
   subject_key: "watch:o/r#2"},
  {id: "bi-old", url: "https://github.com/o/r/issues/3", tags: ["probe"], status: "active",
   action_state: "awaiting_us", snooze_until: null, cadence_hours: 24, last_seen_labels: ["bug"], last_checked_at: $old}]}' \
  > "$T/watch/watchlist.json" && [ -s "$T/watch/watchlist.json" ] \
  || { echo "FAIL fixture setup: watchlist.json"; exit 1; }
# The view (cross-repo dhx-signals-view/1): the ready row listed unheld, stale_after a day out (the
# clock shims move `now` by 61 s, never across it).
jq -n --arg gen "$(iso 60)" --arg stale "$(date -u -d "@$(( T0 + 86400 ))" +%Y-%m-%dT%H:%M:%S.000Z)" '{schema: "dhx-signals-view/1",
  schema_minor: 0, run_id: "run-probe", generated_at: $gen, stale_after: $stale, passes: 1, degraded: false, watch: "loaded",
  items: {}, by_subject: {"watch:o/r#2": {entries: [], next_action: {kind: "upstream_pr", state: null, condition: null,
  handles: [], act_handle: null, command: "/dhx:upstream pr https://github.com/o/r/issues/2", reason: null, caveat: null,
  text: "/dhx:upstream pr https://github.com/o/r/issues/2"}}}}' > "$T/watch/signals-view.json" \
  && [ -s "$T/watch/signals-view.json" ] || { echo "FAIL fixture setup: signals-view.json"; exit 1; }
[ -f "$HISTORY_CLI" ] || { echo "FAIL fixture setup: the delta CLI is absent at $HISTORY_CLI (set DHX_PROBE_HISTORY_CLI)"; exit 1; }

REAL_JQ=$(command -v jq); REAL_DATE=$(command -v date)
cat > "$T/shim/jq" <<EOF
#!/usr/bin/env bash
[ -n "\${DHX_PROBE_NOW:-}" ] || exec "$REAL_JQ" "\$@"
out=(); done=0
while [ \$# -gt 0 ]; do
  if [ \$done = 1 ]; then out+=("\$1"); shift; continue; fi
  case "\$1" in
    --arg|--argjson|--slurpfile|--rawfile) out+=("\$1" "\$2" "\$3"); shift 3 ;;
    -*) out+=("\$1"); shift ;;
    *) out+=("def now: \${DHX_PROBE_NOW}; \$1"); done=1; shift ;;
  esac
done
exec "$REAL_JQ" "\${out[@]}"
EOF
cat > "$T/shim/date" <<EOF
#!/usr/bin/env bash
[ -n "\${DHX_PROBE_NOW:-}" ] || exec "$REAL_DATE" "\$@"
for a in "\$@"; do case "\$a" in -d|--date|--date=*|-d?*|-r|--reference|--reference=*|-s|--set|--set=*) exec "$REAL_DATE" "\$@" ;; esac; done
exec "$REAL_DATE" -d "@\$DHX_PROBE_NOW" "\$@"
EOF
chmod +x "$T/shim/jq" "$T/shim/date" || { echo "FAIL fixture setup: chmod shims"; exit 1; }
[ "$(DHX_PROBE_NOW=1000000000 "$T/shim/jq" -rn 'now')" = 1000000000 ] \
  && [ "$(DHX_PROBE_NOW=1000000000 "$T/shim/date" -u +%s)" = 1000000000 ] \
  || { echo "FAIL fixture setup: the clock shims do not pin jq now / date"; exit 1; }

# Sabotaged digest for the negative control: the real one with a clock-printing line right after
# the shebang (the digest exits early on a fixture with no digest.jsonl, so an appended line never runs).
{ head -n 1 "$REPO/dhx/dhx-watch-digest.sh"; printf '%s\n' 'echo "probe-sabotage $(date -u +%H:%M:%S) $(jq -rn "now|floor")"'; tail -n +2 "$REPO/dhx/dhx-watch-digest.sh"; } \
  > "$T/sabotage-digest.sh" || { echo "FAIL fixture setup: sabotage digest"; exit 1; }

STDIN='{"session_id":"probe-byte-identity","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-work","hook_event_name":"SessionStart","source":"startup"}'

# run <out> <now> [digest-override]  — prints the dispatcher's rc
run() {
  local extra=()
  [ -n "${3:-}" ] && extra=(--ro-bind "$3" "$LIVE_DHX/dhx-watch-digest.sh")
  printf '%s' "$STDIN" | timeout "$_T40" "${BW[@]}" \
    --ro-bind "$REPO/dhx" "$LIVE_DHX" --ro-bind "$REPO/scripts" "$LIVE_SCRIPTS" "${extra[@]}" \
    --ro-bind "$T/watch" /tmp/probe-watch --ro-bind "$T/shim" /tmp/probe-shim \
    --dir /tmp/probe-home --dir /tmp/probe-work --dir /tmp/probe-cache --chdir /tmp/probe-work \
    /usr/bin/env -i PATH="/tmp/probe-shim:$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_WATCH_DIR=/tmp/probe-watch DHX_WATCH_HEALTH_CACHE=/tmp/probe-home/no-health-cache.json \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 DHX_PROBE_NOW="$2" \
      DHX_WATCH_HISTORY_CLI="$HISTORY_CLI" \
      bash "$DISPATCHER" > "$1" 2> "$1.err"
  echo $?
}

# ── (1) The real dispatcher, T0 vs T0+61 ──
rc1=$(run "$T/r1.out" "$T0"); rc2=$(run "$T/r2.out" "$((T0 + 61))")  # mkdir-gate: prints the hook output, never a path
if [ "$rc1" = 0 ] && [ "$rc2" = 0 ]; then ok "(1) both dispatcher runs exit 0"
else fail "(1) both dispatcher runs exit 0" "rc1=$rc1 rc2=$rc2 err1=$(head -c 300 "$T/r1.out.err")"; fi

# The digest must have SPOKEN — identity over two empty outputs would prove nothing.
if grep -q '⚠ Action required (2)' "$T/r1.out" && grep -q '✔ Ready for your PR (1)' "$T/r1.out" \
   && grep -q ' · polled .*(overdue)$' "$T/r1.out" \
   && grep -qF '› /dhx:upstream pr https://github.com/o/r/issues/2 · /dhx:watch snooze bi-pr 8h' "$T/r1.out"; then
  ok "(1) run 1 carries the fixture's inbox rows (both blocks, one overdue, the ready row's view action) — the output is not vacuous"
else fail "(1) run 1 carries the fixture's inbox rows" "stdout: $(head -c 600 "$T/r1.out")"; fi
if ! grep -q 'history unavailable' "$T/r1.out" "$T/r2.out"; then
  ok "(1) the history leg ran (the real delta CLI answered; no \"history unavailable\" in either run)"
else fail "(1) the history leg ran" "a run printed history unavailable: $(grep -h 'history' "$T/r1.out" "$T/r2.out" | head -2)"; fi

if cmp -s "$T/r1.out" "$T/r2.out"; then
  ok "(1) stdout byte-identical a simulated minute apart ($(wc -c < "$T/r1.out") bytes)"
else fail "(1) stdout byte-identical a simulated minute apart" "$(diff "$T/r1.out" "$T/r2.out" | head -8 | tr '\n' '|')"; fi

# ── (2) Negative control: a clock-printing digest through the same dispatcher MUST differ ──
run "$T/n1.out" "$T0" "$T/sabotage-digest.sh" >/dev/null
run "$T/n2.out" "$((T0 + 61))" "$T/sabotage-digest.sh" >/dev/null
if grep -q '^probe-sabotage ' "$T/n1.out" && grep -q '^probe-sabotage ' "$T/n2.out" && ! cmp -s "$T/n1.out" "$T/n2.out"; then
  ok "(2) negative control: a child printing date/jq-now DOES change stdout (bind + both clock shims reach it)"
else fail "(2) negative control: a clock-printing child changes stdout" \
  "n1=$(grep '^probe-sabotage' "$T/n1.out") n2=$(grep '^probe-sabotage' "$T/n2.out")"; fi
n1=$(sed -n 's/^probe-sabotage //p' "$T/n1.out"); n2=$(sed -n 's/^probe-sabotage //p' "$T/n2.out")
if [ "${n1##* }" = "$T0" ] && [ "${n2##* }" = "$((T0 + 61))" ]; then
  ok "(2) the pinned clocks are exactly T0 and T0+61 inside the child"
else fail "(2) the pinned clocks are exactly T0 and T0+61 inside the child" "n1='$n1' n2='$n2' T0=$T0"; fi

finish
