#!/bin/bash
# probe-draft-buffer-gate-key-parity.sh — buffer↔gate marker-key source parity.
#
# Backs the 2026-06-13 current-session-stamp retirement (hooks docs/decisions.md
# row; cross-repo docs/prompts/done/2026-06-13-retire-current-session-stamp-prompt.md).
# Asserts the cross-process INVARIANT documented at the two key-derivation sites:
#   scripts/dhx-draft-buffer.sh  (WRITER) — builds draft-buffer-<id>.json where
#       <id> = resolve_session_id  (env $CLAUDE_CODE_SESSION_ID, else pid-file .sessionId)
#   dhx/dhx-gsd-canonical-mirror-gate.sh (READER) — builds draft-buffer-<id>.json
#       where <id> = its hook-stdin .session_id
# If the two <id> sources disagree, an operator-authorized edit silently fails to
# suppress the gate (the exact 2026-06-13 break this migration closed).
#
# WHAT THIS PROBE PROVES (hermetic) vs WHAT THE DOC PROVES (empirical):
#   - Probe (here): the MECHANISM. Fed a single id S, the buffer's written marker is
#     the one the gate validates (positive), and a different id does NOT match
#     (negative, session-scoped). Plus resolve_session_id's env-primary + pid-file
#     fallback, and a regression guard that the buffer no longer reads the retired
#     .current-session.id stamp.
#   - Doc (decisions.md + the INVARIANT comments): the CC-internal EQUALITY
#     $CLAUDE_CODE_SESSION_ID == hook-stdin .session_id (incl. bridged sessions, where
#     it is the local UUID, never bridgeSessionId). Verified 2026-06-13 against the
#     UserPromptSubmit registry + transcript records + pid-file — NOT hermetically
#     re-derivable (it would need a live bridged session), so THIS hermetic probe
#     assumes it via the shared-S construction. DIRECTLY CAPTURED 2026-07-15 on a
#     real bridged session (bridgeSessionId `session_*` flavor, 0 transcript
#     bridge-session entries) and now guarded, in any live session's run, by the
#     live-observer companion probe-session-id-env-stdin-parity.sh (env ==
#     registry-captured real stdin == pid-file .sessionId, ≠ bridgeSessionId). See
#     docs/decisions.md 2026-07-15 escape-valve-under-bridge capture row + HP-043.
#
# Run: bash tests/probes/probe-draft-buffer-gate-key-parity.sh
# Exit: 0 all pass; 1 any fail; 0-with-SKIP when the shared resolver lib is absent
#       (skills repo not mounted — e.g. fresh hooks checkout / CI).
#
# All fixtures live under one mktemp -d (sandbox HOME + sandbox dhx-shared symlink +
# DHX_DRAFT_BUFFER_DIR/DHX_BACKUP_META overrides for the gate). The live
# ~/.cache/dhx/, ~/.claude/, and the operator's session state are never touched.

# SAFE_FOR_LIVE: yes  (mktemp sandbox HOME + dhx-shared symlink + DHX_DRAFT_BUFFER_DIR/DHX_BACKUP_META overrides; never reads/writes live ~/.cache/dhx/ or ~/.claude/)
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUFFER="$REPO_ROOT/scripts/dhx-draft-buffer.sh"
GATE="${GATE:-$REPO_ROOT/dhx/dhx-gsd-canonical-mirror-gate.sh}"   # overridable: run against a candidate gate

# Resolve the installed shared lib the way the buffer does (tier-1 CLAUDE_CONFIG_DIR,
# tier-2 $HOME/.claude literal). SKIP cleanly if the skills repo isn't mounted.
LIB="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/dhx-shared/lib/session-identity.sh"
[ -r "$LIB" ] || LIB="$HOME/.claude/dhx-shared/lib/session-identity.sh"
[ -r "$LIB" ] || { echo "SKIP: shared resolver lib absent ($LIB) — skills repo not mounted"; exit 0; }
SHARED_REAL="$(readlink -f "$(dirname "$(dirname "$LIB")")")"   # …/dhx-shared

