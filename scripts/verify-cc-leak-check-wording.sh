#!/usr/bin/env bash
# scripts/verify-cc-leak-check-wording.sh — set-drift pin for the Claude Code code regions that
# dhx/dhx-agent-leak-check.sh's live_background_work reads.
#
# WHY THIS EXISTS. live_background_work decides whether a worktree agent is really finished. Its
# interim-notification rule matches CC's <note> wording ("background work of its own still running",
# "will notify again"), and its launch rules read toolUseResult fields CC's renderers produce. CC
# reworded that note at least twice in the builds on disk (HP-099), and 2.1.312 added a fifth Bash
# launch wording that the rule of the day missed (decisions.md 2026-10-28). Either kind of change
# makes the leak check misread in silence: a live agent looks finished and its later writes go
# unchecked, or a finished one is never released. This pin names the change at the first session
# start on the new build.
#
# WHAT IT CHECKS. scripts/lib/cc-region-literals.js reads the binary and prints, per region, EVERY
# string and template literal of the innermost function around the region's anchor literals, the
# structural fields the hook reads there, and the XML tag-name constants the notification builder
# and its serializer name. Regions: the Bash background-result renderer, the agent
# task-notification builder and the serializer it calls, the async-Agent tool-result mapper and
# the SendMessage resume path; plus an inventory of every site that builds, rewrites or merges the
# `origin` marker (`kind: "task-notification"`, `producer: "session-task"`), each with a fingerprint
# of its code (the tables and anchors: the lib's REGIONS and INVENTORIES). The whole snapshot is
# compared against config/cc-leak-check-wording.txt, so a reworded, ADDED or removed line is a
# drift — a presence list never sees a new wording added beside the old ones.
#
# FAIL CLOSED. A region the lib cannot locate or bound prints `empty` (EMPTY, exit 2), and a field
# or constant the hook reads that is gone from its region prints ABSENT (DRIFT, exit 1); neither is
# in any baseline, so neither is ever a pass, and --print refuses to write either into one.
#
# WHAT A RED MEANS. A human read, never an edit: compare the drifted region against HP-099 and the
# rules in live_background_work, fix the rule if CC's meaning moved, then re-pin with --print. The
# pin never edits the leak check.
#
# WHERE IT RUNS. Its own registered SessionStart hook, dhx/dhx-cc-wording-banner.sh, runs it with
# --banner every session and shows a drift to the operator as a systemMessage banner (HP-055) until
# the baseline moves — not a dispatcher child, whose failure notice is first-sight, once per machine,
# into model context, so a headless session that starts first after an update would consume it
# (operator decision 2026-10-28). tests/probes/probe-cc-leak-check-wording-live.sh (LIVE_RUNTIME: yes)
# also checks the installed build, never in the tier that blocks delivery: a drift holds only commits
# staging config/cc-leak-check-wording.txt until re-pinned (docs/decisions.md
# 2026-11-26). Not CI: a runner has no CC binary.
#
# WHICH BINARY. The one this session runs: CLAUDE_CODE_EXECPATH, else ~/.local/bin/claude resolved;
# --binary <path> overrides (doctored copies in probes and controls).
#
# CACHE. The extracted SNAPSHOT is cached, never the verdict: every run re-compares it, so a drift
# re-reports every session until the baseline moves. Keyed per executable identity (path, device,
# inode, size, mtime in ns) AND per extractor revision (sha256 of this script and every file the lib
# loads, from its --deps), so an unchanged build costs a stat and a file read, and a fixed extractor
# re-reads a build an older one read. A snapshot with an `empty` or ABSENT line is never cached.
# Concurrent sessions on a new build share one extraction under a bounded flock (CC_LCW_LOCK_WAIT,
# default 60 s): the second re-reads the cache the first wrote; a lock it cannot get within the
# bound is not a failure, it extracts itself.
#
# USAGE
#   bash scripts/verify-cc-leak-check-wording.sh                  # check the running build
#   bash scripts/verify-cc-leak-check-wording.sh --binary <path>  # check that file
#   bash scripts/verify-cc-leak-check-wording.sh --print [--binary <path>] > tmp && mv tmp config/cc-leak-check-wording.txt
#
#   bash scripts/verify-cc-leak-check-wording.sh --banner         # operator text on stdout (the hook)
#
# Override seams (probes): CC_LCW_BASELINE, CC_LCW_CACHE_DIR, CC_LCW_NO_CACHE=1, CC_LCW_LOCK_WAIT (s).

#
# EXIT
#   0  the build matches the baseline
#   1  DRIFT — the changed regions and lines are on stderr (a field or constant gone included)
#   2  EMPTY — a region could not be read (not a pass), or no binary to read
#   3  usage / baseline missing / node missing
#   4  UNMEASURED — the build is compiled ahead of time (scripts/lib/cc-build-kind.js says `aot`): there
#      are no regions to read. Not a pass; --banner stays silent on it, the update run reports it.

set -uo pipefail

