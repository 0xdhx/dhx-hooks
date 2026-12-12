#!/usr/bin/env bash
# scripts/lib/live-tier-record.sh — the ONE reader and writer of the live-tier record,
# tests/probes/.results/live-tier/status.json (gitignored, machine-local).
#
# Consumers (neither may carry its own key, lock or merge):
#   scripts/run-probes.sh --stamp         `key` before the live tier runs, `write` after it
#   scripts/verify-hook-patterns.sh 8c    `status` — fresh or stale, and the failing names
#   scripts/verify-hook-patterns.sh 8b    `clear <probe>` after a green commit-time run
#
# RUN IT, NEVER SOURCE IT (same rule as scripts/lib/tab-ifs-scan.sh, 2026-09-25): both callers
# execute it as a child, so nothing here reaches the gate's shell options, traps or FAIL state.
#
# THE KEY (docs/decisions.md 2026-10-30, live-tier stamp row). Three inputs decide the live
# verdicts, so all three key the record:
#   gsd_version  ~/.claude/gsd-core/VERSION, or "absent" — six probes assert against gsd-core.
#   cc_builds    every installed Claude Code build, enumerated EXACTLY as
#                tests/probes/probe-cc-matcher-routing-fingerprint.sh `installed()` does
#                (regular files at depth 1 plus dirs holding modules.json, semver names,
#                sort -V): its section C reads every one of them, not only the active one.
#   cc_active    the build ~/.local/bin/claude resolves to: probe-mods-log-episode-live.sh
#                executes it (tests/probes/lib/resolve-cc-binary.sh), so a link switch between
#                installed builds flips a verdict with cc_builds unchanged.
# A name stands in for a hash: builds are files named by release and are not rewritten under
# the same name (a sha256 of the 470 MB build was offered and declined at the steer-point).
#   "unknown" — a versions dir that exists but cannot be listed, or a link that resolves
#               nowhere. It NEVER matches, so a broken install is never read as an empty one.
#   "none"    — no ~/.local/bin/claude at all. A stable observation: it matches itself.
# Seams: CC_VERSIONS_DIR (shared with the probes), HOME.
#
# THE STAMP RECORDS THE RUN, NOT THE VERDICT (2026-08-20). `write` runs on pass AND fail, so a
# live red never holds unrelated commits. It records the key captured BEFORE the run: an install
# landing mid-run leaves the record keyed on the old inputs, so the gate sees it stale and asks
# again rather than crediting the run to builds it never saw.
#
# ONE RECORD PER REPOSITORY (2026-12-12). Every key input describes the box, none the checkout, so a
# linked worktree reads and writes its PRIMARY checkout's record: one live-tier run, from any of them,
# clears 8c for all. The run covers the live probes of the checkout it ran in: a lane behind main
# clears 8c without running a live probe main has gained, and `failing` holds that lane's verdicts.
# `failing` feeds 8c's NOTE only; 8b re-runs a probe on the committing checkout's own bytes.
#
# CLEARING (2026-10-30). A live probe that passes under the commit gate (8b) leaves `failing`:
# its name moves to `cleared` with the time. Only when the record's key still matches the
# installed key — a stale record is about to be re-run anyway. A commit-time red is never
# written. `write` and `clear` serialize on one flock, and `write` keeps any name cleared AFTER
# its own run started out of `failing`, so a full run that began before a fix and finished after
# it cannot put the red back. Age never clears anything.
#
# Usage:
#   live-tier-record.sh key                       one-line JSON {gsd_version,cc_builds,cc_active}
#   live-tier-record.sh now                       a sortable UTC timestamp (ns), for --started
#   live-tier-record.sh path                      the record's absolute path (it may not exist yet)
#   live-tier-record.sh status                    KEY value lines; STATE fresh|stale (exit 0)
#   live-tier-record.sh write --key <json> --started <ts> --passed <n> [--] [failing...]
#   live-tier-record.sh clear <probe-basename>    prints one line when it clears; else silent
#   live-tier-record.sh fresh                     a record for the current key, passed 0, no reds
#                                                 (fixtures that must satisfy 8c)
# Exit: 0 ok; 2 usage; 3 cannot write (jq missing, lock timeout, I/O).
# Pinned by tests/probes/probe-live-runtime-tier.sh.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
REC_DIR="$ROOT/tests/probes/.results/live-tier"
# ONE RECORD PER REPOSITORY (2026-12-12): see the header. Where .git is a real directory this checkout
# is the primary. Anywhere else git names the common git dir, the same path from every checkout of one
# repository: <primary>/.git gives the primary. Any other name (--separate-git-dir, a submodule, a
# bare repository) does not tell where the primary is, so the record sits in that dir, and the primary
# of such a repository, whose .git is no directory either, looks there too. The three GIT_* variables
# that would point the lookup at a caller's repository are dropped.
if [ -f "$ROOT/.git" ] || [ -L "$ROOT/.git" ]; then
  if _common="$(env -u GIT_DIR -u GIT_COMMON_DIR -u GIT_WORK_TREE \
      git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" && [ -n "$_common" ]; then
    case "$_common" in
      */.git) REC_DIR="${_common%/.git}/tests/probes/.results/live-tier" ;;
      *)      REC_DIR="$_common/dhx-live-tier" ;;
    esac
  fi
