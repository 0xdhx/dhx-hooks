#!/usr/bin/env bash
# dhx-plugin session-start-schedule — the /dhx:schedule SessionStart PAIR, as its own hook.
# Patterns: HP-015, HP-080, HP-103, HP-109
# Registered beside session-start.sh in hooks.json (SessionStart, startup|resume|clear|compact).
# Receives the same stdin JSON CC hands every SessionStart hook (session_id, source, etc.).
#
# WHAT THIS HOOK IS: the liveness reference record, then the schedule context child, then the
# child's due list — and nothing else. It exists as a SEPARATE registration (2026-10-06) because
# Claude Code persists one hook's output over ~10 KB to a file and shows the model a 2 KB preview,
# judging each registered hook on its own (HP-080). While this pair lived inside session-start.sh
# the list shared one attachment with every advisory child, and a long advisory run hid it behind
# the preview — on a resume or compact the model then had no copy until the next prompt (cross-repo
# .planning/backlog/2026-10-06-schedule-sessionstart-output-own-hook-attachment.md). Alone, this
# attachment is the list (the compact form's 2,000-character backstop) or nothing.
#
# WHY THE PAIR MOVED TOGETHER, NOT THE SHIM ALONE: the health verb pairs the reference record with
# the renderer's schedule record per session DIRECTORY key and per event digest, and its grace
# window never covers MISSING-REFERENCE. Inside one process the reference is written first, by
# construction; as two independently registered hooks the schedule record could land first and
# read MISSING-REFERENCE on a healthy event. Keeping them parent-and-child also keeps both
# forwarded values (below), which the renderer and its require-failure breadcrumb rely on when the
# child's own stdin copy is unreadable. docs/decisions.md 2026-10-06 row.
#
# Silent on the clean path: empty stdout whenever nothing is due. Startup and clear render the list
# like resume and compact since the per-prompt leg retired on 2026-12-03 (it delivered the list with
# the first prompt, which is why those two sources were withheld until then).
#
# THE ONE SIGNAL THIS HOOK ANSWERS (operator ruling 2026-10-28, cross-repo design note
# 2026-08-23-dhx-schedule-beat-record-layout-and-gc-design.md § 4d; docs/decisions.md 2026-11-01
# row): Claude Code's shutdown SIGTERMs a still-running hook's whole process group (HP-103), and a
# kill inside the reference-to-beat gap used to leave an occurrence with no partner, which health
# reads DEAD for 7 days. So a TERM trap, in this outer layer only, sets a flag; once the child has
# returned, a flag and no beat stamped with this occurrence's id leaves one `terminated:SIGTERM`
# record. There is deliberately no handler in the shim or the renderer: the render is synchronous,
# so a JS handler could only delay death past CC's SIGKILL and let a `rendered` beat claim output
# CC had already discarded. The id is the one thing that crosses into the child for this: a passive
# data field (operator ruling 2026-11-01, a narrow exception to "no inner-layer protocol") that
# changes neither when a beat is written nor how the renderer takes a signal.

set -uo pipefail

INPUT=$(cat)
SID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null || echo unknown)

# --- QW_CELL: a measured quota cell's client session is SILENT (2026-09-23, N9 B R-B12) ---
# Same rule as session-start.sh: RUN WHOLE, discard stdout. The reference record below is what
# dhx-guard-load-assert.sh (the settings-channel observer) reads as "the plugin loaded", and the
# schedule child's record is what keeps this leg from scoring DEAD — an early exit would lose
# both. Only the printed list is dropped.
if [ "${QW_CELL:-}" = "1" ]; then
  exec >/dev/null
fi