# The decision this script carries out (/dhx:discuss mini pre-steer release; a no-op here-doc so the
# record line stands on its own, as the commit-time evidence gate reads it):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-10-28-presteer-leak-check-wording-pin-evidence/presteer-release-2.json
PRESTEER_EVIDENCE

TAG="cc-leak-check-wording:"
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
LIB="$REPO/scripts/lib/cc-region-literals.js"
BASELINE="${CC_LCW_BASELINE:-$REPO/config/cc-leak-check-wording.txt}"
CACHE_DIR="${CC_LCW_CACHE_DIR:-$HOME/.cache/dhx/cc-leak-check-wording}"
READ_ME="read HP-099 (docs/hook-patterns.md) and live_background_work (dhx/dhx-agent-leak-check.sh), then re-pin with --print"

BIN="" PRINT=0 BANNER=0
while [ $# -gt 0 ]; do
  case "$1" in
    --binary) BIN=${2:-}; shift 2 || { echo "$TAG --binary needs a path" >&2; exit 3; } ;;
    --print) PRINT=1; shift ;;
    --banner) BANNER=1; shift ;;
    *) echo "$TAG unknown argument: $1" >&2; exit 3 ;;
  esac
done

if [ -z "$BIN" ]; then
  if [ -n "${CLAUDE_CODE_EXECPATH:-}" ] && [ -f "$CLAUDE_CODE_EXECPATH" ]; then BIN=$CLAUDE_CODE_EXECPATH
  else BIN=$(readlink -f "$HOME/.local/bin/claude" 2>/dev/null || true)
  fi
fi
[ -n "$BIN" ] && [ -f "$BIN" ] && [ -r "$BIN" ] || { echo "$TAG no CC binary to read (${BIN:-none}) — nothing was inspected (not a pass)" >&2; exit 2; }
command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — the regions cannot be read" >&2; exit 3; }
VER=$(basename "$BIN")

# Compiled ahead of time (docs/decisions.md 2026-12-10, operator pick "Skip + type-check"): the regions
# are JavaScript functions a compiled build does not carry, and finding the hook's strings somewhere in
# the file proves nothing, so a named UNMEASURED and exit 4 — never 0, never an extraction. The answer
# is kept per file identity and classifier revision, so a session start pays the ~0.2 s read once.
# The replacement, replaying real notification samples through the hook, is
# .planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md.
build_kind() {
  local id f k
  id=$(stat -L -c '%d.%i.%s.%.9Y' -- "$BIN" 2>/dev/null).$(sha256sum "$REPO/scripts/lib/cc-build-kind.js" 2>/dev/null | cut -c1-12)
  f="$CACHE_DIR/$id.kind"
  if [ "${CC_LCW_NO_CACHE:-0}" != 1 ] && [ -r "$f" ]; then cat -- "$f"; return 0; fi
  k=$(node "$REPO/scripts/lib/cc-build-kind.js" "$BIN" 2>/dev/null | cut -f1)
  case "$k" in aot|js-bundle) mkdir -p "$CACHE_DIR" 2>/dev/null && printf '%s\n' "$k" > "$f" 2>/dev/null ;; *) k=unknown ;; esac
  printf '%s\n' "$k"
}
if [ "$(build_kind)" = aot ]; then
  if [ "$PRINT" = 1 ]; then echo "$TAG --print refused: $VER is compiled ahead of time; there are no regions to pin" >&2; exit 4; fi
  [ "$BANNER" = 1 ] || echo "$TAG UNMEASURED on $VER — compiled ahead of time: the regions live_background_work depends on are not readable from it (docs/decisions.md 2026-12-10); replacement filed: .planning/backlog/2026-12-10-event-sample-replay-for-compiled-cc-builds.md" >&2
  exit 4
fi

snapshot() {   # stdout: the lib's snapshot of $BIN, from the cache when the key matches
  local key="" deps rev ident entry out
  if [ "${CC_LCW_NO_CACHE:-0}" != 1 ]; then
    deps=$(node "$LIB" --deps 2>/dev/null) || deps=""
    ident=$(stat -L -c '%n %d %i %s %.9Y' -- "$BIN" 2>/dev/null) || ident=""
    if [ -n "$deps" ] && [ -n "$ident" ]; then
      # shellcheck disable=SC2086
      rev=$(cat -- "${BASH_SOURCE[0]}" $deps 2>/dev/null | sha256sum | cut -c1-16)
      key=$(printf '%s %s' "$ident" "$rev" | sha256sum | cut -c1-32)
      entry="$CACHE_DIR/$key.snap"
      if [ -r "$entry" ]; then cat -- "$entry"; return 0; fi
      if mkdir -p "$CACHE_DIR" 2>/dev/null && command -v flock >/dev/null 2>&1 && exec 9>>"$CACHE_DIR/.lock"; then
        flock -w "${CC_LCW_LOCK_WAIT:-60}" 9 2>/dev/null || true
        if [ -r "$entry" ]; then cat -- "$entry"; return 0; fi   # a peer extracted while we waited
      fi
    fi
  fi
  out=$(node "$LIB" "$BIN") || { echo "$TAG cc-region-literals.js failed on $VER" >&2; return 2; }
  printf '%s\n' "$out"
  if [ -n "$key" ] && ! grep -qE '^empty | ABSENT$' <<<"$out"; then
    mkdir -p "$CACHE_DIR" 2>/dev/null && printf '%s\n' "$out" > "$entry.$$" 2>/dev/null && mv -f "$entry.$$" "$entry" 2>/dev/null
  fi
  return 0
}

