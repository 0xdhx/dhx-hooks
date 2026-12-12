#!/usr/bin/env bash
# probe-session-start-dirty-tree-cap.sh — the post-deploy bar's worst-case dirty-tree fixture: with the
# dirty-tree block at its 2048-byte session-start cap, the REAL SessionStart dispatcher's whole stdout
# stays under the 10,000 characters past which Claude Code persists it behind a 2 KB preview (HP-080).
# Backs docs/decisions.md 2026-11-21 dirty-tree cap row (design note
# docs/research/2026-11-21-sessionstart-content-and-channels-design-note.md § 4a row 3, § 5 F4 and F5).
#
# THE FIXTURE MACHINE (a fixture HOME bound into the sandbox): ~/repos/cross-repo is a git repo with 300
# untracked files (an allowlisted shared tree, so dhx-dirty-tree.sh asks dhx-who for the owner map), and
# ~/.claude/dhx-tools/dhx-history/dhx-who.sh is a STUB helper. The stub answers the protocol probe, logs
# its argv, and prints a payload shaped like dhx-who's (head line, imperative line, owner groups,
# pointer) of exactly the --max-bytes it was passed: the most the hook can relay. The real helper's
# capping is proven where it lives (skills tests/probe-dhx-who-session-start-cap.sh: a 15,281-byte
# fixture payload renders 1,958 bytes). A second stub ignores --max-bytes and prints ~15 KB, a helper
# regression the hook's own 2048-byte backstop must absorb.
#
# SCOPE. The other children run as they do on this machine with an empty fixture watch dir. The watch
# board and history (design note F1/F2) leave session start in their own commits; their size is not
# what this probe measures. A coincident-alarm fixture is the F5 deploy record's, not this probe's.
#
# Arms:
#   [C1] CONTROL: the stub run directly prints exactly 2048 bytes for --max-bytes 2048 (so "the block
#        is at the cap" is a fact of the fixture, not an assumption)
#   [1]  the dispatcher exits 0 and ran to its last child
#   [2]  the hook passed --max-bytes 2048 to the helper
#   [3]  the stub's whole 2048-byte block is in the dispatcher's stdout, verbatim
#   [4]  the dispatcher's whole stdout is under 10,000 characters
#   [5]  regression stub (~15 KB whatever the flag): the hook's backstop prints the bare count and the
#        over-cap notice, none of the payload, and the whole stdout is still under 10,000 characters
#
# WHAT IT RUNS. `dhx-plugin/plugins/dhx/hooks/session-start.sh` from THIS tree, inside bwrap with `/`
# read-only, a tmpfs /tmp, no network, its own pid namespace — the harness of
# probe-session-start-posture-silent.sh: the dispatcher's hardcoded /home/dhx/.claude/hooks/<x> children
# resolve into the delivered tree's dhx/ (scripts/lib/dhx-delivery.sh dd_live_root), and this tree's
# dhx/ and scripts/ are bind-mounted over that tree's two dirs, so a lane tests its own children.
#
# Control-tested 2026-11-21: with the pre-change dhx-dirty-tree.sh (CEILING 16384, no --max-bytes;
# DHX_DIRTY_TREE_HOOK_UNDER_TEST=<copy>) [2]-[5] are RED: no flag passed, so the stub prints ~15 KB,
# the hook relays it whole and the dispatcher's stdout passes 10,000 characters.
#
# A missing or unusable bwrap is a FAIL, not a SKIP: this probe has nothing else to run.
#
# Run: bash tests/probes/probe-session-start-dirty-tree-cap.sh
#
# SAFE_FOR_LIVE: yes   (every run is inside bwrap with `/` read-only, a fresh tmpfs /tmp, no network;
#                       the env is `env -i` from an allowlist; the only writable host paths are a fixture
#                       HOME and cache dir under one mktemp root, removed on exit; the fixture git repo
#                       is built in that root; a child writing a hardcoded live path fails with EROFS)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (2 sandboxed dispatcher runs + 1 stub run, ~4 s)
# SUITE_TIMEOUT: 90
set -uo pipefail
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }
_T40=$(probe_scaled 40)

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
DISPATCHER="$REPO/dhx-plugin/plugins/dhx/hooks/session-start.sh"
HOOK_SRC="${DHX_DIRTY_TREE_HOOK_UNDER_TEST:-$REPO/dhx/dhx-dirty-tree.sh}"   # control-testing seam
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

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-ss-dtcap-XXXXXX")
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
mkdir -p "$T/home/.claude/dhx-tools/dhx-history" "$T/home/repos" "$T/cache" "$T/watch" "$T/dhx" \
  || { echo "FAIL fixture setup: fixture dirs under $T"; exit 1; }
