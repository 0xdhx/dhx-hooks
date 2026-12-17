#!/usr/bin/env bash
# dhx-watch-digest.sh — the watch board (cross-repo REQ-CROSS-06; read model since cross-repo phase
# 45.1, plan 14). NOT a SessionStart child since 2026-11-21 (design note F2,
# docs/research/2026-11-21-sessionstart-content-and-channels-design-note.md): no session start runs it.
# Patterns: HP-009, HP-015, HP-068
#
#   dhx-watch-digest.sh           text: the board rendered as lines (cross-repo's watch probes read it)
#   dhx-watch-digest.sh --json    one `dhx-watch-banner/1` document; a pure state query (D-06), read by
#                                 opsband on every refresh
#
# ONE DERIVATION (cross-repo 45.1 D-06). Every state row comes from ONE jq program ($DERIVE below)
# over watchlist.json, signals-view.json, signals-heartbeat.json and the health cache. `--json`
# prints its document and exits: it reads no stdin and writes no file (opsband runs it on every
# refresh, 45.1-16). Text mode renders that same document ($RENDER). Nothing below derives a state
# row a second time. Neither mode reads or writes watch history: the history delta left with F1
# (2026-11-21) — the hub router is the outbox's reader of record and opsband toasts recent events from
# its own read (cross-repo dhx-watch-history.cjs `recent`) — and history-cursor.json is retired.
#
#   { schema: "dhx-watch-banner/1",
#     view:   { status },        ok | stale | missing | unparseable | invalid | degraded, or a run fault
#                                (write-failed | run-id-mismatch | drift) on an ok/stale view
#     rows:   [ { block: "action"|"pr", id, url, tag, labels[≤3], subject_key, origin_report,
#                 polled (ISO, UTC) | null, overdue, action } ],
#     health: { refresh_stale: {state, at} | null, timer_stale: {fire_at, threshold_hours} | null,
#               polls_degraded, failing_items[], drift_count, audit_pending },
#     (refresh_stale, 2026-12-05: non-null when the health cache's last refresh was not ok — the
#     refresh wrapper kept the previous verdict. timer_stale, polls_degraded and failing_items are
#     then withheld, so without it a timed-out cache read exactly like a healthy one.)
#     board:  { status, generated_at (ISO, UTC, seconds) | null, revise: [row], activity: [row + {event}] } }
#
# RECORDS ELSEWHERE (2026-12-17, cross-repo docs/provisioning/2026-12-16-dhx-x870e-services-split.md § What has to
# be built, item 5). When the health cache carries `records_elsewhere` (cross-repo dhx-watch-health.cjs writes it,
# absent while this machine owns the records; it reads the mark, this script never does), the watch files here are
# a frozen copy, so nothing is derived from them: `--json` prints { schema, view: {status: "elsewhere"}, rows: [],
# board: {status: "elsewhere", …, revise: [], activity: []}, health: (no faults, zero counts), records_elsewhere:
# {reason, owner, alias, host, text} } and text mode prints `text` alone. `text` is the producer's line with
# control characters blanked and cut at 300, or a stock line naming the owner when it is missing. Any non-null
# value counts, so a malformed field still hides the frozen rows. Absent: every byte below is unchanged.
# Pins: tests/probes/probe-watch-health-render.js (f).
#
# THE BOARD KEY (2026-11-24, cross-repo shape A; steer-point rulings F1/F2 of
# reports/2026-11-24-presteer-opsband-revise-count-evidence/). Read from the board snapshot the cross-repo
# status driver publishes after every poll (watch/status-board.json, schema `dhx-watch-board-snapshot/1`,
# contract cross-repo watch/README.md § "The board snapshot"), never re-derived: rank, court and event are
# the board's. `status`: ok | stale (generated_at older than the snapshot's stale_after_s) | partial (the
# board reported a partial fetch or a truncated authored-PR search) | missing | unparseable | invalid |
# unjoined (the watchlist could not be read, so no snooze could be honoured);
# rows are kept on stale and partial, so a reader marks them, and are [] otherwise. A row is
# {url, ref, title, watch_id, rank, verdict, next_action}. `revise`: our own PRs at ranks 0-2 (CI red,
# changes requested, conflicting), the set /dhx:upstream revise reads. `activity`: rank-3 ball-ours rows
# carrying an actionable event, ours or watched, less any whose watch_id is an `action` row here and any
# revise URL. Both drop rows the watchlist has snoozed or not active, joined on the board's `watch_id` (the
# board itself never reads snooze). The `rows` block never reads the board: `N action` stays the poller's
# (operator ruling F1, 2026-11-24). Text mode does not render it.
#
# READY ROWS READ THE VIEW (D-01, D-10, D-14, D-55; contract cross-repo
# docs/notifications/dhx-signals-view-1.md § Reader rules). Membership is the stamped `pr_ready` when
# the key holds a verdict (true / false / null — null is a verdict, never "absent"), else the old
# inline predicate (pr_eligible and no open closing PR). Each ready row's `action` is the view's
# `next_action` for its stamped `subject_key`, plus `view_status`; every fault — no stamp, a view that
# is missing, unreadable, unparseable, the wrong type or major, invalid, degraded, or proven not the
# last run's by the heartbeat (Reader rule 7), a row the view does not list, a malformed action, an
# enum outside the contract, a `none` on a ready row — is the fallback `hold state unknown —
# /dhx:schedule health` with `command: null`. A held or unknown row NEVER carries `/dhx:upstream pr`
# (OUT-02), and no ready row is ever hidden. The files reach jq through `--rawfile x <(cat -- file)`
# and a guarded `fromjson`, never a slurp-file read: an unreadable or malformed file is an empty
# string or a null, so the program always runs and falls back (D-55). Only `[ -e ]` is tested, to tell
# `missing` from `unparseable`.
#
# THE TWO BLOCKS (operator ruling F1, 45.1-14 session, 2026-10-22). Action required = active,
# unsnoozed, not closed/merged upstream, awaiting_us, and NOT a ready row whose action is
# `upstream_pr`. So an unheld ready row leaves Action required (its ask IS the PR), while a held, act
# or hold-unknown ready row awaiting our reply shows in BOTH blocks: holding suppresses only the PR
# invitation, never the reply signal (brief 1 AC3). An item is never in neither block when it is
# awaiting_us. Action rows carry `action: null` so no reader can attach a PR button to them.
#
# ─── Emitted-line contract (CROSS-BOUNDARY — read before changing ANY output line) ───
# INVARIANT (cross-repo, producer<->consumer): this stdout is read by literal match in ANOTHER repo:
#   ~/repos/cross-repo/scripts/watch/tests/probe-dhx-watch-digest.sh, probe-dhx-watch-e2e.sh,
#   probe-dhx-watch-check.sh (reads --json health.drift_count)
# and opsband's band reads `--json` (`watchRowsFromBanner`, schema `dhx-watch-banner/1`, every row field
# and the action's `command`/`text`/`caveat`; hooks 54889e06, cross-repo 45.1-16; `boardFromBanner`, the
# `board` key, since 2026-11-24). Opsband no longer
# reads the text (its inbox and history strips retired with F2, 2026-11-21). There is NO automated sync
# across either boundary; change an emitted line or a `--json` field and update those readers in the
# SAME change.
# Hooks-side pins: tests/probes/probe-watch-action-render.js (rows, forms, --json, the board key (21)),
# probe-watch-health-render.js (health lines), probe-watch-digest-scan.sh (no history, no cursor, the
# stdin envelope).
# Emitted lines, in D-11 order (lead token · trigger):
#   [!] watch health stale · …         refresh_stale          (health cache; last refresh not ok)
#   [!] watch checker stale · …        timer_stale verdict    (health cache)
#   [!] watch polls degraded · …       polls_degraded verdict (health cache)
#   ⚠ N watch item(s) failing: …       failing_items verdict  (health cache)
#   [!] watch audit pending · N …      watchlist audit_pending non-empty (D-47)
#   ⚠ Action required (N): …           awaiting_us inbox
#   ✔ Ready for your PR (N): …         ready inbox; `›` line is one of the six D-10 forms:
#       › /dhx:upstream pr <url> · /dhx:watch snooze <id> 8h[ · <third-party caveat>]
#       › waiting on <condition> → <handles> · /dhx:watch snooze <id> 8h
#       › snoozed until <when> → <handles> · …     › waiting (source unavailable) → <handles> · …
#       › /dhx:schedule act <handle> · …           › hold state unknown — /dhx:schedule health · …
#     a stale view adds ` · (stale)` after the form, before the snooze suffix (the parser's PR command
#     stops at the first ` · `, so the marker never joins the command)
#       ↳ from reports/<file>.md        origin_report context sub-line on both inbox rows, above `›`
#   ⚠ N item(s) closed upstream …      upstream-closed drift
#   [!] watch rows unavailable · …     the derivation itself failed (health lines still print)
#
# Poll stamps are ABSOLUTE (`· polled YYYY-MM-DD HH:MM CDT`, America/Chicago fixed here — STAMP_ZONE),
# never `N ago`: this stdout is prompt bytes (HP-068, DEC-4), pinned byte-identical a minute apart.
#
# Suppression: DHX_SKIP_WATCH_DIGEST=1
# Source-of-truth: ~/repos/hooks/dhx/dhx-watch-digest.sh
# Delivered as:    ~/.claude/hooks/dhx-watch-digest.sh (-> ~/.local/share/dhx-guards/current/dhx/)