# --- /dhx:schedule liveness reference beat (cross-repo phase 40, D-03/D-22/D-28) ----------
# Reuses $SID/$INPUT already in hand — no second jq call. One ~200-byte write; no lock, no
# directory scan (scans belong to the health verb alone); every failure path silent.
# Root = DHX_HOOKS_CACHE_DIR, else `$DHX_SCHEDULE_CACHE_DIR/.hooks`, else the literal default —
# the cross-repo reader's store.resolveHooksCacheDir() rule, case for case. The middle case
# (2026-10-07) keeps a SCHEDULE-only redirected run's beat beside its schedule record; without
# it the beat landed in the live root with no partner and health scored the session DEAD. Same
# rule in dhx-session-registry-prompt.sh and dhx-guard-load-assert.sh (which reads this beat as
# "the plugin loaded"); parity: probe-schedule-wiring.sh [B20]. Production sets neither variable.
if [ -n "${DHX_HOOKS_CACHE_DIR:-}" ]; then _SCH_HB_ROOT="$DHX_HOOKS_CACHE_DIR"
elif [ -n "${DHX_SCHEDULE_CACHE_DIR:-}" ]; then _SCH_HB_ROOT="$DHX_SCHEDULE_CACHE_DIR/.hooks"
else _SCH_HB_ROOT="$HOME/.cache/dhx/hooks"; fi
_SCH_HB_DIR="$_SCH_HB_ROOT/session-start"
# printf '%s', never echo — echo appends a newline, the hasher hashes it, and this digest
# would then never equal the Node side's for the same session.
# Digest chain: sha256sum, then shasum -a 256 (macOS) — the dhx/dhx-poll-guard.sh SESSION_HASH
# precedent. Inlined (no sourced lib) so this file stays a single self-contained unit. Both
# the SESSION key and the EVENT key go through it; neither tool present -> empty -> the
# guarded beat block below skips, fail-open, exactly as an empty key always did.
_dhx_digest16() {
  if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$1" | sha256sum 2>/dev/null | cut -c1-16
  elif command -v shasum >/dev/null 2>&1; then printf '%s' "$1" | shasum -a 256 2>/dev/null | cut -c1-16
  fi
}
_SCH_HB_KEY=$(_dhx_digest16 "$SID") || _SCH_HB_KEY=""
# The literal string `unknown` must never become a session key.
[ "$SID" = "unknown" ] && _SCH_HB_KEY=""
# The EVENT digest: the RAW payload this hook already holds. `$(cat)` above already
# stripped trailing newlines — that is the canonicalisation, and the Node side strips
# identically. Never compare beat timestamps: hooks on one event run concurrently.
#
# THIS VALUE IS FORWARDED TO THE SCHEDULE CHILD (see its dispatch line below) rather than
# recomputed there. The PROMPT leg's two sides are separately registered hooks that genuinely
# cannot talk, so each hashes its own stdin; this leg's schedule side is this hook's own CHILD,
# in this process, so handing it the value is parent-to-child, not an inter-hook channel.
_SCH_EV_KEY=$(_dhx_digest16 "$INPUT") || _SCH_EV_KEY=""
# D-28: BOTH identities — the one from stdin and the one visible in this process's environment.
# Digested only when a record is still possible.
_SCH_ENV_KEY=""
[ -z "$_SCH_HB_KEY" ] || _SCH_ENV_KEY=$(_dhx_digest16 "${CLAUDE_CODE_SESSION_ID:-}") || _SCH_ENV_KEY=""
# THE HAND-RUN GATE (2026-11-11), on the LIVE root only: with neither cache variable set, write only
# when CLAUDE_CODE_SESSION_ID is non-empty and its digest equals the stdin session digest. Every real
# fire agrees (every live reference record on disk, measured 2026-11-11: HP-109, the observation
# cross-repo XR-40 D-28 asked for); a hand run does not. A withheld occurrence also blanks the EVENT digest, which is what
# the child is handed below: the renderer writes no record without one ("no digest, no record"), so a
# hand run leaves neither half in the live cache, where it once left a reference health scored DEAD
# (renderer absent) or an ownerless paired session (renderer present). The child still runs and
# prints. A redirected run (fixtures, probes) is not gated. Probe: probe-schedule-wiring.sh [B25].
if [ -n "$_SCH_HB_KEY" ] && [ -z "${DHX_HOOKS_CACHE_DIR:-}" ] && [ -z "${DHX_SCHEDULE_CACHE_DIR:-}" ] \
   && { [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] || [ "$_SCH_ENV_KEY" != "$_SCH_HB_KEY" ]; }; then
  _SCH_HB_KEY=""; _SCH_EV_KEY=""
