#!/bin/bash
# probe-mods-log-episode-live.sh
#
# SAFE_FOR_LIVE: yes  (spawns the resolved CC binary inside `bwrap --unshare-net` — a network
#                      namespace with no route out — under `env -i` with NO credentials, a mktemp
#                      CLAUDE_CONFIG_DIR and a mktemp trusted project; every write lands in that
#                      mktemp root. Reads ~/.cache/dhx/mods-session-*.json and
#                      `node scripts/lib/mod-policy.js` read-only. Refuses (red) rather than run
#                      un-isolated when the namespace is unavailable.)
# LIVE_RUNTIME: yes  (a CC install that rewords its mod-registration debug lines flips this with the repo unchanged)
# LIVE_SUBJECT: scripts/lib/mods-scan.js
# SUITE_TIMEOUT: 90
# RUNTIME: ~2s (one ~0.5s CC launch; up to ~60s only when the fallback cell runs)
#
# CC-STDERR-EXEMPT: every verdict is read from the CC child's --debug-file, never from its
#   stdout/stderr. Those go to files in the mktemp root and are only PRINTED (bounded) on a red,
#   for diagnosis; no grep, no `2>&1` capture feeds a classifier. Measured 2026-10-03.
#   Convention: tests/probes/README.md § "A classifier's INPUT is a surface too".
#
# WHAT THIS GUARDS. scripts/lib/mods-scan.js folds Claude Code's own mod-load verdict into each
# per-session finding by parsing two UNDOCUMENTED debug-log lines (HP-077):
#   engine.create: … $ built for <names>                                   (BUILT_RX)
#   plugin.register: <name> (<tier>, <id>), judged by <judge>: admitted|refused …|hooks module left out …   (REG_RX;
#                    "left out", CC 2.1.327+, reads refused)
# If a CC release rewords either, nothing goes falsely clean — every finding silently degrades to
# `unconfirmed` and the verdict is lost. probe-health-mods.js § G feeds hand-written lines and stays
# green whatever CC writes. This probe makes the CURRENT binary write a real episode with a known
# scratch mod (positive control by construction: no log, no pass) and asserts the shipped code reads it.
#
# HOW. A mktemp project, trusted in a throwaway config, carries the scratch mod `modprobe` in
# .claude/skills/modprobe (written below — not copied from a report dir that can move to done/).
# CC is launched with NO API key: measured 2026-10-03 on 2.1.288, it registers mods, logs the full
# episode, then exits rc 1 "Not logged in" in ~0.5s (6/6, and 3/3 inside the namespace).
# If that launch logs no `built for` line at all — e.g. a release moves its auth check ahead of
# plugin load — ONE fallback cell runs with ANTHROPIC_API_KEY=x (still no route out), polled until
# the episode completes and then killed by explicit process group. The fallback keys ONLY on a
# missing `built for` line: an episode that has the line but lacks register lines is the regression
# this probe exists for, and must red, not retry.
#
# ARMS, in order (a later arm is meaningless unless the earlier ones held):
#   [1] isolation + binary + policy preconditions
#   [2] the real log: parseEpisode complete, modprobe tier `user`, verdict matches mod-policy state
#       (on ⇒ refused; off:* ⇒ admitted; ?:* ⇒ either, but a real verdict line is still required)
#   [3] end to end: the same log through sessionRun() — production's entry — via DHX_MODS_CMDLINE
#       (the child's real argv, carrying --debug-file) and DHX_MODS_SESSION_DIR (mktemp); the
#       skills-dir finding must carry that verdict, in the returned result AND the written file
#   [4] negative control: a copy of mods-scan.js whose REG_RX matches nothing (module still loads)
#       must FAIL both [2] and [3] on the same log — re-proves every run that the arms discriminate
#   [5] policy re-read after the launch agrees with the one before it
# INFO (never counted): how many real startup sessions since this binary was installed read a
# complete episode through the production path (<CLAUDE_CODE_DEBUG_LOGS_DIR>/<sid>.txt), which no
# -p or unauthenticated launch exercises (measured 2026-10-03: neither writes there).
#
# COVERAGE BOUNDARY: a skills-dir mod in -p mode. A format change confined to marketplace/inline
# ids or to interactive sessions stays green here.
#
# Never a silent pass: no binary, no namespace, a launch failure, a timeout, or a missing episode
# is a FAIL with its own message. CC's own exit code is expected to be non-zero and is ignored.
#
# Backs docs/decisions.md "Live mods log-episode probe" (2026-10-03). Runs on commits staging
# scripts/lib/mods-scan.js (check #8b), in the live tier, and on every CC bump via /ccup
# (~/repos/skills/personal/ccup/references/per-bump-checks.md § "1. Detect").
set -uo pipefail
# The episode deadline scales with the runner's load factor (tier-load brief AC-2).
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh"
_CELL_T30=$(probe_scaled 30)
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=lib/resolve-cc-binary.sh
source "$REPO/tests/probes/lib/resolve-cc-binary.sh"

