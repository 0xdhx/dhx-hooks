#!/usr/bin/env bash
# dhx-compact-summary-instructions.sh — a standing instruction to the compaction summariser, plus
# the sentinel that proves it still arrives.
# Patterns: HP-022, HP-023, HP-067
#
# WHY. The 2026-09-25 compaction-fidelity study (cross-repo
# docs/research/2026-09-25-compaction-fidelity-corpus-study.md) found a rare summary that cites the
# `<analysis>` block CC deletes before the summary is used. Telling the summariser not to is
# prevention by obedience. A PreCompact hook's plain stdout is appended to the summariser prompt as
# "Additional Instructions: <stdout>" (HP-067 — UNDOCUMENTED, observed on 2.1.282), so the lines
# here reach the summariser on every compaction, manual and auto, at zero per-turn context cost.
# Ordinary subagent compactions receive them too (3/3 observed 2026-09-25); only delegated-
# observation subagents drop them (bundle `Uo`, HP-067). Decision: D1 of that study, operator-ruled
# 2026-09-25 (docs/decisions.md 2026-09-25 rows).
# 2026-10-09: the "keep exact commands, flags, paths, schemas and config values verbatim" line was
# removed (pre-registered retention rerun, Δ −0.0125 → remove band) and the sentinel bumped to v2 —
# see study D1 and docs/decisions.md 2026-10-09.
# 2026-12-11: the "never refer to the analysis block" line was removed and the sentinel bumped to v3.
# CC 2.1.341 fixed anthropics/claude-code#97284: its compaction prompt asks for "a <summary> block"
# only and no longer has the model draft an <analysis> block (live request capture, operator
# ruling — docs/decisions.md 2026-12-11). `pre` now asks for the sentinel alone, which keeps this
# undocumented channel measured for the next instruction that needs it.
#
# MODES (one file so the sentinel is spelled once — INVARIANT: `pre` asks for exactly the
# SENTINEL that `post` looks for; probe-compact-summary-instructions.sh asserts both):
#   pre    PreCompact.  Prints the instruction. stdout IS the deliverable.
#   post   PostCompact. Reads `compact_summary` from stdin (PostCompact carries the finished
#          summary; SessionStart:compact fires BEFORE the summary row is written, HP-067) and
#          appends {ts,trigger,sentinel,has_summary,optout,session_id,transcript_path,agent_id,
#          keys} to the log. Silent. `optout` is true when an opt-out below silenced `pre` — the
#          row is still written (the live observer's negative leg asserts that miss), but it is
#          an uninstructed compaction, not a delivery failure. The identity fields are CONTEXT,
#          not a join key: subagent hook payloads carry the PARENT's session_id/transcript_path
#          (HP-003 isolation table). Through CC 2.1.322 a subagent row carried no agent_id
#          (measured 2026-09-26, 2.1.283), so only a transcript join told it from a main row.
#          From 2.1.323 a subagent compaction's PreCompact, PostCompact and SessionStart:compact
#          payloads carry agent_id and agent_type (measured 2026-11-13, HP-067); session_id and
#          transcript_path are still the parent's. `keys` records which build wrote a row.
#   check  session-start.sh dispatcher child. If the last CHECK_N records NOT marked optout all
#          lack the sentinel, prints ONE warning line (session context), once per newest failing
#          record. Opted-out rows are skipped: they cannot say whether the ENABLED instruction
#          still arrives, and seven of them in a row fired a false warning on 2026-09-25. Five
#          in a row, not one: delegated-observation subagents drop the instruction, and through
#          2.1.322 their payloads carried no agent identity (anthropics/claude-code#91910; whether
#          a delegated-observation subagent's does from 2.1.323 is unmeasured), so a single miss is
#          noise.
#   classify  NOT registered — run by hand or by the retention rerun. Prints every log row with
#          class main | subagent | unknown | ambiguous: a row with a non-empty agent_id (2.1.323+)
#          is subagent outright; every other row is looked up in the transcripts afterwards (see
#          the arm for why not at fire time). The lookup window misses a boundary written more
#          than 15 s before post (a slow summary: 20-91 s seen on subagent rows, 2026-11-13), and
#          that row reads unknown, never a wrong class. Projects root: $DHX_COMPACT_PROJECTS_DIR,
#          else $CLAUDE_CONFIG_DIR/projects.
#
# EXIT: 0 on every path. An exit 2 from a PreCompact hook BLOCKS the compaction (HP-067), so the
# registration also wraps it `2>/dev/null || true`; a failure here must only ever cost the
# instruction, never the compaction.
#
# Opt-outs — `pre` prints nothing when either is set, so a measurement's compactions are not perturbed
# by text it did not declare; `post` tags the row optout:true and `check` skips it:
#   QW_CELL=1                a measured quota cell (qw-call.sh).
#   DHX_COMPACT_INSTR_OFF=1  anything that studies UNINSTRUCTED summaries — a compaction-fidelity
#                            baseline, the live observer's negative leg.
#
# State: ${DHX_COMPACT_INSTR_STATE_DIR:-~/.cache/dhx/compact-instructions}/{log.jsonl,warned}.
# Machine-wide on purpose: every CCS lane loads the same plugin, so a lane-local view would only
# delay the signal. Trimmed to the last 200 records once it passes 400.

