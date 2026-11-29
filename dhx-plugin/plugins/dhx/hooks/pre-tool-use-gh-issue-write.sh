#!/usr/bin/env bash
# pre-tool-use-gh-issue-write.sh — PreToolUse:Bash matcher (Phase 7 — REQ-UPSTR-01)
# Patterns: HP-049 (structured PreToolUse surface / exit-0 JSON), HP-009 (exit 2
#           blocks / exit 1 does not), HP-043 ($CLAUDE_CODE_SESSION_ID in tool subprocs), HP-088
#           (no onFailure: a timed-out hook lets the call run — the deadline answers first),
#           HP-091 (the deadline helper tells an input-caused cut from a host stall)
#
# HARD-DENY (D-12 landed 2026-07-21; was soft-warn 2026-07-10..2026-07-21): blocks a
# FOREIGN-repo MUTATION of an issue or PR thread — create, comment, edit, close, reopen,
# review, merge, ready, a `gh api` write method, or a graphql mutation — when it runs outside
# the /dhx:upstream gated pre-flight. Upstream writes are
# irreversible and one-shot; a soft warning could only ever inform the SECOND call
# (PreToolUse `additionalContext` on an `allow` reaches the model alongside the tool
# result — structurally too late). See docs/decisions.md 2026-07-21 + 2026-08-03 rows.
#
# Four ways past this gate, in order of preference:
#   1. `/dhx:upstream <report-path>`  — new issue (the create driver writes the marker at Stage 7)
#   2. `/dhx:upstream reply <issue>`  — anything on an existing ISSUE: post a comment, amend a
#                                        comment already posted, or edit the issue body
#                                        (the reply driver writes the identical marker)
#   3. `/dhx:upstream revise <pr>`     — anything on an existing PR: response comment, retitle,
#                                        body edit, published-comment correction. NO marker on
#                                        any of them — the child-process invisibility below is
#                                        the mechanism, and every such driver lands BEFORE the
#                                        verb it needs is widened in, precisely so the deny
#                                        routes into a sanctioned path rather than the bypass.
#   4. `dhx-upstream-bypass.sh --reason "<why>"` — deliberate, audited, SINGLE-USE 60s window
#      (the script writes an audit line; this gate requires that line, then CONSUMES the
#      window on the write it allows — see the gated-path check below)
#   DELIBERATELY NOT ENUMERATED HERE OR IN THE DENY REASON: the driver script FILENAMES, and
#   the skills-repo rule for when an edit beats a follow-up. Both are another repo's canon on
#   another repo's clock; enumerating them aged this file three separate ways in three weeks
#   (see the 2026-08-25 row in docs/decisions.md). Route by SKILL MODE — those names are the
#   stable surface — and let the skill own its own route list and its own doctrine.
# Own-owner writes (see OWN_OWNERS) never reach the gate at all — silent allow.
#
# --- Ownership scoping (the no-friction-on-my-own-repos rule) ---
# The upstream discipline protects credibility with OTHER projects' maintainers; it has
# nothing to say about the operator filing an issue on their own repo. Since 2026-09-25 the
# owner is the UNION of every source the command names — every `--repo`/`-R`/`GH_REPO`
# spelling, the hook's own `$GH_REPO`, every `repos/<owner>/` path (api arm), every
# `github.com/<owner>/` URL, and the cwd's `origin` — and the write is silent only when EVERY
# one is in OWN_OWNERS. It was a precedence ladder (first rung that resolved won) until then,
# and precedence was the hole: an own-looking signal on a high rung hid foreign evidence on a
# lower one (four such foreign writes verified by an adversarial pass). A union cannot be
# spoofed by ADDING text, only made to deny more. UNRESOLVABLE owner -> deny (fail-closed:
# ambiguity on an outward write defaults to the gate, and the bypass script is the door).
# ACCEPTED COST of the union, priced before it shipped: an own write run from a checkout whose
# origin is foreign denies (2 such checkouts under ~/repos), as does an own write whose body
# quotes a foreign URL or `--repo` (0 of 27 explicit own-repo writes in the transcript corpus).
#
# --- Marker contract (unchanged, verified 2026-07-21) ---
# `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/dhx-tools/.upstream-marker-<session-id>`, written
# by run.sh (create path) and run-comment.sh (reply path) at Stage 7 start, both deleted
# on EXIT by file-and-wire.sh / comment-and-wire.sh. (Line pins removed 2026-08-02 — the
# four they carried had all drifted; resolve these by content.) 5-min TTL — do NOT
# extend it; a long TTL rots hard mode back into soft. The bypass marker is a SEPARATE
# path (`.upstream-bypass-<session-id>`, 60s TTL) so the audit trail stays distinguishable.
# The BYPASS marker is not merely read: as of 2026-09-20 an allow on that branch requires a
# matching audit line and then CONSUMES the window (marker removed, consume recorded). The
# SKILL marker is read-only by comparison — it legitimately covers several calls inside one
# Stage 7, so consuming it would break the flow it exists to permit.
#
# NOTE: /dhx:upstream's own gh calls run INSIDE file-and-wire.sh / comment-and-wire.sh,
# so PreToolUse (which sees only the top-level Bash command) never matches them. The
# fresh-marker allow branch is therefore belt-and-braces for a model-issued gh call made
# mid-flow — not the mechanism that keeps the skill working.
#
# --- Emit shape (HP-049 + HP-009) ---
# Structured deny on **exit 0**. CC reads stdout JSON on exit 0; `exit 2` blocks via
# stderr but discards the structured reason (cf. `updatedInput` "Ignored on exit 2",
# docs/hook-dev-guide.md L160) — so an exit-2 deny would block with no routing, and the
# routing IS the point. `exit 2` is kept as the emit-failure fallback ONLY, paired with
# an explicit stderr line so the block still carries a reason. Same shape as the sibling
# `dhx/dhx-worktree-bash-guard.sh:126-140`.
#
# Wiring: registered in this plugin's `hooks.json` PreToolUse array as a
# `Bash` matcher (RESEARCH Track 3 Q3.1 Option A — plugin-manifest channel,
# NOT shared settings.json). Auto-distributes across CCS instances when the
# plugin updates.
#
# --- Matcher scope (token-anchored) ---
# The verb set is MUTATION-shaped, not creation-shaped, since 2026-08-03. It was creation-only
# until then, and that gap was measured rather than theorised: two foreign mutations went out
# ungated in one session (a `--title` retitle of open-gsd/gsd-core#2493, and a PATCH rewriting an
# already-published maintainer-visible comment). An edit is as publishable as a post and worse in
# one respect — it silently rewrites text a maintainer may already have read, with no marker in
# the thread. See reports/2026-08-03-gh-write-deny-covers-create-not-edit.md.
# COVERED:
#   - `gh issue create --title x --body y`            (canonical create)
#   - `gh issue comment 123 --body y`                 (canonical comment / reply path)
#   - `gh pr comment <url|num> --body-file b`         (revise path; widened 2026-08-02)
#   - `gh issue edit|close|reopen`                    (widened 2026-08-03)
#   - `gh pr edit|review|close|reopen|merge|ready`    (widened 2026-08-03; `review` would
#     otherwise let a session approve or request-changes on a FOREIGN PR ungated)
#   - `gh api repos/o/r/issues/1/comments -X POST`    (raw-API detour; also --method, and the
#     `pulls` variant. Method set widened POST -> POST|PATCH|PUT|DELETE on 2026-08-03: PATCH on
#     the identical path was the measured bypass, same owner-resolution inputs and same
#     publication consequence, passing on one verb token)
#   - `gh api repos/o/r/security-advisories/…` writes (widened 2026-11-23: private report, advisory
#     comment create/edit, advisory edit — the same judge as an issue thread)
#   - `gh api graphql … mutation …`                   (widened 2026-08-03 — see the residual below)
#   - `bash -c '…'` wrappers, pipes, leading/trailing whitespace
# ALREADY covered before 2026-08-03, do NOT "add" it: `gh issue comment --edit-last` and
#   `gh pr comment --edit-last` match on their `issue comment` / `pr comment` tokens. A probe arm
#   written for them would have been green before the widening and would prove nothing.
# STATED RESIDUAL — `gh api graphql`. The api branch cannot key on owner for graphql: there is no
#   `repos/<o>/<r>/` path in a mutation, and its targets are opaque node IDs, so owner resolution
#   has nothing to read unless the caller happens to pass `--repo` or names a github.com URL. The
#   detector therefore matches `graphql` + a `mutation` token and falls through to the SAME owner
#   resolution as every other branch — which for a typical node-ID mutation resolves NOTHING and
#   therefore DENIES (fail-closed, consistent with the unresolvable-owner posture since D-12).
#   Honest consequence, stated rather than discovered later, and MEASURED not assumed (probes
#   [62]-[64b]): the cwd-origin rung still resolves, so a graphql mutation run from inside an
#   own-repo checkout stays SILENT — the residual is narrower than "all own-repo graphql denies".
#   What denies is a mutation whose owner resolves NOWHERE: no `--repo`, no github.com URL, and a
#   cwd that is not an own-owner git repo. That is accepted — measured zero legitimate top-level
#   consumers (the only live `gh api graphql` in the
#   trees is cross-repo `scripts/upstream/ci-verdict.sh`, a read-only QUERY carrying no `mutation`
#   token, and it runs inside a script this hook cannot see anyway). The deny is loud and names
#   the bypass; a silent ungated graphql mutation is the failure worth trading it for.
# NOT COVERED — deliberate non-goals, each with a live legitimate consumer that a deny
# would break (do NOT "close the gap" without reading these first):
#   (`gh pr comment` WAS listed here and was WIDENED IN on 2026-08-02 — see the covered
#   list below. It was a non-goal because /dhx:upstream revise RV9 posted one as a
#   top-level model call; that write moved into cross-repo scripts/upstream/
#   post-pr-comment.sh, so the sanctioned path is now a child process this hook cannot
#   see. /dhx:review still posts own-repo review bodies with it and is unaffected because
#   it passes a BARE PR NUMBER, so ownership resolves from its cwd origin — pinned as a
#   permanent tooth by probe [44], not assumed.)
#   - `gh pr create` — /dhx:upstream's PR path runs it inside run-pr.sh behind 10 gates,
#     and /gsd-ship uses it routinely on own repos.
#   - raw `curl` POSTs to api.github.com — unbounded shape; not worth the false-positive
#     surface for a detour nothing in the toolchain takes.
#   Precedent for pinning a known gap at the widening site rather than closing it:
#   reports/done/2026-07-08-worktree-bash-guard-gap-is-loadbearing-for-deliberate-cross-tree-writes.md
#
# LIVE CONSUMERS OF THE 2026-08-03 VERBS THAT SURVIVE ON OWNERSHIP SCOPING, NOT ON THE VERB SET.
# Measured before the widening, not assumed — these are why the scoping must never be narrowed:
#   - `/gsd-inbox` (gsd-core workflows/inbox.md) runs `gh issue edit|close` and `gh pr edit|close`
#     to triage an inbox, and `/gsd-ship` (workflows/ship.md) runs `gh pr edit --add-reviewer`.
#   - `/dhx:upstream revise` RV7's retitle and RV9.5's comment correction (both now inside
#     drivers, so this hook never sees them at all).
#   Every gsd-core call passes a BARE NUMBER, so ownership resolves from the cwd's origin and they
#   stay silent on the operator's own repos — the identical shape probe [44] already pins for
#   /dhx:review. Probes [50]-[53] pin these as permanent teeth: if they ever red, gsd-inbox and
#   gsd-ship are broken. Corollary worth stating: triaging an inbox on a repo you maintain that is
#   NOT under OWN_OWNERS will deny. That is the ownership list being too narrow, not the verb set
#   being too wide — widen OWN_OWNERS in a reviewable commit, do not re-narrow the verbs.
# ALSO NOT matched (token-anchoring, as before): `gh issue list`, `gh issue create-else`,
# `mygh issue comment`.
#
# ACCEPTED FALSE POSITIVE — RE-PRICED 2026-08-25, the original pricing was wrong.
# Stated 2026-08-03 as: a doc whose prose carries a covered verb at line-start AND a foreign
# `github.com/<owner>/` URL now denies. **The AND was never in the code.** The verb arm above
# requires no URL at all — the URL-bearing condition belongs to the `gh api` arm — so the real
# surface is every command that merely CONTAINS a covered verb, mid-line included (live since
# 565b9c4) and heredoc bodies included (visible since the 2026-08-03 parse fix). The 2026-08-03
# clause "no complaint on record" is also retired: it was measured twice in one session on
# 2026-08-24, the second time on the probe written to characterise the first, so the defect
# briefly made itself unprobeable.
# STILL ACCEPTED, and now for a stated reason rather than a mis-priced one. What turned those
# two matches into DENIES was the ownership rung reading a local path (fixed above), not the
# verb match; with that fixed, a doc-authoring command whose cwd is an own repo resolves the
# own owner and stays SILENT. What remains is a doc that ALSO quotes a foreign
# `github.com/<owner>/` URL — that resolves foreign on the deliberately-loose positional rung
# and denies. Over-matching is the correct direction on an irreversible outward write.
# REJECTED FIX, so nobody reaches for it again: stripping quoted heredoc bodies from $CMD
# before the greps (proposed in reports/2026-08-24-gh-write-deny-false-positives-…md § 1b on
# the argument that a quoted heredoc is inert). It is not inert —
#   `cat <<'X' >/tmp/f; bash /tmp/f`  and  `tee >(bash) <<'X'`
# both execute the body in the same command, so an allowlist keyed on the heredoc's opener
# cannot prove the compound command inert, and a strip would hide an invocation that really
# runs. The shared extractor that now backs the api arm (dhx/lib/shell-commands.js) does not
# change that: it reads such a heredoc as DATA and cannot read the file `bash /tmp/f` runs, which
# is exactly why the api arm counts unseen `gh api` text as unsure rather than as inert.
# THE MITIGATION IS NOW IN THE DENY REASON, not just in the sibling skill: an author who is
# writing a document rather than making a call is told to assemble the verb tokens from shell
# variables (as tests/probes/probe-gh-issue-write.sh does) or to use the Write/Edit tool.
# Do NOT re-narrow the verb set and do NOT reinstate the truncating parse.