TMPDIR=$(mktemp -d)
[[ -n "$TMPDIR" && -d "$TMPDIR" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPDIR"; exit 1; }
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0
assert() {
  local name="$1"; shift
  if "$@"; then echo "OK   $name"; PASS=$((PASS + 1))
  else echo "FAIL $name"; FAIL=$((FAIL + 1)); fi
}

echo "=== draft-buffer ↔ gate marker-key parity (tmpdir-isolated) ==="

# Sandbox HOME with a dhx-shared symlink so the buffer can source the resolver, and
# a redirected ~/.cache/dhx so the buffer's hardcoded marker dir lands in the sandbox.
HOME_SB="$TMPDIR/home"
mkdir -p "$HOME_SB/.claude" "$HOME_SB/.cache/dhx"
ln -s "$SHARED_REAL" "$HOME_SB/.claude/dhx-shared"

S="parity-probe-$$"
REL="gsd-core/probe/parity-fixture.md"
GATEFILE="$HOME_SB/.claude/$REL"                       # under sandbox GSD_LIVE_ROOT
MARKER="$HOME_SB/.cache/dhx/draft-buffer-${S}.json"

BACKUP_META_FIXTURE="$TMPDIR/backup-meta.json"
jq -n --arg p "$REL" '{version:1, files:[$p]}' > "$BACKUP_META_FIXTURE"

# ---- WRITER: buffer resolves the session id from $CLAUDE_CODE_SESSION_ID and writes
#      the marker. HOME + CLAUDE_CONFIG_DIR point at the sandbox (lib + marker dir). ----
ADD_OUT=$(HOME="$HOME_SB" CLAUDE_CONFIG_DIR="$HOME_SB/.claude" CLAUDE_CODE_SESSION_ID="$S" \
  bash "$BUFFER" add "$REL" --reason "parity probe" --expires 1h 2>&1)
assert "[writer] buffer 'add' exits 0" bash -c '[ "$1" = "0" ]' _ "$?"
assert "[writer] marker written at resolver-keyed filename draft-buffer-<S>.json" \
  test -f "$MARKER"
assert "[writer] marker .session_id == resolved id S" \
  bash -c '[ "$(jq -r .session_id "$1")" = "$2" ]' _ "$MARKER" "$S"

run_gate() {  # $1=session_id $2=file_path → sets EC
  local sid="$1" file="$2" envelope
  envelope=$(jq -n --arg sid "$sid" --arg file "$file" \
    '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
  printf '%s' "$envelope" | \
    HOME="$HOME_SB" DHX_DRAFT_BUFFER_DIR="$HOME_SB/.cache/dhx" DHX_BACKUP_META="$BACKUP_META_FIXTURE" \
    bash "$GATE" >/dev/null 2>&1
  EC=$?
}

# ---- POSITIVE: gate keyed by the SAME id S finds the buffer-written marker → exit 0. ----
run_gate "$S" "$GATEFILE"
assert "[parity+] gate with matching session_id finds buffer marker → exit 0 (suppressed)" \
  bash -c '[ "$1" = "0" ]' _ "$EC"

# ---- NEGATIVE: gate keyed by a DIFFERENT id does NOT find the marker → blocks (exit 2). ----
run_gate "${S}-WRONG" "$GATEFILE"
assert "[parity-] gate with different session_id does NOT match marker → exit 2 (session-scoped)" \
  bash -c '[ "$1" = "2" ]' _ "$EC"

# ---- ARMS: every guarded prefix arm of the gate must be keyable by the writer. ----
# The fixture above is a gsd-core/ path, the one shape both halves always agreed on
# (reports/done/2026-08-01-draft-buffer-escape-valve-unreachable-outside-gsd-core.md).
# Here the arms are READ FROM THE GATE'S OWN case block and pinned to an expected
# set, so a new arm reds this probe until the writer and this list both learn it —
# the 2026-07-15 agents/skills/commands widen landed with no writer change and no
# failing check for 82 days.
# hooks/ and scripts/ (2026-10-06) are manifest arms: the directory routes the
# write to a gsd-file-manifest.json membership test, so their fixtures below must
# be manifest-listed (ARM_MANIFEST, fed through the gate's DHX_GSD_MANIFEST).
EXPECTED_ARMS='$HOME/.claude/agents/gsd-
$HOME/.claude/commands/gsd-
$HOME/.claude/gsd-core/
$HOME/.claude/hooks/
$HOME/.claude/scripts/
$HOME/.claude/skills/gsd-'
DISCOVERED_ARMS=$(awk '/^case "\$FILE" in$/{on=1; next} on && /^esac$/{exit} on' "$GATE" \
  | sed -nE 's/^[[:space:]]*"([^"]+)"\*\).*/\1/p' \
  | sed 's|^\$GSD_LIVE_ROOT/|$HOME/.claude/gsd-core/|' | LC_ALL=C sort)
assert "[arms] gate's guarded case arms == pinned expected set (discovered: $(printf '%s' "$DISCOVERED_ARMS" | tr '\n' ' '))" \
  bash -c '[ "$1" = "$2" ]' _ "$DISCOVERED_ARMS" "$EXPECTED_ARMS"

ARM_META="$TMPDIR/backup-meta-arms.json"
jq -n '{version:1, files:[]}' > "$ARM_META"     # empty files[] = the block-all steady state
# Every directory arm's leaf + sibling fixture, listed — only the manifest arms read it.
ARM_MANIFEST="$TMPDIR/gsd-file-manifest-arms.json"
jq -n '{version:"probe", files:{"hooks/probe/arm-fixture.md":"x","hooks/probe/arm-sibling.md":"x",
  "scripts/probe/arm-fixture.md":"x","scripts/probe/arm-sibling.md":"x"}}' > "$ARM_MANIFEST"
gate_ec() {  # $1=session_id $2=file_path → echoes the gate's exit code
  local env; env=$(jq -n --arg sid "$1" --arg file "$2" \
    '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
  printf '%s' "$env" | HOME="$HOME_SB" DHX_DRAFT_BUFFER_DIR="$HOME_SB/.cache/dhx" DHX_BACKUP_META="$ARM_META" \
    DHX_GSD_MANIFEST="$ARM_MANIFEST" bash "$GATE" >/dev/null 2>&1
  echo $?
}
buffer_add() {  # $1=session_id $2=path-arg → writer stdout+stderr; exit code in BUF_EC
  BUF_OUT=$(HOME="$HOME_SB" CLAUDE_CONFIG_DIR="$HOME_SB/.claude" CLAUDE_CODE_SESSION_ID="$1" \
    bash "$BUFFER" add "$2" --reason "parity probe (arms)" --expires 1h 2>&1); BUF_EC=$?
}
n=0
while IFS= read -r arm; do
  [ -n "$arm" ] || continue
  n=$((n + 1))
  rel_prefix="${arm#\$HOME/.claude/}"                       # e.g. agents/gsd-
  case "$rel_prefix" in */) leaf="probe/arm-fixture.md"; sib="probe/arm-sibling.md" ;;
                        *)  leaf="probe-arm-fixture.md"; sib="probe-arm-sibling.md" ;; esac
  rel="$rel_prefix$leaf"; abs="$HOME_SB/.claude/$rel"; sib_abs="$HOME_SB/.claude/$rel_prefix$sib"
  for form in bare absolute; do
    sid="arms-$n-$form-$$"
    [ "$form" = bare ] && arg="$rel" || arg="$abs"
    assert "[arms:$rel_prefix:$form] gate blocks before any add (control)" \
      bash -c '[ "$1" = "2" ]' _ "$(gate_ec "$sid" "$abs")"
    buffer_add "$sid" "$arg"
    assert "[arms:$rel_prefix:$form] writer 'add' exits 0" bash -c '[ "$1" = "0" ]' _ "$BUF_EC"
    assert "[arms:$rel_prefix:$form] marker key == the gate's REL_PATH ($rel)" \
      bash -c 'jq -e --arg p "$2" "(.paths // []) | index(\$p) != null" "$1" >/dev/null 2>&1' \
      _ "$HOME_SB/.cache/dhx/draft-buffer-${sid}.json" "$rel"
    assert "[arms:$rel_prefix:$form] gate allows the edit after add → exit 0" \
      bash -c '[ "$1" = "0" ]' _ "$(gate_ec "$sid" "$abs")"
    assert "[arms:$rel_prefix:$form] a sibling path the marker does not name stays blocked" \
      bash -c '[ "$1" = "2" ]' _ "$(gate_ec "$sid" "$sib_abs")"
  done
  # The command the gate's BLOCKED message prescribes must itself produce a working key.
  sid="arms-$n-prescribed-$$"
  env=$(jq -n --arg sid "$sid" --arg file "$abs" '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
  msg=$(printf '%s' "$env" | HOME="$HOME_SB" DHX_DRAFT_BUFFER_DIR="$HOME_SB/.cache/dhx" DHX_BACKUP_META="$ARM_META" \
    DHX_GSD_MANIFEST="$ARM_MANIFEST" bash "$GATE" 2>&1 >/dev/null)
  prescribed=$(printf '%s\n' "$msg" | sed -nE 's/^  .*dhx-draft-buffer\.sh add ([^ ]+) --reason.*/\1/p' | head -1)
  assert "[arms:$rel_prefix:prescribed] BLOCKED message prescribes an add argument" test -n "$prescribed"
  buffer_add "$sid" "$prescribed"
  assert "[arms:$rel_prefix:prescribed] running the prescribed add, the gate allows the edit" \
    bash -c '[ "$1" = "0" ] && [ "$2" = "0" ]' _ "$BUF_EC" "$(gate_ec "$sid" "$abs")"
done <<< "$DISCOVERED_ARMS"
assert "[arms] every pinned arm was exercised (6)" bash -c '[ "$1" = "6" ]' _ "$n"

# ---- FILE ARMS: exact-file arms (no trailing `*`) are discovered separately. ----
# 2026-10-07: the gate's "$GSD_MANIFEST" arm guards gsd-file-manifest.json itself, the
# oracle the hooks/ + scripts/ arms trust. It is the one arm NO marker opens (the file
# has no legitimate hand-edit; the gsd installer regenerates it), so its parity case is
# the inverse of the prefix arms': the writer CAN key it, and the gate must STILL block,
# and its BLOCKED message must prescribe no `add`. A new exact-file arm reds the pin
# below until it gets a case here.
EXPECTED_FILE_ARMS='$GSD_MANIFEST
$GSD_MANIFEST_DEFAULT'
DISCOVERED_FILE_ARMS=$(awk '/^case "\$FILE" in$/{on=1; next} on && /^esac$/{exit} on' "$GATE" \
  | sed -nE 's/^[[:space:]]*"([^"*]+)"\).*/\1/p' | LC_ALL=C sort)
assert "[file-arms] gate's exact-file arms == pinned expected set (discovered: $(printf '%s' "$DISCOVERED_FILE_ARMS" | tr '\n' ' '))" \
  bash -c '[ "$1" = "$2" ]' _ "$DISCOVERED_FILE_ARMS" "$EXPECTED_FILE_ARMS"
assert "[file-arms] \$GSD_MANIFEST defaults to \$HOME/.claude/gsd-file-manifest.json" \
  grep -qF 'GSD_MANIFEST="${DHX_GSD_MANIFEST:-$HOME/.claude/gsd-file-manifest.json}"' "$GATE"
assert "[file-arms] \$GSD_MANIFEST_DEFAULT is \$HOME/.claude/gsd-file-manifest.json" \
  grep -qF 'GSD_MANIFEST_DEFAULT="$HOME/.claude/gsd-file-manifest.json"' "$GATE"
gate_ec_default() {  # $1=session_id $2=file_path → exit code; DEFAULT manifest (no DHX_GSD_MANIFEST)
  local env; env=$(jq -n --arg sid "$1" --arg file "$2" \
    '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
  printf '%s' "$env" | env -u DHX_GSD_MANIFEST HOME="$HOME_SB" DHX_DRAFT_BUFFER_DIR="$HOME_SB/.cache/dhx" \
    DHX_BACKUP_META="$ARM_META" bash "$GATE" >/dev/null 2>&1
  echo $?
}
nf=0
while IFS= read -r farm; do
  [ -n "$farm" ] || continue
  nf=$((nf + 1))
  case "$farm" in
    '$GSD_MANIFEST')
      abs="$HOME_SB/.claude/gsd-file-manifest.json"; rel="gsd-file-manifest.json"
      cp "$ARM_MANIFEST" "$abs"
      sid="farm-$nf-$$"
      assert "[file-arms:$rel] gate blocks the oracle (control)" bash -c '[ "$1" = "2" ]' _ "$(gate_ec_default "$sid" "$abs")"
      buffer_add "$sid" "$abs"
      assert "[file-arms:$rel] writer 'add' keys it as the gate's REL_PATH ($rel)" \
        bash -c '[ "$1" = "0" ] && jq -e --arg p "$3" "(.paths // []) | index(\$p) != null" "$2" >/dev/null 2>&1' \
        _ "$BUF_EC" "$HOME_SB/.cache/dhx/draft-buffer-${sid}.json" "$rel"
      assert "[file-arms:$rel] …and the gate STILL blocks: no marker opens the oracle" \
        bash -c '[ "$1" = "2" ]' _ "$(gate_ec_default "$sid" "$abs")"
      env=$(jq -n --arg sid "$sid" --arg file "$abs" '{session_id:$sid, tool_name:"Edit", cwd:"/tmp", tool_input:{file_path:$file}}')
      msg=$(printf '%s' "$env" | env -u DHX_GSD_MANIFEST HOME="$HOME_SB" DHX_DRAFT_BUFFER_DIR="$HOME_SB/.cache/dhx" \
        DHX_BACKUP_META="$ARM_META" bash "$GATE" 2>&1 >/dev/null)
      assert "[file-arms:$rel] BLOCKED message prescribes NO draft-buffer add" \
        bash -c '! grep -qF "dhx-draft-buffer.sh add" <<<"$1" && grep -qF "never hand-edit" <<<"$1"' _ "$msg"
      rm -f "$abs"
      ;;
    '$GSD_MANIFEST_DEFAULT')
      # The live default stays guarded while DHX_GSD_MANIFEST points the gate's trust elsewhere.
      abs="$HOME_SB/.claude/gsd-file-manifest.json"; rel="gsd-file-manifest.json"
      cp "$ARM_MANIFEST" "$abs"
      sid="farm-$nf-$$"
      assert "[file-arms:default] with DHX_GSD_MANIFEST set elsewhere, the default path still blocks" \
        bash -c '[ "$1" = "2" ]' _ "$(gate_ec "$sid" "$abs")"
      buffer_add "$sid" "$abs"
      assert "[file-arms:default] …and a marker naming it does not open it" \
        bash -c '[ "$1" = "0" ] && [ "$2" = "2" ]' _ "$BUF_EC" "$(gate_ec "$sid" "$abs")"
      rm -f "$abs"
      ;;
    *) assert "[file-arms] exact-file arm '$farm' has a parity case in this probe" false ;;
  esac
