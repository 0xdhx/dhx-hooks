#!/bin/bash
# probe-gsd-canonical-mirror-gate-tiered-outcome.sh — Phase 16 (REQ-DRIFT-ACTION-03),
# reworked 2026-07-14 for the block-all-steady-state ratification (see docs/decisions.md).
#
# Backs REQ-DRIFT-ACTION-03. Exercises the canonical-mirror gate hook's tiered
# outcome (dhx/dhx-gsd-canonical-mirror-gate.sh) under the BLOCK-ALL steady state:
# with a readable backup-meta.json, every in-subtree edit lacking a valid marker
# blocks (exit 2); `files[]` membership now selects only the MESSAGE, not
# block-vs-warn. The only WARN survivor is an ABSENT backup-meta (fresh install).
#
#   (a) BLOCK/member      — exit 2 + "load-bearing" on a backup-meta member
#   (b) PASS              — exit 0 silent with a valid (unexpired, listed) marker
#   (c) BLOCK/non-member  — exit 2 + "no live fork patch" on a non-member subtree
#                           file WITH a POPULATED files[] (was WARN/exit 1 pre-
#                           2026-07-14; this case pins the block-all flip)
#   (d) happy             — exit 0 silent for a path outside the guarded subtree
#   (e) EXPIRED           — an expired marker (past the D-28 60s grace) is treated
#                           as absent → falls through to the BLOCK tier
#   (f) CORRUPT           — an unreadable/non-array backup-meta → WR-02 fail-safe
#                           BLOCK, with the honest "unreadable/corrupt" message
#                           (NOT "load-bearing")
#   (g) EMPTY/negative-control — a parseable `files: []` (today's live steady
#                           state) → block-all with "no live fork patch". This
#                           case is the NEGATIVE CONTROL: it asserts on the
#                           MESSAGE, not just exit 2, because the pre-fix script
#                           ALSO exit-2'd on parseable-empty but with the wrong
#                           "load-bearing" message. Run it against the old script
#                           to see it fail:  GATE=<old> bash <this probe>
#   (h) ABSENT            — a missing backup-meta (fresh install) → WARN/exit 1,
#                           the one surviving WARN tier
#   (i)-(m) prefix-arms   — 2026-07-15 widen to ~/.claude/{agents,skills,
#                           commands}/gsd-* (GSD_PREFIX_MANAGED_DIRS parity):
#                           member block on the agents/ dialect (i), dhx-*
#                           same-dir precision control passes (j), skills/
#                           commands block (k)/(l), marker escape valve honors
#                           the agents/ rel dialect (m)
#   (n)-(t) manifest-arms — 2026-10-06 ~/.claude/hooks/ + scripts/ arms, keyed on
#                           gsd-file-manifest.json membership (DHX_GSD_MANIFEST
#                           fixtures): hooks/ listed → fork-route message, no cp
#                           (n); listed without a gsd- prefix still blocks (o);
#                           scripts/ → build-artifact-patch message (p); unlisted
#                           cohabitants silent (q); manifest absent → WARN, dhx-*
#                           silent (r); corrupt / non-object .files → BLOCK,
#                           dhx-* silent (s); marker valve on the hooks/ key and
#                           over a corrupt manifest (t)
#   (u) lane alias        — sandbox HOME: ~/.ccs/instances/<lane>/<dir> that
#                           resolves to ~/.claude/<dir> is guarded like the
#                           canonical path; a lane's own real dir is not
#   (v)-(aa) spellings    — 2026-10-07 physical location + file identity (see
#                           each section's INVARIANT)
#   (bb) the oracle       — 2026-10-07 gsd-file-manifest.json itself: blocked by
#                           identity under every spelling, own remediation, no
#                           marker opens it, nor does DHX_SKIP_DRIFT_GATE (which
#                           still silences every other arm)
#   (cc) byte-exact target — 2026-10-07 a newline (file name or directory segment) is
#                           part of the name: distinct newline-bearing files pass, a
#                           hardlink that IS a guarded file blocks (71e67b52 let it
#                           through — the strip was a bypass too), NUL keeps its
#                           denial, a LF/NUL-suffixed session_id borrows no marker.
#                           GATE=<71e67b52 gate> reds 19: the exit-0, hardlink,
#                           NUL-warning and session cases
#   Negative control 2026-10-06: GATE=<pre-change gate> reds 19 assertions across
#   (n)(o)(p)(r)(s)(u). The precision/valve assertions (q)(r-dhx)(s-dhx)(t)(u-real)
#   assert exit 0, which a gate guarding nothing passes trivially; they were proven
#   by mutants instead (a directory-wide arm, no dhx-* carve-out, marker ignored,
#   alias rewrite by spelling) — each mutant reds its case.
#
# Backs: 16-SPEC.md REQ-DRIFT-ACTION-03 acceptance criteria (a)-(e), extended
# (f)-(h) for the 2026-07-14 corrupt/parseable-empty split + block-all ratify.
# Run: bash tests/probes/probe-gsd-canonical-mirror-gate-tiered-outcome.sh
# Negative control: GATE=/path/to/pre-fix-gate.sh bash tests/probes/probe-...sh
#   (case (g) — and (c) — MUST fail: the pre-fix script emits "load-bearing" for
#    parseable-empty/non-member instead of "no live fork patch".)
#
# All fixtures (marker dir, backup-meta fixtures, marker files) live under a
# single mktemp -d; the gate hook is fed them via DHX_DRAFT_BUFFER_DIR +
# DHX_BACKUP_META env overrides (locked as MUST-haves by Plan 16-02 Task 2.1).
# The live ~/.cache/dhx/ and ~/.claude/gsd-local-patches/ are never touched.

# SAFE_FOR_LIVE: yes  (mktemp + env-override via DHX_DRAFT_BUFFER_DIR + DHX_BACKUP_META + DHX_GSD_MANIFEST, sandbox HOME for the lane-alias cases; never reads/writes live ~/.cache/dhx/, ~/.claude/gsd-local-patches/ or the live manifest)
set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# GATE is overridable so the negative control can point at a pre-fix copy of the
# hook and prove the message assertions (cases (c)/(g)) actually discriminate.
GATE="${GATE:-$REPO_ROOT/dhx/dhx-gsd-canonical-mirror-gate.sh}"