set -euo pipefail

# Owners whose repos are exempt — the operator's own namespace. Hardcoded on purpose:
# an env var or a dotfile allowlist would be settable by the model it gates, which is
# soft mode with extra steps. Widening this list is a reviewable commit.
OWN_OWNERS="0xdhx"

# The whole-guard deadline counts from here (api_scope below; dhx/lib/guard_deadline.py). The
# backstop's body run (DHX_GH_BODY, below) keeps its parent's clock.
[[ -n "${DHX_GUARD_SUPERVISED:-}${DHX_GH_BODY:-}" ]] || export DHX_GUARD_T0="$EPOCHREALTIME"
# Everything from here to the backstop below is bash builtins only (close review round 3, 2026-10-16:
# the backstop's budget came from `awk`, run before `timeout` started, and an `awk` that stalled held the
# hook to 6 s). A stalled binary can only stall a process, so no process runs before the bound.
# _gd_us <decimal seconds> <var> — sets var to integer microseconds; false when malformed.
_gd_us() {
  local v=${1/,/.} f
  [[ $v =~ ^([0-9]+)(\.([0-9]*))?$ ]] || return 1
  f=${BASH_REMATCH[3]}000000
  printf -v "$2" '%d' $(( 10#${BASH_REMATCH[1]} * 1000000 + 10#${f:0:6} ))
}
# Seconds left until $1 s after T0, floor 0.05: every timer below reads this one clock.
_gd_until() {
  local now at t0 r
  _gd_us "$EPOCHREALTIME" now && _gd_us "$1" at || { printf '2.0'; return; }
  if _gd_us "${DHX_GUARD_T0:-}" t0; then r=$(( t0 + at - now )); else r=2000000; fi
  (( r >= 50000 )) || r=50000
  printf '%d.%06d' $(( r / 1000000 )) $(( r % 1000000 ))
}
# `timeout` by absolute path: a PATH lookup could resolve to a stalled one.
_gd_to=""
for _c in /usr/bin/timeout /bin/timeout; do [[ -x $_c ]] && { _gd_to=$_c; break; }; done
# SIZE LANE (brief 2026-10-15-extractor-step-budget, § Design A), the body's half. The backstop below hands a
# large input to this script with `--size-lane N`: it becomes the helper, which runs the body as its watched
# child with stdin untouched, so the one full read and the parse happen in the window. N is an argument and
# never the environment, which a settings `env` entry could plant. The whole-text test is the lane's
# pre-filter, over-approximating every arm on the raw JSON (a newline there is the two characters `\n`): a
# large command naming no gh subcommand ends here. Exit 97 past it therefore means the input may name one,
# and the backstop denies. No python3 or helper: the body reads it all and runs unbounded, as before.
if [[ -n "${DHX_GH_BODY:-}" && "${1:-}" == --size-lane ]]; then
  _gd_self=$(readlink -f "${BASH_SOURCE[0]}")
  _gd_lib="${_gd_self%/*}/../../../../dhx/lib/guard_deadline.py"
  if command -v python3 >/dev/null 2>&1 && [[ -f "$_gd_lib" ]]; then
    DHX_GUARD_LABEL=gh-issue-write exec python3 -B "$_gd_lib" run --bytes "$2" -- "$BASH" "$_gd_self" --size-lane-body
  fi
  set -- --size-lane-body
fi
# One byte past lib/guard_deadline.py's INPUT_BYTES and no further: the rest stays on stdin for the body.
if [[ -n "${DHX_GH_BODY:-}" && "${1:-}" == --size-lane-body ]]; then
  INPUT=$(cat)
  _gh_sep='([[:space:]]|\\[nrt])'
  _gd_rc=0
  LC_ALL=C grep -qE "(^|[^[:alnum:]_]|\\\\[nrt])gh${_gh_sep}.*(issue|pr|api)${_gh_sep}" <<< "$INPUT" || _gd_rc=$?
  (( _gd_rc != 1 )) || exit 0
else
  IFS= read -r -d '' -n 524289 INPUT || true
fi

# jq absent -> defensive no-op (cannot parse stdin)
if ! command -v jq >/dev/null 2>&1; then exit 0; fi
# The size lane's parent half: past lib/guard_deadline.py's INPUT_BYTES nothing is parsed or scanned here
# (the steps below lost the verdict from 16 MB at load ~90, 2026-11-01). Bytes, not characters: `local
# LC_ALL=C` scopes the count.
_gd_size() { local LC_ALL=C; _gd_n=${#INPUT}; }
_gd_size
_gh_lane=()
[[ -n "${DHX_GUARD_SUPERVISED:-}${DHX_GH_BODY:-}" ]] || (( _gd_n < 524288 )) || _gh_lane=(--size-lane "$_gd_n")
# Every arm below needs the letters `gh`; JSON spells ASCII letters as themselves, so input without them
# can match nothing: allow before any cost (the exact token test follows the parse, below).
(( ${#_gh_lane[@]} > 0 )) || [[ $INPUT == *gh* ]] || exit 0
# --- The whole-hook deadline backstop (2026-10-16, close review rounds 2 and 3) ---
# The hook runs its own body as a child under `timeout` to 4.6 s after its first line — after the
# helper's 4.5 s verdict limit and the timed reads below, before CC's 5 s hook kill. Close review
# round 2 found a step past the timed ones (the bypass audit read, a FIFO) holding the hook to 6 s;
# timing each step proves only the steps someone thought of, so the bound is on the whole body, and
# (round 3) nothing but builtins runs before it: the parse included. The child is `$BASH` itself and
# `timeout` an absolute path, so no PATH lookup starts it. A body cut there is a host stall: allow
# (operator, 2026-10-16: "Stall allows" — the same allow CC's own timeout gives, now inside the
# deadline). The verdict deadline itself is kept by this shell, not by a binary: the body's output and
# then its exit status arrive on a pipe this shell reads with `read -t` to 4.7 s, so a `timeout` that
# never even starts (a hung disk) still cannot hold the hook. `timeout` remains inside, cutting the
# body's process group at 4.6 s so a blocked grandchild does not outlive the call.
if [[ -z "${DHX_GH_BODY:-}" ]]; then
  _bs_to=()
  [[ -z $_gd_to ]] || _bs_to=("$_gd_to" -k 0.1 "$(_gd_until 4.6)")
  # `set +e` in the substitution: the status line must follow whatever the body exits with.
  if (( ${#_gh_lane[@]} > 0 )); then
    # The feeder holds no descriptor of the hook's but stdin: a host that stays on stdin never holds the verdict.
    exec {_bs_fd}< <(set +e; DHX_GH_BODY=1 "${_bs_to[@]}" "$BASH" "${BASH_SOURCE[0]}" "${_gh_lane[@]}" < <(exec 2>/dev/null; printf '%s' "$INPUT"; exec cat); printf '\n\037rc=%d\n' "$?")
  else
    exec {_bs_fd}< <(set +e; DHX_GH_BODY=1 "${_bs_to[@]}" "$BASH" "${BASH_SOURCE[0]}" <<< "$INPUT"; printf '\n\037rc=%d\n' "$?")
  fi
  _bs_pid=$!
  _bs_lines=()
  while :; do
    _bs_rs=0
    IFS= read -r -t "$(_gd_until 4.7)" -u "$_bs_fd" _bs_l || _bs_rs=$?
    if (( _bs_rs == 0 )); then _bs_lines+=("$_bs_l"); else break; fi
  done
  # read past its deadline (status > 128): a stall the bound itself could not reach — allow now.
  if (( _bs_rs > 128 )); then kill -KILL "$_bs_pid" 2>/dev/null || true; exit 0; fi
  [[ -z $_bs_l ]] || _bs_lines+=("$_bs_l")
  (( ${#_bs_lines[@]} > 0 )) || exit 0  # the stream closed with nothing on it: no verdict to relay
  _bs_rc=${_bs_lines[-1]#$'\037'rc=}
  [[ $_bs_rc =~ ^[0-9]+$ ]] || exit 0  # no status line: the body never reported — treat as a stall
  case $_bs_rc in 124|137|98) exit 0 ;; esac
  # A size-lane cut (helper exit 97): the body's pre-filter passed the input or never finished, so it may name
  # a gh subcommand and its target was not checked. This is the `unsure` of the size lane, denied unjudged.
  if (( _bs_rc == 97 )); then
    _gd_why="this command, over 512 KiB, may name a gh issue, pr or api call and could not be analyzed before the guard's deadline, so its target was not checked; split the call into smaller commands, or run gh outside Claude's Bash tool"
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$_gd_why"
    exit 0
  fi
  unset '_bs_lines[-1]'
  _bs_out=""
  (( ${#_bs_lines[@]} == 0 )) || printf -v _bs_out '%s\n' "${_bs_lines[@]}"
  printf '%s' "${_bs_out%$'\n'}"
  exit "$_bs_rc"
fi

# Parse cwd + command from PreToolUse stdin JSON.
# TWO INDEPENDENT READS — do NOT "simplify" this back to `jq … | @tsv` + `read`. That was
# the shipped idiom from 565b9c4 until 2026-08-03 and it broke the matcher two ways, both
# measured (not theorised) and both silent:
#   1. `@tsv` escapes a real newline/tab into the TWO characters `\`+`n` / `\`+`t`. The
#      character immediately preceding a line-start `gh` therefore became the letter `n`
#      (or `t` under tab indentation) — which IS `[[:alnum:]_]`, so the `(^|[^[:alnum:]_])`
#      anchor below could never match and every covered verb at the start of a continuation
#      line was SILENTLY ALLOWED. Note the predicate is the escaped whitespace char, not
#      "multi-line": `cd /tmp && gh pr edit` on line 2, and a SPACE-indented line-2 call,
#      both matched correctly even before the fix.
#   2. Tab is IFS-*whitespace*, so `read` collapses a leading empty field: an empty `.cwd`
#      shifted the whole command into $CWD and left $CMD empty — MATCHED=0, allow again.
# `$(…)` strips trailing newlines only; interior newlines survive, which is exactly what
# the anchor needs. Same reasoning, same fix, as dhx/dhx-read-dedup.sh:120 (which abandoned
# @tsv for the field-collapse half in its own header note).
# Sibling with the identical defect, fixed in the same commit: dhx/dhx-worktree-bash-guard.sh.
CWD=$(jq -r '.cwd // ""'                <<<"$INPUT" 2>/dev/null || true)
CMD=$(jq -r '.tool_input.command // ""' <<<"$INPUT" 2>/dev/null || true)

# Every arm below needs `gh` then whitespace after a non-word character (the verb arm's repo flag
# starts with whitespace too), so a command without one can match nothing: allow.
_gh_re='(^|[^[:alnum:]_])gh[[:space:]]'
[[ $CMD =~ $_gh_re ]] || exit 0

# --- Match: gh issue|pr MUTATION verb (token-anchored) OR gh api write-method to an
#     issue/PR thread OR a gh api graphql MUTATION (widened 2026-08-03 — see header) ---
# Widened 2026-09-25 (fix 1 of reports/2026-09-25-guard-false-positive-census.md), each shape
# measured SILENT against the prior hook (probe [89]-[105] BITE arms):
#   - a repo flag BETWEEN `gh` and the subcommand (`gh --repo o/r issue …`, `gh -R o/r pr …`) —
#     gh accepts it (verified live), and the old anchor needed `gh issue` adjacent;
#   - api method as `--method=X` or attached `-XPOST` (was space-separated only);
#   - api IMPLICIT POST: gh api sends POST whenever a field flag (-f/-F/--field/--raw-field/
#     --input) is present without an explicit GET — no method token at all;
#   - an api endpoint ENDING at `issues`/`pulls` (the issue-create endpoint), not only `…/`.
# NOT widened: `gh issue delete|lock|unlock|transfer`, `gh pr lock` — each needs maintainer
#   rights on the target, so a foreign one fails at GitHub; an own one is silent anyway.
#
# --- The api arm is judged PER `gh api` INVOCATION (2026-10-09) ---
# Until then its three tests — issue/PR path, explicit write method, field flag without GET — read
# the WHOLE command, so they could be satisfied by DIFFERENT calls. Measured both ways: a REST GET
# on `repos/open-gsd/gsd-core/pulls/999999` beside a read-only `gh api graphql … -F owner=…` DENIED
# (the graphql call's -F was credited to the REST call; the live incident, ci-verdict lane), and a
# `-X GET` on a sibling call EXEMPTED a real implicit POST (the residual this header used to state).
# Now `api_scope` hands the command to the shared extractor (dhx/lib/shell-commands.js, `--json`:
# the simple commands the string will run, quotes / heredocs / bash -c / eval / $( ) honoured) and
# parses each `gh api` call's own words with gh's flag grammar — a value flag consumes its value
# (`--template '-X=GET'` is not a GET), a short cluster ends at its first value flag (`-ifbody=x`
# is `-i -f body=x`), `--` ends flags, the endpoint is the first positional. A call whose endpoint
# is `graphql` is skipped: gh takes exactly one endpoint, so it can never be a REST issue/PR write
# (graphql MUTATIONS stay with the separate whole-command graphql arm below).
# FAIL-CLOSED, three ways. The verdict is `match` (some single call writes -> the arm matches),
# `clean` (no call writes -> the arm does not), or `unsure` -> the PAIRED FALLBACK below, never an
# allow by itself. Unsure is:
#   - the extractor missing, crashing, or reporting the string opaque (`eval "$X"`);
#   - a `gh api` the extractor did not see as a command — counted, not assumed: fewer parsed calls
#     than written `gh api` occurrences (a heredoc later run by `bash /tmp/f`, an echoed string, a
#     comment). Calls whose head the extractor RESOLVED from a variable (`for C in gh …; do $C api`)
#     are not counted: they are alternatives, not text, and once inflated the count past a hidden
#     heredoc write (GPT pre-steer pass, W1); nor are records of a heredoc body's second, unescaped
#     reading (`unescaped`, 2026-10-14): one written `gh api` there parsed twice hid a second one
#     the extractor never saw (fresh-context-11 on brief 1's candidate); nor are records of env -S's
#     GNU split (`split`, brief 2), the second reading of a string the shell reading already counts:
#     `env -S 'gh api user' --jq .login` read both ways hid an ssh-carried write (pass 18). Both stay
#     in the call list, so a write only one reading shows still matches. Every record a pasted
#     reading makes keeps its tag's not-fully-known mark (S2, operator 2026-10-14), even one that
#     repeats a plain call word for word: identical words need not run identically once the paste can
#     define an alias, a function or a lookup path. Accepted cost (operator 2026-10-31): two plain
#     reads beside a pasted `echo "$T"` go to the fallback (pass 19; 0 calls in 60 days).
#     2026-10-31: the pasted-twin waiver and its rebind test withdrawn (four close-review rounds each
#     found a spelling past it) — see git and docs/decisions.md;
#   - a call the words cannot fully describe: any `$` or backtick in a non-graphql call (the
#     extractor leaves top-level `$R` as written and dequotes `'$x'` to the same text, so a literal
#     dollar cannot be told from a live one), a $( ) substitution, an unknown gh flag, a second
#     positional, or arguments appended at runtime (xargs, find -exec);
#   - a command that could BECOME a gh api call at runtime: a `gh` whose subcommand slot is dynamic
#     (a function forwarding "$@") or any command head the extractor could not resolve;
#   - ANY command or process substitution in the raw command (`$(`, a backtick, `<(`, `>(`), and an
#     explicit method outside GET/POST/PATCH/PUT/DELETE/HEAD/OPTIONS. Both added at the close review
#     (2026-10-09, round 1, reports/2026-10-09-close-review-2026-10-09-gh-issue-write-guard-credits-a-
#     sibling-invocations-field-flag-as-implicit-post-evidence/): until 2026-10-09 the extractor
#     dropped its `subst` marker on a word whose FIRST fragment is single-quoted, so
#     `'-XP'$(printf OST)` parsed as method `P` and `'-XGET'$(printf ' -X POST')` as a GET, and both
#     read clean while the pre-change test denied them (fixed: .planning/backlog/shipped/2026-10-09-
#     extractor-drops-subst-marker-on-a-word-opening-single-quoted.md). This check never lets such a
#     command read `clean`; since 2026-11-29 the paired fallback judges it call by call, trusting the
#     marker (operator, F3), and probe [154] fails if the extractor ever drops it again;
#   - a REST endpoint holding a glob character (`*`, `?`, `[`) that matches a path under the call's cwd
#     (or no usable cwd). Found by the close review's round 2: `repos/o/r/issu[e]s/1/comments` reads as
#     no issue path, but bash expands it when that directory exists. Tested the way bash expands it —
#     `compgen -G` from the cwd — so a pattern matching nothing stays literal and judged, as bash leaves
#     it (the `runs?head_sha=…` endpoints of the live incident stay clean).
# THE PAIRED FALLBACK (2026-11-29, `api_fallback`; .planning/backlog/shipped/2026-10-14-gh-issue-write-
#   fallback-any-get-suppresses-field-write.md and …/2026-10-13-gh-issue-write-api-method-completed-at-run-
#   time-not-judged.md). Until then an unsure verdict ran ONE regex over the whole command, so it was wrong
#   both ways: a `-f`/`-F` of ANY command made a read a write (`[ -f x ]`, `rm -f`, `mv -f`, `grep -F` beside a
#   `$( )` — six live refusals 2026-11-25..29, all reads), a `-X GET` on another call cancelled a real post,
#   and a method completed at run time (`-X "$M"`) passed. Now the command is read again by the same
#   extractor in process with its fillTopLevel option (a top-level `$NAME` whose one dominating same-string
#   assignment is literal reads as that value, split as bash splits it; a loop or a conditional assignment
#   reads as one alternative record per value; a value completed at run time stays unknown), and each
#   `gh api` record is judged on its OWN words:
#   - `may` (could reach an issue/PR/advisory endpoint): the endpoint matches the path, or it is not fully
#     known and its literal text before the first `$` or backtick names no other collection under
#     `repos/OWNER/REPO/` (`…/actions/runs/$N` cannot; `$E`, `repos/$O/…` can);
#   - THE DEFAULT READING (2026-11-29, operator F1 "Judge both readings"; .planning/backlog/shipped/2026-11-29-
#     gh-issue-write-subshell-default-method-and-operator-adjacent-field-flag-pass.md): the filled reading
#     credits an assignment bash never carries out of its `( … )`, so `(M=GET); gh api … -X "${M:-POST}"` read
#     as a GET and `(F=--paginate); gh api … "${F:--f}" body=x` as a read while bash sends POST / `-f body=x`.
#     So each record is ALSO parsed with every simple default form in its words as written (`src`) put in as
#     its default text: if that reading writes on a path the call `may` reach (or its own endpoint is an issue
#     path) the call is `own`, and a run-time method in it is `method`. A default the rewrite cannot read (one
#     holding a brace, `$`, a quote or a backslash: `"${F:-"-f"}"`) leaves the call `method`. Price: a read whose
#     name IS set at top level and whose default writes (`M=GET; … -X "${M:-POST}"`, bash sends GET) is
#     refused, 0 in 60 days — the records carry no frame for the assignment that reached them (the open brief
#     2026-10-14-extractor-paste-execution-order-and-frames owns that). An unset `-X "${M:-GET}"` stays a GET
#     (the 2026-10-13 decline stands, operator F2: a write only if the shell inherits M=POST). A substituted
#     default is one word; bash may split it, which can only add a field flag the reading already counts;
#   - `own` (outranks the rest): `may` and a literal write method, or a field flag with no GET in that call,
#     or a default reading that writes (above);
#   - `method`: `may` and a method completed at run time or outside the seven literal ones, or a default the
#     rewrite cannot read -> the "cannot tell" refusal, which names no override (operator, F2);
#   - `import`: a call NOT fully known (an unknown or `$`-holding word, a substitution in its words, an
#     unknown flag, a second positional, xargs / find -exec, a variable-resolved head, a pasted, unescaped
#     or split record) that is `may` counts the WHOLE command's write-method text and field-flag text
#     (`IMPORT_FIELD_RE`: a `-f` after a quote or `=` too, and one ending at `;` `&` `|` `)` `<` `>` or a
#     backtick; under any `IFS=` assignment any `-f`/`-F`), with only its own GET exempting: such a call's
#     arguments may arrive from anywhere (`"$@"` from a function's callers, `$_`, `set --`, a here-string
#     read, an unquoted split, `xargs` appending to a trailing `-f;`);
#   - `whole`: an opaque string, a dynamic `gh` subcommand or command head, or fewer placed calls than
#     written `gh api` text -> `api_write_whole`, the whole-command test with NO GET exemption (a GET there
#     cannot be paired to its call) and a run-time method counted as a write;
#   - else `clean` (a glob endpoint matching under the cwd turns it `whole`, as above).
#   Any failure of the filled reading, a deadline cut of either kind included, is `whole`: before this an
#   unsure command got the whole-command test with no process at all.
# PRICE, stated (measured 2026-11-29 on 60 days of calls, 4,388 entering this arm, base vs this change): 17
#   refused reads allowed, no real post moved to allowed; 8 new refusals, 7 of them commands that only
#   quote `gh api` text (their old allow came from a quoted `-X GET`), 1 a read whose repository comes from
#   substitutions beside a graphql call's `-f`. Still refused, and accepted (operator, F1): a read whose OWN
#   words hold a run-time value beside any `-f`/`-F` (`--jq "$(…)"` beside `[ -f x ]`; 2 in 60 days): the
#   extractor's records carry no quoting, so `"$(…)"` cannot be told from an unquoted `$(…)` that splits
#   into `-f body=x`; and a GET read with query fields beside quoted `gh api` text (0 in 60 days). Every
#   option trusts the extractor's reading of which words belong to which command: a misparse that hands
#   gh-bound text to another command fails open, as on the precise path; an inherited function, alias or
#   PATH wrapper with no `gh api` text in the string is invisible. The read advice (`API_FALLBACK=1`) is
#   split-only, never `-X GET`. Hook time p50/p99 0.144/0.173 s -> 0.154/0.316 s on that corpus.
#   The 2026-11-29 default reading and operator end class moved no verdict of the 4,420 calls of the next
#   60-day corpus the arm entered (reports/2026-11-29-presteer-gh-issue-write-default-method-and-operator-
#   flag-evidence/); still refused and accepted: a read beside another program's flag that ends at one of
#   those characters, when the read itself is unsure (`grep -F</dev/null; gh api … --jq "$(printf .)"`).
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-29-presteer-gh-issue-write-read-false-deny-evidence/presteer-release-1.json
presteer-evidence: reports/2026-11-29-presteer-gh-issue-write-fallback-per-call-evidence/presteer-release-1.json
presteer-evidence: reports/2026-11-29-presteer-gh-issue-write-default-method-and-operator-flag-evidence/presteer-release-1.json
PRESTEER_EVIDENCE
# The extractor path is fixed to the tree this hook was DELIVERED in (repo or deployed copy) with
#   NO environment override — unlike dhx/dhx-git-destructive-guard.sh's DHX_SHELL_COMMANDS_CLI: an
#   inherited variable could point it at a parser that always says `clean`, the soft-mode door the
#   OWN_OWNERS note below refuses. Probes copy the hook into a scratch tree instead.
# OWNER resolution below still reads the whole command (census item 1 of
#   reports/2026-09-25-guard-false-positive-census.md, deliberately out of scope here).
MATCHED=0
MATCH_ARM=""
API_FALLBACK=0  # 1: the paired fallback read the whole command (read advice below); method: a run-time method was the only write evidence
Q="[\"']"
REPOFLAG='([[:space:]]+(-R[[:space:]]*|--repo([[:space:]]+|=))[^[:space:]]+)*'
FIELDFLAG='(^|[[:space:]])(-f|-F|--field|--raw-field|--input)([[:space:]=;&|)<>`]|$)|(^|[[:space:]])-[fF][A-Za-z0-9_]+='
# `security-advisories` joined 2026-11-23: a private advisory report, a comment on its thread, a comment
# edit and an advisory edit were all ALLOWED raw from the Bash tool (measured at c62117a8) while the same
# write on an issue thread was denied. Private text is where an ungated write costs most; the sanctioned
# route is /dhx:upstream advisory (cross-repo scripts/upstream/advisory-send.sh, invisible here like every
# driver). The alternation feeds the per-invocation jq judge, the paired fallback's and its whole-command test.
ISSUE_PATH_RE="(^|[^[:alnum:]_])repos/[^[:space:]/]+/[^[:space:]/]+/(issues|pulls|security-advisories)([/?[:space:]\"']|\$)"
SHELL_COMMANDS_CLI="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../../../../dhx/lib/shell-commands.js"
GUARD_DEADLINE="${SHELL_COMMANDS_CLI%/*}/guard_deadline.py"
# shellcheck disable=SC2016  # a jq program: its `$` are jq's, not the shell's
API_VERDICT_JQ='
  def dyn: test("[$`]");
  def isgh: ((.words[0] // "") | split("/") | last) == "gh";
  def ghapi: isgh and (.words[1] // "") == "api";
  def resolved_head: any((.via // [])[]; test("^\\$[A-Za-z_{]"));
  def long_val: ["method", "field", "raw-field", "header", "jq", "template", "preview", "input", "hostname", "cache"];
  def long_bool: ["include", "paginate", "slurp", "silent", "verbose", "help"];
  def short_val: ["X", "f", "F", "H", "q", "t", "p"];
  def short_bool: ["i", "h"];
  def note($flag; $v):
    if $flag == "method" or $flag == "X" then .methods += [$v]
    elif ($flag | IN("field", "raw-field", "input", "f", "F")) then .field = true
    else . end;
  def parse($a):
    def short($w; $k; $i; $s):
      if $k >= ($w | length) then {s: $s, next: ($i + 1)}
      else $w[$k:$k + 1] as $c
      | if (short_bool | index([$c])) then short($w; $k + 1; $i; $s)
        elif (short_val | index([$c])) then
          ($w[$k + 1:] | sub("^="; "")) as $rest
          | if $rest != "" then {s: ($s | note($c; $rest)), next: ($i + 1)}
            elif $i + 1 < ($a | length) then {s: ($s | note($c; $a[$i + 1])), next: ($i + 2)}
            else {s: ($s | .unk = true), next: ($i + 1)} end
        else {s: ($s | .unk = true), next: ($i + 1)} end end;
    def go($i; $s):
      if $i >= ($a | length) then $s
      else $a[$i] as $w
      | if $s.dd or ($w | startswith("-") | not) or $w == "-" then
          go($i + 1; $s | (if .npos == 0 then .ep = $w else . end) | .npos += 1)
        elif $w == "--" then go($i + 1; $s | .dd = true)
        elif ($w | startswith("--")) then
          ($w[2:] | split("=")) as $kv
          | if (long_val | index([$kv[0]])) then
              if ($kv | length) > 1 then go($i + 1; $s | note($kv[0]; $kv[1:] | join("=")))
              elif $i + 1 < ($a | length) then go($i + 2; $s | note($kv[0]; $a[$i + 1]))
              else go($i + 1; $s | .unk = true) end
            elif (long_bool | index([$kv[0]])) then go($i + 1; $s)
            else go($i + 1; $s | .unk = true) end
        else short($w; 1; $i; $s) as $r | go($r.next; $r.s) end end;
    go(0; {ep: null, npos: 0, methods: [], field: false, unk: false, dd: false});
  [ .commands[] | select(ghapi)
    | .words[2:] as $a | parse($a) as $p
    | select($p.ep != "graphql" or $p.unk)
    | { ep: ($p.ep // ""),
        unknown: ($p.unk or $p.npos != 1 or any($a[]; dyn) or resolved_head
                  or any($p.methods[]; test("^(GET|POST|PATCH|PUT|DELETE|HEAD|OPTIONS)$"; "i") | not)
                  or ((.subst // []) | length) > 0 or .unresolvedAt != null
                  or any((.via // [])[]; . == "xargs" or startswith("find "))),
        write: ((($p.ep // "") | test($path))
                and (any($p.methods[]; test("^(POST|PATCH|PUT|DELETE)$"; "i"))
                     or (($p.methods | length) == 0 and $p.field))) } ] as $calls
  | any(.commands[]; (isgh and (.words[1] // "$" | dyn)) or ((.words[0] // "") | dyn)) as $latent
  | ([.commands[] | select(ghapi and ((.alt // false) | not) and ((.unescaped // false) | not) and ((.split // false) | not) and (resolved_head | not))] | length) as $seen
  | if any($calls[]; .write) then "match"
    elif ((.opaque // []) | length) > 0 or any($calls[]; .unknown) or $latent or $seen < $raw then "unsure"
    else ("clean", ($calls[] | .ep | select(test("[*?\\[]")))) end'
# api_scope -> prints match | clean | unsure (see the block above). Every failure prints unsure.
# The jq stage prints `clean` followed by any REST endpoint holding a glob character, one per line.
api_scope() {
  local raw verdict rc
  if ! command -v node >/dev/null 2>&1 || [ ! -f "$SHELL_COMMANDS_CLI" ]; then echo unsure; return; fi
  # A substitution anywhere may splice text into a gh api word the extractor reports as literal.
  case "$CMD" in *'$('*|*'`'*|*'<('*|*'>('*) echo unsure; return ;; esac
  # Counted WITHOUT the trailing-space anchor the arm uses, so it can only over-count (-> unsure).
  raw=$(grep -oE '(^|[^[:alnum:]_])gh[[:space:]]+api' <<< "$CMD" | wc -l) || raw=999
  # The extractor and the jq verdict run under the whole-guard deadline (2026-10-15; decisions.md
  # § "Brief 1's follow-ups ruled … (2026-10-14)" item 2): cut 3.5 s after the first line. A cut the
  # INPUT caused (helper exit 97) is `unsure`, the paired fallback, never a deny of its own; a
  # cut the HOST caused (exit 98) reads `clean` — the api arm stays open on a host stall, as the other
  # two guards do and as CC's own 5 s timeout did (operator, 2026-10-16: "Stall allows"; before, any
  # cut was `unsure` and the fallback denied read-only calls under host load). Without python3 or the
  # helper the pipeline runs unbounded, as before.
  # shellcheck disable=SC2016  # $1-$4 belong to the inner bash
  local pipe='node "$1" --json 2>/dev/null | jq -r --arg path "$2" --argjson raw "$3" "$4" 2>/dev/null'
  if command -v python3 >/dev/null 2>&1 && [ -f "$GUARD_DEADLINE" ]; then
    verdict=$(DHX_GUARD_LABEL=gh-issue-write python3 -B "$GUARD_DEADLINE" run --bytes "$_gd_n" -- \
                "$BASH" -c "set -o pipefail; $pipe" _ "$SHELL_COMMANDS_CLI" "$ISSUE_PATH_RE" "$raw" "$API_VERDICT_JQ" \
                <<< "$CMD" 2>/dev/null); rc=$?
    case $rc in 0) ;; 98) verdict=clean ;; *) verdict=unsure ;; esac
  else
    verdict=$("$BASH" -c "set -o pipefail; $pipe" _ "$SHELL_COMMANDS_CLI" "$ISSUE_PATH_RE" "$raw" "$API_VERDICT_JQ" \
                <<< "$CMD") || verdict=unsure
  fi
  case "${verdict%%$'\n'*}" in
    match) echo match ;;
    clean)
      while IFS= read -r ep; do
        [ -n "$ep" ] || continue
        if [ -z "$CWD" ] || [ ! -d "$CWD" ] \
           || [ -n "$(cd "$CWD" 2>/dev/null && compgen -G "$ep" 2>/dev/null | head -n 1)" ]; then
          echo unsure; return
        fi
      done < <(tail -n +2 <<< "$verdict")
      echo clean ;;
    *) echo unsure ;;
  esac
}
# Write-method text anywhere in the command: a literal POST/PATCH/PUT/DELETE, or a method completed at run
# time (`-X "$M"`, `--method=$M`, `-X$(…)`, a backtick).
WRITE_METHOD_TEXT_RE="(-X[[:space:]]*|--method([[:space:]]+|=))${Q}?((POST|PATCH|PUT|DELETE)([^[:alnum:]]|\$)|[\$\`])"
# A field flag anywhere in the command, after any character bash could split on or quote with (`"-f body`,
# `'-F k=v`, `=-f x`), and followed by a space, `=`, the end, or a character that ends the word for bash
# (`;` `&` `|` `)` `<` `>` or a backtick: `xargs gh api … -f; true`, `$(echo -f) body=x`, `-f>out`) — never a
# quote, so `awk -F'\t'` is no field flag: what a call holding a value completed at run time imports
# (`read A <<< "-f body=x"; gh api … $A`). FIELDFLAG (the whole-command test) shares the end class and keeps
# its narrower start, a space or the start of text (2026-11-29, operator F3: no write found needs it wider).
IMPORT_FIELD_RE='(^|[^[:alnum:]_-])(-f|-F|--field|--raw-field|--input)([[:space:]=;&|)<>`]|$)|(^|[^[:alnum:]_-])-[fF][A-Za-z0-9_]+='
# The whole-command test, for gh api text the paired fallback cannot place. A GET exempts nothing here: it
# cannot be paired to the call it belongs to.
api_write_whole() {
  grep -qE "$ISSUE_PATH_RE" <<< "$CMD" \
    && { grep -qiE "$WRITE_METHOD_TEXT_RE" <<< "$CMD" || grep -qE "$FIELDFLAG" <<< "$CMD"; }
}
# The filled reading: the same extractor, in process, with its fillTopLevel option (a top-level `$NAME` whose
# one dominating same-string assignment is literal reads as that value; a loop or a conditional assignment
# reads as one alternative per value; a value completed at run time stays unknown) and its srcWords option (a
# filled record also carries `src`, its words as written, which the DEFAULT READING below re-parses).
FILLED_NODE='const L=require(process.argv[1]);let s="";process.stdin.setEncoding("utf8");process.stdin.on("data",(c)=>{s+=c;});process.stdin.on("end",()=>{const r=L.extractCommands(s,{fillTopLevel:true,srcWords:true});const p=({words,src,via,alt,unresolvedAt,subst,unknown,unescaped,split,pasted})=>({words,src,via,alt,unresolvedAt,subst,unknown,unescaped,split,pasted});process.stdout.write(JSON.stringify({commands:r.commands.map(p),opaque:r.opaque}));});'
# shellcheck disable=SC2016  # a jq program: its `$` are jq's, not the shell's
FALLBACK_JQ='
  def dyn: test("[$`]");
  def isgh: ((.words[0] // "") | split("/") | last) == "gh";
  def ghapi: isgh and (.words[1] // "") == "api";
  def resolved_head: any((.via // [])[]; test("^\\$[A-Za-z_{]"));
  def long_val: ["method", "field", "raw-field", "header", "jq", "template", "preview", "input", "hostname", "cache"];
  def long_bool: ["include", "paginate", "slurp", "silent", "verbose", "help"];
  def short_val: ["X", "f", "F", "H", "q", "t", "p"];
  def short_bool: ["i", "h"];
  def note($flag; $v; $vi):
    if $flag == "method" or $flag == "X" then .methods += [$v] | .mi += [$vi]
    elif ($flag | IN("field", "raw-field", "input", "f", "F")) then .field = true
    else . end;
  def parse($a):
    def short($w; $k; $i; $s):
      if $k >= ($w | length) then {s: $s, next: ($i + 1)}
      else $w[$k:$k + 1] as $c
      | if (short_bool | index([$c])) then short($w; $k + 1; $i; $s)
        elif (short_val | index([$c])) then
          ($w[$k + 1:] | sub("^="; "")) as $rest
          | if $rest != "" then {s: ($s | note($c; $rest; $i)), next: ($i + 1)}
            elif $i + 1 < ($a | length) then {s: ($s | note($c; $a[$i + 1]; $i + 1)), next: ($i + 2)}
            else {s: ($s | .unk = true), next: ($i + 1)} end
        else {s: ($s | .unk = true), next: ($i + 1)} end end;
    def go($i; $s):
      if $i >= ($a | length) then $s
      else $a[$i] as $w
      | if $s.dd or ($w | startswith("-") | not) or $w == "-" then
          go($i + 1; $s | (if .npos == 0 then .ep = $w | .epi = $i else . end) | .npos += 1)
        elif $w == "--" then go($i + 1; $s | .dd = true)
        elif ($w | startswith("--")) then
          ($w[2:] | split("=")) as $kv
          | if (long_val | index([$kv[0]])) then
              if ($kv | length) > 1 then go($i + 1; $s | note($kv[0]; $kv[1:] | join("="); $i))
              elif $i + 1 < ($a | length) then go($i + 2; $s | note($kv[0]; $a[$i + 1]; $i + 1))
              else go($i + 1; $s | .unk = true) end
            elif (long_bool | index([$kv[0]])) then go($i + 1; $s)
            else go($i + 1; $s | .unk = true) end
        else short($w; 1; $i; $s) as $r | go($r.next; $r.s) end end;
    go(0; {ep: null, epi: null, npos: 0, methods: [], mi: [], field: false, unk: false, dd: false});
  # THE DEFAULT READING: each simple ${N:-d} ${N-d} ${N:=d} ${N=d} in the words as written, put in as d.
  def dflt: gsub("\\$\\{[A-Za-z0-9_]+:?[-=](?<d>[^{}$`\"\u0027\\\\]*)\\}"; "\(.d)");
  [ .commands[] | select(ghapi)
    | .words[2:] as $a | parse($a) as $p
    | ((.src // [])[2:]) as $sa | ([$sa[] | dflt]) as $da
    | (if ($sa | length) > 0 and $da != $sa then parse($da) else null end) as $pd
    | [((.unknown // []) + (.subst // []))[] | . - 2] as $u
    | select($p.ep != "graphql" or $p.unk or any($u[]; . == $p.epi))
    | (($p.ep == null) or any($u[]; . == $p.epi) or ($p.ep | dyn)) as $epx
    | { ep: ($p.ep // ""), glob: (($p.ep // "") | test("[*?\\[]")),
        may: ((($p.ep // "") | test($path)) or ($epx and ((($p.ep // "") | capture("^(?<pre>[^$`]*)").pre | test("(^|[^[:alnum:]_])repos/[^/]+/[^/]+/[^/]+/") | not)))),
        known: ((($u | length) == 0) and ($p.unk | not) and $p.npos == 1 and (any($a[]; dyn) | not)
                and (resolved_head | not) and .unresolvedAt == null
                and ((.pasted // false) or (.unescaped // false) or (.split // false) | not)
                and (any((.via // [])[]; . == "xargs" or startswith("find ")) | not)),
        wm: any($p.methods[]; test("^(POST|PATCH|PUT|DELETE)$"; "i")),
        dm: (any($p.methods[]; (test("^(GET|POST|PATCH|PUT|DELETE|HEAD|OPTIONS)$"; "i") | not) or dyn)
             or any($p.mi[]; . as $m | any($u[]; . == $m))),
        get: any($p.methods[]; test("^GET$"; "i")),
        field: $p.field,
        dmay: ($pd != null and (($pd.ep // "") | test($path))),
        dw: ($pd != null
             and (any($pd.methods[]; test("^(POST|PATCH|PUT|DELETE)$"; "i"))
                  or ($pd.field and (any($pd.methods[]; test("^GET$"; "i")) | not)))),
        ux: ((if ($sa | length) > 0 then $da else $a end) | any(.[]; test("\\$\\{[A-Za-z0-9_]+:?[-=]"))),
        ddm: ($pd != null and any($pd.methods[]; (test("^(GET|POST|PATCH|PUT|DELETE|HEAD|OPTIONS)$"; "i") | not) or dyn)) } ] as $calls
  | any(.commands[]; (isgh and (.words[1] // "$" | dyn)) or ((.words[0] // "") | dyn)) as $latent
  | ([.commands[] | select(ghapi and ((.alt // false) | not) and ((.unescaped // false) | not) and ((.split // false) | not) and (resolved_head | not))] | length) as $seen
  | if any($calls[]; (.may and (.wm or (.field and (.get | not)))) or ((.may or .dmay) and .dw)) then "own"
    elif any($calls[]; (.may and (.dm or .ux)) or ((.may or .dmay) and .ddm)) then "method"
    elif any($calls[]; (.known | not) and .may and ($wm or ($wf and (.get | not)))) then "import"
    elif ((.opaque // []) | length) > 0 or $latent or $seen < $raw then "whole"
    else ("clean", ($calls[] | select(.glob) | .ep)) end'
# api_fallback -> own | method | import | whole | clean: the PAIRED FALLBACK for an unsure verdict (see the
# api-arm header). A verified write (`own`) outranks a run-time method. Every failure prints whole.
api_fallback() {
  local raw verdict wf=false wm=false
  if ! command -v node >/dev/null 2>&1 || [ ! -f "$SHELL_COMMANDS_CLI" ]; then echo whole; return; fi
  raw=$(grep -oE '(^|[^[:alnum:]_])gh[[:space:]]+api' <<< "$CMD" | wc -l) || raw=999
  grep -qE "$IMPORT_FIELD_RE" <<< "$CMD" && wf=true
  # Under an IFS assignment a field flag may end at any character (`F='-f,body=x'`), so any -f/-F counts.
  grep -qE '(^|[^[:alnum:]_])IFS=' <<< "$CMD" && grep -qE '(^|[^[:alnum:]_-])(-f|-F|--field|--raw-field|--input)' <<< "$CMD" && wf=true
  grep -qiE "$WRITE_METHOD_TEXT_RE" <<< "$CMD" && wm=true
  # The filled reading runs under the same whole-guard deadline as api_scope. Any cut, host-caused (98)
  # included, is `whole`: before 2026-11-29 an unsure command got the whole-command test with no process at
  # all, so a stall here keeps that; the 2026-10-16 "stall allows" ruling governs api_scope's cut, unchanged.
  # shellcheck disable=SC2016  # $1-$7 belong to the inner bash
  local pipe='node -e "$1" "$2" 2>/dev/null | jq -r --arg path "$3" --argjson raw "$4" --argjson wf "$5" --argjson wm "$6" "$7" 2>/dev/null'
  if command -v python3 >/dev/null 2>&1 && [ -f "$GUARD_DEADLINE" ]; then
    verdict=$(DHX_GUARD_LABEL=gh-issue-write python3 -B "$GUARD_DEADLINE" run --bytes "$_gd_n" -- \
                "$BASH" -c "set -o pipefail; $pipe" _ "$FILLED_NODE" "$SHELL_COMMANDS_CLI" "$ISSUE_PATH_RE" "$raw" \
                "$wf" "$wm" "$FALLBACK_JQ" <<< "$CMD" 2>/dev/null) || verdict=whole
  else
    verdict=$("$BASH" -c "set -o pipefail; $pipe" _ "$FILLED_NODE" "$SHELL_COMMANDS_CLI" "$ISSUE_PATH_RE" "$raw" \
                "$wf" "$wm" "$FALLBACK_JQ" <<< "$CMD") || verdict=whole
  fi
  case "${verdict%%$'\n'*}" in
    method|own|import) echo "${verdict%%$'\n'*}" ;;
    clean)
      while IFS= read -r ep; do
        [ -n "$ep" ] || continue
        if [ -z "$CWD" ] || [ ! -d "$CWD" ] \
           || [ -n "$(cd "$CWD" 2>/dev/null && compgen -G "$ep" 2>/dev/null | head -n 1)" ]; then
          echo whole; return
        fi
      done < <(tail -n +2 <<< "$verdict")
      echo clean ;;
    *) echo whole ;;
  esac
}
api_write() {
  case "$(api_scope)" in
    match) return 0 ;;
    clean) return 1 ;;
  esac
  case "$(api_fallback)" in
    own) return 0 ;;
    method) API_FALLBACK=method; return 0 ;;
    import) API_FALLBACK=1; return 0 ;;
    clean) return 1 ;;
    *) api_write_whole && API_FALLBACK=1 ;;
  esac
}
if grep -qE "(^|[^[:alnum:]_])gh${REPOFLAG}[[:space:]]+(issue[[:space:]]+(create|comment|edit|close|reopen)|pr[[:space:]]+(comment|edit|review|close|reopen|merge|ready))([[:space:]]|\$)" <<< "$CMD"; then
  MATCHED=1; MATCH_ARM=verb
elif grep -qE '(^|[^[:alnum:]_])gh[[:space:]]+api([[:space:]]|$)' <<< "$CMD" && api_write; then
  MATCHED=1; MATCH_ARM=api
elif grep -qE '(^|[^[:alnum:]_])gh[[:space:]]+api[[:space:]]+graphql([[:space:]]|$)' <<< "$CMD" \
     && grep -qE '(^|[^[:alnum:]_])mutation([^[:alnum:]_]|$)' <<< "$CMD"; then
  MATCHED=1; MATCH_ARM=graphql
fi
[ "$MATCHED" = "1" ] || exit 0

# --- Resolve the target owners: the UNION of every source (2026-09-25) ---
# Each rung below APPENDS to $OWNERS; none short-circuits another. Until 2026-09-25 this was a
# precedence ladder — each later rung ran only `if [ -z "$OWNER" ]`, and each rung took only
# its FIRST match — so an own-looking hit on an early rung hid every foreign signal after it.
# Verified holes that shape had (all now denied, probe [89]-[101]): `--repo=` and attached
# `-R` never parsed at all; `GH_REPO` was never read; an own `--repo` in one call exempted a
# foreign `--repo` in the next call of the same command; an own positional URL exempted a
# foreign-origin cwd. Appending can only add denies, never remove one.
OWNERS=""
# 1. explicit repo flags — EVERY occurrence, every spelling gh accepts: `--repo o/r`,
#    `--repo=o/r`, `-R o/r`, `-Ro/r`, quoted or not. A `HOST/OWNER/REPO` value resolves the
#    host as the owner and so denies (fail-closed; the value form is rare and the deny names it).
#    The owner is taken by STRIPPING the flag prefix, never by a trailing character class:
#    `[A-Za-z0-9_.-]+/$` also swallows an attached `-R` (the class contains `-`), turning
#    `-R0xdhx/…` into owner `-R0xdhx` — measured, probe [109], and it had made [90] pass by
#    accident rather than by parse.
OWNERS+=$'\n'$(grep -oE "(--repo([[:space:]]+|=)|(^|[[:space:]])-R[[:space:]]*)${Q}?[A-Za-z0-9_.-]+/" <<< "$CMD" 2>/dev/null \
          | sed -E "s/^.*(--repo([[:space:]]+|=)|-R[[:space:]]*)${Q}?//; s|/\$||" || true)
# 1b. GH_REPO — gh's own override, read from BOTH places it can come from: an assignment in
#     the command (`GH_REPO=o/r gh …`, `export GH_REPO=o/r`) and the environment this hook
#     inherits, which is the environment the tool call's gh would inherit too.
OWNERS+=$'\n'$(grep -oE "(^|[^[:alnum:]_])GH_REPO=${Q}?[A-Za-z0-9_.-]+/" <<< "$CMD" 2>/dev/null \
          | grep -oE '[A-Za-z0-9_.-]+/$' | tr -d '/' || true)
if [ -n "${GH_REPO:-}" ]; then OWNERS+=$'\n'"${GH_REPO%%/*}"; fi
# 2. gh api path shape: repos/<owner>/<name>/… — SCOPED TO THE api ARM (2026-08-25).
#    This rung reads a path, and a path is only an ownership signal on the arm that
#    matched ON a path. It used to run for every arm, which broke BOTH ways and both
#    were measured, not theorised:
#      - FALSE DENY: a purely local file write whose command merely contained
#        `repos/cross-repo/scripts/…` — a directory under ~/repos, never a GitHub
#        account — resolved OWNER=cross-repo, missed OWN_OWNERS and denied a write
#        whose real destination was an own repo. Twice in one session, the second time
#        on the probe written to characterise the first.
#      - FALSE ALLOW (the worse half, and the one nobody had found): a FOREIGN
#        `issue comment` from a FOREIGN checkout whose --body prose mentioned
#        `repos/0xdhx/…` resolved an OWN owner out of the prose and was SILENTLY
#        ALLOWED. Same failure mode the positional-URL rung was added for on
#        2026-08-02 ("a FOREIGN target resolved to an OWN owner and the deny silently
#        no-opped"), living on a different rung.
#    Strict no-op for the api arm: that arm already REQUIRES a literal
#    `repos/<o>/<r>/(issues|pulls)/`, so every command it matched resolves the same
#    owner as before. The issue/pr verbs take a number, a URL or --repo — never a
#    filesystem path — so nothing legitimate is lost on the verb arm.
#    STATED RESIDUAL: a foreign target supplied DYNAMICALLY (e.g. a `$(cat …)` whose
#    file happens to live under a `repos/` directory) denied here by accident before
#    and now falls to the cwd-origin rung. That coverage was incidental — the same
#    call with the file anywhere outside `repos/` already allowed — and owner resolution reads
#    the raw command, so it is blind to a target a `$(…)` supplies at runtime (docs/backlog.md
#    `gh-write-dynamic-target-ownership`).
if [ "$MATCH_ARM" = "api" ]; then
  OWNERS+=$'\n'$(grep -oE '(^|[^[:alnum:]_])repos/[A-Za-z0-9_.-]+/' <<< "$CMD" 2>/dev/null \
            | sed -E 's|.*repos/||; s|/$||' || true)
fi
# 3. positional target URL: https://github.com/<owner>/<repo>/...
#    Added 2026-08-02. Without this branch a positional issue/PR URL resolved NOTHING
#    here and fell through to the cwd's origin — so from a fork checkout (origin
#    0xdhx/...) a FOREIGN target resolved to an OWN owner and the deny silently
#    no-opped. That was a live bypass of the hard deny, not a theoretical one; a revise
#    worktree IS such a cwd. Must precede the cwd fallback.
#    Deliberately loose: any github.com/<owner>/<repo> in the command counts, including
#    one quoted inside --body. That over-matches (a foreign link in prose denies a write
#    aimed at the cwd's own repo) and over-matching is the correct direction — the deny
#    message already tells the operator to pass --repo explicitly, which outranks this.
#    CASE-INSENSITIVE (2026-11-23): hostnames are, and gh accepts `https://GitHub.com/<o>/…` as a
#    target, so a case-sensitive match let a FOREIGN positional URL spelled GitHub.com fall through
#    to an own cwd origin and be SILENTLY ALLOWED (close review of the skills advisory-route brief,
#    round 3; probe [39c]/[39d], [AD13]).
OWNERS+=$'\n'$(grep -oiE 'github\.com/[A-Za-z0-9_.-]+/' <<< "$CMD" 2>/dev/null \
            | sed -E 's|.*[Gg][Ii][Tt][Hh][Uu][Bb]\.[Cc][Oo][Mm]/||; s|/$||' || true)
# 4. the cwd's origin remote — ALWAYS joins (2026-09-25; was a fallback). A bare issue number
#    targets this repo, and a flag or URL that only APPEARS in body prose cannot be told from a
#    real one without tokenizing, so the cwd is evidence even when other rungs resolved.
#    The read is host I/O, not input-scaled, so it is bounded by the whole-guard verdict cutoff
#    (4.5 s after the first line, less 0.3 s to emit): a read the host stalls past it is a host
#    stall (2026-10-16 close review: a blocked git config read held the hook past 6 s). The stall
#    allows only when no other rung named a foreign owner (below) — a foreign owner the command's
#    own text resolves still denies, on that text alone.
ORIGIN_STALLED=0
if [ -n "$CWD" ] && [ -d "$CWD" ]; then
  if [[ -n $_gd_to ]]; then
    _gd_rc=0  # captured through `||`: the hook runs under `set -e`, and a bare failing assignment exits it
    ORIGIN=$("$_gd_to" -k 0.1 "$(_gd_until 4.2)" git -C "$CWD" remote get-url origin 2>/dev/null) || _gd_rc=$?
    case $_gd_rc in 124|137) ORIGIN=""; ORIGIN_STALLED=1 ;; esac
  else
    ORIGIN=$(git -C "$CWD" remote get-url origin 2>/dev/null || true)
  fi
  # git@github.com:owner/repo.git | https://github.com/owner/repo(.git)
  OWNERS+=$'\n'$(sed -E 's|^[^:]+://[^/]+/||; s|^[^@]+@[^:]+:||; s|/.*$||' <<< "$ORIGIN" 2>/dev/null || true)
fi

# Own-owner target -> silent allow, ONLY when every resolved owner is own. No marker, no
# bypass, no friction (the upstream discipline is about OTHER maintainers' repos). GitHub
# owners are case-insensitive, so the comparison is too. $OWNER ends up as the FIRST foreign
# owner (named in the deny and the audit line), or empty when nothing resolved at all.
OWNER=""
RESOLVED=0
while IFS= read -r o; do
  [ -n "$o" ] || continue
  RESOLVED=1
  is_own=0
  for own in $OWN_OWNERS; do [ "${o,,}" = "${own,,}" ] && is_own=1; done
  if [ "$is_own" = 0 ] && [ -z "$OWNER" ]; then OWNER="$o"; fi
done <<< "$OWNERS"
if [ "$RESOLVED" = 1 ] && [ -z "$OWNER" ]; then exit 0; fi
# The origin read stalled and nothing else named a foreign owner: a host stall, fail-open.
if [ "$ORIGIN_STALLED" = 1 ] && [ -z "$OWNER" ]; then exit 0; fi

# --- Gated-path check: fresh /dhx:upstream marker OR AUDITED deliberate-bypass window ---
# The bypass branch requires POSITIVE EVIDENCE that the audited script ran for THIS session
# inside the TTL -- a marker mtime is not that evidence. Before 2026-09-20 this branch read
# the marker's mtime alone, and `touch` is in the settings allow list while
# $CLAUDE_CODE_SESSION_ID is exported into every tool subprocess (HP-043) and the marker
# directory path is printed verbatim in this gate's own deny message. So the window could be
# opened by a one-token command that wrote nothing to the audit log and named nothing
# recognisable in the transcript: of the three properties dhx-upstream-bypass.sh claims --
# LOUD, LOGGED, SHORT -- only SHORT actually survived.
# Now BOTH must hold: the per-session marker is fresh AND the audit log's last line for this
# session is inside the same window. The script writes both, in that order; `touch` writes
# neither. This does not make the hatch harder to open on purpose -- nothing can, there being
# no human-only channel in this session model -- it makes a defection leave a record in the
# file that gets reviewed, which is the whole security argument.
# TIMESTAMP SOURCE is the log line's own `date -Is` field, NOT the log file's mtime: mtime
# is a property of the last write by ANY session, so a peer session opening its own window
# would refresh it for everyone.
# FAIL-CLOSED throughout: log unreadable, no line for this session, an unparseable timestamp,
# or a future-dated one -> the branch does not allow, and the deny below routes as usual.
# The `find ... -mmin` form is LOAD-BEARING and must not become a relative `-newermt`: this
# machine's `find` is a bfs shim where a relative `-newermt` exits 1 with no output, which
# reads as a clean miss (global CLAUDE.md; docs/troubleshooting.md).
# STATED RESIDUAL -- the 5-min SKILL marker branch above is still mtime-only and has the
# same touch-ability. Lower stake, deliberately left: it attests that the gated pre-flight
# ran, and the pre-flight is the thing a defector would be skipping anyway. The bypass marker
# is the one with a self-service door and an explicit audit claim attached to it.
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // empty' 2>/dev/null || echo "")
MARKER_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/dhx-tools"
BYPASS_TTL_SEC=60
if [ -n "$SESSION_ID" ]; then
  MARKER="$MARKER_DIR/.upstream-marker-$SESSION_ID"
  BYPASS="$MARKER_DIR/.upstream-bypass-$SESSION_ID"
  AUDIT="$MARKER_DIR/upstream-bypass.log"
  # Skill marker: 5-min TTL, mtime-only (see the stated residual above).
  if [ -f "$MARKER" ] && [ -n "$(find "$MARKER" -mmin -5 2>/dev/null)" ]; then exit 0; fi
  # Bypass window: 60s TTL, marker AND audit line.
  if [ -f "$BYPASS" ] && [ -n "$(find "$BYPASS" -mmin -1 2>/dev/null)" ] && [ -r "$AUDIT" ]; then
    # Read the LAST audit event for this session and require it to be an OPEN.
    # Two event kinds name a session: an opening (`session=<id>`, written by
    # dhx-upstream-bypass.sh) and a consume (`consumed_by=<id>`, written below). Matching
    # only openings would make the consume unenforceable -- the opening line stays inside
    # its own TTL for the rest of the 60s, so re-touching the marker would reopen the
    # window on a line that had already been spent. Measured, not theorised: probe [35d]
    # was red for exactly this before the check became last-event-wins.
    # awk compares WHOLE TAB-SEPARATED FIELDS, so a session id that is a strict prefix of
    # another cannot match it, and no part of the id is ever treated as a regex -- which a
    # `grep -E` alternation over an interpolated id would have done.
    # awk absent, or no event for this session -> empty -> deny (fail-closed). The read is host
    # I/O, timed to 4.2 s after the first line (close review round 2: a FIFO audit log held the
    # hook past 6 s); a read cut there is empty too -> deny, before the backstop's allow.
    _au_to=()
    [[ -z $_gd_to ]] || _au_to=("$_gd_to" -k 0.1 "$(_gd_until 4.2)")
    LAST_EVENT=$("${_au_to[@]}" awk -F'\t' -v s="$SESSION_ID" '
      { hit = 0
        for (i = 1; i <= NF; i++) {
          if      ($i == "session="     s) { hit = 1; kind = "open" }
          else if ($i == "consumed_by=" s) { hit = 1; kind = "consume" }
        }
        if (hit) last = kind "\t" $1 }
      END { if (last != "") print last }' "$AUDIT" 2>/dev/null || true)
    LAST_KIND=${LAST_EVENT%%$'\t'*}
    LAST_LINE=${LAST_EVENT#*$'\t'}
    [ "$LAST_KIND" = "open" ] || LAST_LINE=""
    if [ -n "$LAST_LINE" ]; then
      LAST_TS=$LAST_LINE
      LAST_EPOCH=$(date -d "$LAST_TS" +%s 2>/dev/null || true)
      NOW_EPOCH=$(date +%s)
      if [ -n "$LAST_EPOCH" ] && [ "$LAST_EPOCH" -le "$NOW_EPOCH" ] \
         && [ "$((NOW_EPOCH - LAST_EPOCH))" -lt "$BYPASS_TTL_SEC" ]; then
        # CONSUME the window. Before 2026-09-20 the gate only READ the marker, so one
        # opening bought every covered write that fit inside 60 seconds -- while the script
        # and this header both described it as "one command's worth". Removing the marker
        # here makes the single-use claim true rather than aspirational: a second write needs
        # a second opening, which needs a second audit line naming its own reason.
        # FIELD NAME IS `consumed_by=`, NOT `session=`, and that is load-bearing. The audit
        # check above matches a tab-bounded `session=<id>`; a consume line carrying that field
        # would itself satisfy the check, so re-touching the marker after a consume would
        # reopen the window on the gate's own bookkeeping. Do not rename this field.
        rm -f "$BYPASS" 2>/dev/null || true
        printf '%s\tevent=consume\tconsumed_by=%s\tarm=%s\towner=%s\n' \
          "$(date -Is)" "$SESSION_ID" "$MATCH_ARM" "${OWNER:-<unresolved>}" \
          >> "$AUDIT" 2>/dev/null || true
        exit 0
      fi
    fi
  fi
fi

# --- Deny (structured, exit 0 — see "Emit shape" in the header) ---
TARGET="${OWNER:-<unresolved owner>}"
# Notes by how the api arm matched (2026-11-29; the api-arm header's PAIRED FALLBACK block). Single-quoted:
# nothing in them may expand.
#   API_FALLBACK=1      the fallback read the whole command (an `import` or `whole` verdict): read advice,
#                       ahead of the routes;
#   API_FALLBACK=method a method completed at run time was the only write evidence: the "cannot tell"
#                       refusal below, which asks for a literal method and names no override.
FALLBACK_NOTE=""
MSG_READ=""
if [ "$MATCH_ARM" = "api" ] && [ "$API_FALLBACK" = "1" ]; then
  FALLBACK_NOTE=' HOW THIS WAS JUDGED: the hook could not judge this gh api call on its own words alone, so it read the whole command, where a -f or -F of ANY command counts as a posting flag, including one that belongs to another command such as [ -f x ], rm -f, mv -f or grep -F. That happens when the call itself holds a value set only at run time (a $( ) output, a read, a positional parameter, an environment variable), or when the command holds gh api text the hook cannot place as a call (a heredoc body, an echo or printf string, an eval). IF YOU WERE ONLY READING: run that gh api read as its own Bash call (a pipe into jq, a redirect or a $( ) inside the read is fine; keep test, rm, mv and grep flags out of it) and it is judged on its own words. Do not open the audited override (route 4 below) for a read; it is for deliberate writes.'
  MSG_READ=' Only reading? Run that gh api read as its own Bash call.'
fi
REASON="DENIED: this is an irreversible write to a foreign upstream repo ($TARGET) running outside the /dhx:upstream gated pre-flight, which protects upstream credibility with a 7-stage discipline (pristine fetch, fork audit, self-shim audit, redaction sweep, search corpus, evidence inventory, atomic wire-up). A bare call skips all of it, and the write cannot be taken back.${FALLBACK_NOTE} Take one of these routes: (1) a NEW issue -> '/dhx:upstream <report-path>'; (1b) a private security ADVISORY — filing a report, a note on its thread, amending that note, or editing the report's own fields -> '/dhx:upstream advisory report|comment|amend|edit …', and never a 'paste this in the GitHub UI' step; (2) anything on an EXISTING issue -> '/dhx:upstream reply <issue-url-or-number>' — that mode covers posting a comment, amending a comment you already posted, and editing the issue body, so an edit is NOT a reason to reach for the bypass; (3) anything on an EXISTING PR of yours — response comment, retitle, body edit, or correcting an already-published comment -> '/dhx:upstream revise <pr-url>'. The skill owns the current route list and the current rule for when an edit is preferred over a follow-up; read it there rather than inferring either from this message, which deliberately names no driver scripts and restates no doctrine. (4) deliberate one-off, audited + single-use 60s window -> 'bash \"\${CLAUDE_CONFIG_DIR:-\$HOME/.claude}/dhx-tools/dhx-upstream-bypass.sh\" --reason \"<why the gated path does not fit>\"' then re-run this command. That opening is spent by the first write it lets through, so a second write needs a second opening with its own stated reason. NOT ACTUALLY MAKING A CALL? This gate greps the whole command string, so a command that merely AUTHORS OR QUOTES A DOCUMENT containing one of the covered verbs matches too, heredoc bodies included — nothing upstream is written by such a command. Assemble the verb tokens from shell variables, or write the file with the Write/Edit tool instead of a shell heredoc, and this deny disappears. Own-repo writes (owner in the hook's OWN_OWNERS list) are never gated — but EVERY owner the command names must be yours: each --repo / -R / GH_REPO, each github.com URL (body prose included), and the origin of the directory you run it from. If this target IS yours, either the owner did not resolve (pass '--repo <owner>/<name>' explicitly; a graphql mutation on a node ID resolves no owner at all, so it always lands here) or something else in the command names a foreign owner — drop the foreign mention, or run from a checkout whose origin is yours."
MSG="Blocked: upstream write to $TARGET outside /dhx:upstream.${MSG_READ} Use '/dhx:upstream reply <issue>', '/dhx:upstream <report-path>' or '/dhx:upstream advisory …' — or run dhx-tools/dhx-upstream-bypass.sh --reason \"...\" for a deliberate one-off."
if [ "$MATCH_ARM" = "api" ] && [ "$API_FALLBACK" = "method" ]; then
  REASON="DENIED: the hook cannot tell whether this gh api call to $TARGET writes: its -X / --method value is completed at run time (for example -X \"\$M\" or --method=\$(…)), or one of its words is a \${NAME:-…} default the hook cannot read (a default holding a quote, \$, brace or backslash), so it may be a write to a foreign upstream repo. Write the method out literally in the command, and any such default as plain text, and re-run it; the call is then judged on its own words. A write to a foreign repo goes through /dhx:upstream: '/dhx:upstream <report-path>' for a new issue, '/dhx:upstream reply <issue-url-or-number>' on an existing issue, '/dhx:upstream revise <pr-url>' on an existing PR of yours, '/dhx:upstream advisory …' for a private security advisory."
  MSG="Blocked: a gh api call to $TARGET whose -X/--method value is set at run time, so the hook cannot tell read from write. Write the method out literally; a write goes through /dhx:upstream."
fi

if DENY_JSON=$(jq -cn --arg r "$REASON" --arg m "$MSG" \
      '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r},systemMessage:$m}' 2>/dev/null) \
   && printf '%s\n' "$DENY_JSON"; then
  exit 0
fi

# Emit failed (jq/printf) — fall CLOSED. exit 2 blocks via stderr (HP-009); the explicit
# stderr line is what carries the reason, since stdout JSON is discarded on exit 2.
echo "BLOCKED (fallback): upstream gh write to $TARGET outside the /dhx:upstream gated pre-flight, and the structured deny could not be emitted. Use '/dhx:upstream reply <issue>' or '/dhx:upstream <report-path>', or dhx-tools/dhx-upstream-bypass.sh --reason \"...\"." >&2
exit 2
