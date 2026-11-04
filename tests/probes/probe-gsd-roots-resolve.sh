#!/bin/bash
# Probe: the hardcoded gsd-runtime path constants track the live gsd install
# dir name. Six surfaces hardcode it:
#   - dhx/statusline-wrapper.js          GSD_LIVE_ROOT / GSD_FORK_ROOT (drift detection)
#   - dhx/dhx-health-check.sh            symlink-checklist `for item in ...` loop
#   - dhx/dhx-gsd-canonical-mirror-gate.sh  GSD_LIVE_ROOT write-protection subtree
#   - dhx/dhx-gsd-drift-surface.sh       cp repair-command paths
#   - scripts/dhx-gsd-triad.sh           LIVE_ROOT/CANONICAL_ROOT defaults + rel-strip dialect
#   - scripts/dhx-draft-buffer.sh        canonical path-dialect normalizer
# The first two were fixed 2026-06-05 (the user-visible follow-ups); the latter
# four are the silently-broken tail migrated by the 2026-06-05 follow-up brief.
#
# Failure mode this guards (observed 2026-06-05): `@opengsd/gsd-core@1.3.1`
# renamed `~/.claude/get-shit-done/` -> `~/.claude/gsd-core/` and migrated the
# fork mirror to `gsd-local-patches/gsd-core/`. The stale `get-shit-done`
# literals were SILENT — health-check counted a permanently-missing dir (false
# `patches:DRIFT 1 broken symlink`), and scanRecursive(missing dir) returned
# gsd_mtime/count=0 so the statusline gsd drift trigger never fired (dead, no
# error). A future rename does the same. This is NOT hermetically guardable from
# the consumer side — the existing probe-gsd-fork-aware-drift.sh exercises the
# mechanism with OVERRIDE roots, so it can't catch a stale DEFAULT.
#
# Static checks (always run): the source literals name `gsd-core`, not the
# retired `get-shit-done`. Live-resolve checks (only when gsd is installed):
# the named live root + fork mirror actually exist — catches the NEXT rename
# (source still names the old dir, live dir moved -> red).
#
# Backs decisions.md 2026-06-05 "gsd-core 1.3.1 rename — hooks follow-ups" row
# AND the 2026-06-05 "gsd-core runtime-surface migration tail" row (4 surfaces).
# Run: bash tests/probes/probe-gsd-roots-resolve.sh
# SAFE_FOR_LIVE: yes   (grep-only against in-repo source + read-only dir-exists checks on live ~/.claude; no writes)
# LIVE_RUNTIME: yes  (asserts the live gsd-core root + agents/skills populations resolve; a gsd layout move flips it with the repo unchanged)
# Also: the gate's hooks/ + scripts/ manifest arms and the live manifest's staleness (2026-10-06).
# LIVE_SUBJECT: dhx/dhx-gsd-canonical-mirror-gate.sh dhx/dhx-gsd-drift-surface.sh scripts/dhx-gsd-triad.sh scripts/dhx-draft-buffer.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WRAPPER="$REPO_ROOT/dhx/statusline-wrapper.js"
HEALTH="$REPO_ROOT/dhx/dhx-health-check.sh"

pass=0
fail=0
assert() {
  local name="$1" cond="$2"
  if eval "$cond"; then echo "OK   $name"; pass=$((pass+1));
  else echo "FAIL $name"; fail=$((fail+1)); fi
}

# --- Static: source literals name the live gsd dir, not the retired name ---
LIVE_LINE="$(grep -nE 'const GSD_LIVE_ROOT' "$WRAPPER" || true)"
FORK_LINE="$(grep -nE 'const GSD_FORK_ROOT' "$WRAPPER" || true)"
HEALTH_LOOP="$(grep -nE '^for item in .* hooks ' "$HEALTH" || true)"

assert "statusline GSD_LIVE_ROOT names 'gsd-core'"            "grep -q \"'gsd-core'\" <<<\"\$LIVE_LINE\""
assert "statusline GSD_LIVE_ROOT drops retired 'get-shit-done'" "! grep -q 'get-shit-done' <<<\"\$LIVE_LINE\""
assert "statusline GSD_FORK_ROOT names 'gsd-local-patches','gsd-core'" "grep -q \"'gsd-local-patches', 'gsd-core'\" <<<\"\$FORK_LINE\""
assert "statusline GSD_FORK_ROOT drops retired 'get-shit-done'" "! grep -q 'get-shit-done' <<<\"\$FORK_LINE\""
assert "health-check checklist names 'gsd-core'"              "grep -q 'gsd-core' <<<\"\$HEALTH_LOOP\""
assert "health-check checklist drops retired 'get-shit-done'" "! grep -q 'get-shit-done' <<<\"\$HEALTH_LOOP\""
# 2026-09-15: the loop's membership, not just the gsd name. `dhx-tools` is in
# symlinks.yaml ccs-profiles.links and the dashboard's parity check skips its own
# reference profile, so this loop is the only per-lane detector for it. The
# retired config-root `package.json` (gsd-core 1.10.0 #2544) must stay out — it
# counted a permanently-missing item for two months.
assert "health-check checklist names 'dhx-tools'"             "grep -q 'dhx-tools' <<<\"\$HEALTH_LOOP\""
assert "health-check checklist drops retired 'package.json'"  "! grep -q 'package\.json' <<<\"\$HEALTH_LOOP\""

