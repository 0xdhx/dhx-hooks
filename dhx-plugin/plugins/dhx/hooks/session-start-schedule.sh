#!/usr/bin/env bash
# dhx-plugin session-start-schedule — the /dhx:schedule SessionStart PAIR, as its own hook.
# Patterns: HP-015, HP-080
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
# attachment is the list (RENDER_MAX_CHARS, 4,000) or nothing.
#
# WHY THE PAIR MOVED TOGETHER, NOT THE SHIM ALONE: the health verb pairs the reference record with
# the renderer's schedule record per session DIRECTORY key and per event digest, and its grace
# window never covers MISSING-REFERENCE. Inside one process the reference is written first, by
# construction; as two independently registered hooks the schedule record could land first and
# read MISSING-REFERENCE on a healthy event. Keeping them parent-and-child also keeps both
# forwarded values (below), which the renderer and its require-failure breadcrumb rely on when the
# child's own stdin copy is unreadable. docs/decisions.md 2026-10-06 row.
#
# Silent on the clean path: empty stdout on startup and clear (the renderer withholds the list —
# the prompt leg delivers it), and whenever nothing is due.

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
_dhx_sch_record() {
  mkdir -p "$_SCH_REC_DIR" 2>/dev/null || return 1
  printf '{"schema_version":2,"kind":"%s","leg":"%s","fired_at":"%s","event_hash":%s,"session_hash_stdin":"%s","session_hash_env":"%s"}\n' \
    "$_SCH_KIND" "$_SCH_LEG" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$_SCH_EV_JSON" "$_SCH_HB_KEY" "$_SCH_ENV_KEY" \
    > "$_SCH_REC_F.tmp.$$" 2>/dev/null \
    && mv -f "$_SCH_REC_F.tmp.$$" "$_SCH_REC_F" 2>/dev/null && return 0
  rm -f "$_SCH_REC_F.tmp.$$" 2>/dev/null
  return 1
}
if [ -n "$_SCH_HB_KEY" ]; then
  _SCH_LEG=session-start
  # D-28: BOTH identities — the one from stdin and the one visible in this process's
  # environment — so a later plan can OBSERVE whether they agree instead of assuming it.
  _SCH_ENV_KEY=$(_dhx_digest16 "${CLAUDE_CODE_SESSION_ID:-}") || _SCH_ENV_KEY=""
  # `kind:"undigested"` (event_hash null, file part `none`) keeps the printf total. In
  # practice the session key and the event key share one digest chain, so an empty event
  # key with a non-empty session key does not occur — the arm exists so no shape is unwritable.
  if [ -n "$_SCH_EV_KEY" ]; then
    _SCH_KIND=event; _SCH_EV_JSON='"'"$_SCH_EV_KEY"'"'; _SCH_EV_NAME="$_SCH_EV_KEY"
  else
    _SCH_KIND=undigested; _SCH_EV_JSON=null; _SCH_EV_NAME=none
  fi
  # Epoch ms for the file name; BSD date prints `%3N` literally, so anything not all-digits
  # falls back to whole seconds padded with 000. Nonce $RANDOM covers pid reuse.
  _SCH_MS=$(date +%s%3N 2>/dev/null)
  case "$_SCH_MS" in ''|*[!0-9]*) _SCH_MS="$(date +%s)000" ;; esac
  _SCH_REC_DIR="$_SCH_HB_DIR/$_SCH_HB_KEY"
  _SCH_REC_F="$_SCH_REC_DIR/$_SCH_EV_NAME.$_SCH_MS.$$.$RANDOM.json"
  _dhx_sch_record || _dhx_sch_record || true
fi
# --- end /dhx:schedule beat ---------------------------------------------------------------

# --- /dhx:schedule context child: DIRECTLY UNDER THE REFERENCE RECORD (2026-09-14) ---------
# Nothing runs between the reference record and this child, and that adjacency is the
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
# Probes: tests/probes/probe-schedule-wiring.sh [A4] pins this line, [B15] kills this hook the
# instant the child starts and requires both records, [B19] proves the list's attachment stays
# under the persist line while the advisory hook's crosses it.
_SCH_CTX_OUT=$(printf '%s' "$INPUT" | DHX_SCHEDULE_EVENT_HASH="$_SCH_EV_KEY" DHX_SCHEDULE_SESSION_KEY="$_SCH_HB_KEY" bash /home/dhx/.claude/hooks/dhx-schedule-context.sh || true)
# --- end /dhx:schedule context child ------------------------------------------------------

# Due /dhx:schedule commitments as session context. Plain text, exactly as the renderer printed
# it; `$( )` stripped the child's trailing newlines and exactly one is restored.
if [ -n "$_SCH_CTX_OUT" ]; then printf '%s\n' "$_SCH_CTX_OUT"; fi

exit 0