fi
# RECORD LAYOUT (schema_version 2 — cross-repo docs/research/2026-08-23-dhx-schedule-beat-record-
# layout-and-gc-design.md §1-§2): one directory per session, one IMMUTABLE file per occurrence,
#   <root>/session-start/<session16>/<event16|none>.<fired_ms>.<pid>.<nonce>.json
# Never overwritten, no `count` field — "how many" is the cardinality of the directory, and
# repeated byte-identical events (startup|resume|clear|compact) are MEANT to produce N files
# sharing one <event16>. The name is for uniqueness only; dating is the record's `fired_at`.
# Field names/types must pass the Node side's `validateRecord` exactly (the schedule-only
# `result`/`due_hash` fields are deliberately absent on a reference record).
#
# _dhx_sch_record IS the whole transaction: mkdir -p the session dir, printf to a `.tmp.$$`
# sibling, rename. It is called a second time on failure because the schedule driver's GC
# quarantines an idle session directory by RENAMING it away — a writer that had already opened
# its temp file inside then loses the rename target; re-running the three steps recreates the
# directory, and the orphaned temp dies with the quarantine. That retry is what makes the
# GC's directory removal lossless.
#
# THE STAMP IS TAKEN AND CHECKED BEFORE THE PRINTF, because the TERM trap below lets bash survive a
# group SIGTERM that kills only the `date` it is waiting on. Inside the printf's arguments that
# would render `"fired_at":""` and rename a malformed record into place, a shape that could not
# exist while the same signal took bash down too. A bad stamp fails the transaction, so the retry
# gets a fresh `date`, which the signal already sent can no longer reach.
_dhx_sch_stamp() {
  _SCH_STAMP=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
  case "$_SCH_STAMP" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z) return 0 ;;
  esac
  return 1
}
# Epoch ms into _SCH_NOW_MS, empty when no clock answered. BSD date prints `%3N` literally, so
# anything not all-digits falls back to whole seconds padded with 000.
_dhx_sch_now_ms() {
  _SCH_NOW_MS=$(date +%s%3N 2>/dev/null)
  case "$_SCH_NOW_MS" in
    ''|*[!0-9]*)
      _SCH_NOW_MS=$(date +%s 2>/dev/null)
      case "$_SCH_NOW_MS" in ''|*[!0-9]*) _SCH_NOW_MS="" ;; *) _SCH_NOW_MS="${_SCH_NOW_MS}000" ;; esac ;;
  esac
}
_dhx_sch_record() {
  mkdir -p "$_SCH_REC_DIR" 2>/dev/null || return 1
  _dhx_sch_stamp || return 1
  printf '{"schema_version":2,"kind":"%s","leg":"%s","fired_at":"%s","event_hash":%s,"session_hash_stdin":"%s","session_hash_env":"%s"}\n' \
    "$_SCH_KIND" "$_SCH_LEG" "$_SCH_STAMP" "$_SCH_EV_JSON" "$_SCH_HB_KEY" "$_SCH_ENV_KEY" \
    > "$_SCH_REC_F.tmp.$$" 2>/dev/null \
    && mv -f "$_SCH_REC_F.tmp.$$" "$_SCH_REC_F" 2>/dev/null && return 0
  rm -f "$_SCH_REC_F.tmp.$$" 2>/dev/null
  return 1
}
# The termination record: the SCHEDULE side's record, so its fields are the renderer's (`key_source`,
# `occurrence`, `result`, `due_hash`) plus the two only this layer knows. Same transaction and same retry as
# _dhx_sch_record, for the same GC-quarantine reason. The clock is read here so a retry re-reads it,
# and an unreadable clock fails the write rather than emit a non-integer `elapsed_ms`, which health
# reads FAULTED. `elapsed_ms` is measured from $_SCH_MS, the stamp taken just before the reference
# record, to this point. The group's SIGTERM kills the child, so that is the kill time within
# scheduling noise; a hang killed at CC's 600 s timeout reads 600 s, which is what the record's
# 3000 ms cutoff exists to see. Negative is clamped to 0: it means the clock stepped back, or a
# whole-second fallback here against a millisecond reference. Cross-repo validateRecord judges the
# bytes: probe-schedule-wiring.sh [B15].
_dhx_sch_term_record() {
  _dhx_sch_now_ms
  [ -n "$_SCH_NOW_MS" ] || return 1
  _SCH_ELAPSED=$((_SCH_NOW_MS - _SCH_MS))
  [ "$_SCH_ELAPSED" -ge 0 ] || _SCH_ELAPSED=0
  _SCH_TERM_F="$_SCH_TERM_DIR/$_SCH_EV_NAME.$_SCH_NOW_MS.$$.$RANDOM.json"
  mkdir -p "$_SCH_TERM_DIR" 2>/dev/null || return 1
  _dhx_sch_stamp || return 1
  printf '{"schema_version":2,"kind":"%s","leg":"%s","fired_at":"%s","event_hash":%s,"session_hash_stdin":"%s","session_hash_env":"%s","key_source":null,"occurrence":"%s","result":"terminated:SIGTERM","due_hash":null,"elapsed_ms":%s,"child_status":%s}\n' \
    "$_SCH_KIND" "$_SCH_LEG" "$_SCH_STAMP" "$_SCH_EV_JSON" "$_SCH_HB_KEY" "$_SCH_ENV_KEY" "$_SCH_OCC" "$_SCH_ELAPSED" "$_SCH_CHILD_RC" \
    > "$_SCH_TERM_F.tmp.$$" 2>/dev/null \
    && mv -f "$_SCH_TERM_F.tmp.$$" "$_SCH_TERM_F" 2>/dev/null && return 0
  rm -f "$_SCH_TERM_F.tmp.$$" 2>/dev/null
  return 1
}
# Set by the TERM trap / to this occurrence's id once its reference record is on disk, and empty
# until then, so nothing the renderer could stamp is sent for a reference that never landed.
_SCH_TERM_SEEN=""
_SCH_OCC=""
if [ -n "$_SCH_HB_KEY" ]; then
  _SCH_LEG=session-start
  # `kind:"undigested"` (event_hash null, file part `none`) keeps the printf total. In
  # practice the session key and the event key share one digest chain, so an empty event
  # key with a non-empty session key does not occur — the arm exists so no shape is unwritable.
  if [ -n "$_SCH_EV_KEY" ]; then
    _SCH_KIND=event; _SCH_EV_JSON='"'"$_SCH_EV_KEY"'"'; _SCH_EV_NAME="$_SCH_EV_KEY"
  else
    _SCH_KIND=undigested; _SCH_EV_JSON=null; _SCH_EV_NAME=none
  fi
  # THE TRAP SITS HERE, below every digest and above the first fork of the reference write.
  # Above the digests a survived kill would empty one mid-subshell: an empty `_SCH_EV_KEY` flips
  # the kind to `undigested` on a healthy event. Above the `if`, it would arm with no occurrence to
  # report. It only sets a flag: the handler is a handler, not `trap ''`, so children get the
  # default action and the renderer still dies at the signal.
  trap '_SCH_TERM_SEEN=1' TERM
  # Epoch ms for the file name. Nonce $RANDOM covers pid reuse. An unreadable clock writes no
  # reference: everything after this is measured from it.
  _dhx_sch_now_ms
  _SCH_MS="$_SCH_NOW_MS"
  _SCH_REC_DIR="$_SCH_HB_DIR/$_SCH_HB_KEY"
  _SCH_REC_STEM="$_SCH_EV_NAME.$_SCH_MS.$$.$RANDOM"
  _SCH_REC_F="$_SCH_REC_DIR/$_SCH_REC_STEM.json"
  if [ -n "$_SCH_MS" ] && { _dhx_sch_record || _dhx_sch_record; }; then _SCH_OCC="$_SCH_REC_STEM"; fi