TMPDIR=$(mktemp -d)
[[ -n "$TMPDIR" && -d "$TMPDIR" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPDIR"; exit 1; }
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0

assert() {
  local name="$1"; shift
  if "$@"; then
    echo "OK   $name"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== canonical-mirror gate tiered outcome (tmpdir-isolated) ==="
echo "    GATE=$GATE"

SESSION_ID="probe-tiered-$$"

# Fixture backup-metas — keep the probe independent of the live backup-meta.json.
# Populated fixture carries one gsd-core member AND one agents/ member so the
# 2026-07-15 prefix-arm cases (i)-(m) can exercise membership on the new dialect.
BACKUP_META_POPULATED="$TMPDIR/backup-meta-populated.json"
jq -n '{version:1, files:["gsd-core/workflows/execute-phase.md","agents/gsd-ui-auditor.md"]}' > "$BACKUP_META_POPULATED"
BACKUP_META_EMPTY="$TMPDIR/backup-meta-empty.json"          # parseable []  (live steady state)
jq -n '{version:1, files:[]}' > "$BACKUP_META_EMPTY"
BACKUP_META_CORRUPT="$TMPDIR/backup-meta-corrupt.json"      # truncated / unreadable JSON
printf '{"files":' > "$BACKUP_META_CORRUPT"
BACKUP_META_ABSENT="$TMPDIR/backup-meta-absent.json"        # deliberately never created
rm -f "$BACKUP_META_ABSENT"
# Mirror copies beside the fixture backup-metas (dirname = $TMPDIR is the fixture mirror
# root). Since 2026-11-04 the gate picks its MESSAGE from the mirror, not from files[]
# (INVARIANT 2): a mirror copy = load-bearing, none = unmirrored edit. Cases (mirror-empty)/(phantom) pin that
# files[] membership no longer decides it.
mkdir -p "$TMPDIR/gsd-core/workflows" "$TMPDIR/agents"
printf 'mirror copy\n' > "$TMPDIR/gsd-core/workflows/execute-phase.md"
printf 'mirror copy\n' > "$TMPDIR/agents/gsd-ui-auditor.md"
BACKUP_META_PHANTOM="$TMPDIR/backup-meta-phantom.json"      # lists a path with NO mirror copy
jq -n '{version:1, files:["gsd-core/workflows/some-non-mirrored-file.md"]}' > "$BACKUP_META_PHANTOM"

# Marker dir — empty initially (marker-absent path).
MARKER_DIR="$TMPDIR/markers"
mkdir -p "$MARKER_DIR"
MARKER="$MARKER_DIR/draft-buffer-${SESSION_ID}.json"

# Guarded-subtree paths (derived rel path matches backup-meta files[] dialect).
MEMBER_FILE="$HOME/.claude/gsd-core/workflows/execute-phase.md"
NON_MEMBER_FILE="$HOME/.claude/gsd-core/workflows/some-non-mirrored-file.md"

run_gate() {
  # $1 = file_path. $2 = backup-meta fixture (default: populated). Emits the
  # gate's combined stdout+stderr into OUT; sets global EC.
  local file_path="$1"
  local meta="${2:-$BACKUP_META_POPULATED}"
  local envelope
  envelope=$(jq -n --arg sid "$SESSION_ID" --arg file "$file_path" \
    '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
  OUT=$(printf '%s' "$envelope" | \
    DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" DHX_BACKUP_META="$meta" \
    bash "$GATE" 2>&1)
  EC=$?
}

# ---- Case (a): BLOCK/member — backup-meta member, populated files[], no marker ----
rm -f "$MARKER"
run_gate "$MEMBER_FILE" "$BACKUP_META_POPULATED"
assert "[a] member (populated files[]) w/o marker → exit 2" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[a] member → 'load-bearing' message" \
  bash -c 'grep -qF "load-bearing" <<<"$1"' _ "$OUT"
assert "[a] member → emits a cp mirror command" \
  bash -c 'grep -qF "cp " <<<"$1"' _ "$OUT"

# ---- Case (b): PASS — valid marker (unexpired, path listed) ----
# // INVARIANT: a valid marker (expires_at in the future AND the rel path in
# // paths[]) makes the gate exit 0 silent regardless of tier.
FUTURE=$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
jq -n --arg sid "$SESSION_ID" --arg exp "$FUTURE" \
  '{session_id:$sid, paths:["gsd-core/workflows/execute-phase.md"], expires_at:$exp, reason:"probe fixture"}' \
  > "$MARKER"
run_gate "$MEMBER_FILE" "$BACKUP_META_POPULATED"
assert "[b] valid marker → exit 0" \
  bash -c '[ "$1" = "0" ]' _ "$EC"
assert "[b] valid marker → silent (no stderr)" \
  bash -c '[ -z "$1" ]' _ "$OUT"

# ---- Case (c): BLOCK/non-member — populated files[], target NOT a member ----
# // INVARIANT (block-all steady state, ratified 2026-07-14): with a readable
# // backup-meta a non-member subtree edit BLOCKS (exit 2), not WARNs. Pre-fix
# // this was exit 1 / "WARN:". Assert the exit code AND the message so the case
# // fails against the pre-fix script (which emitted "load-bearing" here too).
rm -f "$MARKER"
run_gate "$NON_MEMBER_FILE" "$BACKUP_META_POPULATED"
assert "[c] non-member (populated files[]) w/o marker → exit 2 (block-all)" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[c] non-member → 'no live fork patch' message" \
  bash -c 'grep -qF "no live fork patch" <<<"$1"' _ "$OUT"
assert "[c] non-member → NOT 'load-bearing' (truthful: it is not a member)" \
  bash -c '! grep -qF "load-bearing" <<<"$1"' _ "$OUT"
assert "[c] non-member → NOT 'WARN:' (block-all, no warn downgrade)" \
  bash -c '! grep -qF "WARN:" <<<"$1"' _ "$OUT"

# ---- Case (d): happy path — file outside the guarded subtree ----
run_gate "/tmp/random-non-gsd-file.txt" "$BACKUP_META_POPULATED"
assert "[d] non-GSD path → exit 0" \
  bash -c '[ "$1" = "0" ]' _ "$EC"
assert "[d] non-GSD path → silent" \
  bash -c '[ -z "$1" ]' _ "$OUT"

# ---- Case (e): EXPIRED marker treated as absent → BLOCK tier ----
# // INVARIANT: a marker whose expires_at is past the D-28 60s grace is treated
# // as absent — the gate falls through to the tier it would emit with no marker.
PAST=$(date -u -d '-2 hours' +%Y-%m-%dT%H:%M:%SZ)
jq -n --arg sid "$SESSION_ID" --arg exp "$PAST" \
  '{session_id:$sid, paths:["gsd-core/workflows/execute-phase.md"], expires_at:$exp, reason:"probe expired fixture"}' \
  > "$MARKER"
run_gate "$MEMBER_FILE" "$BACKUP_META_POPULATED"
assert "[e] expired marker treated as absent → exit 2" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[e] expired marker → BLOCK tier (BLOCKED:)" \
  bash -c 'grep -qF "BLOCKED:" <<<"$1"' _ "$OUT"

# ---- Case (f): CORRUPT backup-meta → WR-02 fail-safe BLOCK, honest message ----
# // INVARIANT: an unreadable / non-array backup-meta blocks (mirror state
# // unverifiable) and must NOT masquerade as a "load-bearing" member — the two
# // states were conflated pre-2026-07-14.
rm -f "$MARKER"
run_gate "$NON_MEMBER_FILE" "$BACKUP_META_CORRUPT"
assert "[f] corrupt backup-meta → exit 2 (fail-safe)" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[f] corrupt → 'unreadable/corrupt' message" \
  bash -c 'grep -qF "unreadable/corrupt" <<<"$1"' _ "$OUT"
assert "[f] corrupt → NOT 'load-bearing' (it is not a member; it is corrupt)" \
  bash -c '! grep -qF "load-bearing" <<<"$1"' _ "$OUT"

# ---- Case (g): EMPTY files[] (NEGATIVE CONTROL) → block-all, truthful message ----
# // INVARIANT (negative control, ratified 2026-07-14): a parseable `files: []`
# // (today's live steady state) is NOT corruption — it blocks by design as
# // unmirrored-WIP. The assertion is on the MESSAGE, because exit-2 alone does
# // not discriminate the fix: the PRE-FIX script also exit-2'd here, but with
# // "load-bearing". Running this probe with GATE=<pre-fix> MUST fail this case.
rm -f "$MARKER"
run_gate "$NON_MEMBER_FILE" "$BACKUP_META_EMPTY"
assert "[g] parseable-empty files[] → exit 2 (block-all steady state)" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[g] parseable-empty → 'no live fork patch' message (truthful)" \
  bash -c 'grep -qF "no live fork patch" <<<"$1"' _ "$OUT"
assert "[g] parseable-empty → NOT 'load-bearing' (negative control vs pre-fix)" \
  bash -c '! grep -qF "load-bearing" <<<"$1"' _ "$OUT"

# ---- Case (h): ABSENT backup-meta (fresh install) → the one surviving WARN ----
# // INVARIANT: a missing backup-meta is legitimate (fork mirror not yet
# // installed) and warns (exit 1) rather than blocking — do not obstruct a
# // not-yet-set-up host. This is distinct from CORRUPT (present but unreadable).
rm -f "$MARKER"
run_gate "$NON_MEMBER_FILE" "$BACKUP_META_ABSENT"
assert "[h] absent backup-meta → exit 1 (WARN, fresh-install advisory)" \
  bash -c '[ "$1" = "1" ]' _ "$EC"
assert "[h] absent → 'WARN:' message" \
  bash -c 'grep -qF "WARN:" <<<"$1"' _ "$OUT"

# ════ 2026-07-15 prefix-managed arms (agents/skills/commands gsd-*) ════
# // INVARIANT: the gate's guarded surface includes the GSD_PREFIX_MANAGED_DIRS
# // arms — ~/.claude/{agents,skills,commands}/gsd-* — with IDENTICAL tier
# // behavior to the gsd-core/ subtree (block-all, membership picks message,
# // marker escape valve honors the agents/... rel-path dialect). A dhx-*
# // agent in the SAME directory must stay unguarded (precision control).

# ---- Case (i): BLOCK/member on the agents/ dialect — registered fork-tracked agent ----
rm -f "$MARKER"
run_gate "$HOME/.claude/agents/gsd-ui-auditor.md" "$BACKUP_META_POPULATED"
assert "[i] agents/ member (gsd-ui-auditor) w/o marker → exit 2" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[i] agents/ member → 'load-bearing' message" \
  bash -c 'grep -qF "load-bearing" <<<"$1"' _ "$OUT"
assert "[i] agents/ member → cp command targets gsd-local-patches/agents/" \
  bash -c 'grep -qF "gsd-local-patches/agents/gsd-ui-auditor.md" <<<"$1"' _ "$OUT"

# ---- Case (j): PRECISION negative-control — dhx-* agent in the same dir passes ----
# // INVARIANT: the arm is the gsd- PREFIX, not the agents/ DIRECTORY. User
# // agents (dhx-*) share ~/.claude/agents/ by design (D-08 namespace split)
# // and must never block. This case fails if the arm ever widens to the dir.
run_gate "$HOME/.claude/agents/dhx-coupling-verifier.md" "$BACKUP_META_POPULATED"
assert "[j] agents/dhx-* (user agent, same dir) → exit 0" \
  bash -c '[ "$1" = "0" ]' _ "$EC"
assert "[j] agents/dhx-* → silent" \
  bash -c '[ -z "$1" ]' _ "$OUT"

# ---- Case (k): BLOCK/non-member on skills/gsd-* (sweep-DELETE surface) ----
run_gate "$HOME/.claude/skills/gsd-capture/SKILL.md" "$BACKUP_META_POPULATED"
assert "[k] skills/gsd-* w/o marker → exit 2 (block-all)" \
  bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[k] skills/gsd-* → 'no live fork patch' message (non-member)" \
  bash -c 'grep -qF "no live fork patch" <<<"$1"' _ "$OUT"

# ---- Case (l): BLOCK/non-member on commands/gsd-* (profile-staged surface) ----
run_gate "$HOME/.claude/commands/gsd-plan.md" "$BACKUP_META_POPULATED"
assert "[l] commands/gsd-* w/o marker → exit 2 (block-all)" \
  bash -c '[ "$1" = "2" ]' _ "$EC"

# ---- Case (m): escape-valve parity — valid marker on the agents/ rel dialect ----
# // INVARIANT: the draft-buffer marker suppresses the gate for agents/... rel
# // paths exactly as for gsd-core/... ones (REL_PATH strip is prefix-agnostic;
# // the operator-authorized-edit valve must not be subtree-only).
# // This case pins the READER half only — it hand-writes the marker. The WRITER
# // half could not produce this key until 2026-10-06; it is pinned per gate arm
# // by probe-draft-buffer-gate-key-parity.sh.
FUTURE=$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
jq -n --arg sid "$SESSION_ID" --arg exp "$FUTURE" \
  '{session_id:$sid, paths:["agents/gsd-ui-auditor.md"], expires_at:$exp, reason:"probe agents-dialect fixture"}' \
  > "$MARKER"
run_gate "$HOME/.claude/agents/gsd-ui-auditor.md" "$BACKUP_META_POPULATED"
assert "[m] valid marker on agents/ dialect → exit 0" \
  bash -c '[ "$1" = "0" ]' _ "$EC"
assert "[m] valid marker on agents/ dialect → silent" \
  bash -c '[ -z "$1" ]' _ "$OUT"
rm -f "$MARKER"

# ════ 2026-10-06 manifest arms (~/.claude/hooks/, ~/.claude/scripts/) ════
# // INVARIANT: under hooks/ and scripts/ the discriminator is membership of
# // REL_PATH in gsd-file-manifest.json `.files` (fed here via DHX_GSD_MANIFEST):
# // listed → BLOCK with a FORK-route message and NO cp line; unlisted → silent;
# // manifest absent → WARN; unparseable / `.files` not an object → fail-safe
# // BLOCK; in both degraded states a dhx-* basename still passes. Every case
# // below fails against the pre-2026-10-06 gate, which exits 0 for both dirs.
MANIFEST_OK="$TMPDIR/gsd-file-manifest.json"
jq -n '{version:"probe", files:{"hooks/gsd-statusline.js":"x","hooks/lib/git-cmd.js":"x",
  "hooks/managed-hooks-registry.cjs":"x","scripts/lib/cli-exit.cjs":"x","scripts/changeset/cli.cjs":"x"}}' > "$MANIFEST_OK"
MANIFEST_CORRUPT="$TMPDIR/gsd-file-manifest-corrupt.json"
printf '{"files":' > "$MANIFEST_CORRUPT"
MANIFEST_ARRAY="$TMPDIR/gsd-file-manifest-array.json"     # parses, but .files is not an object
jq -n '{files:["hooks/gsd-statusline.js"]}' > "$MANIFEST_ARRAY"
MANIFEST_ABSENT="$TMPDIR/gsd-file-manifest-absent.json"   # deliberately never created

run_gate_m() {  # $1=file_path $2=manifest fixture [$3=HOME override] → OUT, EC
  local envelope
  envelope=$(jq -n --arg sid "$SESSION_ID" --arg file "$1" \
    '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
  OUT=$(printf '%s' "$envelope" | HOME="${3:-$HOME}" \
    DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" DHX_BACKUP_META="$BACKUP_META_EMPTY" DHX_GSD_MANIFEST="$2" \
    bash "$GATE" 2>&1)
  EC=$?
}

# ---- Case (n): hooks/ listed (gsd- prefix) → BLOCK, fork-route message, no cp ----
rm -f "$MARKER"
run_gate_m "$HOME/.claude/hooks/gsd-statusline.js" "$MANIFEST_OK"
assert "[n] hooks/ manifest-listed → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[n] hooks/ → 'gsd-shipped file' message" bash -c 'grep -qF "gsd-shipped file" <<<"$1"' _ "$OUT"
assert "[n] hooks/ → names the fork route (forks.md)" bash -c 'grep -qF "register a fork" <<<"$1" && grep -qF "forks.md" <<<"$1"' _ "$OUT"
assert "[n] hooks/ → names the fork-registry entry AND a verify verb (brief AC-3)" \
  bash -c 'grep -qF "fork-registry entry" <<<"$1" && grep -qF "verify verb" <<<"$1" && grep -qF "verify-read-guard-fork" <<<"$1"' _ "$OUT"
assert "[n] hooks/ → prints NO cp mirror line" bash -c '! grep -qE "^  cp " <<<"$1"' _ "$OUT"
assert "[n] hooks/ → prescribes the absolute-path draft-buffer add" \
  bash -c 'grep -qF "dhx-draft-buffer.sh add $2 --reason" <<<"$1"' _ "$OUT" "$HOME/.claude/hooks/gsd-statusline.js"

# ---- Case (o): hooks/ listed WITHOUT a gsd- prefix → still BLOCK (why no prefix arm) ----
run_gate_m "$HOME/.claude/hooks/lib/git-cmd.js" "$MANIFEST_OK"
assert "[o] hooks/lib/git-cmd.js (listed, no gsd- prefix) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$HOME/.claude/hooks/managed-hooks-registry.cjs" "$MANIFEST_OK"
assert "[o] hooks/managed-hooks-registry.cjs (listed, no gsd- prefix) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"

# ---- Case (p): scripts/ listed → BLOCK, build-artifact-patch message, no cp ----
run_gate_m "$HOME/.claude/scripts/lib/cli-exit.cjs" "$MANIFEST_OK"
assert "[p] scripts/ manifest-listed → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[p] scripts/ → 'build-artifact-patch' fork route" bash -c 'grep -qF "build-artifact-patch" <<<"$1"' _ "$OUT"
assert "[p] scripts/ → says a bare cp is NOT reapplied" bash -c 'grep -qF "NOT reapplied" <<<"$1"' _ "$OUT"
assert "[p] scripts/ → prints NO cp mirror line" bash -c '! grep -qE "^  cp " <<<"$1"' _ "$OUT"
run_gate_m "$HOME/.claude/scripts/changeset/cli.cjs" "$MANIFEST_OK"
assert "[p] scripts/changeset/cli.cjs (listed) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"

# ---- Case (q): PRECISION — unlisted cohabitants pass silently (healthy manifest) ----
# // INVARIANT: the arm is manifest MEMBERSHIP, not the directory. dhx-* hooks,
# // scripts/dhx-sym.sh, stale gsd-era lib files the manifest dropped, and other
# // local files share these dirs and must never block.
for f in hooks/dhx-gsd-canonical-mirror-gate.sh hooks/dhx-statusline.js hooks/cc-check-update.js hooks/lib/cli-exit.js \
         hooks/archive/CHANGELOG.md scripts/dhx-sym.sh scripts/context-bar.sh scripts/changeset/README.md; do
  run_gate_m "$HOME/.claude/$f" "$MANIFEST_OK"
  assert "[q] unlisted $f → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
done

# ---- Case (r): manifest ABSENT → WARN for non-dhx, silent for dhx-* ----
run_gate_m "$HOME/.claude/hooks/gsd-statusline.js" "$MANIFEST_ABSENT"
assert "[r] manifest absent → exit 1 (WARN advisory)" bash -c '[ "$1" = "1" ]' _ "$EC"
assert "[r] manifest absent → 'WARN:' + 'not found'" bash -c 'grep -qF "WARN:" <<<"$1" && grep -qF "not found" <<<"$1"' _ "$OUT"
run_gate_m "$HOME/.claude/hooks/dhx-routing.sh" "$MANIFEST_ABSENT"
assert "[r] manifest absent → dhx-* hook still silent (exit 0)" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"

# ---- Case (s): manifest CORRUPT / non-object .files → fail-safe BLOCK; dhx-* passes ----
run_gate_m "$HOME/.claude/scripts/lib/cli-exit.cjs" "$MANIFEST_CORRUPT"
assert "[s] corrupt manifest → exit 2 (fail-safe)" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[s] corrupt manifest → 'unreadable/corrupt' message" bash -c 'grep -qF "gsd-file-manifest.json unreadable/corrupt" <<<"$1"' _ "$OUT"
run_gate_m "$HOME/.claude/hooks/some-local-file.js" "$MANIFEST_CORRUPT"
assert "[s] corrupt manifest → non-dhx unknown file also BLOCKS (membership unknowable)" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$HOME/.claude/hooks/gsd-statusline.js" "$MANIFEST_ARRAY"
assert "[s] .files an array (not an object) → exit 2 (corrupt, not 'unlisted')" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$HOME/.claude/scripts/dhx-sym.sh" "$MANIFEST_CORRUPT"
assert "[s] corrupt manifest → dhx-* script still silent (exit 0)" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"

# ---- Case (t): escape valve — valid marker on the hooks/ key → silent ----
FUTURE=$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)
jq -n --arg sid "$SESSION_ID" --arg exp "$FUTURE" \
  '{session_id:$sid, paths:["hooks/gsd-statusline.js"], expires_at:$exp, reason:"probe hooks fixture"}' > "$MARKER"
run_gate_m "$HOME/.claude/hooks/gsd-statusline.js" "$MANIFEST_OK"
assert "[t] valid marker on hooks/ key → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_m "$HOME/.claude/hooks/gsd-statusline.js" "$MANIFEST_CORRUPT"
assert "[t] valid marker beats a corrupt manifest (marker precedes the tier)" bash -c '[ "$1" = "0" ]' _ "$EC"
rm -f "$MARKER"

# ════ 2026-10-07 path normalization (//, /./ lexical; /../ physical — see [w]) ════
# // INVARIANT: every arm and the manifest key are literal matches, so a spelling that
# // reaches a guarded file through `//`, `/./` or `/../` must be normalized before them.
# // Found by the close review of the manifest arms (round 1): `hooks//lib/git-cmd.js`
# // passed silently. Each case below exits 0 on the 2026-10-06 gate.
rm -f "$MARKER"
run_gate_m "$HOME/.claude/hooks//lib/git-cmd.js" "$MANIFEST_OK"
assert "[v] hooks//lib/git-cmd.js (doubled slash, listed file) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[v] the BLOCKED message names the normalized path" \
  bash -c 'grep -qF "edit of hooks/lib/git-cmd.js —" <<<"$1" && grep -qF "add $2 --reason" <<<"$1"' _ "$OUT" "$HOME/.claude/hooks/lib/git-cmd.js"
run_gate_m "$HOME/.claude/scripts/./lib/cli-exit.cjs" "$MANIFEST_OK"
assert "[v] scripts/./lib/cli-exit.cjs (dot segment, listed file) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$HOME/.claude/hooks/lib/../gsd-statusline.js" "$MANIFEST_OK"
assert "[v] hooks/lib/../gsd-statusline.js (dot-dot segment, listed file) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$HOME/.claude//gsd-core/workflows/execute-phase.md" "$MANIFEST_OK"
assert "[v] ~/.claude//gsd-core/... (doubled slash before the arm) → exit 2 (old arms too)" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$HOME/.claude/hooks/../hooks/dhx-routing.sh" "$MANIFEST_OK"
assert "[v] a dot-dot spelling of an UNLISTED cohabitant still passes silently (precision)" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_m "/tmp/../tmp/random-non-gsd-file.txt" "$MANIFEST_OK"
assert "[v] a dot-dot spelling outside ~/.claude → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"

# ════ 2026-10-06 CCS lane-alias rewrite (sandbox HOME) ════
# // INVARIANT: ~/.ccs/instances/<lane>/<dir> that RESOLVES to ~/.claude/<dir> is
# // rewritten to the ~/.claude form before the arms, so the alias cannot dodge a
# // guard; a lane dir that is its OWN real directory is never rewritten. Pre-fix,
# // every aliased write exited 0.
SB="$TMPDIR/sbhome"
mkdir -p "$SB/.claude/hooks" "$SB/.claude/gsd-core/workflows" "$SB/.claude/scripts" \
         "$SB/.ccs/instances/q" "$SB/.ccs/instances/r/scripts/lib"
ln -s "$SB/.claude/hooks" "$SB/.ccs/instances/q/hooks"
ln -s "$SB/.claude/gsd-core" "$SB/.ccs/instances/q/gsd-core"
run_gate_m "$SB/.ccs/instances/q/gsd-core/workflows/execute-phase.md" "$MANIFEST_OK" "$SB"
assert "[u] lane alias → gsd-core/ arm → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[u] lane alias → message names the canonical ~/.claude path" \
  bash -c 'grep -qF "add $2 --reason" <<<"$1"' _ "$OUT" "$SB/.claude/gsd-core/workflows/execute-phase.md"
run_gate_m "$SB/.ccs/instances/q/hooks/gsd-statusline.js" "$MANIFEST_OK" "$SB"
assert "[u] lane alias → hooks/ manifest arm → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB/.ccs/instances/r/scripts/lib/cli-exit.cjs" "$MANIFEST_OK" "$SB"
assert "[u] lane's OWN real scripts/ dir (not an alias) → exit 0" bash -c '[ "$1" = "0" ]' _ "$EC"

# ════ 2026-10-07 `..` after a symlinked component resolves PHYSICALLY (sandbox HOME) ════
# // INVARIANT: the kernel follows a symlinked directory BEFORE applying the `..` after
# // it, so the gate must too. Close review round 2 reproduced `hooks/alias/../git-cmd.js`
# // (alias -> lib/nested) writing the listed hooks/lib/git-cmd.js while a lexical
# // collapse (realpath -s) keyed hooks/git-cmd.js and exited 0. Each [w] case below
# // that expects exit 2 exits 0 on the lexical gate; the precision case expects 0 and
# // gets 2 there (lexical lands on a LISTED file the write never touches).
mkdir -p "$SB/.claude/hooks/lib/nested" "$SB/.claude/scripts/lib/deep"
ln -s lib/nested "$SB/.claude/hooks/alias"
ln -s lib/deep "$SB/.claude/scripts/salias"
rm -f "$MARKER"
run_gate_m "$SB/.claude/hooks/alias/../git-cmd.js" "$MANIFEST_OK" "$SB"
assert "[w] hooks/alias/../git-cmd.js (alias -> lib/nested; writes listed lib/git-cmd.js) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[w] …and the message names the physically reached key hooks/lib/git-cmd.js" \
  bash -c 'grep -qF "edit of hooks/lib/git-cmd.js —" <<<"$1"' _ "$OUT"
run_gate_m "$SB/.claude/scripts/salias/../cli-exit.cjs" "$MANIFEST_OK" "$SB"
assert "[w] scripts/salias/../cli-exit.cjs (salias -> lib/deep; writes listed lib/cli-exit.cjs) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB/.claude/hooks/alias/../gsd-statusline.js" "$MANIFEST_OK" "$SB"
assert "[w] precision: hooks/alias/../gsd-statusline.js writes UNLISTED lib/gsd-statusline.js → exit 0 silent" \
  bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
SB2="$TMPDIR/sbhome-linked"
mkdir -p "$SB2/real-claude/hooks/lib"
ln -s "$SB2/real-claude" "$SB2/.claude"
run_gate_m "$SB2/.claude/hooks/lib/../gsd-statusline.js" "$MANIFEST_OK" "$SB2"
assert "[w] ~/.claude itself a link: the physical prefix maps back → listed hooks/gsd-statusline.js → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"

# ════ 2026-10-07 physical location + file identity (sandbox HOME $SB3) ════
# // INVARIANT: the gate classifies where a write PHYSICALLY lands, and a manifest-
# // surface write that names no listed key is compared by file identity (-ef) with
# // the listed files. Close review round 3 reproduced both gaps on fc4c2530: with
# // hooks/lib -> backing, `hooks/lib/nested/../git-cmd.js` resolved to the unlisted
# // spelling hooks/backing/git-cmd.js, and `hooks/direct/git-cmd.js` (direct -> lib)
# // was never resolved at all. Each [x] case expecting exit 2 exits 0 on fc4c2530
# // except the linked-skill regression guard, which must hold on both.
SB3="$TMPDIR/sbhome-identity"
mkdir -p "$SB3/.claude/hooks/backing/nested" "$SB3/.claude/scripts/sbacking" "$SB3/repo/gsd-x" "$SB3/.claude/skills"
ln -s backing "$SB3/.claude/hooks/lib"
ln -s lib "$SB3/.claude/hooks/direct"
ln -s sbacking "$SB3/.claude/scripts/lib"
printf 'x\n' > "$SB3/.claude/hooks/backing/git-cmd.js"
printf 'x\n' > "$SB3/repo/dhx-a.sh"; ln -s "$SB3/repo/dhx-a.sh" "$SB3/.claude/hooks/dhx-a.sh"
ln "$SB3/.claude/hooks/backing/git-cmd.js" "$SB3/.claude/hooks/hl.js"
ln -s "$SB3/.claude/hooks" "$SB3/x"
ln -s "$SB3/repo/gsd-x" "$SB3/.claude/skills/gsd-x"
rm -f "$MARKER"
run_gate_m "$SB3/.claude/hooks/lib/nested/../git-cmd.js" "$MANIFEST_OK" "$SB3"
assert "[x] key's own dir is a link (lib -> backing): hooks/lib/nested/../git-cmd.js → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[x] …and the message names the LISTED key hooks/lib/git-cmd.js, with its canonical add path" \
  bash -c 'grep -qF "edit of hooks/lib/git-cmd.js —" <<<"$1" && grep -qF "add $2 --reason" <<<"$1"' _ "$OUT" "$SB3/.claude/hooks/lib/git-cmd.js"
for sp in "hooks/direct/git-cmd.js" "hooks/direct/./git-cmd.js" "hooks/direct//git-cmd.js" "hooks/backing/git-cmd.js"; do
  run_gate_m "$SB3/.claude/$sp" "$MANIFEST_OK" "$SB3"
  assert "[x] $sp (same inode as listed hooks/lib/git-cmd.js) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
done
run_gate_m "$SB3/.claude/hooks/hl.js" "$MANIFEST_OK" "$SB3"
assert "[x] hooks/hl.js, a HARDLINK of the listed file under another name → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB3/x/gsd-statusline.js" "$MANIFEST_OK" "$SB3"
assert "[x] ~/x -> ~/.claude/hooks (alias from OUTSIDE ~/.claude), listed name → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB3/.claude/scripts/sbacking/cli-exit.cjs" "$MANIFEST_OK" "$SB3"
assert "[x] creating a MISSING listed file through its linked dir (scripts/lib -> sbacking) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB3/.claude/hooks/backing/other.js" "$MANIFEST_OK" "$SB3"
assert "[x] precision: an unlisted file beside the aliased listed one → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_m "$SB3/.claude/hooks/dhx-a.sh" "$MANIFEST_OK" "$SB3"
assert "[x] precision: a dhx-* hook symlink into a repo → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_m "$SB3/x/../outside.txt" "$MANIFEST_OK" "$SB3"
assert "[x] precision: x/../outside.txt (lands at \$HOME/outside.txt) → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_m "$SB3/.claude/skills/gsd-x/SKILL.md" "$MANIFEST_OK" "$SB3"
assert "[x] regression guard: a gsd skill dir that is a link OUT of ~/.claude stays guarded → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"

# ════ 2026-10-07 universal file identity (sandbox HOME $SB4) ════
# // INVARIANT: a write that IS a listed hooks/ or scripts/ file (same inode) blocks
# // under the listed name WHATEVER its spelling — checked before any arm. Close review
# // round 4: with hooks/lib -> <outside>/backing, `hooks/lib/nested/../git-cmd.js`
# // landed outside ~/.claude, missed every arm, and exited 0 on ab625ede (Edit and
# // Write). The four blocking spellings and the outside hardlink red on ab625ede; the
# // precision cases pass on both.
SB4="$TMPDIR/sbhome-outlink"
mkdir -p "$SB4/.claude/hooks" "$SB4/.claude/agents" "$SB4/outside/backing/nested" "$SB4/elsewhere"
ln -s "$SB4/outside/backing" "$SB4/.claude/hooks/lib"
printf 'x\n' > "$SB4/outside/backing/git-cmd.js"
printf 'x\n' > "$SB4/outside/backing/other.js"
ln "$SB4/outside/backing/git-cmd.js" "$SB4/elsewhere/renamed.js"
printf 'x\n' > "$SB4/elsewhere/unrelated.js"
rm -f "$MARKER"
run_gate_m "$SB4/.claude/hooks/lib/nested/../git-cmd.js" "$MANIFEST_OK" "$SB4"
assert "[y] key dir links OUT of ~/.claude: hooks/lib/nested/../git-cmd.js → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[y] …re-keyed to the listed hooks/lib/git-cmd.js and its canonical add path" \
  bash -c 'grep -qF "edit of hooks/lib/git-cmd.js —" <<<"$1" && grep -qF "add $2 --reason" <<<"$1"' _ "$OUT" "$SB4/.claude/hooks/lib/git-cmd.js"
_env=$(jq -n --arg sid "$SESSION_ID" --arg file "$SB4/.claude/hooks/lib/nested/../git-cmd.js" \
  '{session_id:$sid, tool_name:"Write", cwd:"/tmp", tool_input:{file_path:$file, content:"y"}}')
printf '%s' "$_env" | HOME="$SB4" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" DHX_BACKUP_META="$BACKUP_META_EMPTY" \
  DHX_GSD_MANIFEST="$MANIFEST_OK" bash "$GATE" >/dev/null 2>&1; EC=$?
assert "[y] …same spelling as a Write envelope → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB4/.claude//hooks/lib/nested/../git-cmd.js" "$MANIFEST_OK" "$SB4"
assert "[y] ~/.claude//hooks/lib/nested/../git-cmd.js (doubled slash before the surface) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB4/.claude/agents/../hooks/lib/nested/../git-cmd.js" "$MANIFEST_OK" "$SB4"
assert "[y] ~/.claude/agents/../hooks/lib/nested/../git-cmd.js → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB4/elsewhere/renamed.js" "$MANIFEST_OK" "$SB4"
assert "[y] a HARDLINK of the listed file under another name OUTSIDE ~/.claude → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB4/.claude/hooks/lib/nested/../other.js" "$MANIFEST_OK" "$SB4"
assert "[y] precision: an unlisted file in the linked-out dir, via .. → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_m "$SB4/elsewhere/unrelated.js" "$MANIFEST_OK" "$SB4"
assert "[y] precision: an unrelated file outside ~/.claude → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"

# // INVARIANT: with the DEFAULT manifest (no DHX_GSD_MANIFEST), the key list is read from
# // the manifest itself on every call — no cache, so a reinstall takes effect at once.
cp "$MANIFEST_OK" "$SB4/.claude/gsd-file-manifest.json"
_env=$(jq -n --arg sid "$SESSION_ID" --arg file "$SB4/elsewhere/renamed.js" \
  '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
printf '%s' "$_env" | env -u DHX_GSD_MANIFEST HOME="$SB4" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
  DHX_BACKUP_META="$BACKUP_META_EMPTY" bash "$GATE" >/dev/null 2>&1; EC=$?
assert "[y] default manifest: identity blocks the outside hardlink → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
jq '.files |= with_entries(select(.key != "hooks/lib/git-cmd.js"))' "$MANIFEST_OK" > "$SB4/.claude/gsd-file-manifest.json"
printf '%s' "$_env" | env -u DHX_GSD_MANIFEST HOME="$SB4" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
  DHX_BACKUP_META="$BACKUP_META_EMPTY" bash "$GATE" >/dev/null 2>&1; EC=$?
assert "[y] a manifest that un-lists the key takes effect on the very next call → exit 0" bash -c '[ "$1" = "0" ]' _ "$EC"

# ════ 2026-10-07 identity never depends on ~/.cache (sandbox HOME $SB5) ════
# // INVARIANT: identity membership reads the manifest itself; nothing under ~/.cache.
# // Close review round 5: with ~/.cache/dhx unwritable (chmod 555) and no cache, the
# // key list came back empty and the round-4 spelling, an outside hardlink and a
# // missing listed file all exited 0 on 107ad0c1, printing "Permission denied".
# // The blocking cases red on 107ad0c1; the no-diagnostic case too.
SB5="$TMPDIR/sbhome-rocache"
mkdir -p "$SB5/.claude/hooks" "$SB5/outside/backing/nested" "$SB5/elsewhere" "$SB5/.cache/dhx"
ln -s "$SB5/outside/backing" "$SB5/.claude/hooks/lib"
printf 'x\n' > "$SB5/outside/backing/git-cmd.js"
ln "$SB5/outside/backing/git-cmd.js" "$SB5/elsewhere/renamed.js"
cp "$MANIFEST_OK" "$SB5/.claude/gsd-file-manifest.json"
run_gate_default() {  # $1=file_path $2=tool → OUT, EC — DEFAULT manifest (no DHX_GSD_MANIFEST)
  local envelope
  envelope=$(jq -n --arg sid "$SESSION_ID" --arg file "$1" --arg t "$2" \
    '{session_id:$sid, tool_name:$t, cwd:"/tmp", tool_input:{file_path:$file}}')
  OUT=$(printf '%s' "$envelope" | env -u DHX_GSD_MANIFEST HOME="$SB5" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
    DHX_BACKUP_META="$BACKUP_META_EMPTY" bash "$GATE" 2>&1)
  EC=$?
}
chmod 555 "$SB5/.cache/dhx"
rm -f "$MARKER"
run_gate_default "$SB5/.claude/hooks/lib/nested/../git-cmd.js" Edit
assert "[z] cache dir unwritable, no cache: round-4 spelling, Edit → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[z] …and no 'Permission denied' leaks into the output" bash -c '! grep -q "Permission denied" <<<"$1"' _ "$OUT"
run_gate_default "$SB5/.claude/hooks/lib/nested/../git-cmd.js" Write
assert "[z] …same, Write → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_default "$SB5/elsewhere/renamed.js" Edit
assert "[z] cache dir unwritable: outside hardlink → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
chmod 755 "$SB5/.cache/dhx"
# A reinstall under a WSL2 clock lag: the gate runs against a manifest WITHOUT the key
# (a cached gate would cache that list now), then the manifest is reinstalled WITH the
# key but an OLDER mtime. A cache trusted by `-nt` would stay stale; the manifest must win.
jq '.files |= with_entries(select(.key != "hooks/lib/git-cmd.js"))' "$MANIFEST_OK" > "$SB5/.claude/gsd-file-manifest.json"
run_gate_default "$SB5/elsewhere/renamed.js" Edit
assert "[z] precondition: manifest without the key → exit 0" bash -c '[ "$1" = "0" ]' _ "$EC"
cp "$MANIFEST_OK" "$SB5/m.old"; touch -d '-1 day' "$SB5/m.old"; mv -f "$SB5/m.old" "$SB5/.claude/gsd-file-manifest.json"
run_gate_default "$SB5/elsewhere/renamed.js" Edit
assert "[z] reinstalled WITH the key but an OLDER mtime (clock lag) → honoured at once → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[z] the gate writes nothing under ~/.cache/dhx" bash -c '[ -z "$(ls -A "$1")" ]' _ "$SB5/.cache/dhx"

# ════ 2026-10-07 manifest keys decoded byte-exact (sandbox HOME $SB6) ════
# // INVARIANT: each manifest key reaches the identity step WHOLE, and a spelling that
# // is itself a listed key is never re-keyed. Close review round 6: a listed key
# // `hooks/aaa<LF>z` was split by newline decoding into a phantom `hooks/aaa`; with
# // hooks/aaa a hardlink of the listed hooks/lib/git-cmd.js, the CANONICAL path was
# // re-keyed onto the unlisted phantom and passed silently (e30ffda4, both surfaces).
SB6="$TMPDIR/sbhome-nlkey"
mkdir -p "$SB6/.claude/hooks/lib" "$SB6/.claude/scripts/lib" "$SB6/outside" "$SB6/jqshim"
printf 'x\n' > "$SB6/.claude/hooks/lib/git-cmd.js"; ln "$SB6/.claude/hooks/lib/git-cmd.js" "$SB6/.claude/hooks/aaa"
printf 'x\n' > "$SB6/.claude/scripts/lib/cli-exit.cjs"; ln "$SB6/.claude/scripts/lib/cli-exit.cjs" "$SB6/.claude/scripts/aaa"
printf 'y\n' > "$SB6/.claude/hooks/aaa"$'\n'"z"; printf 'y\n' > "$SB6/.claude/scripts/aaa"$'\n'"z"
ln "$SB6/.claude/hooks/lib/git-cmd.js" "$SB6/outside/renamed.js"
MANIFEST_NL="$TMPDIR/gsd-file-manifest-nlkey.json"
jq '.files += {"hooks/aaa\nz":"0", "scripts/aaa\nz":"0"}' "$MANIFEST_OK" > "$MANIFEST_NL"
rm -f "$MARKER"
run_gate_m "$SB6/.claude/hooks/lib/git-cmd.js" "$MANIFEST_NL" "$SB6"
assert "[aa] newline-bearing key + phantom hardlink: canonical hooks/lib/git-cmd.js → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[aa] …and the message names the canonical key, not the phantom" bash -c 'grep -qF "edit of hooks/lib/git-cmd.js —" <<<"$1"' _ "$OUT"
run_gate_m "$SB6/.claude/scripts/lib/cli-exit.cjs" "$MANIFEST_NL" "$SB6"
assert "[aa] …same on scripts/: canonical scripts/lib/cli-exit.cjs → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$SB6/.claude/hooks/aaa" "$MANIFEST_NL" "$SB6"
assert "[aa] the unlisted hardlink hooks/aaa itself → exit 2, re-keyed to the listed file" \
  bash -c '[ "$1" = "2" ] && grep -qF "edit of hooks/lib/git-cmd.js —" <<<"$2"' _ "$EC" "$OUT"
# Fallback: a jq without --raw-output0 (< 1.7) must not empty the key list.
REAL_JQ=$(command -v jq)
printf '#!/usr/bin/env bash\nfor a in "$@"; do [ "$a" = --raw-output0 ] && { echo "jq: Unknown option: --raw-output0" >&2; exit 2; }; done\nexec %q "$@"\n' "$REAL_JQ" > "$SB6/jqshim/jq"
chmod +x "$SB6/jqshim/jq"
_env=$(jq -n --arg sid "$SESSION_ID" --arg file "$SB6/outside/renamed.js" '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
OUT=$(printf '%s' "$_env" | PATH="$SB6/jqshim:$PATH" HOME="$SB6" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
  DHX_BACKUP_META="$BACKUP_META_EMPTY" DHX_GSD_MANIFEST="$MANIFEST_NL" bash "$GATE" 2>&1); EC=$?
assert "[aa] jq without --raw-output0: fallback keeps identity → outside hardlink → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
_env=$(jq -n --arg sid "$SESSION_ID" --arg file "$SB6/.claude/hooks/lib/git-cmd.js" '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
OUT=$(printf '%s' "$_env" | PATH="$SB6/jqshim:$PATH" HOME="$SB6" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
  DHX_BACKUP_META="$BACKUP_META_EMPTY" DHX_GSD_MANIFEST="$MANIFEST_NL" bash "$GATE" 2>&1); EC=$?
assert "[aa] jq without --raw-output0: canonical path with the phantom hardlink → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
# Two LISTED keys on one inode: `add` for the later one must unlock it — a listed
# spelling is never re-keyed onto the other listed key (whose marker it would miss).
mkdir -p "$SB6/.claude/hooks/pair"
printf 'p\n' > "$SB6/.claude/hooks/pair/a.js"; ln "$SB6/.claude/hooks/pair/a.js" "$SB6/.claude/hooks/pair/b.js"
MANIFEST_PAIR="$TMPDIR/gsd-file-manifest-pair.json"
jq '.files += {"hooks/pair/a.js":"0", "hooks/pair/b.js":"0"}' "$MANIFEST_OK" > "$MANIFEST_PAIR"
jq -n --arg sid "$SESSION_ID" --arg exp "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
  '{session_id:$sid, paths:["hooks/pair/b.js"], expires_at:$exp, reason:"probe pair fixture"}' > "$MARKER"
run_gate_m "$SB6/.claude/hooks/pair/b.js" "$MANIFEST_PAIR" "$SB6"
assert "[aa] two listed keys on one inode: a marker for hooks/pair/b.js unlocks b.js → exit 0" bash -c '[ "$1" = "0" ]' _ "$EC"
rm -f "$MARKER"

# ════ 2026-10-07 the oracle: gsd-file-manifest.json itself (sandbox HOME $SB7) ════
# // INVARIANT: an Edit/Write that IS the manifest — by identity, whatever the
# // spelling — BLOCKS (exit 2) with its own remediation (regenerated by the gsd
# // installer, never hand-edited), and NO marker opens it. Before this, un-listing a
# // file in the manifest silenced the gate for that file (backlog brief
# // 2026-10-07-mirror-gate-path-spelling-residuals). Every blocking case below exits 0
# // on b886df10; the precision cases pass on both and were proven by a basename-only
# // mutant (it reds the other-dir case).
SB7="$TMPDIR/sbhome-oracle"
mkdir -p "$SB7/.claude/hooks" "$SB7/.claude/other" "$SB7/.ccs/instances/q" "$SB7/elsewhere"
cp "$MANIFEST_OK" "$SB7/.claude/gsd-file-manifest.json"
ln -s "$SB7/.claude/gsd-file-manifest.json" "$SB7/.ccs/instances/q/gsd-file-manifest.json"
ln -s "$SB7/.claude" "$SB7/lane"
ln "$SB7/.claude/gsd-file-manifest.json" "$SB7/elsewhere/m.json"
run_gate_o() {  # $1=file_path [$2=tool] → OUT, EC — DEFAULT manifest under $SB7, extra env via ORACLE_ENV
  local envelope
  envelope=$(jq -n --arg sid "$SESSION_ID" --arg file "$1" --arg t "${2:-Edit}" \
    '{session_id:$sid, tool_name:$t, cwd:"/tmp", tool_input:{file_path:$file}}')
  OUT=$(printf '%s' "$envelope" | env -u DHX_GSD_MANIFEST HOME="$SB7" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
    DHX_BACKUP_META="$BACKUP_META_EMPTY" ${ORACLE_ENV:-} bash "$GATE" 2>&1)
  EC=$?
}
ORACLE_ENV=""
rm -f "$MARKER"
run_gate_o "$SB7/.claude/gsd-file-manifest.json"
assert "[bb] Edit of ~/.claude/gsd-file-manifest.json → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[bb] …message: regenerated by the gsd installer, never hand-edited" \
  bash -c 'grep -qF "regenerated by the gsd installer" <<<"$1" && grep -qF "never hand-edit" <<<"$1"' _ "$OUT"
assert "[bb] …names the re-install command (/dhx:sym gsd-update)" bash -c 'grep -qF "/dhx:sym gsd-update" <<<"$1"' _ "$OUT"
assert "[bb] …prescribes NO draft-buffer add and NO cp (neither would be right)" \
  bash -c '! grep -qF "dhx-draft-buffer.sh add" <<<"$1" && ! grep -qE "^  cp " <<<"$1"' _ "$OUT"
run_gate_o "$SB7/.claude/gsd-file-manifest.json" Write
assert "[bb] Write of the manifest → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
for sp in ".ccs/instances/q/gsd-file-manifest.json" "lane/gsd-file-manifest.json" ".claude/hooks/../gsd-file-manifest.json" \
          ".claude//gsd-file-manifest.json" ".claude/./gsd-file-manifest.json" "elsewhere/m.json"; do
  run_gate_o "$SB7/$sp"
  assert "[bb] $sp (the manifest by identity) → exit 2, keyed as gsd-file-manifest.json" \
    bash -c '[ "$1" = "2" ] && grep -qF "edit of gsd-file-manifest.json —" <<<"$2"' _ "$EC" "$OUT"
done
jq -n --arg sid "$SESSION_ID" --arg exp "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
  '{session_id:$sid, paths:["gsd-file-manifest.json"], expires_at:$exp, reason:"probe oracle fixture"}' > "$MARKER"
run_gate_o "$SB7/.claude/gsd-file-manifest.json"
assert "[bb] a valid marker naming gsd-file-manifest.json does NOT open it → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
rm -f "$MARKER"
ORACLE_ENV="DHX_SKIP_DRIFT_GATE=1"
run_gate_o "$SB7/.claude/gsd-file-manifest.json"
assert "[bb] DHX_SKIP_DRIFT_GATE=1 does NOT open the oracle → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_o "$SB7/lane/gsd-file-manifest.json"
assert "[bb] …nor through an alias spelling → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
mkdir -p "$SB7/.claude/hooks/lib" "$SB7/.claude/gsd-core/workflows"
run_gate_o "$SB7/.claude/hooks/gsd-statusline.js"
assert "[bb] …while it still silences a LISTED hooks/ file → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_o "$SB7/.claude/gsd-core/workflows/execute-phase.md"
assert "[bb] …and a gsd-core/ file → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
ORACLE_ENV=""
run_gate_o "$SB7/.claude/hooks/gsd-statusline.js"
assert "[bb] control: without the switch that listed hooks/ file blocks → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_o "$SB7/.claude/gsd-file-manifest.json.bak"
assert "[bb] precision: gsd-file-manifest.json.bak → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
run_gate_o "$SB7/.claude/other/gsd-file-manifest.json"
assert "[bb] precision: same basename in another dir → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
printf '{"files":' > "$SB7/m.corrupt"; mv -f "$SB7/m.corrupt" "$SB7/.claude/gsd-file-manifest.json"
run_gate_o "$SB7/.claude/gsd-file-manifest.json"
assert "[bb] a CORRUPT manifest is still the oracle → exit 2 (blocked whatever its content)" bash -c '[ "$1" = "2" ]' _ "$EC"
rm -f "$SB7/.claude/gsd-file-manifest.json"
run_gate_o "$SB7/.claude/gsd-file-manifest.json" Write
assert "[bb] manifest ABSENT: a Write creating it → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_o "$SB7/lane/hooks/../gsd-file-manifest.json" Write
assert "[bb] manifest ABSENT: creating it through a dir alias + .. → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_m "$MANIFEST_OK" "$MANIFEST_OK"
assert "[bb] DHX_GSD_MANIFEST override: the overridden file is the oracle → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
cp "$MANIFEST_OK" "$SB7/.claude/gsd-file-manifest.json"
run_gate_m "$SB7/lane/gsd-file-manifest.json" "$MANIFEST_OK" "$SB7"
assert "[bb] …and the live default stays an oracle under that override (alias spelling) → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"

# ════ 2026-10-07 byte-exact target: a newline is part of the name (sandbox HOME $SB8) ════
# // INVARIANT: the gate classifies the exact bytes file_path names. `$( )` strips trailing
# // newlines, so before this a DISTINCT file named `gsd-file-manifest.json<LF>` blocked as the
# // manifest, `hooks/<listed><LF>` was re-keyed onto the listed file, and a directory segment
# // ending in <LF> (`.claude<LF>/…`) resolved onto ~/.claude through the realpath captures —
# // all false BLOCKs (backlog brief 2026-10-07-mirror-gate-trailing-newline-path-
# // misidentified). The strip cut the other way too: a HARDLINK of the manifest or of a listed
# // hook, named with a trailing <LF>, was stripped to a name that does not exist, so identity
# // (`-ef`) never matched it and the write passed — a silent bypass. On 71e67b52 every exit-0
# // case, both hardlink cases, the NUL-warning case and both session cases red (19); only the
# // real-path controls pass on both.
SB8="$TMPDIR/sbhome-newline"
NL=$'\n'
mkdir -p "$SB8/.claude/hooks" "$SB8/.claude$NL" "$SB8/.claude/hooks$NL" "$SB8/elsewhere"
cp "$MANIFEST_OK" "$SB8/.claude/gsd-file-manifest.json"
printf 'g\n' > "$SB8/.claude/hooks/gsd-statusline.js"
printf 'd\n' > "$SB8/.claude/gsd-file-manifest.json$NL"
printf 'd\n' > "$SB8/.claude/gsd-file-manifest.json$NL$NL"
printf 'd\n' > "$SB8/.claude/hooks/gsd-statusline.js$NL"
printf 'd\n' > "$SB8/.claude$NL/gsd-file-manifest.json"
printf 'd\n' > "$SB8/.claude/hooks$NL/gsd-statusline.js"
ln "$SB8/.claude/gsd-file-manifest.json" "$SB8/elsewhere/m.json$NL"
ln "$SB8/.claude/hooks/gsd-statusline.js" "$SB8/.claude/hooks/alias.js$NL"
run_gate_e() {  # $1=envelope JSON → OUT, EC — DEFAULT manifest under $SB8
  OUT=$(printf '%s' "$1" | env -u DHX_GSD_MANIFEST HOME="$SB8" DHX_DRAFT_BUFFER_DIR="$MARKER_DIR" \
    DHX_BACKUP_META="$BACKUP_META_EMPTY" bash "$GATE" 2>&1)
  EC=$?
}
env_for() {  # $1=file_path [$2=tool] [$3=jq session_id expression] → envelope on stdout
  jq -n --arg sid "$SESSION_ID" --arg file "$1" --arg t "${2:-Edit}" \
    "{session_id:(${3:-\$sid}), tool_name:\$t, cwd:\"/tmp\", tool_input:{file_path:\$file}}"
}
rm -f "$MARKER"
# Fixture identity is asserted, not assumed: each distinct name exists and is NOT the file
# its newline-stripped spelling names; each hardlink IS.
for pair in "gsd-file-manifest.json$NL|gsd-file-manifest.json" "gsd-file-manifest.json$NL$NL|gsd-file-manifest.json" \
            "hooks/gsd-statusline.js$NL|hooks/gsd-statusline.js" "$NL/gsd-file-manifest.json|/gsd-file-manifest.json" \
            "hooks$NL/gsd-statusline.js|hooks/gsd-statusline.js"; do
  d="$SB8/.claude${pair%%|*}"; [[ "${pair%%|*}" == "$NL"* ]] || d="$SB8/.claude/${pair%%|*}"
  s="$SB8/.claude${pair#*|}"; [[ "${pair#*|}" == /* ]] || s="$SB8/.claude/${pair#*|}"
  assert "[cc] fixture $(printf %q "${d#"$SB8"/}") exists and is NOT -ef $(printf %q "${s#"$SB8"/}")" \
    bash -c '[ -f "$1" ] && ! [ "$1" -ef "$2" ]' _ "$d" "$s"
done
assert "[cc] fixture: elsewhere/m.json<LF> IS the manifest, hooks/alias.js<LF> IS the listed hook" \
  bash -c '[ "$1" -ef "$2" ] && [ "$3" -ef "$4" ]' _ "$SB8/elsewhere/m.json$NL" "$SB8/.claude/gsd-file-manifest.json" \
  "$SB8/.claude/hooks/alias.js$NL" "$SB8/.claude/hooks/gsd-statusline.js"
for t in Edit Write; do
  for sp in ".claude/gsd-file-manifest.json$NL" ".claude/gsd-file-manifest.json$NL$NL" ".claude/hooks/gsd-statusline.js$NL" \
            ".claude$NL/gsd-file-manifest.json" ".claude/hooks$NL/gsd-statusline.js" ".claude$NL//gsd-file-manifest.json"; do
    run_gate_e "$(env_for "$SB8/$sp" "$t")"
    assert "[cc] $t $(printf %q "$sp") (a distinct file) → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
  done
  run_gate_e "$(env_for "$SB8/elsewhere/m.json$NL" "$t")"
  assert "[cc] $t hardlink elsewhere/m.json<LF> (IS the manifest) → exit 2, keyed as gsd-file-manifest.json" \
    bash -c '[ "$1" = "2" ] && grep -qF "edit of gsd-file-manifest.json —" <<<"$2"' _ "$EC" "$OUT"
  run_gate_e "$(env_for "$SB8/.claude/hooks/alias.js$NL" "$t")"
  assert "[cc] $t hardlink hooks/alias.js<LF> (IS the listed hook) → exit 2, keyed as hooks/gsd-statusline.js" \
    bash -c '[ "$1" = "2" ] && grep -qF "edit of hooks/gsd-statusline.js —" <<<"$2"' _ "$EC" "$OUT"
  run_gate_e "$(env_for "$SB8/.claude/gsd-file-manifest.json" "$t")"
  assert "[cc] $t control: the real manifest → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
  run_gate_e "$(env_for "$SB8/.claude/hooks/gsd-statusline.js" "$t")"
  assert "[cc] $t control: the real listed hook → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
done
# NUL policy. file_path: a NUL is dropped exactly as the old `$( )` dropped it, so the denial
# stands — and no bash `ignored null byte` warning leaks into the block message any more.
run_gate_e "$(jq -n --arg sid "$SESSION_ID" --arg f "$SB8/.claude/gsd-file-manifest.json" \
  '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:($f + "\u0000")}}')"
assert "[cc] manifest + NUL → still exit 2 (a guard never loosens on a NUL)" bash -c '[ "$1" = "2" ]' _ "$EC"
assert "[cc] …and the message opens with BLOCKED:, no bash null-byte warning" bash -c '[[ "$1" == BLOCKED:* ]]' _ "$OUT"
# session_id: a marker for $SESSION_ID opens the listed hook (control); a session_id carrying a
# trailing LF or a NUL is a DIFFERENT id and must not borrow that marker (71e67b52 stripped/dropped
# the byte and unlocked it).
jq -n --arg sid "$SESSION_ID" --arg exp "$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
  '{session_id:$sid, paths:["hooks/gsd-statusline.js"], expires_at:$exp, reason:"probe newline fixture"}' > "$MARKER"
run_gate_e "$(env_for "$SB8/.claude/hooks/gsd-statusline.js" Edit)"
assert "[cc] control: a valid marker for this session opens the listed hook → exit 0" bash -c '[ "$1" = "0" ]' _ "$EC"
run_gate_e "$(env_for "$SB8/.claude/hooks/gsd-statusline.js" Edit '$sid + "\n"')"
assert "[cc] session_id + LF does NOT borrow that marker → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
run_gate_e "$(env_for "$SB8/.claude/hooks/gsd-statusline.js" Edit '$sid + "\u0000"')"
assert "[cc] session_id + NUL does NOT borrow that marker → exit 2" bash -c '[ "$1" = "2" ]' _ "$EC"
rm -f "$MARKER"
for e in '{"session_id":"s","tool_input":"str"}' '{"session_id":"s","tool_input":{"file_path":null}}' \
         '{"session_id":"s","tool_input":{}}' 'null'; do
  run_gate_e "$e"
  assert "[cc] malformed / empty envelope $e → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"
done
# A JSON STREAM of two envelopes is a bad envelope, and a bad envelope never blocks — even when
# the first targets the manifest (close review round 1: per-envelope reads took the first
# object's fields and blocked; 71e67b52's joined `$(jq -r)` string matched nothing and passed).
_one=$(env_for "$SB8/.claude/gsd-file-manifest.json" Edit | jq -c .)
run_gate_e "$_one$_one"
assert "[cc] two concatenated manifest envelopes (a stream) → exit 0 silent" bash -c '[ "$1" = "0" ] && [ -z "$2" ]' _ "$EC" "$OUT"

# ---- Case (mirror-empty): mirrored file, EMPTY files[] → still 'load-bearing' ----
# // The post-2026-11-04 steady state: backup-meta.json is restored to the installer's
# // empty list, so a files[]-membership message would call every live fork unmirrored.
# // Fails against the pre-2026-11-04 gate (which keyed the message on files[]).
run_gate "$MEMBER_FILE" "$BACKUP_META_EMPTY"
assert "[mirror-empty] mirrored + empty files[] → exit 2" bash -c '[ "$1" -eq 2 ]' _ "$EC"
assert "[mirror-empty] mirrored + empty files[] → 'load-bearing' (mirror decides, not files[])" \
  bash -c 'grep -qF "load-bearing" <<<"$1"' _ "$OUT"

# ---- Case (phantom): files[] lists a path with NO mirror copy → 'no live fork patch' ----
# // A stale installer entry (e.g. the 2026-08-08 verify-work.md relocation) is not a fork.
run_gate "$NON_MEMBER_FILE" "$BACKUP_META_PHANTOM"
assert "[phantom] phantom files[] entry → exit 2" bash -c '[ "$1" -eq 2 ]' _ "$EC"
assert "[phantom] phantom files[] entry → 'no live fork patch' (truthful)" \
  bash -c 'grep -qF "no live fork patch" <<<"$1"' _ "$OUT"
assert "[phantom] phantom files[] entry → NOT 'load-bearing'" \
  bash -c '! grep -qF "load-bearing" <<<"$1"' _ "$OUT"

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