pass=0; fail=0
ok()  { echo "OK   $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
finish() {
  echo ""
  echo "$pass passed, $fail failed"
  [ "$fail" -eq 0 ]
  exit $?
}

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/probe-mle.XXXXXX") || { echo "FAIL mktemp"; exit 1; }
CELL_PID=""
cleanup() {
  if [ -n "$CELL_PID" ] && alive "$CELL_PID"; then kill -KILL -- "-$CELL_PID" 2>/dev/null; kill -KILL "$CELL_PID" 2>/dev/null; fi
  rm -rf "${ROOT:?}"
}
trap cleanup EXIT

# Liveness by /proc state (field 3), never kill -0: a zombie passes kill -0.
alive() {
  local st
  st=$(awk '{print $3}' "/proc/$1/stat" 2>/dev/null) || return 1
  [ -n "$st" ] && [ "$st" != "Z" ] && [ "$st" != "X" ]
}

# --- [1] preconditions ---------------------------------------------------------------------
BIN=$(resolve_cc_binary) || { bad "[1] no resolvable CC binary (~/.local/bin/claude) — cannot observe"; finish; }
VER=$(resolve_cc_version "$BIN" || echo unknown)  # mkdir-gate: prints a version string or nothing, never a path
ok "[1] CC binary resolved: $BIN ($VER)"

# No route out: bwrap with a fresh network namespace (loopback only), the filesystem bound exactly as
# outside, the child taken down with bwrap. bwrap, not `unshare -rn`: Ubuntu's AppArmor refuses the latter
# and allows the former; the root mapping `-r` gave was never used here (decisions.md 2026-12-17).
NETNS=(bwrap --dev-bind / / --unshare-net --die-with-parent --)
if command -v bwrap >/dev/null 2>&1 && "${NETNS[@]}" true 2>/dev/null; then
  ok "[1] network namespace available (bwrap --unshare-net)"
else
  bad "[1] bwrap --unshare-net missing or refused — this probe will not launch CC without network isolation"
  finish
fi

# The verdict is checked against the policy the REAL CC reads (/etc/claude-code), so the reader must read
# it too. run-probes.sh exports DHX_MOD_POLICY_ROOT at a mods-in-force fixture for the statusline probes;
# inherited here it made the reader say `on` while CC (on a host with no managed mods, Dhx-X870E) admitted
# the mod, and every tier run went red there while a direct run passed (2026-12-17).
unset DHX_MOD_POLICY_ROOT DHX_MOD_POLICY_PROC_START_MS
policy_state() { node "$REPO/scripts/lib/mod-policy.js" 2>/dev/null | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{process.stdout.write(String(JSON.parse(s).state||""))}catch{}})'; }
POL_BEFORE=$(policy_state)
case "$POL_BEFORE" in
  on|off:*|\?:*) ok "[1] managed mod policy read: $POL_BEFORE" ;;
  *) bad "[1] mod-policy.js state unreadable or unknown ('$POL_BEFORE')"; finish ;;
esac