fi
# --- end /dhx:schedule beat ---------------------------------------------------------------

# A signal that also cost the reference record: run no child. Its beat would have no partner, which
# health reads MISSING-REFERENCE and FAILS on, where this occurrence leaving nothing at all is what
# every kill above the trap has always meant. Builtins only: see the adjacency property below.
if [ -n "$_SCH_TERM_SEEN" ] && [ -z "$_SCH_OCC" ]; then exit 0; fi

# --- /dhx:schedule context child: DIRECTLY UNDER THE REFERENCE RECORD (2026-09-14) ---------
# Nothing that forks runs between the reference record and this child, and that adjacency is the
# property, not the line order: the health verb pairs the two records, and while the child has
# not run the session looks byte-for-byte like a dead leg. CC terminates a still-running
# SessionStart hook when the session exits, so any work placed between them widens a window in
# which a quitting session scores DEAD on a leg that never got its turn (measured 2026-09-14,
# when ~10 advisory siblings sat there: 8/8 all-time unpaired occurrences ended 5-32 s after the
# fire; 0/568 paired ones ever ended before their record). The advisory siblings now live in a
# different hook altogether (session-start.sh), so this one's whole lifetime is the record write
# plus the ~0.06 s renderer. Never move the reference record DOWN to meet the child: that turns
# every mid-dispatch exit into a zero-record miss the health verb cannot see.
# Why capture rather than print straight through: it hands the child a pipe to THIS process
# instead of CC's, so a closed CC pipe cannot SIGPIPE the child mid-record; and CC discards a
# cancelled hook's output wholesale, so buffering costs nothing on the delivery axis. Only
# stdout is captured; stderr passes through.
# BOTH correlation values are forwarded, for one reason: this leg's two sides are a parent and
# its child in ONE PROCESS, not two independently registered hooks, so the child never has to
# re-derive what the parent already computed and validated. `_SCH_EV_KEY` is the event digest
# (2026-08-22). `_SCH_HB_KEY` is the SESSION key, added 2026-09-03 — and it is the more
# load-bearing of the two: the health classifier groups the reference and schedule trees per
# session by DIRECTORY key, and that directory is this variable. A child that re-parses its own
# stdin copy and comes up empty writes under no key at all, which is exactly the shape measured
# on 2026-09-03 — the renderer emitted the user's due block and wrote nothing, so a leg that had
# DELIVERED scored DEAD. Forwarding an EMPTY value is correct and expected when `$SID` was
# absent or `unknown`: the shim refuses anything that is not a 16-hex digest, and the renderer
# then falls back to its own derivation, and failing that stays silent rather than speak
# unaccountably. See cross-repo f7aa48df5 and its design doc § 3b.
# `_SCH_OCC` is this occurrence's id, the reference record's file stem, and the renderer stamps it
# into every record it writes: the test under this line finds a beat by that id. The store records
# anything malformed as null, which here reads as no beat, so [B24n] holds the id to its regex.
# NO `|| true` ON THIS LINE: the termination record reports the child's status, and `$?` straight
# after is the only place it exists (`set -uo pipefail`, no `-e`, so nothing else depends on it).
# The shim ends in `exit 0`, so this reads 0 or a signal status, never the renderer's own exit code.
# Probes: tests/probes/probe-schedule-wiring.sh [A4] pins this line and the capture under it, [B15]
# group-kills this hook while the child sits between emit and record, and requires the reference
# record plus a termination record the real validator accepts, [B19] proves the list's attachment
# stays under the persist line while the advisory hook's crosses it, [B17b] holds the schedule root
# below to the store's rule.
_SCH_CTX_OUT=$(printf '%s' "$INPUT" | DHX_SCHEDULE_EVENT_HASH="$_SCH_EV_KEY" DHX_SCHEDULE_SESSION_KEY="$_SCH_HB_KEY" DHX_SCHEDULE_OCCURRENCE="$_SCH_OCC" bash /home/dhx/.claude/hooks/dhx-schedule-context.sh)
_SCH_CHILD_RC=$?
# --- end /dhx:schedule context child ------------------------------------------------------