SNAP=$(snapshot) || exit 2
CMP=$(printf '%s\n' "$SNAP" | grep -vE '^region ' | LC_ALL=C sort)

if [ "$PRINT" = 1 ]; then
  if grep -qE '^empty | ABSENT$' <<<"$CMP"; then
    echo "$TAG EMPTY EXTRACTION from $VER ($(printf '%s\n' "$CMP" | grep -E '^empty | ABSENT$' | cut -d' ' -f2 | sort -u | paste -sd, -)) — anchors need re-deriving; nothing printed" >&2
    exit 2
  fi
  printf '%s\n' "# config/cc-leak-check-wording.txt — the pinned snapshot scripts/verify-cc-leak-check-wording.sh" \
    "# compares the running Claude Code build against: what the code regions that" \
    "# dhx/dhx-agent-leak-check.sh's live_background_work depends on say (line kinds: the header of" \
    "# scripts/lib/cc-region-literals.js). Re-pin ONLY after reading the drift against HP-099 and" \
    "# live_background_work:" \
    "#   bash scripts/verify-cc-leak-check-wording.sh --print > tmp && mv tmp config/cc-leak-check-wording.txt"
  printf '# baseline-build: %s\n%s\n' "$VER" "$CMP"
  exit 0
fi

[ -r "$BASELINE" ] || { echo "$TAG baseline missing: $BASELINE" >&2; exit 3; }
BASE=$(grep -vE '^(#|region |$)' "$BASELINE" | LC_ALL=C sort)
[ -n "$BASE" ] || { echo "$TAG baseline has no lines: $BASELINE" >&2; exit 3; }
[ "$CMP" = "$BASE" ] && exit 0

D=$(diff <(printf '%s\n' "$BASE") <(printf '%s\n' "$CMP") | grep -E '^[<>] ')
REGIONS=$(printf '%s\n' "$D" | awk '{print $3}' | sort -u | paste -sd, -)
# What the hook reads in each drifted region (the lib's informational `region … reads=` lines):
# launch-only drift is wording the field-only launch rules no longer read — a possible new launch
# kind to look at; anything else touches the notification rules the hook still applies.
READS=$(printf '%s\n' "$SNAP" | awk -v r=",$REGIONS," '$1 == "region" && index(r, "," $2 ",") { sub(/^reads=/, "", $3); print $3 }' | sort -u | paste -sd, -)
case "$READS" in
  launch) WHAT="launch wording only — the hook's launch rules read toolUseResult fields, not this text; look for a new launch kind" ;;
  *) WHAT="the notification wording or markers the hook reads" ;;
esac
BUILT=$(sed -n 's/^# baseline-build: //p' "$BASELINE" | head -1)
banner() {   # <headline> <what>: the operator text (flush left, one line each)
  [ "$BANNER" = 1 ] || return 0
  printf '⚠ leak-check wording pin: %s on CC %s (pinned %s)\n' "$1" "$VER" "$BUILT"
  printf 'Changed: %s\n' "$(printf '%s' "$REGIONS" | sed 's/,/, /g')"
  printf '%s\n' "$2"
  printf 'Read HP-099 in docs/hook-patterns.md and live_background_work in dhx/dhx-agent-leak-check.sh.\n'
  printf 'Diff: bash ~/repos/hooks/scripts/verify-cc-leak-check-wording.sh\n'
  printf 'Re-pin: the same script with --print over config/cc-leak-check-wording.txt, then commit.\n'
}
if grep -q '^empty ' <<<"$CMP"; then
  echo "$TAG EMPTY EXTRACTION on $VER — region(s) $REGIONS could not be read; this is NOT a clean result — $READ_ME" >&2
  banner "EMPTY" "A region could not be read: an anchor moved, so the pin is blind there until it is re-derived."
  RC=2
elif grep -q ' ABSENT$' <<<"$CMP"; then
  echo "$TAG DRIFT on $VER — region(s) $REGIONS no longer hold a field or constant the hook reads (pinned against $BUILT) — $READ_ME" >&2
  banner "DRIFT" "A field or constant the hook reads is gone from its region."
  RC=1
else
  echo "$TAG DRIFT on $VER — region(s) $REGIONS changed against $BUILT ($WHAT) — $READ_ME" >&2
  case "$READS" in
    launch) banner "DRIFT" "Launch wording only: the hook's launch rules read toolUseResult fields, not this text. Look for a new launch kind." ;;
    *) banner "DRIFT" "This touches the notification wording or markers the hook reads." ;;
  esac
  RC=1
fi
printf '%s\n' "$D" | sed 's/^< /    - /; s/^> /    + /' >&2
exit "$RC"