# --- fixture: trusted project + the scratch mod -------------------------------------------
PROJ="$ROOT/proj"; CFG="$ROOT/cfg"; MOD="$PROJ/.claude/skills/modprobe"
mkdir -p "$MOD/.claude-plugin" "$MOD/hooks" "$CFG"
# $PROJ is its own git root on purpose. CC anchors the project at the nearest `.git` ENTRY walking
# up — measured 2026-10-11 on 2.1.296, an empty dir git itself rejects counts — and checks trust
# there. The leaked empty /tmp/.git a killed codex sandbox exec leaves behind (cross-repo gotchas
# §35) re-anchored every mktemp project under /tmp at /tmp, untrusted, so CC suppressed the
# skills dir and modprobe never registered: [2]-[4] red with the repo unchanged.
git init -q "$PROJ" || { bad "[1] git init of the fixture project failed — CC would anchor it at an ancestor"; finish; }
cat > "$MOD/.claude-plugin/plugin.json" <<'EOF'
{"name":"modprobe","version":"0.1.0","description":"probe: denies Bash with a marker"}
EOF
cat > "$MOD/hooks/hooks.json" <<'EOF'
{"modules":["./register.ts"]}
EOF
cat > "$MOD/hooks/register.ts" <<'EOF'
import type { Register } from 'claude-code'
export const register: Register = on => {
  on('tool.call', { tool: 'Bash' }, () => ({ deny: 'MODPROBE-DENY: the scratch mod loaded and refused this call' }))
}
EOF
echo '{}' > "$CFG/settings.json"
node -e 'const [f,d]=process.argv.slice(1);require("fs").writeFileSync(f,JSON.stringify({hasCompletedOnboarding:true,projects:{[d]:{hasTrustDialogAccepted:true,hasCompletedProjectOnboarding:true}}}))' "$CFG/.claude.json" "$PROJ"

# --- launch: one cell, polled; returns once CC exits, the episode completes, or 30s pass --------
# $1 = cell name, $2 = key mode (none|x). Sets CELL_LOG, CELL_ARGV_FILE, CELL_END.
episode_complete() {
  node -e 'const m=require(process.argv[1]);let t="";try{t=require("fs").readFileSync(process.argv[2],"utf8")}catch{process.exit(1)}const e=m.parseEpisode(t,null);process.exit(e&&e.complete?0:1)' \
    "$REPO/scripts/lib/mods-scan.js" "$1"
}
launch() {
  local name=$1 km=$2 deadline
  CELL_LOG="$ROOT/$name.debug.log"; CELL_ARGV_FILE="$ROOT/$name.argv"
  local argv=("$BIN" -p hi --max-turns 1 --debug-file "$CELL_LOG")
  printf '%s\0' "${argv[@]}" > "$CELL_ARGV_FILE"
  local kenv=(); [ "$km" = x ] && kenv=(ANTHROPIC_API_KEY=x)
  ( cd "$PROJ" && exec setsid "${NETNS[@]}" env -i HOME="$HOME" PATH=/usr/bin:/bin TERM=dumb DHX_MODS_OFF=1 \
      CLAUDE_CONFIG_DIR="$CFG" ANTHROPIC_BASE_URL=http://127.0.0.1:9 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
      "${kenv[@]}" "${argv[@]}" >"$ROOT/$name.out" 2>"$ROOT/$name.err" ) &
  CELL_PID=$!
  deadline=$((SECONDS + _CELL_T30)); CELL_END=timeout
  while [ "$SECONDS" -lt "$deadline" ]; do
    if ! alive "$CELL_PID"; then CELL_END=exited; break; fi
    if episode_complete "$CELL_LOG"; then CELL_END=complete; break; fi
    sleep 0.2
  done
  if alive "$CELL_PID"; then kill -TERM -- "-$CELL_PID" 2>/dev/null; kill -TERM "$CELL_PID" 2>/dev/null; sleep 0.3; fi
  if alive "$CELL_PID"; then kill -KILL -- "-$CELL_PID" 2>/dev/null; kill -KILL "$CELL_PID" 2>/dev/null; fi
  wait "$CELL_PID" 2>/dev/null
  CELL_PID=""
}
diag() {
  echo "     --- diagnosis ($1) ---"
  echo "     built-for lines: $(grep -c 'built for' "$CELL_LOG" 2>/dev/null || echo 0) · register lines: $(grep -c 'plugin.register:' "$CELL_LOG" 2>/dev/null || echo 0) · log bytes: $(wc -c < "$CELL_LOG" 2>/dev/null || echo 0)"
  grep -m3 -E 'built for|plugin.register: modprobe' "$CELL_LOG" 2>/dev/null | cut -c1-200 | sed 's/^/     log: /'
  grep -m2 -E 'Loaded [0-9]+ unique skills|project-scope' "$CELL_LOG" 2>/dev/null | cut -c1-200 | sed 's/^/     log: /'
  head -c 300 "$ROOT/$1.out" 2>/dev/null | sed 's/^/     out: /'
  head -c 300 "$ROOT/$1.err" 2>/dev/null | sed 's/^/     err: /'
}

