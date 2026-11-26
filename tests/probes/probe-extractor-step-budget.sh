#!/usr/bin/env bash
# probe-extractor-step-budget.sh
#
# Regression probe for the extractor's step budget (dhx/lib/shell-commands.js, brief
# 2026-10-15-extractor-step-budget, § Design D, operator ruling SB1 2026-11-01).
#
# Invariant: one extraction may make 4,096 walks and re-tokenize 1 MiB past the input's own length. Past
#   either it stops without throwing and reports the status every consumer maps to its own unjudged verdict.
#   The verdict rests on what the input costs, so it does not move with host load. The first read is free,
#   so a large command that finishes is not refused for its size.
#
# Sections: M — the ruled inputs, unpinned and pinned beside a busy loop: hd349 under both CLI modes and
#   eval400 under --json carry the status; eval400 under --scoped and dense250 finish judged. U — the unit:
#   neither walks nor chars alone would do, and a benign 2 MB heredoc read once spends nothing. L — argForms
#   stays linear. D — the whole-guard deadline stands with the budget out of the way. C — each consumer's
#   mapping (the blocked-fetch gate's is 14i in its own probe). S — static: the funnel every re-read and walk passes through, and the closed inventory of regexes
#   run over a whole text. A new input-dependent loop that reaches neither is not something grep can prove
#   absent; S pins the funnel, and the M, U and C cells are the behaviour.
#
# Tooth: the extractor before the budget reds M1-M3, U*, N1, C1, C2, C4, C5, S1-S3. A walks-only meter (no
#   re-read test) reds M1 and M2; a chars-only meter reds M3. Keeping the pass the budget stopped reds N1 (it
#   holds no commands, so a deny the last whole pass earned is lost). A per-word copy in argForms reds L1; a pass the budget stopped midway, kept, reds N2.
#
# Backs: docs/decisions.md 2026-11-01 "step budget" row; HP-091.
# Run:   bash tests/probes/probe-extractor-step-budget.sh
#
# SUITE_TIMEOUT: 120
# SAFE_FOR_LIVE: yes   (synthetic commands through the extractor and the guards, which never execute what they
#                       inspect; settings and fixtures under one trap-cleaned mktemp dir; XDG_STATE_HOME outside
#                       $HOME; the one busy loop killed by explicit PID)

set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SC="${DHX_STEP_BUDGET_LIB:-$REPO/dhx/lib/shell-commands.js}"
# Byte copies of the panel's inputs (reports/2026-10-15-guard-deadline-fail-closed-evidence/panel-2026-10-15/
# opus-prototype/path/): reports/ is not in the sealed jail the tier runs in.
PATHS="$REPO/tests/fixtures/extractor-step-budget"
[[ -f "$SC" && -d "$PATHS" ]] || { echo "FAIL fixture setup: missing $SC or $PATHS"; exit 1; }
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
PASSED=0; FAILED=0
ok()   { echo "OK   $1"; PASSED=$((PASSED + 1)); }
fail() { echo "FAIL $1"; FAILED=$((FAILED + 1)); }
_check() {  # label condition-rc detail
  if [[ $2 == 0 ]]; then ok "$1"; else fail "$1 — $3"; fi
}