fi
REC="$REC_DIR/status.json"
LOCK="$REC_DIR/.lock"
LOCK_WAIT="${DHX_LIVE_TIER_LOCK_WAIT:-60}"

_now() { date -u +%Y-%m-%dT%H:%M:%S.%NZ; }

_key() {
  local gsd="absent" vd builds="" active link t vdr list
  [ -r "$HOME/.claude/gsd-core/VERSION" ] && gsd="$(tr -d '[:space:]' < "$HOME/.claude/gsd-core/VERSION")"
  vd="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
  if [ ! -e "$vd" ]; then
    builds="[]"
  elif [ ! -d "$vd" ] || [ ! -r "$vd" ] || [ ! -x "$vd" ]; then
    builds='"unknown"'
  else
    list=$( { find "$vd" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null
              for d in "$vd"/*/; do [ -f "$d/modules.json" ] && basename "$d"; done; } \
            | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V )
    # Names are semver-only (the grep above), so they need no JSON escaping.
    builds="[$(printf '%s\n' $list | sed -n 's/.\{1,\}/"&"/p' | paste -sd, -)]"
  fi
  link="$HOME/.local/bin/claude"
  if [ ! -e "$link" ] && [ ! -L "$link" ]; then
    active="none"
  else
    t="$(readlink -f -- "$link" 2>/dev/null || true)"
    if [ -z "$t" ] || [ ! -f "$t" ]; then
      active="unknown"
    else
      vdr="$(readlink -f -- "$vd" 2>/dev/null || true)"
      if [ -n "$vdr" ] && [ "$(dirname "$t")" = "$vdr" ]; then active="$(basename "$t")"; else active="$t"; fi
    fi
  fi
  printf '{"gsd_version":"%s","cc_builds":%s,"cc_active":"%s"}\n' "$gsd" "$builds" "$active"
}

# _with_lock CMD... — run CMD holding the record lock; rc 3 when the lock cannot be had.
_with_lock() {
  mkdir -p "$REC_DIR" || return 3
  command -v flock >/dev/null 2>&1 || { "$@"; return; }
  ( flock -w "$LOCK_WAIT" 9 || exit 3; "$@" ) 9>"$LOCK"
}

# _publish JSON — atomic replace (temp file in the same dir, then rename).
_publish() {
  local tmp
  tmp="$(mktemp "$REC_DIR/.status.XXXXXX")" || return 3
  printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$REC" || { rm -f "$tmp"; return 3; }
}

# A key matches only when all three fields are equal and none is "unknown".
_JQ_MATCH='def k: {gsd_version, cc_builds, cc_active};
  def known: [.gsd_version, .cc_builds, .cc_active] | all(. != "unknown" and . != null);
  ($cur | k) == ($rec | k) and ($cur | known) and ($rec | known)'

_write() {
  local key="$1" started="$2" passed="$3"; shift 3
  local failing old=""
  failing="$(printf '%s\n' "$@" | sed '/^$/d')"
  if ! command -v jq >/dev/null 2>&1; then
    # No jq: the record still records the run (the no-deadlock rule), with no clear history.
    _publish "$(printf '{"gsd_version":%s,"cc_builds":%s,"cc_active":%s,"started_at":"%s","ran_at":"%s","passed":%s,"failing":[%s],"cleared":[]}' \
      "$(sed -E 's/.*"gsd_version":("[^"]*").*/\1/' <<<"$key")" \
      "$(sed -E 's/.*"cc_builds":(\[[^]]*\]|"[^"]*").*/\1/' <<<"$key")" \
      "$(sed -E 's/.*"cc_active":("[^"]*").*/\1/' <<<"$key")" \
      "$started" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$passed" \
      "$(printf '%s\n' $failing | sed -n 's/.*/"&"/p' | paste -sd, -)")"
    return
  fi
  [ -r "$REC" ] && old="$(jq -c . "$REC" 2>/dev/null || true)"
  [ -n "$old" ] || old='{}'
  _publish "$(jq -n --argjson cur "$key" --argjson rec "$old" --arg started "$started" \
      --arg ran "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson passed "$passed" \
      --arg failing "$failing" "
    ($_JQ_MATCH) as \$same
    | (if \$same then [(\$rec.cleared // [])[] | select(.at > \$started)] else [] end) as \$kept
    | (\$kept | map(.probe)) as \$keptnames
    | \$cur + {started_at: \$started, ran_at: \$ran, passed: \$passed,
               failing: [\$failing | split(\"\n\")[] | select(length > 0)
                         | select(. as \$n | \$keptnames | index(\$n) | not)],
               cleared: \$kept}")"
}

_clear() {
  local name="$1" rec cur out
  command -v jq >/dev/null 2>&1 || return 0
  [ -r "$REC" ] || return 0
  rec="$(jq -c . "$REC" 2>/dev/null)" || return 0
  cur="$(_key)"
  out="$(jq -n -c --argjson cur "$cur" --argjson rec "$rec" --arg n "$name" --arg at "$(_now)" "
    if ($_JQ_MATCH) and ((\$rec.failing // []) | index(\$n)) then
      \$rec | .failing -= [\$n] | .cleared = ([(.cleared // [])[] | select(.probe != \$n)] + [{probe: \$n, at: \$at}])
    else empty end" 2>/dev/null)" || return 0
  [ -n "$out" ] || return 0
  _publish "$out" || return 3
  echo "live-tier record: $name passed under the gate — cleared from the failing list"
}

_status() {
  local cur rec="" state=stale failing=""
  cur="$(_key)"
  if [ -r "$REC" ] && command -v jq >/dev/null 2>&1; then
    rec="$(jq -c . "$REC" 2>/dev/null || true)"
  fi
  if [ -n "$rec" ] && jq -e -n --argjson cur "$cur" --argjson rec "$rec" "$_JQ_MATCH" >/dev/null 2>&1; then
    state=fresh
    failing="$(jq -r '(.failing // [])[]' <<<"$rec" | paste -sd' ' -)"
  fi
  _fmt() { jq -r '
      if . == null then "<never>"
      else "gsd-core \(.gsd_version // "?"); Claude Code builds \(
        if (.cc_builds | type) == "array" then (if (.cc_builds | length) == 0 then "none" else (.cc_builds | join(" ")) end)
        else (.cc_builds // "<not recorded>") end), active \(.cc_active // "<not recorded>")" end' 2>/dev/null \
      || echo "<unreadable — is jq installed?>"; }
  echo "STATE $state"
  echo "INSTALLED $(_fmt <<<"$cur")"
  echo "RECORDED $( [ -n "$rec" ] && _fmt <<<"$rec" || echo "<never>")"
  echo "FAILING $failing"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  key)    _key ;;
  now)    _now ;;
  path)   printf '%s\n' "$REC" ;;
  status) _status ;;
  fresh)  printf '%s\n' "$(_key)" | sed -E 's/\}$/,"started_at":"1970-01-01T00:00:00.000000000Z","ran_at":"1970-01-01T00:00:00Z","passed":0,"failing":[],"cleared":[]}/' ;;
  write)
    key="" started="" passed=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --key) key="$2"; shift 2 ;;
        --started) started="$2"; shift 2 ;;
        --passed) passed="$2"; shift 2 ;;
        --) shift; break ;;
        *) break ;;
      esac
    done
    [ -n "$key" ] && [ -n "$started" ] && [[ "$passed" =~ ^[0-9]+$ ]] || { echo "live-tier-record: write needs --key --started --passed" >&2; exit 2; }
    _with_lock _write "$key" "$started" "$passed" "$@"; rc=$?
    [ "$rc" -eq 0 ] || echo "live-tier-record: could not write $REC (rc $rc)" >&2
    exit "$rc" ;;
  clear)
    [ -n "${1:-}" ] || { echo "live-tier-record: clear needs a probe basename" >&2; exit 2; }
    _with_lock _clear "$1" ;;
  *) echo "usage: live-tier-record.sh key|now|path|status|fresh|write|clear" >&2; exit 2 ;;
esac