set -uo pipefail   # NOT -e: every fault below degrades to a line, never an aborted banner

if [ "${DHX_SKIP_WATCH_DIGEST:-0}" = "1" ]; then
  exit 0
fi

MODE=text
[ "${1:-}" = "--json" ] && MODE=json

# Stdin envelope (HP-015): text mode drains a piped stdin so a writer never SIGPIPEs; the board reads
# no field of it. `--json` never reads stdin: a caller holding an open pipe or a terminal on it would
# block the query. Text mode skips the drain on a terminal for the same reason.
if [ "$MODE" = text ] && [ ! -t 0 ]; then
  cat >/dev/null 2>&1 || true
fi

WATCH_DIR="${DHX_WATCH_DIR:-$HOME/repos/cross-repo/watch}"
WATCHLIST="$WATCH_DIR/watchlist.json"
VIEW="$WATCH_DIR/signals-view.json"
HEARTBEAT="$WATCH_DIR/signals-heartbeat.json"
# The board snapshot (cross-repo `dhx-watch-status.cjs status --mine --publish`, written after every
# poll; contract cross-repo watch/README.md § "The board snapshot"). Read for the `board` key only.
BOARD="${DHX_WATCH_BOARD:-$WATCH_DIR/status-board.json}"
# Health cache (cross-repo D-08 producer scripts/watch/dhx-watch-health.cjs, recomputed every
# SessionStart through scripts/watch-health-refresh.sh, its single publisher): read, never recomputed (D-06). Shown only while computed_at is under
# 1 h old and its last refresh is ok (a timed-out or failed refresh keeps the old verdict with refresh != "ok", 2026-11-21) — the
# renderer's own freshness window, distinct from the cache's internal timer_stale verdict.
HEALTH_CACHE="${DHX_WATCH_HEALTH_CACHE:-$HOME/.cache/dhx/dhx-watch-health.json}"