# --- Static: the 2026-06-05 tail — four runtime surfaces. Target the SPECIFIC
#     load-bearing literal on each, never the whole file: the gate + triad carry
#     intentional "renamed get-shit-done → gsd-core" rename-note comments, so a
#     whole-file negative grep would false-fail. The staleness these guard is
#     SILENT — the gate would guard a missing dir (write-protection gap), the
#     triad/draft-buffer/drift-surface would resolve wrong paths with no error. ---
GATE="$REPO_ROOT/dhx/dhx-gsd-canonical-mirror-gate.sh"
DRIFT_SURFACE="$REPO_ROOT/dhx/dhx-gsd-drift-surface.sh"
TRIAD="$REPO_ROOT/scripts/dhx-gsd-triad.sh"
DRAFT_BUFFER="$REPO_ROOT/scripts/dhx-draft-buffer.sh"

# Gate: the GSD_LIVE_ROOT assignment (not the rename-note comment).
GATE_ROOT_LINE="$(grep -nE '^GSD_LIVE_ROOT=' "$GATE" || true)"
assert "gate GSD_LIVE_ROOT names 'gsd-core'"                "grep -q 'gsd-core' <<<\"\$GATE_ROOT_LINE\""
assert "gate GSD_LIVE_ROOT drops retired 'get-shit-done'"   "! grep -q 'get-shit-done' <<<\"\$GATE_ROOT_LINE\""

# Gate prefix-managed arms (2026-07-15 widen): the case arms MUST track
# gsd-core's GSD_PREFIX_MANAGED_DIRS contract (gsd-tools.cjs — agents/skills/
# commands iterated with startsWith('gsd-')). A dropped or renamed arm silently
# reopens the agents/-blind-spot class: the write passes the case-check with no
# error. Grep the case-arm PATTERNS (quoted literals), not comments.
for dir in agents skills commands; do
  GATE_ARM_COUNT="$(grep -cF "\"\$HOME/.claude/$dir/gsd-\"*" "$GATE" || true)"
  assert "gate guards prefix-managed arm '$dir/gsd-*'" "[ \"$GATE_ARM_COUNT\" -ge 1 ]"
done

# Gate manifest arms (2026-10-06): hooks/ and scripts/ route to a
# gsd-file-manifest.json membership test. A dropped arm silently un-guards every
# gsd-shipped file there; a renamed manifest default does the same through the
# `absent` → WARN tier. Grep the arm pattern AND its routing assignment.
for dir in hooks scripts; do
  GATE_MARM_COUNT="$(grep -cF "\"\$HOME/.claude/$dir/\"*) MANIFEST_SURFACE=$dir" "$GATE" || true)"
  assert "gate routes '$dir/' to the manifest test" "[ \"$GATE_MARM_COUNT\" -ge 1 ]"
done
GATE_MANIFEST_DEFAULT="$(grep -cF 'DHX_GSD_MANIFEST:-$HOME/.claude/gsd-file-manifest.json' "$GATE" || true)"
assert "gate manifest default names ~/.claude/gsd-file-manifest.json" "[ \"$GATE_MANIFEST_DEFAULT\" -ge 1 ]"
# The oracle arm (2026-10-07): the manifest itself is write-guarded. A dropped arm
# lets an Edit un-list a gsd file and silence the two arms above for it.
GATE_ORACLE_ARM="$(grep -cF '"$GSD_MANIFEST") ORACLE=1' "$GATE" || true)"
assert "gate guards the manifest itself (\"\$GSD_MANIFEST\" arm)" "[ \"$GATE_ORACLE_ARM\" -ge 1 ]"

# Drift-surface: the cp repair-command printf line.
DRIFT_CP_LINE="$(grep -nF 'printf '\''  cp ~/.claude/' "$DRIFT_SURFACE" || true)"
assert "drift-surface cp command names 'gsd-core'"          "grep -q 'gsd-core' <<<\"\$DRIFT_CP_LINE\""
assert "drift-surface cp command drops 'get-shit-done'"     "! grep -q 'get-shit-done' <<<\"\$DRIFT_CP_LINE\""