done <<< "$DISCOVERED_FILE_ARMS"
assert "[file-arms] every pinned exact-file arm was exercised (2)" bash -c '[ "$1" = "2" ]' _ "$nf"

# A manifest arm is a ROUTE, not a guard: a path under hooks/ the manifest does not
# list passes with no marker at all, so the escape valve is never needed there.
assert "[manifest] an unlisted hooks/ path passes with no marker (precision)" \
  bash -c '[ "$1" = "0" ]' _ "$(gate_ec "unlisted-$$" "$HOME_SB/.claude/hooks/dhx-probe-cohabitant.sh")"

# Bare agents/gsd-* names the managed dir, never the gsd-core twin (34 agent files
# exist in both ~/.claude/agents/ and ~/.claude/gsd-core/agents/ — measured
# 2026-10-06). When the twin exists the writer says how to name it instead.
mkdir -p "$HOME_SB/.claude/gsd-core/agents"; : > "$HOME_SB/.claude/gsd-core/agents/gsd-probe-twin.md"
buffer_add "twin-$$" "agents/gsd-probe-twin.md"
assert "[twin] bare agents/gsd-* keys the managed dir even when a gsd-core twin exists" \
  bash -c 'jq -e ".paths == [\"agents/gsd-probe-twin.md\"]" "$1" >/dev/null 2>&1' _ "$HOME_SB/.cache/dhx/draft-buffer-twin-$$.json"