# --- termination record: a signal landed and no beat carries this occurrence's id ----------
# A flag set before the child launched needs no branch of its own: that child was not in the group
# at the signal, so it ran and beat normally, and the search below finds the beat. Bash defers the
# trap while it waits on the child, but a group SIGTERM takes the child too, so the wait ends at
# the kill; a signal to this pid alone waits out the child and finds its beat the same way.
#
# ONLY THE STAMP CAN NAME A BEAT. Repeated byte-identical events share one <event16> by design
# (RECORD LAYOUT above), so nothing about a file in this event's glob says which occurrence wrote
# it. Two tests tried and failed on that (2026-11-01 close review). A file-name time test took a
# later twin's beat for this occurrence's, so the twin suppressed the record. A count of schedule
# against reference files assumed no surplus, and a surplus was reachable: a kill after a beat with
# a twin in flight wrote one, and the next occurrence's kill then read as paired and wrote nothing.
# So the renderer stamps the id it was handed into each record, and the search is for that exact
# id with both its closing quotes, because a bare prefix would match a longer id. Bytes are read
# in-process, no fork; these records are compact JSON, which cross-repo pins by test. `*.json` does
# not match a writer's `.tmp.<pid>` file. nullglob: an unmatched glob must loop zero times, not read
# a path that does not exist. `_SCH_OCC` is empty without a reference on disk, and then nothing is
# written: a digested record with no partner reads MISSING-REFERENCE and FAILS the row.
#
# The root is the SCHEDULE root, the three-case rule of dhx-schedule-context.sh and cross-repo
# store.resolveCacheDir, which is not the reference root's rule at the top of this file. Parity:
# probe-schedule-wiring.sh [B17b]. After this the hook falls through to its usual emit and `exit 0`:
# no sleep, no wait, and CC discards a killed hook's output anyway.
if [ -n "$_SCH_TERM_SEEN" ] && [ -n "$_SCH_OCC" ]; then
  if [ -n "${DHX_SCHEDULE_CACHE_DIR:-}" ]; then _SCH_SC_ROOT="$DHX_SCHEDULE_CACHE_DIR"
  elif [ -n "${DHX_HOOKS_CACHE_DIR:-}" ]; then _SCH_SC_ROOT="$DHX_HOOKS_CACHE_DIR/.schedule"
  else _SCH_SC_ROOT="$HOME/.cache/dhx/schedule"; fi
  _SCH_TERM_DIR="$_SCH_SC_ROOT/health/session-start/$_SCH_HB_KEY"
  _SCH_OWN=""
  shopt -s nullglob
  for _SCH_F in "$_SCH_TERM_DIR/$_SCH_EV_NAME".*.json; do
    _SCH_BYTES=""
    IFS= read -r -d '' _SCH_BYTES < "$_SCH_F"
    case "$_SCH_BYTES" in *"\"occurrence\":\"$_SCH_OCC\""*) _SCH_OWN=1; break ;; esac
  done
  shopt -u nullglob
  [ -n "$_SCH_OWN" ] || _dhx_sch_term_record || _dhx_sch_term_record || true
fi
# --- end termination record -----------------------------------------------------------------

# Due /dhx:schedule commitments as session context. Plain text, exactly as the renderer printed
# it; `$( )` stripped the child's trailing newlines and exactly one is restored.
if [ -n "$_SCH_CTX_OUT" ]; then printf '%s\n' "$_SCH_CTX_OUT"; fi

exit 0