# ─── The derivation ──────────────────────────────────────────────────────────────────────────────
# Fractional seconds are stripped before every fromdateiso8601: the producers stamp ms-precision
# ISO, and jq 1.7 throws on it — an unstripped snooze gate never hides, an unstripped stale_after
# reads as never stale. Each row is built inside `try`, so one malformed row falls back (a ready row)
# or renders bare (an action row) instead of emptying the whole banner.
# The snooze test is DEFENSIVE (D-13): null / missing / expired / malformed snooze_until RENDERS;
# only a future instant or the literal "perma" hides. WR-04: `status == "active"` is required, since
# action_state is not re-cleared on a status change. Gap 7: closed/merged upstream never demands action.
DERIVE='
def obj: type == "object";
def iso_ts: (if type == "string" then (sub("\\.[0-9]+"; "") | fromdateiso8601)? else null end) // null;
def strs: if type == "array" then map(select(type == "string")) else [] end;
def str: if type == "string" then . else null end;
def snoozed: .snooze_until != null
  and (.snooze_until == "perma"
       or (((.snooze_until | sub("\\.[0-9]+";"") | fromdateiso8601)? // 0) >= now));
def live: .status == "active" and .last_seen_state != "closed" and .last_seen_state != "merged"
  and (snoozed | not);
def pr_ready:
  if has("pr_ready") and (.pr_ready == true or .pr_ready == false or .pr_ready == null)
  then .pr_ready == true
  else .pr_eligible == true and .last_seen_open_closing_pr != true end;
def primary_tag: (if (.tags | type) == "array" then .tags elif (.tag | type) == "string" and .tag != "" then [.tag] else [] end)
  | map(select(type == "string") | gsub("^\\s+|\\s+$"; "") | ascii_downcase | select(. != "")) | .[0] // "untagged";
def fallback($vs): {kind: null, state: null, condition: null, handles: [], act_handle: null, command: null,
  reason: null, caveat: null, text: "hold state unknown — /dhx:schedule health", view_status: $vs};
def clean: gsub("[[:cntrl:]]"; " ") | gsub("^ +| +$"; "");
def cstr: str | if . == null then null else clean end;
def away_doc($r):
  (if ($r | obj) then $r else {} end) as $o
  | ($o.owner | cstr) as $owner
  | ((($o.text | str) // "") | clean | .[0:300]) as $t
  | { schema: "dhx-watch-banner/1",
      view: { status: "elsewhere" },
      rows: [],
      board: { status: "elsewhere", generated_at: null, revise: [], activity: [] },
      health: { refresh_stale: null, timer_stale: null, polls_degraded: false, failing_items: [],
                drift_count: 0, audit_pending: 0 },
      records_elsewhere: { reason: ($o.reason | cstr), owner: $owner, alias: ($o.alias | cstr), host: ($o.host | cstr),
        text: (if $t != "" then $t
               elif $owner != null and $owner != "" then "records live on \($owner); this copy may lag and takes no writes"
               else "records live on another machine; this copy may lag and takes no writes" end) } };

($hcraw | try fromjson catch null) as $hc0
| (if ($hc0 | obj) and ($hc0.schema_version == 1 or $hc0.schema_version == "1") and $hc0.records_elsewhere != null
   then $hc0.records_elsewhere else null end) as $away
| if $away != null then away_doc($away) else

($wlraw | try fromjson catch null) as $wl
| (if ($wl | obj) and ($wl.items | type) == "array" then [$wl.items[] | select(obj)] else [] end) as $items
| ($viewraw | try fromjson catch null) as $v
| ($hbraw | try fromjson catch null) as $hb
| (if $viewfile != "present" then "missing"
   elif $v == null then "unparseable"
   elif ($v | obj | not) or $v.schema != "dhx-signals-view/1" then "invalid"
   elif ($v.run_id | type) != "string" or ($v.generated_at | iso_ts) == null
        or ($v.stale_after | iso_ts) == null or ($v.degraded | type) != "boolean"
        or ($v.by_subject | obj | not) then "invalid"
   elif $v.degraded then "degraded"
   elif now > ($v.stale_after | iso_ts) then "stale"
   else "ok" end) as $vstatus
| (if ($hb | obj) then
     (if ($hb.run_id | type) == "string" and $hb.run_id != "" then $hb.run_id else null end) as $hbrun
     | [ (if ($hb.view | obj) and $hb.view.status == "write-failed" then "write-failed" else empty end),
         (if ($hb.view | obj) and $hbrun != null and ($hb.view.run_id | type) == "string"
             and $hb.view.run_id != $hbrun then "run-id-mismatch" else empty end),
         (if ($v | obj) and $hbrun != null and $v.run_id != $hbrun then "drift" else empty end) ]
   else [] end) as $faults
| def view_action:
    if (.subject_key | type) != "string" or .subject_key == "" then fallback("no-subject-key")
    elif $vstatus != "ok" and $vstatus != "stale" then fallback($vstatus)
    elif ($faults | length) > 0 then fallback($faults[0])
    else .subject_key as $k
    | if ($v.by_subject | has($k) | not) then
      fallback(if $v.watch != "loaded" then "watch-unavailable" else "row-missing" end)
    else $v.by_subject[$k] as $e
      | if ($e | obj | not) then fallback("row-invalid")
        else $e.next_action as $a
        | if ($a | obj | not) or ($a.kind | type) != "string" or ($a.text | type) != "string"
          then fallback("row-invalid")
          elif ($a.kind | IN("upstream_pr", "held", "act", "none") | not)
               or (($a.state == null or ($a.state | IN("waiting", "snoozed", "unavailable", "outstanding"))) | not)
          then fallback("row-unknown-enum")
          elif $a.kind == "none" then fallback("row-none")
          else {kind: $a.kind, state: $a.state, condition: ($a.condition | str), handles: ($a.handles | strs),
                act_handle: ($a.act_handle | str),
                command: (if $a.kind == "held" then null else ($a.command | str) end),
                reason: ($a.reason | str), caveat: ($a.caveat | str),
                text: (if $vstatus == "stale" then $a.text + " (stale)" else $a.text end),
                view_status: $vstatus}
          end
        end
    end
    end;
  def base($block):
    { block: $block, id: (.id | str), url: (.url | str), tag: primary_tag,
      labels: ((.last_seen_labels // []) | strs | .[0:3]),
      subject_key: (.subject_key | str),
      origin_report: ((.origin_report.path? // null) as $o | if ($o | type) == "string" and $o != "" then $o else null end),
      polled: ((.last_checked_at | iso_ts) as $p | if $p == null then null else ($p | todate) end),
      overdue: ((.last_checked_at | iso_ts) as $p
        | if $p == null then false
          else ((if (.cadence_hours | type) == "number" and .cadence_hours >= 1 then (.cadence_hours | floor) else 24 end) as $cad
                | (now - $p) > (($cad + 2) * 3600)) end) };
  def bare($block): {block: $block, id: (.id | str), url: (.url | str), tag: "untagged", labels: [],
    subject_key: (.subject_key | str), origin_report: null, polled: null, overdue: false};
  ( [ $items[] | select(live and .action_state == "awaiting_us"
                         and ((pr_ready | not) or (view_action.kind != "upstream_pr")))
       | (try base("action") catch bare("action")) + {action: null} ] ) as $actrows
  | def board_row: { url: (.url | str), ref: (.ref | str), title: (.title | str), watch_id: (.watch_id | str),
      rank: .urgency_rank, verdict: (.verdict | str), next_action: (.next_action | str) };
  def board_doc($st; $g; $rv; $av): { status: $st, generated_at: $g, revise: $rv, activity: $av };
  { schema: "dhx-watch-banner/1",
    view: { status: (if ($vstatus == "ok" or $vstatus == "stale") and ($faults | length) > 0 then $faults[0] else $vstatus end) },
    rows: ( $actrows
          + [ $items[] | select(live and pr_ready)
              | (try (base("pr") + {action: view_action}) catch (bare("pr") + {action: fallback("row-invalid")})) ] ),
    board: (try (
      ($bdraw | try fromjson catch null) as $b
      | if $boardfile != "present" then board_doc("missing"; null; []; [])
        elif $b == null then board_doc("unparseable"; null; []; [])
        elif ($b | obj | not) or ($b.snapshot | obj | not) or ($b.snapshot.schema | str) != "dhx-watch-board-snapshot/1"
             or ($b.rows | type) != "array" or ($b.generated_at | iso_ts) == null then board_doc("invalid"; null; []; [])
        elif ($wl | obj | not) or ($wl.items | type) != "array" then board_doc("unjoined"; null; []; [])
        else ($b.generated_at | iso_ts) as $g
          | (if ($b.snapshot.stale_after_s | type) == "number" and $b.snapshot.stale_after_s > 0 then $b.snapshot.stale_after_s else 7200 end) as $sa
          | (if (now - $g) > $sa then "stale"
             elif $b.partial == true or (($b.bounds | obj) and $b.bounds.authored_truncated == true) then "partial"
             else "ok" end) as $st
          | ([ $items[] | select((.id | type) == "string") | {key: .id, value: .} ] | from_entries) as $byid
          | ([ $actrows[] | .id | select(type == "string") ]) as $actids
          | def quiet: (.watch_id | str) as $w
              | ($byid[$w // ""] // null) as $it | $w != null and $it != null and ($it.status != "active" or ($it | snoozed));
            ([ $b.rows[] | select(obj and .kind == "pr" and .authored == true and (.urgency_rank | type) == "number"
                                  and .urgency_rank >= 0 and .urgency_rank <= 2 and (.url | str) != null)
               | select(quiet | not) | board_row ]) as $rv
          | ([ $rv[] | .url ]) as $rvurls
          | ([ $b.rows[] | select(obj and .kind != "error" and .court == "ball_ours" and .urgency_rank == 3
                                  and (.actionable_event | str) != null and (.url | str) != null
                                  and (.authored == true or (.watch_id | str) != null))
               | select(quiet | not)
               | select(((.watch_id | str) as $w | $w != null and ($actids | index($w)) != null) | not)
               | select(.url as $u | ($rvurls | index($u)) == null)
               | board_row + {event: (.actionable_event | str)} ]) as $av
          | board_doc($st; ($g | todate); $rv; $av)
        end) catch board_doc("invalid"; null; []; [])),
    health: ( ($hcraw | try fromjson catch null) as $hc
      | (if ($hc | obj) and ($hc.schema_version == 1 or $hc.schema_version == "1")
         then ($hc.computed_at | iso_ts) else null end) as $hct
      | ($hct != null and (now - $hct) >= 0 and (now - $hct) < 3600
         and (($hc.refresh // "ok") == "ok")) as $fresh
      | { refresh_stale: (if ($hc | obj) and ($hc.schema_version == 1 or $hc.schema_version == "1")
                             and ($hc.refresh | str) != null and $hc.refresh != "ok"
                          then {state: $hc.refresh, at: ($hc.refresh_at | str)} else null end),
          timer_stale: (if $fresh and $hc.timer_stale == true
                        then {fire_at: ($hc.timer_fire_at // "never"), threshold_hours: ($hc.timer_stale_threshold_hours // "?")}
                        else null end),
          polls_degraded: ($fresh and $hc.polls_degraded == true),
          failing_items: (if $fresh and ($hc.failing_items | type) == "array" then [$hc.failing_items[] | select(obj)] else [] end),
          drift_count: ([ $items[] | select(.status == "active" and (.last_seen_state == "closed" or .last_seen_state == "merged")) ] | length),
          audit_pending: (if ($wl | obj) and ($wl.audit_pending | type) == "array" then ($wl.audit_pending | length) else 0 end) } ) }
end
'

# derive <rows|health-only> — prints the document; non-zero when jq itself failed. health-only feeds
# no watchlist, view or heartbeat, so a fault in those files cannot reach it: it is the fallback
# that keeps the health lines alive when the full derivation fails.
derive() {
  local wl=$WATCHLIST view=$VIEW hb=$HEARTBEAT viewfile=absent bd=$BOARD boardfile=absent
  if [ "$1" = health-only ]; then wl=/dev/null; view=/dev/null; hb=/dev/null; bd=/dev/null; fi
  [ -e "$view" ] && viewfile=present
  [ -e "$bd" ] && boardfile=present
  [ "$1" = health-only ] && viewfile=absent && boardfile=absent
  jq -nc "$DERIVE" \
    --rawfile wlraw <(cat -- "$wl" 2>/dev/null) \
    --rawfile viewraw <(cat -- "$view" 2>/dev/null) \
    --arg viewfile "$viewfile" \
    --rawfile hbraw <(cat -- "$hb" 2>/dev/null) \
    --rawfile hcraw <(cat -- "$HEALTH_CACHE" 2>/dev/null) \
    --rawfile bdraw <(cat -- "$bd" 2>/dev/null) \
    --arg boardfile "$boardfile" 2>/dev/null
}

ROWS_FAULT=0
DOC=$(derive rows) && [ -n "$DOC" ] || DOC=""
if [ -z "$DOC" ]; then
  ROWS_FAULT=1
  DOC=$(derive health-only) && [ -n "$DOC" ] || DOC=""
fi

if [ "$MODE" = json ]; then
  # A failed derivation is no document: the reader keeps its last good rows (45.1-16, D-53).
  if [ "$ROWS_FAULT" = 1 ]; then
    echo "dhx-watch-digest: the banner derivation failed; no document" >&2
    exit 1
  fi
  printf '%s\n' "$DOC"
  exit 0
fi

# ─── Text: render the document ───────────────────────────────────────────────────────────────────
# Poll stamps: `YYYY-MM-DD HH:MM <abbrev>` in America/Chicago, the operator's zone, hard-coded here as
# dhx-duplicate-launch.sh's `_stamp` hard-codes it, so every session renders the same bytes whatever
# the caller's TZ (HP-068). ONE `TZ=$STAMP_ZONE date -f -` call formats every row's instant, paired
# with its epoch BY POSITION (a line-count mismatch discards the whole map, so a stamp can fall back
# to `UTC` but never shift onto another row). jq 1.7's strflocaltime("%Z") mislabels DST, hence date.
# If the operator moves: STAMP_ZONE here, `_stamp` in dhx-duplicate-launch.sh, and the schedule
# store's config.timezone. probe-watch-action-render.js (12) pins the stamps.
STAMP_ZONE="America/Chicago"
STAMP_EPOCHS=""
STAMP_LINES=""
if [ -n "$DOC" ]; then
  STAMP_EPOCHS=$(printf '%s' "$DOC" | jq -r '.rows[] | (.polled // empty) | fromdateiso8601 | "@\(.)"' 2>/dev/null)
  if [ -n "$STAMP_EPOCHS" ]; then
    STAMP_LINES=$(printf '%s\n' "$STAMP_EPOCHS" | TZ="$STAMP_ZONE" date -f - '+%Y-%m-%d %H:%M %Z' 2>/dev/null)
  fi
fi

# The ready row's `›` line: the action text, a stale marker moved out of it into its own ` · `
# segment, the snooze shortcut (the row id's only copy, and the deployed parser's row key), then the
# third-party caveat last, so no third-party text sits before the id.
RENDER='
if .records_elsewhere != null then .records_elsewhere.text else
($stamp_epochs | split("\n") | map(select(length > 0) | ltrimstr("@"))) as $se
| ($stamp_lines | split("\n") | map(select(length > 0))) as $sl
| (if ($se | length) == ($sl | length) then [range(0; $se | length) | {($se[.]): $sl[.]}] | add // {} else {} end) as $stamps
| def rowhead:
    "    " + .tag
    + ((.labels | join(", ")) as $l | if $l == "" then "" else " · " + $l end)
    + " · " + (.url // "")
    + (if .polled == null then ""
       else (.polled | fromdateiso8601) as $p
         | " · polled " + ($stamps[$p | tostring] // ($p | strftime("%Y-%m-%d %H:%M UTC")))
           + (if .overdue then " (overdue)" else "" end) end)
    + (if .origin_report == null then "" else "\n      ↳ from " + .origin_report end);
  def id: (.id // "?");
  def pr_line:
    .action as $a
    | (if $a.view_status == "stale" and ($a.text | endswith(" (stale)"))
       then ($a.text | .[0:length - 8]) + " · (stale)" else $a.text end)
      + " · /dhx:watch snooze " + id + " 8h"
      + (if ($a.caveat | type) == "string" and $a.caveat != "" then " · " + $a.caveat else "" end);
  .health as $h
  | ([.rows[] | select(.block == "action")]) as $act
  | ([.rows[] | select(.block == "pr")]) as $pr
  | (if $h.refresh_stale != null then
       "[!] watch health stale · last refresh \($h.refresh_stale.state)" + (if $h.refresh_stale.at != null then " at \($h.refresh_stale.at)" else "" end)
       + " — the watch checks below are hidden until a refresh succeeds."
     else empty end),
    (if $h.timer_stale != null then
       "[!] watch checker stale · last timer fire \($h.timer_stale.fire_at) (>\($h.timer_stale.threshold_hours)h threshold) — the watch checker may be dead."
     else empty end),
    (if $h.polls_degraded then
       "[!] watch polls degraded · last run accomplished nothing (auth failure / rate-limit halt / no items processed)."
     else empty end),
    (if ($h.failing_items | length) > 0 then
       "⚠ \($h.failing_items | length) watch item(s) failing:",
       ($h.failing_items[] | "    \(.url) · \(.last_failure_reason) (\(.consecutive_failures)x)")
     else empty end),
    (if $h.audit_pending > 0 then
       "[!] watch audit pending · \($h.audit_pending) record(s) — the next /dhx:watch ack, snooze or remove exports them"
     else empty end),
    (if ($act | length) > 0 then
       "⚠ Action required (\($act | length)):",
       ($act[] | rowhead + "\n      › /dhx:watch ack " + id + " · snooze " + id + " 8h")
     else empty end),
    (if ($pr | length) > 0 then
       "✔ Ready for your PR (\($pr | length)):",
       ($pr[] | rowhead + "\n      › " + pr_line)
     else empty end),
    (if $h.drift_count > 0 then
       "⚠ \($h.drift_count) item(s) closed upstream, still active locally — enable config.auto_close_on_upstream_close to auto-close, or close manually."
     else empty end)
end
'
OUT=""
if [ -n "$DOC" ]; then
  OUT=$(printf '%s' "$DOC" | jq -r "$RENDER" --arg stamp_epochs "$STAMP_EPOCHS" --arg stamp_lines "$STAMP_LINES" 2>/dev/null)
fi
if [ "$ROWS_FAULT" = 1 ]; then
  OUT="${OUT:+$OUT
}[!] watch rows unavailable · the banner could not derive its rows — /dhx:watch status reads the watchlist directly"
fi

# Silent when there is nothing to say (BACKLOG-INTEGRATION obligation 2): no stdout at all.
[ -n "$OUT" ] && printf '%s\n' "$OUT"

exit 0