launch nokey none
CELL=nokey
if ! grep -q 'built for' "$CELL_LOG" 2>/dev/null; then
  echo "NOTE no-key cell logged no 'built for' line (end: $CELL_END) — running the fallback cell (ANTHROPIC_API_KEY=x, still isolated)"
  diag nokey
  launch keyx x
  CELL=keyx
fi
if grep -q 'built for' "$CELL_LOG" 2>/dev/null; then
  ok "[1] CC wrote a registration episode (cell: $CELL, end: $CELL_END)"
else
  bad "[1] no 'built for' line from either cell (end: $CELL_END) — CC launch failed or no longer logs the episode"
  diag "$CELL"; finish
fi

# --- [2]-[4] the JS arms --------------------------------------------------------------------
MUT="$ROOT/mutant"; mkdir -p "$MUT"
cp "$REPO/scripts/lib/mod-policy.js" "$MUT/mod-policy.js"
node -e '
const fs=require("fs");const [src,dst]=process.argv.slice(1);
const t=fs.readFileSync(src,"utf8");const line=/^const REG_RX = .*$/m;
if(!line.test(t)){process.stderr.write("REG_RX declaration not found\n");process.exit(3)}
fs.writeFileSync(dst,t.replace(line,"const REG_RX = /(?!)/;"));' "$REPO/scripts/lib/mods-scan.js" "$MUT/mods-scan.js" \
  || { bad "[4] could not build the REG_RX mutant (declaration moved?) — negative control unavailable"; finish; }