# This tree's dhx/, with the hook under test in place of its own (identical unless the seam is set).
cp -a "$REPO/dhx/." "$T/dhx/" && cp "$HOOK_SRC" "$T/dhx/dhx-dirty-tree.sh" \
  || { echo "FAIL fixture setup: copy of dhx/ with the hook under test"; exit 1; }
FR="$T/home/repos/cross-repo"
git init -q "$FR" && git -C "$FR" config maintenance.auto false \
  && git -C "$FR" -c user.email=p@e -c user.name=p commit -q --allow-empty -m init \
  || { echo "FAIL fixture setup: fixture repo"; exit 1; }
[[ "$(git -C "$FR" rev-parse --show-toplevel 2>/dev/null)" == "$(cd "$FR" && pwd -P)" ]] \
  || { echo "FAIL fixture setup: $FR is not its own git repo"; exit 1; }
for i in $(seq -w 1 300); do echo x > "$FR/dirty-$i.md"; done
[ "$(git -C "$FR" status --porcelain | wc -l)" -eq 300 ] || { echo "FAIL fixture setup: 300 dirty files"; exit 1; }

# The stubs. "capped" fits its payload to --max-bytes exactly; "regressed" ignores it.
mk_stub() { # <path> <capped|regressed>
  cat > "$1" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "\$HOME/who-argv.log"
[ "\${1:-}" = "--version" ] && { echo "dhx-who protocol 1"; exit 0; }
mode=$2 cap=""
while [ \$# -gt 0 ]; do [ "\$1" = "--max-bytes" ] && cap=\$2; shift; done
[ "\$mode" = regressed ] && cap=15000
[ -n "\$cap" ] || cap=15000
python3 - "\$cap" <<'PY'
import sys
cap = int(sys.argv[1])
head = ["[shared-tree state] cross-repo: 300 uncommitted (0 modified, 300 untracked). Snapshot 11-21 12:00Z — recompute with \`git status\` + \`dhx-who\`; files may have been committed or newly dirtied since.",
        "State report, not a task: do not commit, revert, or clean listed files unprompted. A LIVE peer's files are that session's work in progress unless its header reports a finished bg job — exclude them from any pathspec you stage.",
        'changed while a background Bash call by "fixture peer" (CCS a) — LIVE, session busy']
tail = "› full report: dhx-who --repo /tmp/probe-home/repos/cross-repo — N of 300 dirty paths listed here; 1 owner group shortened to fit the 2048-byte session-start cap."
lines, i = list(head), 0
size = lambda ls: len("\n".join(ls + [tail]).encode()) + 1
while size(lines + [f"  ? dirty-{i:03d}.md (mtime 11-21 11:00Z)"]) <= cap - 12:   # room for the rollup
    lines.append(f"  ? dirty-{i:03d}.md (mtime 11-21 11:00Z)"); i += 1
pad = cap - size(lines)
lines.append("  rollup: " + "x" * max(0, pad - 11))
out = "\n".join(lines + [tail])
print(out)
PY
EOF
  chmod +x "$1"
}
mk_stub "$T/home/.claude/dhx-tools/dhx-history/dhx-who.sh" capped
mk_stub "$T/regressed.sh" regressed

STDIN='{"session_id":"probe-dtcap","transcript_path":"/tmp/probe-home/t.jsonl","cwd":"/tmp/probe-home/repos/cross-repo","hook_event_name":"SessionStart","source":"startup"}'
# sandboxed <out> <cmd…> — runs cmd in the sandbox with the fixture env; prints its rc
sandboxed() {
  local out=$1; shift
  printf '%s' "$STDIN" | timeout "$_T40" "${BW[@]}" \
    --ro-bind "$T/dhx" "$LIVE_DHX" --ro-bind "$REPO/scripts" "$LIVE_SCRIPTS" \
    --bind "$T/home" /tmp/probe-home --bind "$T/cache" /tmp/probe-cache --ro-bind "$T/watch" /tmp/probe-watch \
    --chdir /tmp/probe-home/repos/cross-repo \
    /usr/bin/env -i PATH="$PATH" HOME=/tmp/probe-home TMPDIR=/tmp LANG=C.UTF-8 USER="${USER:-probe}" \
      DHX_WATCH_DIR=/tmp/probe-watch DHX_WATCH_HEALTH_CACHE=/tmp/probe-home/no-health-cache.json \
      DHX_HOOKS_CACHE_DIR=/tmp/probe-cache DHX_KM_ACCEPTANCE_DISABLE=1 \
      "$@" > "$out" 2> "$out.err"
  echo $?
}
chars() { python3 -c 'import sys; print(len(open(sys.argv[1], encoding="utf-8", errors="replace").read()))' "$1"; }

# ── CONTROL: the capped stub is at the cap ──
HOME="$T/home" bash "$T/home/.claude/dhx-tools/dhx-history/dhx-who.sh" --repo "$FR" --max-bytes 2048 > "$T/c1.out"
if [ "$(stat -c %s "$T/c1.out")" -eq 2048 ] && grep -qF '[shared-tree state]' < <(head -c 19 "$T/c1.out"); then
  ok "[C1] CONTROL: the stub prints exactly 2048 bytes, payload-shaped, for --max-bytes 2048"
else fail "[C1] CONTROL: the stub is at the cap" "bytes: $(stat -c %s "$T/c1.out")"; fi
: > "$T/home/who-argv.log"

# ── The dispatcher, worst-case dirty tree ──
rc=$(sandboxed "$T/d.out" bash "$DISPATCHER")  # mkdir-gate: prints the run's rc, never a path
TM="$T/cache/session-start-timing"
if [ "$rc" = 0 ] && [ -s "$TM/drift-dark.log" ] && [ -s "$TM/dirty-tree.log" ]; then
  ok "[1] the dispatcher exits 0 and ran to its last child (dirty-tree and drift-dark samples written)"
else
  fail "[1] the dispatcher ran to its last child" "rc=$rc samples: $(ls "$TM" 2>/dev/null | tr '\n' ' ') err: $(head -c 300 "$T/d.out.err")"
  fail "[2]-[5] not judged: a size over a dispatcher that did not run would pass vacuously"
  finish
fi
if grep -qE -- '--max-bytes 2048( |$)' < <(grep -v '^--version' "$T/home/who-argv.log"); then
  ok "[2] the hook passed --max-bytes 2048 to the helper"
else fail "[2] the hook passed --max-bytes 2048" "argv: $(cat "$T/home/who-argv.log")"; fi
if python3 -c 'import sys; a=open(sys.argv[1],"rb").read(); b=open(sys.argv[2],"rb").read(); sys.exit(0 if b in a else 1)' "$T/d.out" "$T/c1.out"; then
  ok "[3] the whole 2048-byte block is in the dispatcher's stdout, verbatim"
else fail "[3] the capped block reached stdout" "stdout head: $(head -c 300 "$T/d.out")"; fi
N=$(chars "$T/d.out")
if [ "$N" -lt 10000 ]; then
  ok "[4] the dispatcher's whole stdout is $N characters, under 10,000"
else fail "[4] the dispatcher's whole stdout is under 10,000 characters" "it is $N"; fi

# ── The dispatcher, helper regression (ignores the cap) ──
cp "$T/regressed.sh" "$T/home/.claude/dhx-tools/dhx-history/dhx-who.sh"
rm -rf "$T/cache"/* 2>/dev/null
rc=$(sandboxed "$T/r.out" bash "$DISPATCHER")  # mkdir-gate: prints the run's rc, never a path
N=$(chars "$T/r.out")
if [ "$rc" = 0 ] && grep -q 'dhx-who attribution payload over cap ([0-9]* bytes vs 2048 limit' "$T/r.out" \
   && grep -qF 'Working tree has 300 uncommitted changes (0 modified, 300 untracked)' "$T/r.out" \
   && ! grep -qF '[shared-tree state]' "$T/r.out" && [ "$N" -lt 10000 ]; then
  ok "[5] a helper that ignores the cap: bare count + over-cap notice, no payload, stdout $N characters"
else fail "[5] the hook's backstop absorbs a ~15 KB payload" "rc=$rc chars=$N notice: $(grep -c 'over cap' "$T/r.out")"; fi

finish