# Triad: the root defaults AND the gsd-core/ dialect (both load-bearing per D-32). Since
# 2026-11-04 the triad walks the mirror's gsd-core subtree instead of stripping a files[]
# prefix, so the dialect lives in the row it builds: display rel + pristine path, both
# `gsd-core/$sub` (2 sites).
TRIAD_ROOT_LINES="$(grep -nE '^(LIVE_ROOT|CANONICAL_ROOT)=' "$TRIAD" || true)"
TRIAD_STRIP_NEW="$(grep -oF 'gsd-core/$sub' "$TRIAD" | wc -l)"
TRIAD_STRIP_OLD="$(grep -cF 'rel#get-shit-done/' "$TRIAD" || true)"
assert "triad LIVE/CANONICAL roots name 'gsd-core'"         "grep -q 'gsd-core' <<<\"\$TRIAD_ROOT_LINES\""
assert "triad roots drop retired 'get-shit-done'"           "! grep -q 'get-shit-done' <<<\"\$TRIAD_ROOT_LINES\""
assert "triad subtree rows use the 'gsd-core/' dialect (display + pristine)" "[ \"\$TRIAD_STRIP_NEW\" -eq 2 ]"
assert "triad rel-strip drops 'get-shit-done/'"             "[ \"\$TRIAD_STRIP_OLD\" -eq 0 ]"

# Draft-buffer: fully migrated — no rename-note comment, so whole-file is valid.
DRAFT_PREPEND="$(grep -cF 'gsd-core/$input' "$DRAFT_BUFFER" || true)"
assert "draft-buffer prepends canonical 'gsd-core/'"        "[ \"\$DRAFT_PREPEND\" -ge 1 ]"
assert "draft-buffer drops retired 'get-shit-done'"         "! grep -q 'get-shit-done' \"$DRAFT_BUFFER\""

# --- Live-resolve: only when gsd is installed (manifest is a stable marker) ---
LIVE_ROOT="$HOME/.claude/gsd-core"
FORK_PARENT="$HOME/.claude/gsd-local-patches"
FORK_ROOT="$FORK_PARENT/gsd-core"

if [[ -e "$HOME/.claude/gsd-file-manifest.json" ]]; then
  assert "live gsd runtime dir resolves ($LIVE_ROOT)" "[[ -d \"$LIVE_ROOT\" ]]"
  # Prefix-managed arms point at a real population (catches a gsd-side layout
  # move: arm still matches the OLD path while the live files migrated →
  # gate silently guards nothing there). agents/ and skills/ are always
  # populated on an installed gsd; commands/ is profile-staged (may be empty),
  # so it gets no live-population assertion.
  assert "live agents/gsd-* population exists" "compgen -G \"$HOME/.claude/agents/gsd-*\" >/dev/null"
  assert "live skills/gsd-* population exists" "compgen -G \"$HOME/.claude/skills/gsd-*\" >/dev/null"
  # Manifest staleness (2026-10-06): the gate's hooks/ + scripts/ arms trust
  # gsd-file-manifest.json for membership. A manifest that stops parsing fails the
  # gate safe (BLOCK); one whose `.files` stops being a path-keyed object, or that
  # describes a different install than the one on disk, silently mis-scopes it.
  MANIFEST="$HOME/.claude/gsd-file-manifest.json"
  assert "manifest parses and .files is an object" "jq -e '.files | type == \"object\"' \"$MANIFEST\" >/dev/null 2>&1"
  assert "manifest member hooks/managed-hooks-registry.cjs listed AND on disk" \
    "jq -e '.files | has(\"hooks/managed-hooks-registry.cjs\")' \"$MANIFEST\" >/dev/null 2>&1 && [[ -f \"$HOME/.claude/hooks/managed-hooks-registry.cjs\" ]]"
  MANIFEST_HOOKS_N="$(jq -r '.files | keys[]' "$MANIFEST" 2>/dev/null | grep -c '^hooks/' || true)"
  MANIFEST_SCRIPTS_N="$(jq -r '.files | keys[]' "$MANIFEST" 2>/dev/null | grep -c '^scripts/' || true)"
  assert "manifest lists a hooks/ population ($MANIFEST_HOOKS_N)" "[ \"$MANIFEST_HOOKS_N\" -ge 1 ]"
  assert "manifest lists a scripts/ population ($MANIFEST_SCRIPTS_N)" "[ \"$MANIFEST_SCRIPTS_N\" -ge 1 ]"
  if [[ -f "$LIVE_ROOT/VERSION" ]]; then
    MANIFEST_VER="$(jq -r '.version // empty' "$MANIFEST" 2>/dev/null)"
    LIVE_VER="$(tr -d '[:space:]' < "$LIVE_ROOT/VERSION")"
    assert "manifest .version ($MANIFEST_VER) == gsd-core/VERSION ($LIVE_VER)" "[ -n \"$MANIFEST_VER\" ] && [ \"$MANIFEST_VER\" = \"$LIVE_VER\" ]"
  else
    echo "SKIP manifest-version check — $LIVE_ROOT/VERSION absent"
  fi
  # Fork mirror is optional infrastructure; only assert if the fork tree exists.
  if [[ -d "$FORK_PARENT" ]]; then
    assert "live fork mirror resolves ($FORK_ROOT)" "[[ -d \"$FORK_ROOT\" ]]"
  else
    echo "SKIP live fork-mirror check — gsd-local-patches/ absent (no fork system)"
  fi
else
  echo "SKIP live-resolve checks — gsd not installed (no ~/.claude/gsd-file-manifest.json)"
fi

echo ""
echo "$pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