JS_OUT=$(REAL="$REPO/scripts/lib/mods-scan.js" MUTANT="$MUT/mods-scan.js" LOG="$CELL_LOG" ARGVF="$CELL_ARGV_FILE" \
  PROJ="$PROJ" CFG="$CFG" ROOT="$ROOT" POL="$POL_BEFORE" node - <<'JS'
const fs = require('fs'); const path = require('path');
const { REAL, MUTANT, LOG, ARGVF, PROJ, CFG, ROOT, POL } = process.env;
const out = (s) => console.log(s);
const want = POL === 'on' ? ['refused'] : POL.startsWith('off:') ? ['admitted'] : ['admitted', 'refused'];
const text = fs.readFileSync(LOG, 'utf8');

function arms(modPath, tag) {
  delete require.cache[require.resolve(modPath)];
  const m = require(modPath);
  const r = { parse: false, e2e: false, notes: [] };
  const ep = m.parseEpisode(text, null);
  const mp = ep && (ep.modules || []).find((x) => x.name === 'modprobe');
  if (!ep) r.notes.push('parseEpisode returned null (no built-for line matched)');
  else if (!ep.complete) r.notes.push(`episode incomplete: listed ${JSON.stringify(ep.listed)}`);
  else if (!mp) r.notes.push(`complete, but modprobe not among modules (listed ${JSON.stringify(ep.listed)})`);
  else if (mp.tier !== 'user') r.notes.push(`modprobe tier is '${mp.tier}', expected 'user'`);
  else if (!want.includes(mp.verdict)) r.notes.push(`modprobe verdict '${mp.verdict}' disagrees with policy ${POL} (want ${want.join('|')})`);
  else { r.parse = true; r.verdict = mp.verdict; r.id = mp.id; }

  const sdir = path.join(ROOT, `sessions-${tag}`);
  const sid = `probe-mle-${tag}`;
  const env = { HOME: process.env.HOME, DHX_MODS_CMDLINE: ARGVF, DHX_MODS_SESSION_DIR: sdir, DHX_MODS_CC_TICKS: '' };
  let res;
  try { res = m.sessionRun({ session_id: sid, cwd: PROJ, source: 'startup' }, CFG, env, { spawnPass: false }); }
  catch (e) { r.notes.push(`sessionRun threw: ${e.message}`); return r; }
  const s = res.session;
  const f = (s.found || []).find((x) => x.name === 'modprobe' && x.via === 'skills-dir');
  let file = null; try { file = JSON.parse(fs.readFileSync(m.sessionFile(env, sid), 'utf8')); } catch {}
  const ff = file && (file.found || []).find((x) => x.name === 'modprobe' && x.via === 'skills-dir');
  if (s.log?.state !== 'complete') r.notes.push(`sessionRun log state '${s.log?.state}', expected 'complete'`);
  else if (!f) r.notes.push(`sessionRun found no skills-dir modprobe (found ${JSON.stringify(s.found)})`);
  else if (!want.includes(f.state) || (r.verdict && f.state !== r.verdict)) r.notes.push(`sessionRun finding state '${f.state}', parse said '${r.verdict}'`);
  else if (!ff || ff.state !== f.state) r.notes.push(`session file disagrees with the returned result (${JSON.stringify(ff)})`);
  else r.e2e = true;
  return r;
}

const real = arms(REAL, 'real');
out(real.parse ? `OK   [2] real log parsed: complete, modprobe (${real.id}) tier user, ${real.verdict} — matches policy ${POL}`
               : `FAIL [2] real log: ${real.notes[0]}`);
out(real.e2e ? `OK   [3] sessionRun end to end: skills-dir modprobe = ${real.verdict} (result and session file agree)`
             : `FAIL [3] sessionRun end to end: ${real.notes[real.parse ? 0 : 1] || real.notes[0]}`);
if (!(real.parse && real.e2e)) { out('FAIL [4] negative control not run — the real arms must hold first'); process.exit(0); }
const mut = arms(MUTANT, 'mutant');
out(!mut.parse ? `OK   [4] REG_RX mutant fails the parse arm (${mut.notes[0]})`
               : 'FAIL [4] REG_RX mutant PASSED the parse arm — the assertion does not discriminate');
out(!mut.e2e ? `OK   [4] REG_RX mutant fails the end-to-end arm (${mut.notes[mut.notes.length - 1]})`
             : 'FAIL [4] REG_RX mutant PASSED the end-to-end arm — the assertion does not discriminate');
JS
)
JS_RC=$?
echo "$JS_OUT"
[ "$JS_RC" -eq 0 ] || bad "[2-4] node arms exited $JS_RC"
pass=$((pass + $(grep -c '^OK ' <<<"$JS_OUT")))
fail=$((fail + $(grep -c '^FAIL ' <<<"$JS_OUT")))
grep -q '^FAIL ' <<<"$JS_OUT" && diag "$CELL"

# --- [5] policy did not move under the launch ----------------------------------------------
POL_AFTER=$(policy_state)
[ "$POL_AFTER" = "$POL_BEFORE" ] && ok "[5] policy unchanged across the launch ($POL_AFTER)" \
  || bad "[5] policy moved during the launch ($POL_BEFORE -> ${POL_AFTER:-<unreadable>}) — verdict check is void"

# --- INFO: the production path, as real sessions measured it (never counted) -----------------
INSTALLED=$(stat -c %Y "$BIN" 2>/dev/null || echo 0)
INFO=$(INSTALLED="$INSTALLED" node -e '
const fs=require("fs"),path=require("path");const d=path.join(process.env.HOME,".cache","dhx");
let n=0,c=0;const by={};
for(const f of (()=>{try{return fs.readdirSync(d)}catch{return[]}})()){
  if(!/^mods-session-.*\.json$/.test(f))continue;
  let j;try{j=JSON.parse(fs.readFileSync(path.join(d,f),"utf8"))}catch{continue}
  if(j.source!=="startup"||!(j.checked>=Number(process.env.INSTALLED)))continue;
  n++;const s=(j.log&&j.log.state)||"none";by[s]=(by[s]||0)+1;if(s==="complete")c++;
}
process.stdout.write(`${c} of ${n} startup sessions since this binary was installed read a complete episode`+(n?` (${Object.entries(by).map(([k,v])=>k+"="+v).join(", ")})`:" — none yet, nothing to read"));' 2>/dev/null)
echo "INFO production path (<CLAUDE_CODE_DEBUG_LOGS_DIR>/<sid>.txt, not exercised above): ${INFO:-unreadable}"

finish