assert "[twin] writer NOTE names the gsd-core twin's spelling" \
  bash -c 'printf "%s" "$1" | grep -q "^NOTE:.*gsd-core/agents/gsd-probe-twin.md"' _ "$BUF_OUT"

# Legacy dialect + the two real guards are unchanged.
buffer_add "legacy-$$" "workflows/x.md"
assert "[legacy] bare workflow-relative path still keys under gsd-core/" \
  bash -c 'jq -e ".paths == [\"gsd-core/workflows/x.md\"]" "$1" >/dev/null 2>&1' _ "$HOME_SB/.cache/dhx/draft-buffer-legacy-$$.json"
buffer_add "reject1-$$" "agents/../settings.json"
assert "[reject] '..' traversal still rejected" bash -c '[ "$1" != "0" ]' _ "$BUF_EC"
buffer_add "reject2-$$" "/etc/passwd"
assert "[reject] absolute path outside \$HOME/.claude/ still rejected" bash -c '[ "$1" != "0" ]' _ "$BUF_EC"

# ---- RESOLVER unit: env-primary returns $CLAUDE_CODE_SESSION_ID verbatim. ----
# (This is the link that makes the buffer's key equal the gate's stdin id in prod.)
RID=$(CLAUDE_CODE_SESSION_ID="env-id-xyz" bash -c '. "$1"; resolve_session_id' _ "$LIB")
assert "[resolver] env primary: resolve_session_id == \$CLAUDE_CODE_SESSION_ID" \
  bash -c '[ "$1" = "env-id-xyz" ]' _ "$RID"

# ---- RESOLVER unit: pid-file fallback (env unset) reads .sessionId via the seam. ----
FIX_PF="$TMPDIR/fixture-pidfile.json"
jq -n '{pid:999, sessionId:"pidfile-id-abc", cwd:"/x"}' > "$FIX_PF"
RID2=$(env -u CLAUDE_CODE_SESSION_ID SI_SESSION_PIDFILE="$FIX_PF" \
  bash -c '. "$1"; resolve_session_id' _ "$LIB")
assert "[resolver] pid-file fallback: resolve_session_id reads .sessionId" \
  bash -c '[ "$1" = "pidfile-id-abc" ]' _ "$RID2"

# ---- REGRESSION guard: the buffer must no longer read the retired stamp, and must
#      source the shared resolver. Locks the retirement (no silent revert to the stamp). ----
assert "[regress] buffer no longer reads .current-session.id" \
  bash -c '! grep -q "current-session.id" "$1"' _ "$BUFFER"
assert "[regress] buffer sources session-identity.sh" \
  bash -c 'grep -q "session-identity.sh" "$1"' _ "$BUFFER"

echo "---"
echo "$PASS passed, $FAIL failed"
exit $((FAIL > 0 ? 1 : 0))