T=$(mktemp -d "${TMPDIR:-/tmp}/probe-step-budget.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
BUSY=
_cleanup() {
  [[ -n $BUSY ]] && kill -KILL "$BUSY" 2>/dev/null
  rm -rf -- "$T"
}
trap _cleanup EXIT
export XDG_STATE_HOME=/nonexistent/probe-step-budget
export CLAUDE_CONFIG_DIR="$T/cfg"
mkdir -p "$CLAUDE_CONFIG_DIR" "$T/repo"
git -C "$T/repo" init -q || { echo "FAIL fixture setup: git init"; exit 1; }

_status() {  # out-var input mode pin(-|core) → sets out-var to budget|judged, the extractor's own report
  local pre=() f="$PATHS/$2.txt" got=judged
  [[ $4 == - ]] || pre=(taskset -c "$4")
  if [[ $3 == --json ]]; then
    "${pre[@]}" node "$SC" --json < "$f" > "$T/st.out" 2>/dev/null
    jq -e '[.opaque[]? | select(.reason == "step budget")] | length == 1' "$T/st.out" >/dev/null 2>&1 && got=budget
  else
    "${pre[@]}" node "$SC" --scoped < "$f" > "$T/st.out" 2>/dev/null
    [[ $(head -c 6 "$T/st.out" | tr '\0' '|') == '0|0!!|' ]] && got=budget
  fi
  printf -v "$1" '%s' "$got"
}
CORE=$(python3 -B -I -c 'import os; print(sorted(os.sched_getaffinity(0))[-1])')
_cell() {  # label input mode expected
  local u p
  _status u "$2" "$3" -
  taskset -c "$CORE" bash -c 'while :; do :; done' & BUSY=$!
  _status p "$2" "$3" "$CORE"
  kill -KILL "$BUSY" 2>/dev/null; wait "$BUSY" 2>/dev/null; BUSY=
  if [[ $u == "$4" && $p == "$4" ]]; then ok "$1"; else fail "$1 — unpinned $u, pinned $p, expected $4"; fi
}
# ── M: the ruled inputs ───────────────────────────────────────────────────
_cell "M1 hd349 --scoped carries the budget status, unpinned and pinned" hd349 --scoped budget
_cell "M2 hd349 --json carries the budget status, unpinned and pinned" hd349 --json budget
_cell "M3 eval400 --json carries the budget status, unpinned and pinned" eval400 --json budget
_cell "M4 eval400 --scoped finishes judged, unpinned and pinned" eval400 --scoped judged
_cell "M5 dense250 --scoped finishes judged, unpinned and pinned" dense250 --scoped judged
_cell "M6 dense250 --json finishes judged, unpinned and pinned" dense250 --json judged

# ── U: the unit ───────────────────────────────────────────────────────────
out=$(node - "$SC" "$PATHS" <<'JS' 2>&1
const fs = require('fs');
const [sc, dir] = process.argv.slice(2);
const { extractCommands } = require(sc);
const read = (n) => fs.readFileSync(`${dir}/${n}.txt`, 'utf8');
const W = 4096, R = 1 << 20;
const e = extractCommands(read('eval400'), { countOnly: true }).steps;
const h = extractCommands(read('hd349'), { countOnly: true }).steps;
const big = `cat <<EOF\n${'plain text here\n'.repeat(125000)}EOF`;
const b = extractCommands(big);
console.log(JSON.stringify({
  charsOnlyMisses: e.reread <= R && e.walks > W, walksOnlyMisses: h.walks <= W && h.reread > R,
  benign: !b.budget && b.steps.walks === 1 && b.steps.reread === 0 && big.length > 2e6,
  e, h, b: b.steps,
}));
JS
)
jq -e .charsOnlyMisses <<<"$out" >/dev/null 2>&1; _check "U1 a chars-only meter passes eval400 --json: walks are needed" $? "$out"
jq -e .walksOnlyMisses <<<"$out" >/dev/null 2>&1; _check "U2 a walks-only meter passes hd349: re-read chars are needed" $? "$out"
jq -e .benign <<<"$out" >/dev/null 2>&1; _check "U3 a benign 2 MB heredoc read once spends nothing" $? "$out"

# ── L: argForms stays linear ──────────────────────────────────────────────
# The instrument (2026-11-08, docs/decisions.md row of that date). Until then L1 took the best of five
# process.cpuUsage() readings at 40k words, then five at 80k, and asked for a ratio under 3 (linear 2,
# quadratic 4). It went red 5 times in the worker's 202 retained attempts and 3 of 12 sealed runs at load1
# 2-4, where the load factor is 1, so scaling it by load could not help. On a linear extractor that design
# read 1.4-2.5 in a plain process and 3.07-3.71 in the jail, with the 40k sample 24-30 ms against a typical
# 31-45 ms: one size's samples ran faster than the other's (this host is a hybrid i9-13900K under WSL, so
# a sample's speed depends on which core Windows gives it, which load1 cannot see), and process CPU also
# bills V8's GC and compiler threads, which made the median of paired ratios scatter 5.4-22 on the real lib.
# So: main-thread CPU (process.threadCpuUsage), the two sizes measured in adjacent pairs so a host change
# reaches both halves of a pair, the median of the per-pair ratios, and an 8x step, where the linear lib
# reads 7-13 (median, 8 runs, max single pair 17) and the per-word copy below reads 134-153. The bar of 24
# sits about 2x from each. The pairs stop once the median is decided, so the mutant pays four big samples
# (about 10 s each), not seven.
out=$(node - "$SC" <<'JS' 2>&1
const { extractCommands } = require(process.argv[2]);
const cmd = (n) => `echo ${"'a'\"b\" ".repeat(n)}`;
// The options `--scoped` passes: filling the top level is what puts every word through argForms.
const opts = { fillTopLevel: true, homeKnown: true, revParse: true, judgeHead: true, pathHints: true };
const clock = process.threadCpuUsage ? (p) => process.threadCpuUsage(p) : (p) => process.cpuUsage(p);
const cpu = (s) => { const t = clock(); extractCommands(s, opts); const d = clock(t); return d.user + d.system; };
const PAIRS = 7, BAR = 24, HALF = (PAIRS + 1) / 2;
extractCommands(cmd(2000), opts);  // warm the JIT
const small = cmd(10000), big = cmd(80000);
const ratios = [];
let over = 0, under = 0;
while (ratios.length < PAIRS && over < HALF && under < HALF) {
  const r = cpu(big) / cpu(small);
  ratios.push(+r.toFixed(2));
  if (r < BAR) under++; else over++;
}
const median = [...ratios].sort((a, b) => a - b)[(ratios.length - 1) >> 1];
console.log(JSON.stringify({ clock: process.threadCpuUsage ? 'thread' : 'process', bar: BAR, median, decided: under >= HALF ? 'linear' : 'over', ratios }));
JS
)
jq -e '.decided == "linear"' <<<"$out" >/dev/null 2>&1; _check "L1 extraction CPU at 8n words stays under 24x its n-word CPU, median of paired runs (linear is 8, quadratic 64)" $? "$out"

# ── N: never a throw ──────────────────────────────────────────────────────
out=$(node - "$SC" "$PATHS" <<'JS' 2>&1
const fs = require('fs');
const [sc, dir] = process.argv.slice(2);
const { extractCommands } = require(sc);
const r = extractCommands(fs.readFileSync(`${dir}/hd349.txt`, 'utf8'));
const again = extractCommands('git status');
console.log(JSON.stringify({ budget: !!r.budget, fresh: !again.budget && again.steps.walks === 1, kept: r.commands.length > 0 }));
JS
)
[[ $(jq -r '.budget and .fresh and .kept' <<<"$out" 2>/dev/null) == true ]]
_check "N1 exhaustion returns, keeps what it read, and the next extraction starts fresh" $? "$out"

# A written name forces a second pass, which on 1.2 MB re-reads past the ceiling at once and finds nothing. The
# first pass read the whole command, last word included: it is the one that stands.
out=$(node - "$SC" <<'JS' 2>&1
const { extractCommands } = require(process.argv[2]);
const s = `A=$B; G=$F; $G x; read F <<< y\n${': filler words here\n'.repeat(60000)}curl -s https://example.test/last\n`;
const r = extractCommands(s);
console.log(JSON.stringify({ budget: !!r.budget, last: r.commands.some((c) => c.words[0] === 'curl'), n: r.commands.length, steps: r.steps }));
JS
)
[[ $(jq -r '.budget and .last' <<<"$out" 2>/dev/null) == true ]]
_check "N2 a later pass the budget stops is dropped: the last whole pass's commands stand" $? "$out"

# ── D: the deadline stands ────────────────────────────────────────────────
python3 -B -I - "$T/repo" > "$T/d.json" <<'PY'
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": "git status"}, "cwd": sys.argv[1]}))
PY
out=$(env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 DHX_SHELL_COMMANDS_CLI="$REPO/tests/fixtures/guard-deadline/stub-busy.js" \
  DHX_GUARD_DEADLINE_S=2.0,2.6 timeout "$(probe_scaled 8)" bash "$REPO/dhx/dhx-git-destructive-guard.sh" < "$T/d.json" 2>/dev/null)
rc=$?
[[ $rc == 2 && $out == *"could not finish"* ]]
_check "D1 with a busy stub in the extractor's place, which no budget reaches, the deadline still refuses" $? "rc $rc: ${out:0:160}"

# ── C: each consumer's mapping ────────────────────────────────────────────
_payload() {  # file-with-command → stdout
  python3 -B -I - "$1" "$T/repo" <<'PY'
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": open(sys.argv[1]).read()}, "cwd": sys.argv[2]}))
PY
}
_guard() { env -u DHX_GUARD_SUPERVISED -u DHX_GUARD_T0 timeout "$(probe_scaled 8)" "$@"; }
{ printf 'git status\n'; cat "$PATHS/hd349.txt"; } > "$T/c1.cmd"
_payload "$T/c1.cmd" | _guard bash "$REPO/dhx/dhx-git-destructive-guard.sh" > "$T/c1.out" 2>/dev/null
rc=${PIPESTATUS[1]}
[[ $rc == 2 ]] && grep -q 'takes more steps to read' "$T/c1.out"
_check "C1 git guard refuses unjudged, in its own words" $? "rc $rc: $(head -c 160 "$T/c1.out")"
_payload "$PATHS/hd349.txt" | _guard bash "$REPO/dhx/dhx-bash-scope-guard.sh" > "$T/c2.out" 2>/dev/null
grep -q 'step budget' "$T/c2.out"
_check "C2 scope guard denies the unchecked recursive rm in a repo with no config" $? "$(head -c 200 "$T/c2.out")"
{ printf 'gh api -X POST repos/foo/bar/issues/1/comments -f body=x\n'; cat "$PATHS/eval400.txt"; } > "$T/c3.cmd"
_payload "$T/c3.cmd" | _guard bash "$REPO/dhx-plugin/plugins/dhx/hooks/pre-tool-use-gh-issue-write.sh" > "$T/c3.out" 2>/dev/null
grep -q '"permissionDecision":"deny"' "$T/c3.out"
_check "C3 gh-issue-write reads unsure, and its whole-command test denies" $? "$(head -c 200 "$T/c3.out")"
printf '{"permissions":{"deny":["Bash(rm -rf /*)"]}}' > "$CLAUDE_CONFIG_DIR/settings.json"
out=$(node - "$REPO" "$PATHS" "$T/repo" <<'JS' 2>&1
const fs = require('fs');
const [repo, dir, cwd] = process.argv.slice(2);
const { evaluate } = require(`${repo}/dhx/lib/deny-rules.js`);
const t = process.cpuUsage();
const v = evaluate(fs.readFileSync(`${dir}/eval400.txt`, 'utf8'), process.env, cwd);
const d = process.cpuUsage(t);
console.log(JSON.stringify({ code: v && v.code, says: !!(v && /more steps to read/.test(v.reason)), cpu: (d.user + d.system) / 1e6 }));
JS
)
jq -e '.code == "body-undeterminable" and .says' <<<"$out" >/dev/null 2>&1
_check "C4 the deny check returns body-undeterminable, in its own words, where it took the key-read guard 9.7 s" $? "$out"
timeout "$(probe_scaled 8)" node "$REPO/dhx/lib/worktree-write-targets.js" --cwd "$T/repo" --home "$T" < "$PATHS/hd349.txt" >/dev/null 2>&1
rc=$?
_check "C5 worktree-write-targets exits non-zero, which its guard denies as a parser failure" "$([[ $rc == 3 ]]; echo $?)" "rc $rc"
# C6 lives in probe-blocked-fetch-gate.js (14i): the gate reads a stopped extraction as no evidence.

# ── S: the funnel ─────────────────────────────────────────────────────────
n=$(grep -c 'shellTokenize\.tokenize(' "$SC")
[[ $n == 1 ]] && ! grep -qE "^const \{[^}]*\btokenize\b[^}]*\} = " "$SC"
_check "S1 one call reaches the real tokenizer, inside the metered tokenize()" $? "$n calls"
w_first=$(sed -n '/^  walk(str, via, depth, inBody, scope) {/{n;p;q}' "$SC")
[[ $w_first == *meter.walks* ]]
_check "S2 walk() charges on its first line" $? "first line: $w_first"
grep -qE '^const BUDGET_WALKS = 4096;' "$SC" && grep -qE '^const BUDGET_REREAD = 1 << 20;' "$SC"
_check "S3 the ceilings are the ruled ones" $? "changed"
# A regex run over a whole walked text costs that text once per walk, unmetered. These five are known to scan in
# linear time (HINT_OFF_RE since 190c4c64); a sixth reds here until it is priced or anchored.
got=$(sed -n '/^  walk(str, via, depth, inBody, scope) {/,/^  walkSegments(/p; /^function extractOnce/,/^}/p' "$SC" \
  | grep -oE '[A-Z_]+_RE\.test\((str|s)\)|\.matchAll\([A-Z_]+_RE\)|/[^/ ]+/\.test\((str|s)\)' | sort -u | tr '\n' ' ')
want='.matchAll(REF_SCAN_RE) /(?:^|[^A-Za-z0-9_])IFS\+=/.test(str) HINT_OFF_RE.test(str) INDIRECT_RE.test(s) INDIRECT_RE.test(str) '
[[ $got == "$want" ]]
_check "S4 the whole-text regexes are the five known linear ones" $? "got: $got"
# The tokenizer is GENERATED (scripts/vendor-dhx-key-read-guard.py; probe-vendor-tokenizer-reproduces.sh checks the
# build reproduces it) and the budget meters every read through it, so a change to it is a reviewed event: its blob
# is pinned here and re-pinned in the landing that changes it (K11, 2026-11-04; K15 and K16, 2026-11-24, K16 twice; K29, 2026-11-26,
# re-pinned in its own follow-up after the worker blocked 44ccccf8 on this cell). Comparing with
# HEAD instead redded every such landing in the validation worker, whose sealed HEAD is the parent commit (3997ca19).
TOK_BLOB=2d364c7a76981cf15c820793789384bec9301ad3
tok=$(git hash-object "$REPO/dhx/lib/shell-tokenize.js" 2>/dev/null)
[[ $tok == "$TOK_BLOB" ]]
_check "S5 the generated tokenizer is the reviewed build" $? "dhx/lib/shell-tokenize.js blob ${tok:-unreadable}, pinned $TOK_BLOB"

echo
echo "$PASSED passed, $FAILED failed"
[[ $FAILED -eq 0 ]]