set -uo pipefail

SENTINEL='[dhx:precompact-v3]'  # v2 (2026-10-09..12-11) also forbade citing the analysis block; v1 also asked for verbatim specifics
CHECK_N=5
STATE_DIR="${DHX_COMPACT_INSTR_STATE_DIR:-$HOME/.cache/dhx/compact-instructions}"
LOG="$STATE_DIR/log.jsonl"
WARNED="$STATE_DIR/warned"

mode="${1:-}"

case "$mode" in
  pre)
    cat >/dev/null 2>&1 || true
    [ "${QW_CELL:-}" = "1" ] && exit 0
    [ "${DHX_COMPACT_INSTR_OFF:-}" = "1" ] && exit 0
    printf '%s\n' "End the summary with the line ${SENTINEL} on its own."
    ;;
  post)
    input=$(cat 2>/dev/null) || input=""
    command -v jq >/dev/null 2>&1 || exit 0
    mkdir -p "$STATE_DIR" 2>/dev/null || exit 0
    optout=false
    { [ "${QW_CELL:-}" = "1" ] || [ "${DHX_COMPACT_INSTR_OFF:-}" = "1" ]; } && optout=true
    rec=$(printf '%s' "$input" | jq -c --arg s "$SENTINEL" --argjson ts "$(date +%s)" --argjson optout "$optout" '
      {ts:$ts, trigger:(.trigger // "unknown"),
       sentinel:((.compact_summary // "") | type == "string" and contains($s)),
       has_summary:((.compact_summary // "") | type == "string" and length > 0),
       optout:$optout,
       session_id:(.session_id // null), transcript_path:(.transcript_path // null),
       agent_id:(.agent_id // null), keys:(if type == "object" then keys else [] end)}' 2>/dev/null) || exit 0
    [ -n "$rec" ] || exit 0
    printf '%s\n' "$rec" >> "$LOG" 2>/dev/null || exit 0
    lines=$(wc -l < "$LOG" 2>/dev/null || echo 0)
    if [ "${lines:-0}" -gt 400 ]; then
      tmp="$LOG.tmp.$$"
      tail -n 200 "$LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$LOG" 2>/dev/null || rm -f "$tmp" 2>/dev/null
    fi
    ;;
  check)
    command -v jq >/dev/null 2>&1 || exit 0
    [ -r "$LOG" ] || exit 0
    # Opted-out rows are uninstructed by design, not evidence about delivery. `fromjson?` per line
    # so one torn row drops only itself, never the rows after it.
    last=$(jq -R -c 'fromjson? | select(.optout != true)' "$LOG" 2>/dev/null | tail -n "$CHECK_N") || exit 0
    n=$(printf '%s\n' "$last" | jq -s 'length' 2>/dev/null) || exit 0
    [ "${n:-0}" -ge "$CHECK_N" ] || exit 0
    hits=$(printf '%s\n' "$last" | jq -s 'map(select(.sentinel == true)) | length' 2>/dev/null) || exit 0
    [ "$hits" = "0" ] || exit 0
    newest=$(printf '%s\n' "$last" | tail -n 1 | jq -r '.ts' 2>/dev/null) || exit 0
    [ "$(cat "$WARNED" 2>/dev/null)" = "$newest" ] && exit 0
    printf '⚠ compaction summaries: the last %s lack %s — PreCompact stdout may no longer reach the summariser (CC upgrade?). Re-verify with: bash /home/dhx/repos/hooks/.inactive/probe-precompact-stdout-instructions.sh (hooks HP-067)\n' "$CHECK_N" "$SENTINEL"
    printf '%s' "$newest" > "$WARNED" 2>/dev/null || true
    ;;
  classify)
    # Read side only — never registered, never on the compaction path. Prints each log row with
    # `class` added: main | subagent | unknown | ambiguous, from the transcript's own
    # compact_boundary row (`isSidechain`). Not done in `post`: in 3 of 14 live rows the boundary
    # row is timestamped AFTER post ran, so a fire-time lookup races the write. Window [ts-15, ts+3]:
    # post's `ts` is truncated to the second and ran 0.2-5.2 s after the boundary when it followed it.
    # Rows with transcript_path search that session's transcript + its subagents/; older rows fall
    # back to every transcript under the projects root touched since ts-60 (slower, still bounded).
    command -v jq >/dev/null 2>&1 || exit 0
    [ -r "$LOG" ] || exit 0
    PROJ="${DHX_COMPACT_PROJECTS_DIR:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects}"
    jq -R -c 'fromjson? | select(type == "object" and (.ts | type) == "number")' "$LOG" 2>/dev/null |
    while IFS= read -r row; do
      ts=$(printf '%s' "$row" | jq -r '.ts' 2>/dev/null) || continue
      # CC 2.1.323+ names the compacting subagent in the payload: a non-empty agent_id is a subagent
      # row, no join. Not agent_type: a main thread launched as an agent carries that alone. Rows
      # without one (older builds, every main row) take the transcript join below.
      aid=$(printf '%s' "$row" | jq -r 'if (.agent_id | type) == "string" then .agent_id else "" end' 2>/dev/null) || aid=""
      if [ -n "$aid" ]; then
        printf '%s' "$row" | jq -c '. + {class: "subagent"}' 2>/dev/null
        continue
      fi
      tp=$(printf '%s' "$row" | jq -r '.transcript_path // ""' 2>/dev/null) || tp=""
      files=()
      if [ -n "$tp" ]; then
        # $tp names the LAUNCH-time project dir. EnterWorktree / ExitWorktree move a transcript and
        # its subagents/ to the new cwd's project dir, leaving $tp absent or a one-row
        # bridge-session stub (e8b77140 read unknown; 27 names sit in two dirs, measured
        # 2026-09-26). So search every same-named copy under the projects root as well.
        for c in "$tp" "$PROJ"/*/"$(basename -- "$tp")"; do
          files+=("$c" "${c%.jsonl}"/subagents/*.jsonl)
        done
      else
        mapfile -d '' files < <(find -H "$PROJ" -name '*.jsonl' -newermt "@$((ts - 60))" -print0 2>/dev/null)
      fi
      # Each file once (by realpath: $tp is usually one of the same-named copies), then each
      # boundary once by uuid. A row WITHOUT a uuid is never merged: two distinct uuid-less
      # boundaries can share a second and a side, and must stay ambiguous.
      sides=$(for f in "${files[@]}"; do [ -r "$f" ] && readlink -f -- "$f"; done | sort -u |
        while IFS= read -r f; do grep -hF '"compact_boundary"' -- "$f" 2>/dev/null; done |
        jq -R -r --argjson lo "$((ts - 15))" --argjson hi "$((ts + 3))" '
          fromjson? | select(type == "object" and (.timestamp | type) == "string") | . as $r
          | ($r.timestamp | sub("\\.[0-9]+"; "") | fromdateiso8601) as $t
          | select($t >= $lo and $t <= $hi)
          | [($r.uuid // "line:\(input_line_number)"), ($r.isSidechain // false)] | @tsv' 2>/dev/null |
        sort -u | cut -f2)
      n=$(printf '%s' "$sides" | grep -c . 2>/dev/null)
      case "${n:-0}" in
        0) class=unknown ;;
        1) [ "$sides" = "true" ] && class=subagent || class=main ;;
        *) class=ambiguous ;;
      esac
      printf '%s' "$row" | jq -c --arg c "$class" '. + {class: $c}' 2>/dev/null
    done
    ;;
  *) : ;;
esac
exit 0
