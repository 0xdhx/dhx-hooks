#!/usr/bin/env bash
set -euo pipefail
# verify-hook-patterns.sh — pre-commit gate enforcing the hook pattern registry contract.
#
# Behavior:
#   1. Identify staged dhx/*.sh files (added/copied/modified; a rename is checked at its
#      new path — see staged_whole_files, which #1-#4 and #9 share).
#   2. Block any staged dhx hook missing a `# Patterns:` header line.
#   3. Block any staged dhx hook referencing an HP-NNN ID that does not
#      resolve to a `## HP-NNN ` section in docs/hook-patterns.md.
#   4. If docs/hook-patterns.md is staged, block any new `## HP-NNN`
#      section that lacks a non-empty `**Evidence:**` block.
#   5. Block any staged shell file under dhx/, dhx-plugin/plugins/dhx/hooks/,
#      scripts/ or tests/ piping into an early-exit reader (HP-028: grep/egrep/
#      fgrep/rg with -q/-m/--quiet/--silent/--max-count, any spelling or argument
#      position). Detector: scripts/lib/hp028-scan.awk, run from its STAGED copy,
#      fail-closed; shared with tests/probes/probe-sigpipe-pipefail-shapes.sh.
#   5b. Block any staged shell file under the same four roots that assigns IFS a
#      TAB-valued separator (any spelling), outside a reasoned ALLOW list — TAB is IFS
#      whitespace, so `read` collapses an EMPTY field and shifts the rest left.
#      Detector: scripts/lib/tab-ifs-scan.sh, RUN (never sourced) from its STAGED
#      copy, fail-closed; shared with tests/probes/probe-tab-ifs-field-collapse-lint.sh.
#   8. Probe suite, tiered (2026-08-20). Armed by the same narrow pathspec
#      as before (dhx/*.js or tests/probes/*), then split three ways:
#        8a HERMETIC TIER — run-probes.sh --filter LIVE_RUNTIME=no
#           --filter HERMETIC_TIER=yes. Every probe whose verdict a
#           /dhx:sym gsd-update alone CANNOT flip with the repository
#           unchanged, MINUS those too costly to run per-commit
#           (HERMETIC_TIER: no — a separate axis added 2026-09-05; a
#           reclassified probe must name a runner in its own header, and
#           probe-hermetic-tier-cost-axis.sh enforces that). That is the
#           entire guarantee.
#           It is NOT repo-purity: a probe in this tier may read live
#           config, or assert on THIS repo's absolute path, and still be
#           correctly tiered. Before building anything that reconstructs
#           a tree and runs this tier against it, read
#           tests/probes/LIVE_RUNTIME.md § "What this tier does NOT
#           guarantee" — four such oracles were measured on 2026-08-23
#           and all four produced false reds against a GREEN live tree.
#           Blocks on red, exactly as the whole suite used to.
#           GREEN TOKEN (2026-09-14): a green run leaves a token keyed on
#           HEAD + candidate tree + a snapshot (every tracked path, plus
#           untracked/ignored files under the probe input roots, minus
#           tests/probes/.results/) + git config/hooks; an attempt
#           with the same key inside DHX_PROBE_TIER_TTL (900s; 0/off forces)
#           prints a hit line and is not re-run. Never written by a red.
#           Built when 30-deletion-audit.sh refused the first attempt of every
#           deletion-carrying commit after the tier ran; that audit is
#           report-only since 2026-10-03, and the token still spares the tier
#           on a rerun after any LATER leaf blocks.
#        8b STAGED LIVE SUBJECTS — each LIVE_RUNTIME:yes probe runs iff the
#           commit stages the probe itself or one of its declared
#           LIVE_SUBJECT files. Blocks on red. This is what keeps a live
#           differential gating the thing it actually guards. It arms on
#           its own (2026-10-30): a commit staging only a subject outside
#           dhx/*.js and tests/probes/* runs 8b without the hermetic tier or
#           8c (5 of 8 live probes declare such subjects). Under
#           DHX_RED_COMMIT=1 (2026-10-30) a red is honoured only when the
#           probe FILE is staged, none of its LIVE_SUBJECT files are (its own
#           path counts as one), and it is SAFE_FOR_LIVE: yes so 8e can re-run
#           it; the name joins 8d's roster, so 8e owes it a GREEN like any other.
#        8c LIVE-TIER FRESHNESS — blocks if the installed gsd-core VERSION,
#           installed Claude Code builds or active build differ from what the
#           live tier last RAN against (2026-10-30; keyed in
#           scripts/lib/live-tier-record.sh). The fix is one command, printed
#           in the message. A live probe that passes under 8b leaves the
#           record's failing list, so a fixed red stops being replayed.
#        8e UNPAIRED RED DEBT — runs UNARMED, on every commit. A commit that
#           landed under DHX_RED_COMMIT=1 promised a paired GREEN; nothing
#           checked that it arrived. Check #8 is armed only by dhx/*.js or
#           tests/probes/*, so a RED followed by commits touching neither
#           never re-runs the tier at all — which is exactly how 24afeee hid
#           a dead drift-detector for four days. #8e re-checks only the
#           roster the RED commit recorded (DHX-Red-Probes: trailer), warns
#           while the debt is young, and BLOCKS past the grace window.
#   9. Staged multi-cc corpus cells (2026-08-23). Validates cells staged under
#      tests/probes/.results/v1.3-multi-cc-ver/ against the corpus contract,
#      reading them from the INDEX. This is where corpus blocking authority
#      lives; run-probes.sh's copy of the validator is advisory only. Same
#      ruling as the 8a/8b/8c split — gate at the event that owns the
#      invariant. An UNSTAGED artifact from a hand-run can no longer block.
#      Rationale: an install-triggered invariant was being checked at
#      commit time ~450 times per 120 days to catch ~20 possible
#      breakages, and any single live red froze all 223 trigger-matched
#      files across every concurrent session on this shared tree.
#      See docs/decisions.md 2026-08-20 + tests/probes/LIVE_RUNTIME.md.
#
# Exclusions: misc/*.sh, .planned/**, .inactive/**, gsd/**, *.js/*.cjs/*.mjs
# Bypass: git commit --no-verify (git handles natively; no extra envvar).
#
# Exit codes: 0 = pass, 1 = block.
#
# NOTE on DHX_RED_COMMIT=1: it affects ONLY check #8, and even there it never
# skips a run the green token would not skip for everyone — see 8a (token),
# 8d (attribution) and 8b (the same attribution, for a live probe). Checks #1-#7 and #9 gate regardless; #9 in
# particular, because a corpus cell staged under a TDD-RED opt-out is still
# published evidence.

REGISTRY="docs/hook-patterns.md"

# Repo root — bail out gracefully if not in a git workspace
if ! GIT_TOPLEVEL=$(git rev-parse --show-toplevel 2>/dev/null); then
  echo "verify-hook-patterns: not in a git repository, skipping" >&2
  exit 0
fi
cd "$GIT_TOPLEVEL"

# ---------------------------------------------------------------------------
# Probe `set +e` discipline lint (CAL-POLISH-05 / D-07 / D-10 / D-12).
#
# Per docs/decisions.md D-25: errexit (`set -e`) is never enabled in probes, so
# a bare `set +e` is a no-op decoration (the WR-04 anti-pattern). The actual
# gate is `rc=$?` capture immediately after the subprocess. This lint BLOCKS any
# NEW `set +e` staged into tests/probes/* in a file that does NOT enable errexit.
#
# Detection is two-step (D-07): staged-diff finds candidate ADDITIONS, then the
# FULL staged content (`git show :"$file"`) gates each candidate — if errexit is
# present the `set +e` is a legitimate save/restore pair and is SKIPPED. Reading
# full content (not `git diff -U0`) avoids false-positiving on an unchanged
# top-of-file `set -e`.
#
# D-10 errexit-safety: this runs under the host's `set -euo pipefail` (line 2).
# EVERY grep / command-substitution that can legitimately match nothing carries
# `|| true` — an empty match set is rc=1 and would otherwise early-exit the host
# (e.g. a docs-only commit with no staged probe changes). The errexit-present
# GATE regex is flag-order-agnostic and catches `-o errexit` (matches set -e,
# set -eu, set -euo pipefail, set -ue, set -o errexit).
#
# D-12 test-harness seam: extracted as a callable function so
# tests/test-probe-set-flag-lint.sh can source this script and drive the lint
# against fixture-staged content directly (the script's `cd "$GIT_TOPLEVEL"`
# above makes running the whole gate against a mktemp fixture brittle, and risks
# recursion). The function increments the shared FAIL accumulator (so the gate's
# consolidated `exit 1` blocks the commit) AND returns its OWN result — a prior
# check that set FAIL=1 must not make this lint claim a set+e violation it never
# found (WR-02, Phase 20 code-review follow-up). The source-time guard below
# (DHX_SKIP_SET_FLAG_LINT_TESTS) keeps sourcing from running the gate body.
lint_probe_set_flags() {
  # Renames (2026-09-25): this check reads the staged DIFF, so it must not use the
  # whole-file collector's --no-renames. Split into D + A, a `git mv` renders the new
  # path's ENTIRE content as added, and every pre-existing `set +e` would read as new
  # (measured: rename + one appended line → `-U0 -- <new>` shows all 3 lines, while
  # `-M -U0 -- <old> <new>` shows only the appended one). So candidates come from
  # --name-status -M with R kept, and an R row is diffed as the PAIR. Plain ACM dropped
  # R outright, so a rename that added a `set +e` was never linted. Read -z straight off
  # the stream (a `$(...)` would drop the NULs): an R row is status, old, new.
  # Residual, fail-CLOSED: git's pairing is heuristic, so a rename below the similarity
  # threshold, or one git pairs with an identical file added in the same commit, reads
  # as an A and its whole content is linted as new — a false block, never a miss. A probe
  # moved in from outside tests/probes/ is an A too (the pathspec bounds the pairing),
  # which is right: it is entering this lint's scope.
  local status old file added_set_plus_e full_content
  local found=0
  while IFS= read -r -d '' status; do
    old=""
    case "$status" in
      R*) IFS= read -r -d '' old || break
          IFS= read -r -d '' file || break ;;
      *)  IFS= read -r -d '' file || break ;;
    esac
    [ -z "$file" ] && continue
    # D-10: per-file newly-added `set +e` detection; `|| true` — an empty diff
    # (no added set +e in this file) is rc=1 and would abort under errexit.
    if [ -n "$old" ]; then
      added_set_plus_e=$(git diff --cached -M -U0 -- "$old" "$file" | grep -E '^\+.*set \+e' || true)
    else
      added_set_plus_e=$(git diff --cached -U0 -- "$file" | grep -E '^\+.*set \+e' || true)
    fi
    [ -z "$added_set_plus_e" ] && continue

    # Gate on FULL staged content (D-07): skip if errexit is present (legitimate
    # save/restore pair). D-10 hardened regex — flag-order-agnostic + `-o errexit`.
    full_content=$(git show ":$file" 2>/dev/null || true)
    if grep -qE '^[[:space:]]*set[[:space:]]+(-[a-z]*e[a-z]*|-o[[:space:]]+errexit)' <<<"$full_content"; then
      continue
    fi

    cat >&2 <<EOF
ERROR: $file introduces a no-op 'set +e' (probe set-flag discipline lint).

$added_set_plus_e

Per docs/decisions.md D-25 (post-2026-05-03 WR-04 correction): errexit is
never enabled in probes, so 'set +e' is a no-op decoration. The actual gate
is 'rc=\$?' capture immediately after the subprocess. Remove the 'set +e' and
capture the return code directly instead.

This lint reads the FULL staged content (git show :$file), not just the diff,
so a legitimate 'set -e' + 'set +e' save/restore pair is exempt — only files
that never enable errexit are flagged.
EOF
    FAIL=1    # contribute to the shared gate accumulator (the gate's exit 1 blocks)
    found=1   # WR-02: track THIS function's own finding, independent of FAIL
  done < <(git diff --cached -z --name-status -M --diff-filter=ACMR -- 'tests/probes/' 2>/dev/null || true)
  # WR-02 (Phase 20 code-review follow-up): return our OWN result, not the global
  # FAIL — so the test harness (and any future caller) gets an honest verdict even
  # when an unrelated earlier check already set FAIL=1. The shared FAIL above is
  # what actually gates the commit; this return is the function's local contract.
  [ "$found" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Probe unchecked-mktemp lint (2026-09-25, next to #7b and called beside it).
#
# Most probes run `set -uo pipefail` WITHOUT -e (D-25), so a failed `x=$(mktemp …)`
# leaves x empty and the probe keeps going: `cd ""` stays put and `git -C ""` means
# the current directory — the repo root under the pre-commit tier. On 2026-09-25 that
# let 12 probes commit peer work on main, set a probe git identity, or run a real npm
# install when /tmp was read-only or the per-lane TMPDIR had vanished.
#
# Rule (one checker, _mktemp_site_violations, used by BOTH paths below): a
# `VAR=$(mktemp …)` — also `$(command mktemp …)` and a path-qualified `$(/usr/bin/mktemp …)` —
# in tests/probes/**/*.sh passes only if
#   (a) the same statement guards the substitution with an exit — `VAR=$(mktemp -d) || exit 1`, also split
#       over a `\` continuation — and the
#       assignment is not a `local`/`declare`/`export`/`readonly`/`typeset` word, whose own
#       status would mask mktemp's (`local t=$(mktemp) || exit 1` never exits); or
#   (b) within the next 3 code lines (comments and blanks skipped), the FIRST line that uses the
#       variable (a `trap` naming it excepted) is a gate that PROVES the fixture exists on the
#       path that continues: `[[ E ]] || … exit` with E a pure conjunction holding a
#       present-test (-n/-d/-e/-f/-s), or `if [[ E ]]; then … exit` with E a pure disjunction
#       holding a missing-test (-z, `! -d`) — see _alloc_gated for why that one term suffices;
#       or
#   (c) the assignment line carries `# mktemp-gate: <reason>` — for a joint gate placed
#       further down; the reason is the reviewable part.
# (b) was order-blind until 2026-09-25 (a test ANYWHERE counted), which let a cleanup loop's
# `[ -d "$d" ] && rm -rf "$d"` pass for a builder three probes shared; tightened then.
#   - Staged path (lint_probe_mktemp_gates): only ADDED/rewritten lines, located by the -U0
#     hunk headers, are checked; renames are diffed as the pair, as lint_probe_set_flags does.
#   - Whole-tree path (lint_probe_mktemp_gates_tree): every line of every tracked
#     tests/probes/**/*.sh, same checker. tests/probes/probe-mktemp-gates-whole-tree.sh
#     asserts it reports zero, so an untouched regression or a rule edit cannot hide.
# A fixture BUILT inside a function called as `X=$(fn)` is a different hazard: a gate inside it
# stops only the $( ) subshell, a FAIL line it echoes is captured instead of shown, and its
# TMPS+= is discarded. Since 2026-09-26 that class is BLOCKED, by _builder_site_violations,
# on every line of every staged probe (index blob) and on every tracked probe when a
# tests/probes/lib/*.sh is staged — not only on added lines, because an edit to a helper's
# BODY changes the verdict of call sites the diff never touched:
#   - `$(fn …)` where fn runs mktemp (directly or through a same-file / lib callee) always
#     fails: build it with an out-var (`fn T`, printf -v inside) — even for a scratch file the
#     function deletes; the daily audit's traced pass reds that shape too.
#   - `X=$(fn …)` where fn creates a directory with mkdir must be followed, as the next
#     statement in the probe's own shell, by EXACTLY the gate
#     `[[ -n "$X" && -d "$X" ]] || { echo "…"; exit 1; }` (or `|| exit 1`), judged on bash's
#     canonical parse by _PROBE_GATE_AWK — or carry `# mkdir-gate: <reason>` (for a helper that
#     returns something other than a dir path). Stricter than the mktemp rule on purpose: four
#     close-review rounds (2026-09-26) each found a gate a textual rule accepted whose exit
#     stopped something other than the probe (wrong polarity, `-n ||`, a quoted or else-branch
#     exit, a function body or subshell exit, a multi-line `( )` around site and gate); the
#     canonical parse fixes the structure, so one exact form suffices. A `$(fn …)` that is not
#     assigned, or whose `$(` ends a line, fails: it cannot be gated.
# Function bodies come from BASH, not a text reader (_probe_canon): the file is checked with
# `bash -n`, wrapped as one function body, eval'd in `PATH=/nonexistent bash -r` (a
# definition only; with no PATH and no slashes allowed, nothing external is reachable) and
# printed with `declare -f`, whose canonical form puts every nested function at an exact
# indent with comments stripped. `bash -n` passing means the file's group braces balance, so
# the wrapper cannot be closed early and nothing in the file runs at parse time. A file that
# does not parse FAILS (it could not run as a probe either). The canonical text also counts
# the `$(fn` calls bash sees; a different count from the line reader (a call split across
# lines, a backtick form the reader missed) fails closed rather than passing an unread site.
# 2026-09-25 kept this class warn-only because "bash bodies cannot be read reliably from a
# staged blob"; the bash-parsed reader answered that (156/156 probes parse; on deeaa342 it
# finds exactly the 8 builders that row names). The daily scripts/audit-probe-fixtures.sh
# still traces every probe (executed paths) and fault-injects mkdir (pass M).
# Harness: tests/test-probe-mktemp-gate-lint.sh.
_MKTEMP_ASSIGN_RE='(^|[[:space:];])([A-Za-z_][A-Za-z0-9_]*)="?\$\((command[[:space:]]+)?([^[:space:])]*/)?mktemp([[:space:]]|\))'
_MKTEMP_SAMELINE_RE='\$\((command[[:space:]]+)?([^[:space:])]*/)?mktemp[^)]*\)"?[[:space:]]*(\|\|.*)$'
_MKTEMP_DECL_RE='(^|[[:space:];])(local|declare|export|readonly|typeset)[[:space:]]+[^;]*\$\((command[[:space:]]+)?([^[:space:])]*/)?mktemp'
_MKTEMP_MARKER_RE='#[[:space:]]*mktemp-gate:[[:space:]]*[^[:space:]]'
_MKDIR_MARKER_RE='#[[:space:]]*mkdir-gate:[[:space:]]*[^[:space:]]'
_MKTEMP_STOP_RE='\|\|.*(^|[^A-Za-z_])(exit|return)([^A-Za-z_]|$)'
_MKTEMP_EXIT_RE='(^|[^A-Za-z_])(exit|return)([^A-Za-z_]|$)'

# _alloc_gated <index> <var> <kind> <sameline-re> <decl-re> — 0 when the allocation assigned to
# <var> on line L[index] is STOPPED in the probe's own shell. Reads L[] and n from the CALLER's
# scope (bash dynamic scoping). Used by the mktemp checker; a mkdir builder site is judged by
# _PROBE_GATE_AWK instead (one exact gate on bash's canonical parse). <kind> is mktemp or mkdir;
# <sameline-re> empty disables rule (a).
#
# A gate is accepted by what it PROVES, not by how it looks (2026-09-26, close review rounds 1-2:
# `[[ ! -d "$X" ]] || exit 1` and `[[ -n "$X" || -d "$X" ]] || exit 1` both passed a
# "first test that stops" rule while letting a missing dir through). Three forms, each judged on
# the test expression E inside ONE `[[ … ]]` / `[ … ]`:
#   P   `[[ E ]] || … exit`             the probe continues only if E is true, so E must be a
#       `if ! [[ E ]]; then … exit`     pure conjunction (no top-level || / -o) with a conjunct
#                                       that the fixture is PRESENT;
#   N   `if [[ E ]]; then … exit`       the probe continues only if E is false, so E must be a
#                                       pure disjunction (no top-level && / -a) with a disjunct
#                                       that it is MISSING.
# Every conjunct holds (P) or every disjunct fails (N) on the path that continues, so that one
# term is enough and the other terms cannot weaken it. PRESENT is existence (-d/-e) for a
# builder — it prints a path whether or not its mkdir worked — and also -n/-f/-s (or ! -z) for
# mktemp, whose output is empty exactly when it failed. MISSING is the negation. Anything else —
# parentheses, `test`, a chain of `[ ]`, a function that exits — is not recognised and fails
# closed. Only `exit` stops: a `return` ends the function and its caller carries on with the
# variable (no committed gate relied on one, measured 2026-09-26). The FIRST line after the
# assignment that uses the variable (outside single quotes;
# a `trap` line excepted) must BE the gate: a use before it is the damage the gate prevents.
# Rule (a) is kept for mktemp only: `t=$(mktemp -d) || exit 1` carries mktemp's own status,
# while `X=$(helper) || exit 1` carries the helper's last command's (a printf that succeeded).
_alloc_gated() {
  local i="$1" var="$2" kind="$3" same="$4" decl="$5" stmt j k unq ref_re
  stmt=${L[i]} j=$i
  while [[ "$stmt" == *\\ ]] && (( j + 1 < n )); do j=$((j + 1)); stmt="${stmt%\\} ${L[j]}"; done
  # (a) is judged on CODE: quoted text blanked, so `|| echo "exit"` is not a stop
  unq=$(sed -E "s/\"([^\"\\]|\\.)*\"/\"\"/g; s/'[^']*'/''/g" <<<"$stmt")
  if [ -n "$same" ] && [[ "$unq" =~ $same ]]; then
    local rhs=${BASH_REMATCH[${#BASH_REMATCH[@]}-1]}   # read before the decl test resets it
    ! [[ "$stmt" =~ $decl ]] && _stop_runs_exit "$rhs" && return 0
  fi
  ref_re='\$\{?'"$var"'([^A-Za-z0-9_]|$)'
  k=0
  for ((j = j + 1; j < n && k < 3; j++)); do
    [[ "${L[j]}" =~ ^[[:space:]]*(#|$) ]] && continue
    k=$((k + 1))
    stmt=${L[j]}
    while [[ "$stmt" == *\\ ]] && (( j + 1 < n )); do j=$((j + 1)); stmt="${stmt%\\} ${L[j]}"; done
    unq=$(sed -E "s/'[^']*'/''/g" <<<"$stmt")
    [[ "$unq" =~ $ref_re ]] || continue
    _gate_proves "$stmt" "$var" "$kind" "${L[j+1]:-}"$'\n'"${L[j+2]:-}" && return 0
    [[ "$unq" =~ ^[[:space:]]*trap[[:space:]] ]] && continue
    return 1
  done
  return 1
}

# _gate_mask <line> — the line with every ] & | ; { } ( ) # inside '…' or "…" turned into _, so
# the structure below can be matched without a quoted "]]" or "||" faking it; "$X" stays readable.
_gate_mask() {
  awk '{ o = ""; q = ""
         for (i = 1; i <= length($0); i++) {
           c = substr($0, i, 1)
           if (q == "") { if (c == "\047" || c == "\"") q = c; o = o c; continue }
           if (q == "\"" && c == "\\") { o = o c substr($0, i + 1, 1); i++; continue }
           if (c == q) { q = ""; o = o c; continue }
           o = o (index("]&|;{}()#", c) ? "_" : c)
         }
         print o }' <<<"$1"
}

# _gate_code <text> — the text with every quoted string blanked and a trailing comment dropped:
# what bash will EXECUTE, so a quoted "exit 1" is not an exit.
_gate_code() {
  sed -E "s/\"([^\"\\\\]|\\\\.)*\"/\"\"/g; s/'[^']*'/''/g; s/(^|[[:space:]])#.*$//" <<<"$1"
}

# _gate_noredir <code> — the code without redirections (>&2, 2>&1, &>, >|), whose & and | are
# not control operators.
_gate_noredir() { sed -E 's/[0-9]*[<>]&[0-9-]*//g; s/&>>?//g; s/>\|//g' <<<"$1"; }

# _stop_runs_exit <code right of ||> — 0 when it is `exit …`, or a { … } group whose commands run
# in sequence to an exit: straight-line simple commands only — no && / || / | / &, no ( ) { } or
# backtick inside it (a subshell's or a function body's exit stops that, not the probe; round 4),
# no return / continue / break.
_stop_runs_exit() {
  local c="$1" body
  c="${c#*||}"
  c="${c#"${c%%[![:space:]]*}"}"
  [[ "$c" =~ ^exit([[:space:]]+[^[:space:]\;\&\|]+)?[[:space:]]*(\;.*)?$ ]] && return 0
  [[ "$c" =~ ^\{([^{}]*)\}[[:space:]]*(\;.*)?$ ]] || return 1
  body=${BASH_REMATCH[1]}
  body=$(_gate_noredir "$body")
  [[ "$body" =~ \&|\||[\(\)\{\}\`]|(^|[^A-Za-z_])(return|continue|break|function|coproc)([^A-Za-z_]|$) ]] && return 1
  body="${body%"${body##*[![:space:]\;]}"}"
  [[ "$body" =~ (^|\;)[[:space:]]*exit([[:space:]]+[^[:space:]\;]+)?$ ]]
}

# _then_runs_exit <code after `then`, then the next lines> — 0 when the then-branch (up to the
# first else / elif / fi) runs an exit at command position and is straight-line code: no nested
# control flow, no ( ) { } or backtick (`then f() { exit 1; }` defines, it does not exit), no
# function / coproc / return / continue / break / && / || / | in it.
_then_runs_exit() {
  local c b
  c=$(tr '\n' ';' <<<"$1")
  b=$(sed -E 's/(^|[;[:space:]])(else|elif|fi)([;[:space:]]|$).*//' <<<"$c")
  [[ "$b" =~ (^|[\;[:space:]])(if|while|until|for|case|select|return|continue|break|function|coproc)([\;[:space:]]|$) ]] && return 1
  [[ "$b" =~ [\(\)\{\}\`] ]] && return 1
  [[ "$(_gate_noredir "$b")" =~ \&|\| ]] && return 1
  [[ "$b" =~ (^|\;)[[:space:]]*exit([[:space:]]+[^[:space:]\;]+)?[[:space:]]*(\;|$) ]]
}

# _gate_proves <statement> <var> <kind> <next-two-lines> — 0 when the statement is a form-P or
# form-N gate (see _alloc_gated) that proves <var>'s fixture exists on the path that continues.
_gate_proves() {
  local m var="$2" kind="$3" form e tail t has_and=0 has_or=0 ok=0 pos neg iff=0 br
  local -a terms
  m=$(_gate_mask "$1")
  if [[ "$m" =~ ^[[:space:]]*if[[:space:]]+![[:space:]]+(\[\[?)[[:space:]]([^]]*)[[:space:]]\]\]?[[:space:]]*\;[[:space:]]*then(.*)$ ]]; then
    form=P e=${BASH_REMATCH[2]} tail="${BASH_REMATCH[3]} $4" iff=1 br=${BASH_REMATCH[1]}
  elif [[ "$m" =~ ^[[:space:]]*if[[:space:]]+(\[\[?)[[:space:]]([^]]*)[[:space:]]\]\]?[[:space:]]*\;[[:space:]]*then(.*)$ ]]; then
    form=N e=${BASH_REMATCH[2]} tail="${BASH_REMATCH[3]} $4" iff=1 br=${BASH_REMATCH[1]}
  elif [[ "$m" =~ ^[[:space:]]*(\[\[?)[[:space:]]([^]]*)[[:space:]]\]\]?[[:space:]]*\|\|(.*)$ ]]; then
    form=P e=${BASH_REMATCH[2]} tail=${BASH_REMATCH[3]} br=${BASH_REMATCH[1]}
    # the right side of || must RUN an exit: judged on code with quoted text blanked
    _stop_runs_exit "$(_gate_code "${1#*]]}")" || return 1
  else
    return 1
  fi
  [[ "$e" == *'('* || "$e" == *')'* ]] && return 1
  # in [ ], an unquoted operand that expands empty drops out: `[ -d $X ]` becomes `[ -d ]`, a
  # one-argument test of the string "-d", which is TRUE — so there the variable must be quoted
  [ "$br" = "[" ] && [[ "$e" =~ -[a-z][[:space:]]+\$\{?"$var"([^A-Za-z0-9_]|$) ]] && return 1
  # an `if` form stops only if its THEN-branch runs an exit (not an else-branch, not a quoted word)
  [ "$iff" -eq 1 ] && { _then_runs_exit "$(_gate_code "${1#*then}")"$'\n'"$(_gate_code "$4")" || return 1; }
  [[ "$e" =~ \&\&|[[:space:]]-a[[:space:]] ]] && has_and=1
  [[ "$e" =~ \|\||[[:space:]]-o[[:space:]] ]] && has_or=1
  if [ "$kind" = mkdir ]; then pos='de'; else pos='defns'; fi
  neg=$pos
  mapfile -t terms < <(sed -E 's/&&|\|\||[[:space:]]-a[[:space:]]|[[:space:]]-o[[:space:]]/\n/g' <<<"$e")
  for t in "${terms[@]}"; do
    t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
    if [ "$form" = P ]; then
      [ "$has_or" -eq 1 ] && return 1
      if [[ "$t" =~ ^-([a-z])[[:space:]]+\"?\$\{?"$var"\}?\"?$ ]] && [[ "$pos" == *"${BASH_REMATCH[1]}"* ]]; then ok=1; fi
      if [ "$kind" = mktemp ] && [[ "$t" =~ ^![[:space:]]+-z[[:space:]]+\"?\$\{?"$var"\}?\"?$ ]]; then ok=1; fi
    else
      [ "$has_and" -eq 1 ] && return 1
      if [[ "$t" =~ ^![[:space:]]+-([a-z])[[:space:]]+\"?\$\{?"$var"\}?\"?$ ]] && [[ "$neg" == *"${BASH_REMATCH[1]}"* ]]; then ok=1; fi
      if [ "$kind" = mktemp ] && [[ "$t" =~ ^-z[[:space:]]+\"?\$\{?"$var"\}?\"?$ ]]; then ok=1; fi
    fi
  done
  [ "$ok" -eq 1 ]
}

# _mktemp_site_violations <content> <line-numbers|ALL> — prints "<lineno>: <line>" for every
# mktemp assignment on the named lines (space-separated, 1-based) that fails the rule above.
_mktemp_site_violations() {
  local want="$2" line var i n
  local -a L
  mapfile -t L <<<"$1"
  n=${#L[@]}
  for ((i = 0; i < n; i++)); do
    if [ "$want" != ALL ]; then [[ " $want " == *" $((i + 1)) "* ]] || continue; fi
    line=${L[i]}
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ $_MKTEMP_ASSIGN_RE ]] || continue
    var=${BASH_REMATCH[2]}
    [[ "$line" =~ $_MKTEMP_MARKER_RE ]] && continue
    _alloc_gated "$i" "$var" mktemp "$_MKTEMP_SAMELINE_RE" "$_MKTEMP_DECL_RE" && continue
    printf '%d: %s\n' "$((i + 1))" "$line"
  done
}

# Shared awk functions for the two readers below. mask() keeps a line's length but turns every
# character inside '…' or "…" into x (the quote characters stay), so a pattern matched on the
# mask never matches text inside a string while positions still index the real line.
# heredoc_open() queues the delimiters a line opens (`<<` not `<<<`; `<<-` strips tabs; a
# quoted delimiter makes the body literal).
_PROBE_AWK_LIB='
function mask(s,   o, i, c, q) {
  o = ""; q = ""
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (q == "") { if (c == "\047" || c == "\"") q = c; o = o c; continue }
    if (q == "\"" && c == "\\") { o = o "xx"; i++; continue }
    if (c == q) { q = ""; o = o c; continue }
    o = o "x"
  }
  return o
}
function heredoc_open(s,   m, rest, off, tok, pre) {
  m = mask(s); off = 0
  while (match(m, /<<-?[[:space:]]*[\047"]?[A-Za-z_][A-Za-z0-9_]*/)) {
    pre = (RSTART > 1) ? substr(m, RSTART - 1, 1) : ""
    tok = substr(s, off + RSTART, RLENGTH + 1)
    off += RSTART + RLENGTH - 1; m = substr(m, RSTART + RLENGTH)
    if (pre == "<") continue
    nhd++; hstrip[nhd] = (substr(tok, 3, 1) == "-"); hq[nhd] = (tok ~ /[\047"]/)
    sub(/^<<-?[[:space:]]*[\047"]?/, "", tok); sub(/[^A-Za-z0-9_].*$/, "", tok); hword[nhd] = tok
  }
}
# spans(s) — every command substitution in s: SP[k] its inner text, SS[k] the offset of its
# opening `$(` (or backtick) in s; returns the count. A paren stack pairs `$(` with its `)`, so a
# nested $( ) and a $(( )) arithmetic group are handled (arithmetic records no span).
function spans(s,   i, c, top, ns, bt) {
  ns = 0; top = 0; bt = 0
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (c == "`") { if (bt) { SP[++ns] = substr(s, bt + 1, i - bt - 1); SS[ns] = bt - 1; bt = 0 } else bt = i; continue }
    if (c == "$" && substr(s, i + 1, 1) == "(") {
      if (substr(s, i + 2, 1) == "(") { STK[++top] = 0; STK[++top] = -1; i += 2; continue }
      STK[++top] = i; i++; continue
    }
    if (c == "(") { STK[++top] = -1; continue }
    if (c == ")" && top > 0) {
      if (STK[top] > 0) { SP[++ns] = substr(s, STK[top] + 2, i - STK[top] - 2); SS[ns] = STK[top] - 1 }
      top--
    }
  }
  return ns
}
# cmdwords(s) — the command words of s (first word of each ;&|(){} segment, after keywords and
# VAR=value prefixes) into CWD[1..n]; returns n.
function cmdwords(s,   n, a, i, w, nc) {
  gsub(/\$\(/, ";", s); gsub(/`/, ";", s)
  n = split(s, a, /[;&|(){}]/); nc = 0
  for (i = 1; i <= n; i++) {
    w = a[i]; sub(/^[[:space:]]+/, "", w)
    while (w ~ /^(then|do|else|elif|if|while|until|time|!|command|exec|builtin)([[:space:]]|$)/ \
           || w ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=[^[:space:]]*[[:space:]]/)
      sub(/^[^[:space:]]*[[:space:]]*/, "", w)
    sub(/[[:space:]].*/, "", w)
    if (w != "") CWD[++nc] = w
  }
  return nc
}
function heredoc_close(line,   t, i) {
  t = line; if (hstrip[1]) sub(/^\t+/, "", t)
  if (t != hword[1]) return 0
  for (i = 1; i < nhd; i++) { hword[i] = hword[i+1]; hstrip[i] = hstrip[i+1]; hq[i] = hq[i+1] }
  nhd--; return 1
}
'

# Walks `declare -f` output (blocks headed "@@DHX-SRC file|lib"). Prints "FN<TAB>name<TAB>kind"
# for every function that allocates — kind mktemp when it (or a callee, transitively) runs
# mktemp, else mkdir when it MAY create a directory with mkdir — and "CALLS<TAB>n", the number of `$(name` /
# backtick calls of those functions bash sees in the file block (unquoted heredoc bodies count:
# a `$( )` there runs). A command word is the first word of a ;&|(){} segment after leading
# keywords, `command`/`exec`/`builtin` and VAR=value prefixes; the canonical form makes that
# reliable enough, and an over-read only makes a function look allocating (fails safe).
#
# "May create a directory with mkdir" is decided CLOSED-WORLD (2026-09-26, close review round 5:
# `env mkdir` in a helper made no builder, because only a command word spelled mkdir counted).
# A function is a mkdir builder when its body (or a callee, transitively):
#   W  holds the word mkdir anywhere once quotes and backslashes are removed — `env mkdir`,
#      `xargs mkdir`, `timeout 5 mkdir`, `"mk""dir"`, `bash -c "mkdir …"`, a heredoc fed to bash;
#   D  runs ANY command word bash only knows at run time — `$m`, `"${a[@]}"`, `"$@"`, or one it
#      transforms before running (`m${K}dir`, a glob `/bin/mk*r`, brace expansion `m{k,}dir`, round 7) — found by
#      dynscan on the masked line with [[ ]], (( )) and array literals blanked and case patterns
#      skipped. No binding clears it: round 6 refuted judging a variable by the assignments the
#      reader could see (`if false; then M=printf; fi` never runs, and the environment supplies
#      M=mkdir);
#   E  runs eval;  S  runs `sh -c`/`bash -c` or `source`/`.` with an expansion in it.
# False positives only ask for a gate — or, for a helper that prints something other than a
# path, `# mkdir-gate: <why>` on the call line. DHX_BUILDER_WHY=1 in the environment adds a
# "WHY<TAB>fn<TAB>clauses" row naming which clause made each such function a builder.
_PROBE_FN_AWK="$_PROBE_AWK_LIB"'
function words(s, f,   n, a, i, w, v) {
  gsub(/\$\(/, ";", s); gsub(/`/, ";", s)
  n = split(s, a, /[;&|(){}]/)
  for (i = 1; i <= n; i++) {
    w = a[i]; sub(/^[[:space:]]+/, "", w)
    while (w ~ /^(then|do|else|elif|if|while|until|time|!|command|exec|builtin)([[:space:]]|$)/ \
           || w ~ /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=[^[:space:]]*[[:space:]]/)
      sub(/^[^[:space:]]*[[:space:]]*/, "", w)
    sub(/[[:space:]].*/, "", w)
    if (w == "") continue
    HAS[f, w] = 1
    if (w == "mkdir" || w ~ /\/mkdir$/) MKD[f] = 1
    # closed world (2026-09-26, close review round 5): a command word bash only knows at run
    # time could be mkdir, and so could an eval, a `sh -c` / `bash -c` or a `source` of one
    if (w == "eval") EVL[f] = 1
    if ((w ~ /(^|\/)(sh|bash|dash|zsh|ksh|busybox)$/ && a[i] ~ /[[:space:]]-[A-Za-z]*c/ && a[i] ~ /\$/) \
        || ((w == "source" || w == ".") && a[i] ~ /\$/)) SHC[f] = 1
    if (w == "mktemp" || w ~ /\/mktemp$/) MKT[f] = 1
  }
}
# blank(m, r, open, close) — r with every open…close region of the masked m turned to spaces
function blank(m, r, op, cl,   i, j) {
  while ((i = index(m, op)) > 0) {
    j = index(substr(m, i + length(op)), cl); j = (j > 0) ? i + length(op) + j - 1 + length(cl) - 1 : length(m)
    m = substr(m, 1, i - 1) sprintf("%" (j - i + 1) "s", "") substr(m, j + 1)
    r = substr(r, 1, i - 1) sprintf("%" (j - i + 1) "s", "") substr(r, j + 1)
  }
  BM = m; return r
}
# dynscan(s, f) — every command word of s (and of each $( ) inside it, quoted or not) that bash
# only knows at run time — `$m`, `"$m"`, `"${a[@]}"` — recorded as DYNV[f, var]. Command
# positions are found on the MASKED text (quoted content hidden) with [[ ]] and (( )) blanked,
# so an operand after && inside a test is not read as a command.
function dynscan(s, f,   texts, nt, k, m, r, n, i, seg, ms, w, v, cut, ns, wq, wu, bx) {
  nt = 1; texts[1] = s
  ns = spans(s); for (k = 1; k <= ns; k++) texts[++nt] = SP[k]
  for (k = 1; k <= nt; k++) {
    r = texts[k]; m = mask(r)
    r = blank(m, r, "[[", " ]]"); m = BM; r = blank(m, r, "((", "))"); m = BM; r = blank(m, r, "=(", ")"); m = BM
    # ${…} is one word: its braces and operators (${x%%:*}, ${a:-[]}) are not separators
    while (match(m, /\$\{[^{}]*\}/)) m = substr(m, 1, RSTART) sprintf("%" (RLENGTH - 1) "s", "") substr(m, RSTART + RLENGTH)
    # so is brace expansion (m{k,}dir, {1..3}): its braces are not a group
    while (match(m, /\{[^{}[:space:]]*(,|\.\.)[^{}[:space:]]*\}/)) { bx = sprintf("%" RLENGTH "s", ""); gsub(/ /, "b", bx); m = substr(m, 1, RSTART - 1) bx substr(m, RSTART + RLENGTH) }
    gsub(/\$ +/, "$x", m)
    gsub(/\$\(/, "  ", m)
    while (length(m) > 0) {
      if (match(m, /(\|\||&&|[;&|(){}`])/)) { cut = RSTART; seg = substr(r, 1, cut - 1); ms = substr(m, 1, cut - 1); m = substr(m, cut + RLENGTH); r = substr(r, cut + RLENGTH) }
      else { seg = r; ms = m; m = ""; r = "" }
      while (match(ms, /^[[:space:]]+/) || match(ms, /^(then|do|else|elif|if|while|until|time|!|command|exec|builtin|nohup|nice|env|xargs|timeout|stdbuf|setsid|sudo)[[:space:]]+/) \
             || match(ms, /^-[A-Za-z0-9-]*[[:space:]]+/) || match(ms, /^[0-9][0-9smhd.]*[[:space:]]+/) \
             || match(ms, /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=[^[:space:]]*[[:space:]]+/)) {
        ms = substr(ms, RLENGTH + 1); seg = substr(seg, RLENGTH + 1)
      }
      w = seg; sub(/[[:space:]].*/, "", w)
      if (w ~ /^"?\$[{A-Za-z0-9_@*#?]/) { v = w; sub(/^"?\$\{?/, "", v); sub(/[^A-Za-z0-9_@*#?].*/, "", v); DYNV[f, v] = 1 }
      # a word bash TRANSFORMS before running — an expansion or backtick anywhere in it (`m${K}dir`),
      # a glob (`/bin/mk*r`), brace expansion (`m{k,}dir`) — is not a literal program name
      else if (w != "[" && w !~ /^"?[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=/) {
        # judged as bash reads it: single-quoted text is literal; $ and ` expand bare or in "…";
        # globs and brace expansion only bare
        wq = w; gsub(/\047[^\047]*(\047|$)/, "", wq); wu = wq; gsub(/"[^"]*("|$)/, "", wu)
        if (wq ~ /[$`]/ || wu ~ /[*?[]/ || wu ~ /\{[^}]*(,|\.\.)[^}]*\}/) DYNV[f, "~word"] = 1
      }
    }
  }
}
# qend(s, q) — the quote a line ends inside, given the quote it starts inside (q: "", "\047" or "\"")
function qend(s, q,   i, c) {
  for (i = 1; i <= length(s); i++) {
    c = substr(s, i, 1)
    if (q == "") { if (c == "\\") { i++; continue } if (c == "\047" || c == "\"") q = c; continue }
    if (q == "\"" && c == "\\") { i++; continue }
    if (c == q) q = ""
  }
  return q
}
# mkword(s) — s holds the word mkdir once quotes and backslashes are removed (`"mk""dir"`, `\mkdir`)
function mkword(s) { gsub(/[\047"\\]/, "", s); return s ~ /(^|[^A-Za-z0-9_.-])mkdir([^A-Za-z0-9_-]|$)/ }
/^@@DHX-SRC / { src = $2; nst = 0; nhd = 0; pend = ""; ncase = 0; lq = ""; next }
{
  line = $0
  if (nst > 0 && mkword(line)) MKW[st[nst]] = 1
  if (nhd > 0) {
    if (heredoc_close(line)) next
    if (!hq[1] && src == "file") FL[++nfl] = line
    next
  }
  if (pend != "") {
    p = pend; pend = ""
    if (line == pind "{ ") { st[++nst] = p; sind[nst] = pind; FN[p] = 1; next }
  }
  if (line ~ /^[[:space:]]*function [^ ]+ \(\) $/) {
    pind = line; sub(/function .*/, "", pind)
    pend = line; sub(/^[[:space:]]*function /, "", pend); sub(/ \(\) $/, "", pend)
    next
  }
  if (nst > 0 && (line == sind[nst] "}" || line == sind[nst] "};")) { nst--; next }
  m = mask(line); code = line
  # blank single-quoted text only: "$(…)" inside double quotes still runs
  while (match(m, /\047x+\047/)) { code = substr(code, 1, RSTART) substr(code, RSTART + RLENGTH - 1); m = substr(m, 1, RSTART) substr(m, RSTART + RLENGTH - 1) }
  ci = match(line, /[^ ]/) ? RSTART - 1 : 0
  if (ncase > 0 && ci == CASEI[ncase] && line ~ /^ *esac/) ncase--
  pat = (ncase > 0 && ci == CASEI[ncase] + 4)
  if (nst > 0) { words(code, st[nst]); if (!pat) dynscan(lq line, st[nst]) }
  lq = qend(line, lq)
  if (mask(line) ~ /^ *case .* in $/) CASEI[++ncase] = ci
  if (src == "file") FL[++nfl] = code
  heredoc_open(line)
}
END {
  # any command word bash only knows at run time is a possible mkdir (round 6 refuted judging it
  # by the bindings the reader could see: `if false; then M=printf; fi` never runs)
  for (k in DYNV) { split(k, kk, SUBSEP); if (kk[1] != "") DYN[kk[1]] = 1 }
  for (f in FN) {
    if (!MKD[f] && (MKW[f] || DYN[f] || EVL[f] || SHC[f])) {
      MKD[f] = 1
      if ("DHX_BUILDER_WHY" in ENVIRON) print "WHY\t" f "\t" (MKW[f] ? "W" : "") (DYN[f] ? "D" : "") (EVL[f] ? "E" : "") (SHC[f] ? "S" : "")
    }
  }
  for (f in FN) A[f] = MKT[f] ? 2 : (MKD[f] ? 1 : 0)
  do {
    ch = 0
    for (f in FN) for (g in FN) if (g != f && ((f, g) in HAS) && A[g] > A[f]) { A[f] = A[g]; ch = 1 }
  } while (ch)
  for (f in FN) if (A[f]) print "FN\t" f "\t" (A[f] == 2 ? "mktemp" : "mkdir")
  n = 0
  for (i = 1; i <= nfl; i++) {
    ns = spans(FL[i])
    for (k = 1; k <= ns; k++) { nc = cmdwords(SP[k]); for (c = 1; c <= nc; c++) if ((CWD[c] in FN) && A[CWD[c]]) n++ }
  }
  print "CALLS\t" n
}'

# Reads the RAW file (line numbers are what a reader needs). -v mk / -v mt: |-joined names.
# Prints "<lineno><TAB><kind><TAB><name><TAB><var or ->" per `$(name` / backtick call on a code
# line or in an unquoted heredoc body, "<lineno><TAB>split<TAB><name><TAB>-" for a `$(` that
# ends a line with the call on the next, and "RAWCALLS<TAB>n" last.
_PROBE_CALLS_AWK="$_PROBE_AWK_LIB"'
BEGIN { na = split(mk, a1, "|"); for (i = 1; i <= na; i++) if (a1[i] != "") K[a1[i]] = "mkdir"
        nb = split(mt, a2, "|"); for (i = 1; i <= nb; i++) if (a2[i] != "") K[a2[i]] = "mktemp" }
function scan(line, no,   m, code, f, pre, v, ns, k, nc, c) {
  m = mask(line); code = line
  while (match(m, /\047x+\047/)) { code = substr(code, 1, RSTART) substr(code, RSTART + RLENGTH - 1); m = substr(m, 1, RSTART) substr(m, RSTART + RLENGTH - 1) }
  if (match(m, /(^|[[:space:]])#/)) code = substr(code, 1, RSTART)
  # every command word inside every $( … ) / backtick span — `$(cd d && fn)` is a call too
  ns = spans(code)
  for (k = 1; k <= ns; k++) {
    nc = cmdwords(SP[k])
    for (c = 1; c <= nc; c++) {
      f = CWD[c]; if (!(f in K)) continue
      pre = substr(code, 1, SS[k]); v = "-"
      if (match(pre, /[A-Za-z_][A-Za-z0-9_]*="?$/)) { v = substr(pre, RSTART); sub(/="?$/, "", v) }
      print no "\t" K[f] "\t" f "\t" v; n++
    }
  }
  return code
}
{
  if (nhd > 0) {
    if (heredoc_close($0)) next
    if (!hq[1]) scan($0, NR)
    next
  }
  if ($0 ~ /^[[:space:]]*#/) next
  if (split_at && $0 ~ /[^[:space:]]/) {
    w = $0; sub(/^[[:space:]]+/, "", w); sub(/[^A-Za-z0-9_:.-].*$/, "", w)
    if (w in K) { print NR "\tsplit\t" w "\t-"; n++ }
    split_at = 0
  }
  code = scan($0, NR)
  split_at = (code ~ /\$\([[:space:]]*\\?[[:space:]]*$/)
  heredoc_open($0)
}
END { print "RAWCALLS\t" n + 0 }'

# Judges every `$(fn …)` call of a mkdir builder on BASH's canonical text (`declare -f`, blocks
# headed "@@DHX-SRC file|lib"), where the structure is bash's own, not the author's layout:
# compound bodies indent +4, a subshell opens with `( ` at the same indent, a pipe or `&` after a
# closer sits on the closer's line. -v mk / -v mt: |-joined builder names, as for the call reader.
# Prints, for the file block, "SITE<TAB>k<TAB>fn<TAB>var<TAB>ok|<why>" for the k-th call (the
# same order the raw reader lists them, so the caller can align the two and refuse a mismatch),
# and "VIOL<TAB><why>" for each violation not tied to one call.
#
# A site passes only when all hold (2026-09-26, close review round 4 — see _builder_site_violations):
#   - it is a whole statement `X=$(…)` / `local X=$(…)` on its own line;
#   - that line runs in the probe's own shell: not inside a ( ) subshell, $( ), backticks or
#     <( ), and not inside a block that is piped, backgrounded or a coproc;
#   - the next statement is EXACTLY the fixture gate, in bash's canonical form:
#       [[ -n "$X" && -d "$X" ]] || { echo "…"; exit 1; }   (or `|| exit 1`)
#     with nothing in the message that runs (no $( ), no backtick, no backslash);
#   - a function that holds such a site (or calls one that does, transitively) runs in the probe's
#     own process wherever it is called — `( setup )`, `setup | cat`, `setup &` would each run its
#     exit somewhere that is not the probe (`if setup` and `setup || …` are fine; `X=$(setup)` is
#     itself a builder site, gated in turn).
# And the file must not be able to redefine what `exit` means: no function named exit, no
# expand_aliases (an alias for exit), no `enable` (enable -n exit), no extdebug (a DEBUG trap that
# skips the next command). Anything outside this grammar fails closed.
_PROBE_GATE_AWK="$_PROBE_AWK_LIB"'
BEGIN { na = split(mk, a1, "|"); for (i = 1; i <= na; i++) if (a1[i] != "") K[a1[i]] = "mkdir"
        na = split(mt, a2, "|"); for (i = 1; i <= na; i++) if (a2[i] != "") K[a2[i]] = "mktemp"
        WRAP = "__dhx_probe_parse__" }
/^@@DHX-SRC / { NBLK++; BSRC[NBLK] = $2; NL[NBLK] = 0; next }
{ NL[NBLK]++; T[NBLK, NL[NBLK]] = $0 }
# lex(b) — per line of block b: HD (1 unquoted heredoc body, 2 quoted body, 3 terminator), CL (the
# line starts in plain code), CB (it starts inside a subshell, $( ), backtick or <( )), IND, MK
# (the line with quoted text as x). Quote and paren state carry across lines.
function lex(b,   i, s, j, c, o, top, sq, k, pat, pre, ncs, ST, CS) {
  top = 0; sq = 0; nhd = 0; ncs = 0
  for (i = 1; i <= NL[b]; i++) {
    s = T[b, i]; HD[b, i] = 0
    if (nhd > 0) { if (heredoc_close(s)) HD[b, i] = 3; else HD[b, i] = hq[1] ? 2 : 1; CL[b, i] = 0; MK[b, i] = ""; continue }
    CL[b, i] = !sq; CB[b, i] = 0
    for (k = 1; k <= top; k++) {
      if (ST[k] != "OTHER" && ST[k] != "SUB") CL[b, i] = 0
      if (ST[k] != "OTHER" && ST[k] != "DQ") CB[b, i] = 1
    }
    IND[b, i] = match(s, /[^ ]/) ? RSTART - 1 : length(s)
    pat = (CL[b, i] && ncs > 0 && IND[b, i] == CS[ncs] + 4)
    if (CL[b, i] && ncs > 0 && IND[b, i] == CS[ncs] && s ~ /^ *esac/) ncs--
    o = ""
    for (j = 1; j <= length(s); j++) {
      c = substr(s, j, 1)
      if (sq) { if (c == "\047") { sq = 0; o = o c } else o = o "x"; continue }
      if (top > 0 && ST[top] == "DQ") {
        if (c == "\\") { o = o "xx"; j++; continue }
        if (c == "\"") { top--; o = o c; continue }
        if (c == "`") { ST[++top] = "BT"; o = o c; continue }
        if (c == "$" && substr(s, j + 1, 1) == "(") {
          if (substr(s, j + 2, 1) == "(") { ST[++top] = "OTHER"; ST[++top] = "OTHER"; o = o "$(("; j += 2; continue }
          ST[++top] = "SPAN"; o = o "$("; j++; continue
        }
        o = o "x"; continue
      }
      if (c == "\\") { o = o substr(s, j, 2); j++; continue }
      if (c == "\047") { sq = 1; o = o c; continue }
      if (c == "\"") { ST[++top] = "DQ"; o = o c; continue }
      if (c == "`") { if (top > 0 && ST[top] == "BT") top--; else ST[++top] = "BT"; o = o c; continue }
      if (c == "$" && substr(s, j + 1, 1) == "(") {
        if (substr(s, j + 2, 1) == "(") { ST[++top] = "OTHER"; ST[++top] = "OTHER"; o = o "$(("; j += 2; continue }
        ST[++top] = "SPAN"; o = o "$("; j++; continue
      }
      if (c == "(" && !pat) {
        pre = o; sub(/[ \t]+$/, "", pre)
        if (o ~ /[<>]$/) ST[++top] = "PROC"
        else if (pre ~ /^ *$/ || pre ~ /[;|&!{(]$/ || pre ~ /(^|[ ;])(then|do|else|elif|if|while|until|time|coproc)$/) {
          if (substr(s, j + 1, 1) == "(") { ST[++top] = "OTHER"; ST[++top] = "OTHER"; o = o "(("; j++; continue }
          ST[++top] = "SUB"
        } else ST[++top] = "OTHER"
        o = o c; continue
      }
      if (c == ")" && !pat) { if (top > 0) top--; o = o c; continue }
      o = o c
    }
    MK[b, i] = o
    if (CL[b, i] && o ~ /^ *case .* in $/) CS[++ncs] = IND[b, i]
    if (CL[b, i]) heredoc_open(s)
  }
}
function body(b, i,   t) { t = MK[b, i]; return substr(t, IND[b, i] + 1) }
function plain(b, i) { return CL[b, i] && !HD[b, i] }
function opener(b, i,   j) {
  for (j = i - 1; j >= 1; j--) if (plain(b, j) && IND[b, j] == IND[b, i] && body(b, j) !~ /^(else|elif)([ ;]|$)/) return j
  return 1
}
function closer(b, i,   j) {
  for (j = i + 1; j <= NL[b]; j++) if (plain(b, j) && IND[b, j] == IND[b, i] && body(b, j) ~ /^(\}|fi|done|esac)/) return j
  return NL[b]
}
# BR[b, i] — line i lies in a block that runs in a pipeline, in the background or as a coproc.
function badranges(b,   i, t, u, o, c, j) {
  for (i = 1; i <= NL[b]; i++) {
    if (!plain(b, i)) continue
    t = body(b, i)
    if (t ~ /^(\}|fi|done|esac)/) {
      u = t; sub(/^(\}|fi|done|esac)/, "", u); gsub(/\|\||&&|[0-9]*>&[0-9-]*|[0-9]*<&[0-9-]*|&>>?/, "", u)
      if (u ~ /[|&]/) { o = opener(b, i); for (j = o; j <= i; j++) BR[b, j] = 1 }
    }
    if (t ~ /^coproc / || t ~ /(^|[^|])\|&? *(while|until|for|if|case|select|\{)( |$)/) {
      c = closer(b, i); for (j = i; j <= c; j++) BR[b, j] = 1
    }
  }
}
# function ranges: FNS/FNE/FNN/FNB; encl(b, i) — the innermost function holding line i
function fnranges(b,   i, j, name) {
  for (i = 1; i <= NL[b]; i++) {
    if (!plain(b, i) || MK[b, i] !~ /^ *function [^ ]+ \(\) $/) continue
    name = MK[b, i]; sub(/^ *function /, "", name); sub(/ \(\) $/, "", name)
    for (j = i + 1; j <= NL[b]; j++) if (plain(b, j) && IND[b, j] == IND[b, i] && body(b, j) ~ /^\}/) break
    NF_++; FNS[NF_] = i; FNE[NF_] = j; FNN[NF_] = name; FNB[NF_] = b
  }
}
function encl(b, i,   f, best, bs) {
  best = ""; bs = 0
  for (f = 1; f <= NF_; f++) if (FNB[f] == b && FNS[f] < i && i <= FNE[f] && FNS[f] > bs) { bs = FNS[f]; best = FNN[f] }
  return best
}
# hasword(s, w) — w occurs in s as a whole word
function hasword(s, w,   p, r, a, z) {
  r = s
  while ((p = index(r, w)) > 0) {
    a = (p == 1) ? "" : substr(r, p - 1, 1); z = substr(r, p + length(w), 1)
    if (a !~ /[A-Za-z0-9_:.-]/ && z !~ /[A-Za-z0-9_:.-]/) return 1
    r = substr(r, p + length(w))
  }
  return 0
}
# srcscan(b) — every `source`/`.` in block b, at a command position of the lexed text (quotes,
# $( ) and backticks nested across lines), as "SRC<TAB>arg"; an eval outside every function as
# "TOPEVAL<TAB>line". Test brackets and arithmetic are blanked first.
function srcscan(b,   i, m, r, m0, r0, seg, ms, cut, sl, e, base, pos, j, c, d) {
  for (i = 1; i <= NL[b]; i++) {
    if (HD[b, i]) continue
    m = MK[b, i]; r = T[b, i]
    r = blank(m, r, "[[", " ]]"); m = BM; r = blank(m, r, "((", "))"); m = BM
    m0 = m; r0 = r; base = 0
    gsub(/\$\(/, " ;", m)
    while (length(m) > 0) {
      if (match(m, /(\|\||&&|[;&|(){}`])/)) { cut = RSTART; sl = RLENGTH; seg = substr(r, 1, cut - 1); ms = substr(m, 1, cut - 1); m = substr(m, cut + sl); r = substr(r, cut + sl) }
      else { cut = length(m) + 1; sl = 0; seg = r; ms = m; m = ""; r = "" }
      pos = base + 1
      while (match(ms, /^[[:space:]]+/) || match(ms, /^(then|do|else|elif|if|while|until|time|!|command|builtin)[[:space:]]+/) \
             || match(ms, /^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?=[^[:space:]]*[[:space:]]+/)) {
        pos += RLENGTH; ms = substr(ms, RLENGTH + 1); seg = substr(seg, RLENGTH + 1)
      }
      if (ms ~ /^(source|\.)[[:space:]]+[^[:space:]]/ && match(ms, /^[^[:space:]]+[[:space:]]+/)) {
        # the argument runs to the first unquoted space outside any $( ) — read on the unsplit line
        pos += RLENGTH; d = 0
        for (j = pos; j <= length(m0); j++) {
          c = substr(m0, j, 1)
          if (c == "$" && substr(m0, j + 1, 1) == "(") { d++; j++; continue }
          if (c == "(" && d > 0) { d++; continue }
          if (c == ")") { if (d == 0) break; d--; continue }
          if (c ~ /[[:space:];&|]/ && d == 0) break
        }
        print "SRC\t" substr(r0, pos, j - pos)
      }
      if (ms ~ /^eval([[:space:]]|$)/) { e = encl(b, i); if (e == "" || e == WRAP) print "TOPEVAL\t" T[b, i] }
      base += cut - 1 + sl
    }
  }
}
function blank(m, r, op, cl,   i, j) {
  while ((i = index(m, op)) > 0) {
    j = index(substr(m, i + length(op)), cl); j = (j > 0) ? i + length(op) + j - 1 + length(cl) - 1 : length(m)
    m = substr(m, 1, i - 1) sprintf("%" (j - i + 1) "s", "") substr(m, j + 1)
    r = substr(r, 1, i - 1) sprintf("%" (j - i + 1) "s", "") substr(r, j + 1)
  }
  BM = m; return r
}
function gate(b, i, v,   P, x, e) {
  P = sprintf("%" IND[b, i] "s", "")
  x = P "[[ -n \"$" v "\" && -d \"$" v "\" ]] || "
  if (T[b, i + 1] == x "exit 1;" || T[b, i + 1] == x "exit 1") return 1
  if (T[b, i + 1] != x "{ ") return 0
  e = T[b, i + 2]
  if (substr(e, 1, length(P) + 10) != P "    echo \"") return 0
  e = substr(e, length(P) + 11)
  if (e !~ /^[^"`\\]*"( 1>&2)?;$/ || e ~ /\$\(/) return 0
  return T[b, i + 3] == P "    exit 1" && (T[b, i + 4] == P "};" || T[b, i + 4] == P "}")
}
END {
  for (b = 1; b <= NBLK; b++) { lex(b); badranges(b); fnranges(b) }
  for (b = 1; b <= NBLK; b++) if (BSRC[b] == "file") srcscan(b)
  # every builder call in the file block, in the raw reader order, with its verdict
  for (b = 1; b <= NBLK; b++) {
    if (BSRC[b] != "file") continue
    for (i = 1; i <= NL[b]; i++) {
      if (HD[b, i] == 2 || HD[b, i] == 3) continue
      code = T[b, i]; m = mask(code)
      while (match(m, /\047x+\047/)) { code = substr(code, 1, RSTART) substr(code, RSTART + RLENGTH - 1); m = substr(m, 1, RSTART) substr(m, RSTART + RLENGTH - 1) }
      ns = spans(code)
      for (k = 1; k <= ns; k++) {
        nc = cmdwords(SP[k])
        for (c = 1; c <= nc; c++) {
          f = CWD[c]; if (!(f in K)) continue
          nk++; v = "-"; why = ""
          if (K[f] == "mktemp") { print "SITE\t" nk "\t" f "\t-\tmktemp"; continue }
          if (HD[b, i]) why = "inside a heredoc body"
          else if (!CL[b, i]) why = "not on a statement line of its own"
          else if (!match(MK[b, i], /^ *(local )?[A-Za-z_][A-Za-z0-9_]*="?\$\(/)) why = "not a whole X=$(fn …) statement"
          else {
            v = MK[b, i]; sub(/^ *(local )?/, "", v); sub(/=.*/, "", v); dq = (substr(MK[b, i], RLENGTH - 2, 1) == "\"")
            off = RLENGTH - 2; endp = -1
            for (q = 1; q <= ns; q++) if (SS[q] == off) endp = off + 2 + length(SP[q]) + 1
            rest = (endp < 0) ? "x" : substr(code, endp + 1)
            if (dq) { if (substr(rest, 1, 1) == "\"") rest = substr(rest, 2); else rest = "x" }
            if (rest != "" && rest != ";") why = "the $( ) is not the whole statement — a use of $" v " after it on the line runs before any gate"
            else if (CB[b, i]) why = "runs inside ( ), $( ), a backtick or <( ) — its exit would stop that, not the probe"
            else if (BR[b, i]) why = "runs in a piped, backgrounded or coproc block — its exit would stop that, not the probe"
            else if (!gate(b, i, v)) why = "the next statement is not the fixture gate [[ -n \"$" v "\" && -d \"$" v "\" ]] || { echo \"FAIL fixture setup: …\"; exit 1; }"
          }
          SL[b, i, f] = 1
          if (why == "") { e = encl(b, i); if (e != "" && e != WRAP) G[e] = 1 }
          print "SITE\t" nk "\t" f "\t" v "\t" (why == "" ? "ok" : why)
        }
      }
    }
  }
  # a function holding a gated site must be called as a plain statement, transitively
  do {
    ch = 0
    for (b = 1; b <= NBLK; b++) for (i = 1; i <= NL[b]; i++) {
      if (!plain(b, i) || MK[b, i] ~ /^ *function [^ ]+ \(\) $/) continue
      for (g in G) if (hasword(MK[b, i], g)) { e = encl(b, i); if (e != "" && e != WRAP && !(e in G)) { G[e] = 1; ch = 1 } }
    }
  } while (ch)
  for (b = 1; b <= NBLK; b++) {
    if (BSRC[b] != "file") continue
    for (i = 1; i <= NL[b]; i++) {
      if (HD[b, i]) continue
      t = MK[b, i]; lt = t; sub(/^ +/, "", lt)
      if (plain(b, i) && t ~ /^ *function exit \(\) $/) print "VIOL\tdefines a function named exit, so no gate in it can be trusted to stop: " lt
      if (T[b, i] ~ /expand_aliases|extdebug/) print "VIOL\tsets expand_aliases or extdebug, which can make exit do something else: " lt
      if (T[b, i] ~ /command_not_found_handle/) print "VIOL\tdefines command_not_found_handle, which runs code no reader attributes to the command that triggered it: " lt
      if (t ~ /(^|[;&|{( ])set +(-[A-Za-z]*[TE]|-o +(functrace|errtrace))/ || t ~ /(declare|typeset|local) +-[A-Za-z]*t/ || T[b, i] ~ /functrace|errtrace/) print "VIOL\tlets a DEBUG, RETURN or ERR trap run inside functions (functrace/errtrace), code no builder check sees: " lt
      nc = cmdwords(t); for (c = 1; c <= nc; c++) if (CWD[c] == "enable") print "VIOL\truns enable, which can switch the exit builtin off: " lt
      if (t ~ /^ *function [^ ]+ \(\) $/) continue
      # `X=$(g …)` is itself a builder site, judged above (its own gate catches an exit in g); anywhere
      # else g must run in the same process as the probe: not in ( ), $( ), backticks, a pipe, & or coproc
      u = t; gsub(/\|\||&&|[0-9]*>&[0-9-]*|[0-9]*<&[0-9-]*|&>>?/, "", u)
      for (g in G) {
        if (!hasword(t, g) || (b, i, g) in SL) continue
        if (!plain(b, i) || CB[b, i] || BR[b, i] || u ~ /[()`|&]/ || lt ~ /^coproc /)
          print "VIOL\t" g " holds a gated fixture builder, so it must run in the probe'"'"'s own shell (not in ( ), $( ), backticks, a pipe, & or a coproc): " lt
      }
    }
  }
}'

# _probe_canon <content> — the content as `declare -f` prints it (see above); rc 3 when bash
# cannot parse it.
_probe_canon() {
  bash -O extglob -n <<<"$1" 2>/dev/null || return 3
  printf '%s\n' "$1" | BASH_ENV= ENV= PATH=/nonexistent "$BASH" --norc --noprofile -O extglob -r -c '
src=$(</dev/stdin)
eval "__dhx_probe_parse__() {
$src
}" || exit 3
declare -f __dhx_probe_parse__' 2>/dev/null || return 3   # no redirect INSIDE: -r refuses any output redirection
}

# _probe_lib_canon <content>… — "@@DHX-SRC lib" blocks for the given lib files; rc 3 on a
# parse failure. Computed once per lint run and passed to every _probe_alloc_table call.
_probe_lib_canon() {
  local c t
  for c in "$@"; do
    t=$(_probe_canon "$c") || return 3
    printf '@@DHX-SRC lib\n%s\n' "$t"
  done
}

# _probe_alloc_table <content> [<lib-canon>] — FN/CALLS rows (see _PROBE_FN_AWK); rc 3 when the
# content does not parse.
_probe_alloc_table() {
  local t
  t=$(_probe_canon "$1") || return 3
  printf '@@DHX-SRC file\n%s\n%s\n' "$t" "${2:-}" | awk "$_PROBE_FN_AWK"
}

# _builder_site_violations <content> <table> <verdicts> — prints "<lineno>: <line>  [<why>]" for
# every `$(fn …)` call of an allocating function that fails the rule above. <verdicts> is
# _PROBE_GATE_AWK's output: the k-th SITE row judges the k-th call the raw reader lists, and a
# row whose function or variable differs from the raw call's fails closed rather than lending
# one call's verdict to another.
_builder_site_violations() {
  local table="$2" mk="" mt="" row no kind fn var canon raw i n line k=0 vf vv vw
  local -a L VF VV VW
  while read -r row fn kind; do   # default IFS: no field is ever empty (var is - when absent)
    [ "$row" = FN ] || continue
    if [ "$kind" = mktemp ]; then mt+="${mt:+|}$fn"; else mk+="${mk:+|}$fn"; fi
  done <<<"$table"
  [ -z "$mk$mt" ] && return 0
  mapfile -t L <<<"$1"
  n=${#L[@]}
  canon=$(awk -F'\t' '$1 == "CALLS" { print $2 }' <<<"$table")
  while IFS= read -r row; do
    case "$row" in
      SITE$'\t'*) row=${row#SITE$'\t'}; i=${row%%$'\t'*}; row=${row#*$'\t'}
                  VF[i]=${row%%$'\t'*}; row=${row#*$'\t'}; VV[i]=${row%%$'\t'*}; VW[i]=${row#*$'\t'} ;;
      VIOL$'\t'*) printf '0: %s\n' "${row#VIOL$'\t'}" ;;
    esac
  done <<<"${3:-}"
  while read -r no kind fn var; do
    if [ "$no" = RAWCALLS ]; then raw=$kind; continue; fi
    k=$((k + 1))
    line=${L[no - 1]}
    case "$kind" in
      mktemp) printf '%d: %s  [%s runs mktemp: inside $( ) no gate can stop the probe — use an out-var]\n' "$no" "$line" "$fn" ;;
      split)  printf '%d: %s  [the $( ) holding %s spans lines — put the call on one line so it can be gated]\n' "$no" "$line" "$fn" ;;
      mkdir)
        [[ "$line" =~ $_MKDIR_MARKER_RE ]] && continue
        if [ "$var" = - ]; then
          printf '%d: %s  [%s creates a directory; capture it in a variable and gate it]\n' "$no" "$line" "$fn"
        else
          vf=${VF[k]-} vv=${VV[k]-} vw=${VW[k]-}
          if [ "$vf" != "$fn" ] || [ "$vv" != "$var" ]; then
            printf '%d: %s  [bash'"'"'s reading of this call (%s) does not line up with the line reader'"'"'s (%s) — the check cannot place it]\n' "$no" "$line" "${vf:-none}=${vv:-none}" "$fn=$var"
          elif [ "$vw" != ok ]; then
            printf '%d: %s  [%s creates a directory; %s]\n' "$no" "$line" "$fn" "$vw"
          fi
        fi ;;
    esac
  done < <(awk -v mk="$mk" -v mt="$mt" "$_PROBE_CALLS_AWK" <<<"$1")
  if [ "${raw:-0}" != "${canon:-0}" ]; then
    printf '0: bash sees %s $( ) call(s) of allocating functions, the line reader %s — a call it cannot place (split across lines, inside an unusual quote); rewrite it as X=$(fn …) on one line\n' "${canon:-0}" "${raw:-0}"
  fi
}

_builder_lint_message() { # <file> <hits>
  cat >&2 <<LINTMSG
ERROR: $1 calls a fixture-allocating function inside \$( ) with nothing to stop the probe
(probe fixture-builder lint).
$2

Inside \$( ) the function runs in a subshell: an exit there stops only the subshell, and
the probe carries on with whatever the substitution printed — nothing, or a path that was
never created — so its next cd or git lands in the repo. For a function that creates
directories, gate the result in the probe's own shell with EXACTLY this line, next — nothing
may use the variable before it, not even later on the same line, and neither line may sit
inside ( ), a pipe, & or a coproc:

    d=\$(mkfixture a)
    [[ -n "\$d" && -d "\$d" ]] || { echo "FAIL fixture setup: mkfixture a"; exit 1; }

(or mark the line # mkdir-gate: <why> when it returns something other than a dir path).
A function that runs mktemp must set an out-var instead (fn T; printf -v "\$1" inside).
See tests/probes/README.md, "Fixture setup is load-bearing".
LINTMSG
}

_mktemp_lint_message() { # <file> <hits>
  cat >&2 <<LINTMSG
ERROR: $1 assigns a mktemp result that nothing stops on (probe unchecked-mktemp lint).
$2

Probes run without errexit, so a failed mktemp leaves the variable EMPTY and the probe
carries on: cd "" stays in the repo and git -C "" means the repo. Gate it within the next
3 code lines with a test that STOPS, the d865fff5 shape:

    t=\$(mktemp -d)
    [[ -n "\$t" && -d "\$t" ]] || { echo "FAIL fixture setup: mktemp -d failed"; exit 1; }

or guard the line itself: t=\$(mktemp -d) || exit 1 (not after local/declare/export,
whose own status masks mktemp's). For a joint gate further down, mark the assignment
line: # mktemp-gate: <why>. If the fixture is built inside a function, have it set an
out-var (printf -v) rather than being called as X=\$(fn): an exit inside \$( ) stops
only the subshell.
LINTMSG
}

# _probe_resolve_src <probe-path> <sourcing-file> <canon of sourcing file> <expr> — the repo-relative
# path a `source <expr>` names, or rc 1. `$(dirname "$0")` is the probe's directory,
# `$(dirname "${BASH_SOURCE[0]}")` the sourcing file's, `$(cd X && pwd)` is X, and a variable is
# replaced by its value only when the sourcing file assigns it exactly once. Anything else — a
# second assignment, an argument, `~`, an absolute path, a value still holding `$` — fails.
_probe_resolve_src() {
  local probe_dir src_dir canon="$3" e="$4" v val i out="" part
  local -a parts=()
  probe_dir=$(dirname -- "$1"); src_dir=$(dirname -- "$2")
  for ((i = 0; i < 12; i++)); do
    e=${e//\"/}
    e=${e//'$(dirname $0)'/"$probe_dir"}; e=${e//'$(dirname -- $0)'/"$probe_dir"}
    e=${e//'$(dirname ${BASH_SOURCE[0]})'/"$src_dir"}; e=${e//'$(dirname -- ${BASH_SOURCE[0]})'/"$src_dir"}
    e=${e//'$(dirname $BASH_SOURCE)'/"$src_dir"}
    if [[ "$e" =~ \$\(git\ [^\)]*rev-parse\ --show-toplevel[^\)]*\) ]]; then
      e=${e/"${BASH_REMATCH[0]}"/"."}; continue
    fi
    if [[ "$e" =~ \$\(cd\ (--\ )?([^\;\&\)\$]*)(\ \&\&\ |\;\ ?)pwd(\ -P)?\) ]]; then
      e=${e/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[2]}"}; continue
    fi
    if [[ "$e" =~ \$\{?([A-Za-z_][A-Za-z0-9_]*)\}? ]]; then
      v=${BASH_REMATCH[1]}
      [ "$(grep -cE "(^|[^A-Za-z0-9_])$v\+?=" <<<"$canon")" -eq 1 ] || return 1
      val=$(grep -oE "(^|[^A-Za-z0-9_])$v=[^;]*" <<<"$canon" | head -1); val=${val#*"$v="}
      e=${e/"${BASH_REMATCH[0]}"/"$val"}; continue
    fi
    break
  done
  e=${e//\"/}
  [[ -z "$e" || "$e" == *'$'* || "$e" == *'`'* || "$e" == '~'* || "$e" == /* ]] && return 1
  IFS=/ read -r -a parts <<<"$e"
  local -a st=()
  for part in "${parts[@]}"; do
    case "$part" in ''|.) ;; ..) [ "${#st[@]}" -gt 0 ] || return 1; unset 'st[${#st[@]}-1]' ;; *) st+=("$part") ;; esac
  done
  out=$(IFS=/; printf '%s' "${st[*]}")
  [ -n "$out" ] && printf '%s\n' "$out"
}

# _probe_marked_sources <content> <expr> — how many code lines (heredoc bodies skipped) source
# <expr> and carry `# mkdir-gate:`; each unreadable source statement needs one of its own.
_PROBE_MARKSRC_AWK="$_PROBE_AWK_LIB"'
{ if (nhd > 0) { heredoc_close($0); next }
  if ($0 ~ /#[[:space:]]*mkdir-gate:[[:space:]]*[^[:space:]]/ && index($0, e) \
      && $0 ~ /(^|[;&|{(]|then|do)[[:space:]]*(source|\.)[[:space:]]/) n++
  heredoc_open($0) }
END { print n + 0 }'
_probe_marked_sources() { awk -v e="$2" "$_PROBE_MARKSRC_AWK" <<<"$1"; }

# _probe_read_src <path> — a tracked file's content: the index blob when _PROBE_READ=index (the
# staged lint), else the working tree. rc 1 when the path is not tracked.
_probe_read_src() {
  git ls-files --error-unmatch -- "$1" >/dev/null 2>&1 || return 1
  if [ "${_PROBE_READ:-worktree}" = index ]; then git show ":$1" 2>/dev/null; else cat -- "$1"; fi
}

# _builder_file_model <path> <content> <lib-canon> — everything the builder rule reads for one
# file, as prefixed lines: "V <violation>" (file-level: unparseable, an unreadable source, a
# top-level eval, the exit/trace bans), "T <row>" (the allocating-function table) and "G <row>"
# (the canonical-gate verdicts). _builder_file_violations and the AC-1 record generator
# (reports/2026-09-26-probe-mkdir-helpers-evidence/record-sites-at-close.sh) both read it, so
# the record is the lint's own reading. A file bash cannot parse is itself a violation.
#
# A file the probe SOURCES defines functions this reader would otherwise never see, so a
# `$(fn …)` of one of them could be an unread builder (2026-09-26, round 6 follow-through). Every
# `source`/`.` is resolved (_probe_resolve_src); a tracked file is read as a lib, and followed in
# turn; one that cannot be resolved or is not tracked (outside the repo, generated at run time, an
# argument) FAILS unless its source line carries `# mkdir-gate: <why>`. A top-level eval can
# define functions no reader sees: it fails outright (none in the tree, 2026-09-26).
_builder_file_model() {
  local canon table mk="" mt="" row fn kind extra="" p c q e from
  local -a queue=() seen=()
  if ! canon=$(_probe_canon "$2"); then
    echo "V 0: bash cannot parse $1 (bash -n) — a probe that does not parse cannot be checked or run"
    return
  fi
  table=$(printf '@@DHX-SRC file\n%s\n%s\n' "$canon" "${3:-}" | awk "$_PROBE_FN_AWK")
  # follow what the file sources (breadth-first, each tracked file once)
  local bans=""
  queue=("$1"); local -A CAN=(["$1"]="$canon") SEEN=(["$1"]=1) SRCN=()
  while [ "${#queue[@]}" -gt 0 ]; do
    from=${queue[0]}; queue=("${queue[@]:1}")
    while IFS= read -r row; do
      case "$row" in
        VIOL$'\t'*) [ "$from" = "$1" ] && bans+="V 0: ${row#VIOL$'\t'}"$'\n' ;;
        TOPEVAL$'\t'*) [ "$from" = "$1" ] && echo "V 0: runs eval at top level, which can define functions no reader sees — move the code into a function or a tests/probes/lib file" ;;
        SRC$'\t'*)
          e=${row#SRC$'\t'}
          if p=$(_probe_resolve_src "$1" "$from" "${CAN[$from]}" "$e") && c=$(_probe_read_src "$p"); then
            [[ "$p" == tests/probes/lib/* ]] && continue
            [ -n "${SEEN[$p]:-}" ] && continue
            SEEN[$p]=1
            if q=$(_probe_canon "$c"); then CAN[$p]=$q; extra+="@@DHX-SRC lib"$'\n'"$q"$'\n'; queue+=("$p")
            else echo "V 0: sources $p, which bash cannot parse"; fi
          else
            [ "$from" = "$1" ] || e="$e (sourced from $from)"
            SRCN[${row#SRC$'\t'}]=$(( ${SRCN[${row#SRC$'\t'}]:-0} + 1 ))
            [ "$from" = "$1" ] && [ "$(_probe_marked_sources "$2" "${row#SRC$'\t'}")" -ge "${SRCN[${row#SRC$'\t'}]}" ] \
              || echo "V 0: sources $e, a file the lint cannot read (not resolvable to a tracked file) — its functions could be builders no check sees; move them to tests/probes/lib, or mark the source line # mkdir-gate: <why none is called as X=\$(fn …)>"
          fi ;;
      esac
    done < <(printf '@@DHX-SRC file\n%s\n' "${CAN[$from]}" | awk -v mk= -v mt= "$_PROBE_GATE_AWK")
  done
  [ -n "$extra" ] && table=$(printf '@@DHX-SRC file\n%s\n%s\n%s\n' "$canon" "${3:-}" "$extra" | awk "$_PROBE_FN_AWK")
  while read -r row fn kind; do
    [ "$row" = FN ] || continue
    if [ "$kind" = mktemp ]; then mt+="${mt:+|}$fn"; else mk+="${mk:+|}$fn"; fi
  done <<<"$table"
  # the bans (exit, command_not_found_handle, functrace …) guard every gate — mktemp gates too —
  # so they apply to a file with no builder; with builders the verdict pass prints them
  [ -z "$mk$mt" ] && { printf '%s' "$bans"; return 0; }
  sed 's/^/T /' <<<"$table"
  printf '@@DHX-SRC file\n%s\n%s\n%s\n' "$canon" "${3:-}" "$extra" | awk -v mk="$mk" -v mt="$mt" "$_PROBE_GATE_AWK" | sed 's/^/G /'
}

# _builder_file_violations <path> <content> <lib-canon> — the builder rule for one file, printed
# as violations (see _builder_file_model for what is read).
_builder_file_violations() {
  local model
  model=$(_builder_file_model "$@")
  sed -n 's/^V //p' <<<"$model"
  grep -q '^T ' <<<"$model" || return 0
  _builder_site_violations "$2" "$(sed -n 's/^T //p' <<<"$model")" "$(sed -n 's/^G //p' <<<"$model")"
}

lint_probe_mktemp_gates() {
  local status old file diff added nums full_content hits libcanon f
  local found=0
  local -a staged=() libs=() files=()
  while IFS= read -r -d '' status; do
    old=""
    case "$status" in
      R*) IFS= read -r -d '' old || break
          IFS= read -r -d '' file || break ;;
      *)  IFS= read -r -d '' file || break ;;
    esac
    case "$file" in *.sh) ;; *) continue ;; esac
    staged+=("$file")
    if [ -n "$old" ]; then
      diff=$(git diff --cached -M -U0 -- "$old" "$file" || true)
    else
      diff=$(git diff --cached -U0 -- "$file" || true)
    fi
    added=$(grep -E '^\+[^+]' <<<"$diff" | sed 's/^+//' || true)
    [ -z "$added" ] && continue
    # New-file line numbers of every added line, from the -U0 hunk headers (+start[,count]).
    nums=$(awk '/^@@/ { s = $3; sub(/^\+/, "", s); c = split(s, a, ","); n = (c > 1) ? a[2] : 1
                        for (i = 0; i < n; i++) printf "%d ", a[1] + i }' <<<"$diff")
    full_content=$(git show ":$file" 2>/dev/null || true)
    hits=$(_mktemp_site_violations "$full_content" "$nums" | sed 's/^/    /')
    [ -z "$hits" ] && continue
    _mktemp_lint_message "$file" "$hits"
    FAIL=1
    found=1
  done < <(git diff --cached -z --name-status -M --diff-filter=ACMR -- 'tests/probes/' 2>/dev/null || true)

  # Builder rule: every line of each staged probe's INDEX blob; every tracked probe when a lib
  # is staged (a lib body edit changes call sites in files the commit never touched).
  [ "${#staged[@]}" -eq 0 ] && { [ "$found" -eq 0 ]; return; }
  mapfile -t libs < <(git ls-files -- 'tests/probes/lib/*.sh' 2>/dev/null)
  libcanon=""
  for f in "${libs[@]}"; do
    if ! full_content=$(git show ":$f" 2>/dev/null) || ! hits=$(_probe_lib_canon "$full_content"); then
      _builder_lint_message "$f" "    0: bash cannot parse this lib — every probe's helper table depends on it"
      FAIL=1; return 1
    fi
    libcanon+="$hits"$'\n'
  done
  files=("${staged[@]}")
  for f in "${staged[@]}"; do
    [[ "$f" == tests/probes/lib/* ]] || continue
    mapfile -t files < <(git ls-files -- 'tests/probes/*.sh' 2>/dev/null)
    break
  done
  for f in "${files[@]}"; do
    full_content=$(git show ":$f" 2>/dev/null) || continue
    hits=$(_PROBE_READ=index _builder_file_violations "$f" "$full_content" "$libcanon" | sed 's/^/    /')
    [ -z "$hits" ] && continue
    _builder_lint_message "$f" "$hits"
    FAIL=1
    found=1
  done
  [ "$found" -eq 0 ]
}

# lint_probe_mktemp_gates_tree — both checkers over EVERY line of every tracked
# tests/probes/**/*.sh in the working tree (run from the repo root). Prints
# "<file>:<lineno>: <line>" per violation; returns 1 if any. Does not touch FAIL.
lint_probe_mktemp_gates_tree() {
  local f out rc=0 libcanon="" c w i=0
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    c=$(_probe_lib_canon "$(cat "$f")") || { echo "$f:0: bash cannot parse this lib"; rc=1; continue; }
    libcanon+="$c"$'\n'
  done < <(git ls-files -- 'tests/probes/lib/*.sh' 2>/dev/null)
  # Files are independent and each costs a handful of process spawns, so they run 8 at a
  # time into numbered files, read back in ls-files order (the report stays deterministic).
  w=$(mktemp -d "${TMPDIR:-/tmp}/probe-lint-tree.XXXXXX") || { echo "tests/probes:0: cannot create a scratch dir for the whole-tree lint"; return 1; }
  while IFS= read -r f; do
    [ -f "$f" ] || continue
    i=$((i + 1))
    (
      c=$(cat "$f")
      { _mktemp_site_violations "$c" ALL || true; _builder_file_violations "$f" "$c" "$libcanon" || true; } | sed "s|^|$f:|" > "$w/$i"
    ) &
    (( i % 8 == 0 )) && wait
  done < <(git ls-files -- 'tests/probes/*.sh' 2>/dev/null)
  wait
  for ((c = 1; c <= i; c++)); do
    [ -s "$w/$c" ] || continue
    cat "$w/$c"; rc=1
  done
  rm -rf "$w"
  return "$rc"
}

# Staged paths for WHOLE-FILE checks — every caller reads the staged blob (`git show ":$f"`),
# never the staged diff. Prints added/copied/modified paths, optionally limited by the pathspec
# args. Shared by checks #1-#3 (hook headers), #4 (the HP registry), #9 (corpus cells) and the
# #5/#5b collector below, so the rename rule lives once. --no-renames is load-bearing: with
# rename detection on (git's default; diff.renames unset here) a `git mv` is status R, which
# ACM drops, so a moved file was never checked at its new path — even a rename that also edits
# it (measured 2026-09-25 on #5/#5b: R087 with both violation shapes appended, rc=0). Split
# into D + A, the new path is an A and the D is dropped. Same fix as
# scripts/hooks/pre-commit.d/1{0,1}-backlog-*.sh. NOT for a check that reads the staged DIFF:
# with --no-renames the diff renders a renamed file's whole content as added, so such a check
# must pair renames instead — lint_probe_set_flags is the worked example.
# Errexit-safe; always returns 0.
staged_whole_files() {
  git diff --cached --name-only --diff-filter=ACM --no-renames "$@" 2>/dev/null || true
}

# Staged shell files for the commit-time lints #5 and #5b — ONE collector, so the two checks
# cannot disagree about which staged files are shell. Prints staged whole-file candidates
# (staged_whole_files above, so a rename is scanned at its new path — a revived .inactive/
# spike included) that are regular blobs (mode 100…, no symlink/gitlink) under dhx/,
# dhx-plugin/plugins/dhx/hooks/, scripts/ and tests/ and are `*.sh` or carry a shell shebang
# on the STAGED blob's first line (scripts/hooks/commit-msg has no suffix). NO path exclusions
# here: each check applies the gate-wide `Exclusions:` line in this file's header itself — #5
# and #5b both skip .inactive/ and .planned/, as their at-rest probes do. Errexit-safe; always
# returns 0.
staged_shell_files() {
  local candidates f mode first
  candidates=$(staged_whole_files -- dhx dhx-plugin/plugins/dhx/hooks scripts tests)
  [ -z "$candidates" ] && return 0
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    mode=$(git ls-files -s -- "$f" 2>/dev/null || true)
    case "${mode:0:3}" in 100) ;; *) continue ;; esac
    if [[ "$f" != *.sh ]]; then
      first=""
      IFS= read -r first < <(git show ":$f" 2>/dev/null) || true
      [[ "$first" =~ ^\#!.*[/[:space:]](ba|z|k|da)?sh([[:space:]]|$) ]] || continue
    fi
    printf '%s\n' "$f"
  done <<< "$candidates"
  return 0
}

# 5. HP-028 SIGPIPE+pipefail shapes — `p | grep -q X` and every other spelling of a pipe
# into an early-exit reader. ONE detector, scripts/lib/hp028-scan.awk, shared with the
# at-rest probe tests/probes/probe-sigpipe-pipefail-shapes.sh — neither carries its own
# pattern (2026-09-25 row: this check's own `'| *grep -[qm]'` had drifted from the probe
# and scanned staged dhx/*.sh only, so a scripts/ or tests/ site passed every commit).
#
# Scope: staged (ACM) files under the probe's four roots that are shell — `*.sh` or a
# shell shebang on the STAGED blob's first line (scripts/hooks/commit-msg has no suffix).
# The scanner runs from ITS OWN STAGED COPY, never the worktree: this gate executes from
# the worktree of every concurrent session, and a peer's half-saved scanner must not
# change another commit's verdict. FAIL CLOSED: when shell files need scanning and that
# copy is missing, empty or makes awk error, the commit blocks naming the scanner — an
# unusable detector reading as "zero hits" is the silent pass this check exists to stop.
#
# Fixture coupling: a probe that copies THIS script into a fixture repo must copy
# scripts/lib/hp028-scan.awk beside it — staging any shell file there otherwise blocks
# (by design). Five do: probe-red-commit-attribution, probe-red-debt-pairing,
# probe-multi-cc-validator-decoupling, probe-hermetic-tier-green-token, probe-live-runtime-tier.
#
# Callable seam (same shape as lint_probe_set_flags): the probe sources this script with
# DHX_SKIP_SET_FLAG_LINT_TESTS=1 inside a fixture repo and calls it. Sets the shared FAIL
# accumulator and returns its OWN verdict. Errexit-safe: every command that may
# legitimately fail is inside an `if` or carries `|| true`.
lint_hp028_staged() {
  local listed f scanner errf out found=0
  local -a shell_files=()
  listed=$(staged_shell_files)
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    case "$f" in */.inactive/*|*/.planned/*) continue ;; esac   # the header's Exclusions line
    shell_files+=("$f")
  done <<< "$listed"
  [ "${#shell_files[@]}" -eq 0 ] && return 0

  scanner=$(mktemp) errf=$(mktemp)
  if ! git show ":scripts/lib/hp028-scan.awk" > "$scanner" 2>/dev/null || [ ! -s "$scanner" ]; then
    cat >&2 <<EOF
ERROR: HP-028 gate cannot run — scripts/lib/hp028-scan.awk is not in the index.

  ${#shell_files[@]} staged shell file(s) need the HP-028 scan, and this gate fails
  CLOSED rather than read a missing detector as zero hits. Restore and stage it:
    git checkout HEAD -- scripts/lib/hp028-scan.awk && git add scripts/lib/hp028-scan.awk
EOF
    rm -f "$scanner" "$errf"; FAIL=1; return 1
  fi
  for f in "${shell_files[@]}"; do
    if ! out=$(awk -v label="$f" -f "$scanner" < <(git show ":$f" 2>/dev/null) 2>"$errf"); then
      cat >&2 <<EOF
ERROR: HP-028 gate cannot run — the staged scripts/lib/hp028-scan.awk fails on $f:

$(cat "$errf")

  Failing CLOSED. Fix the scanner (its own probe is
  tests/probes/probe-sigpipe-pipefail-shapes.sh), then re-stage it.
EOF
      FAIL=1; found=1; break
    fi
    [ -z "$out" ] && continue
    while IFS= read -r hit; do
      [ -z "$hit" ] && continue
      cat >&2 <<EOF
ERROR: ${hit%%:*}:$(cut -d: -f2 <<<"$hit") introduces a SIGPIPE+pipefail-prone shape (HP-028).

  $(cut -d: -f3- <<<"$hit")

  A pipe into an early-exit reader (grep/egrep/fgrep/rg with -q, -m, --quiet,
  --silent or --max-count, in any spelling or argument position). Replace, BY PRODUCER:
    grep -q PAT <<<"\$VAR"                 # echo "\$VAR" or printf '%s\n' "\$VAR"
    grep -q PAT < <(printf '%s' "\$VAR")   # printf '%s' — NO trailing newline
    grep -q PAT < <(cmd args)              # any command output

  See docs/hook-patterns.md HP-028. A fixture that constructs the broken form on
  purpose is exempted by an 'HP-028' token on the same line.
EOF
      FAIL=1; found=1
    done <<< "$out"
  done
  rm -f "$scanner" "$errf"
  [ "$found" -eq 0 ]
}

# 5b. TAB-valued IFS — `read` with a TAB-valued IFS, in every spelling. TAB is IFS whitespace, so
# `read` collapses a run of tabs: an EMPTY leading or middle field vanishes and every later field
# shifts one variable left, silently. ONE detector, scripts/lib/tab-ifs-scan.sh — pattern, ALLOW
# list and judgement — shared with the at-rest probe tests/probes/probe-tab-ifs-field-collapse-lint.sh
# (docs/decisions.md 2026-09-25 gate-check row: that probe arms at commit only when tests/probes/*
# or dhx/*.js is staged, so a site staged anywhere else passed every commit — measured in a
# fixture repo, gate rc=0).
#
# Same contract as #5, three differences. (1) The detector is bash, RUN as a child process from
# its STAGED copy, never sourced: a sourced staged file would share this gate's FAIL, shell
# options and traps. (2) The staged blobs are written into a temp root and the scanner runs over
# them there — the code path the probe runs over the worktree, so equal bytes get equal verdicts.
# (3) ALLOW judgement is strict: every entry naming a staged file must match exactly one of its
# lines (converting an exempt site forces dropping its entry in the same commit), and when the
# scanner itself is staged, EVERY entry is judged against its path's INDEX copy, so an ALLOW-only
# edit cannot slip through. FAIL CLOSED: the scanner missing or empty in the index, or any exit
# other than 0 (clean) / 1 (findings), blocks naming the scanner. Skips .inactive/ and .planned/
# per the header's `Exclusions:` line: a dormant file is not live code, and reviving one means
# moving it to a live path, which stages it THERE — where this check scans it.
#
# Fixture coupling: probes copying this script into a fixture repo seed its scripts/lib files
# through tests/probes/lib/gate-fixture-libs.sh — one list, and a cell in the TAB-IFS probe fails
# when this file names a scripts/lib path the list lacks.
lint_tab_ifs_staged() {
  local listed f p l tmp rc out errtxt found=0 scanner_staged=0
  local -a rel=() args=()
  local -A seen=()
  listed=$(staged_shell_files)
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    case "$f" in */.inactive/*|*/.planned/*) continue ;; esac   # the header's Exclusions line
    rel+=("$f"); seen[$f]=1
    [ "$f" = "scripts/lib/tab-ifs-scan.sh" ] && scanner_staged=1
  done <<< "$listed"
  [ "${#rel[@]}" -eq 0 ] && return 0

  tmp=$(mktemp -d)
  if ! git show ":scripts/lib/tab-ifs-scan.sh" > "$tmp/scanner.sh" 2>/dev/null || [ ! -s "$tmp/scanner.sh" ]; then
    cat >&2 <<EOF
ERROR: TAB-IFS gate cannot run — scripts/lib/tab-ifs-scan.sh is not in the index.

  ${#rel[@]} staged shell file(s) need the TAB-IFS scan, and this gate fails
  CLOSED rather than read a missing detector as zero hits. Restore and stage it:
    git checkout HEAD -- scripts/lib/tab-ifs-scan.sh && git add scripts/lib/tab-ifs-scan.sh
EOF
    rm -rf "$tmp"; FAIL=1; return 1
  fi
  # Parse the whole file first: bash parses as it runs, so a syntax error past the scanner's
  # last `exit` would otherwise never be seen.
  if ! bash -n "$tmp/scanner.sh" 2>"$tmp/err"; then
    cat >&2 <<EOF
ERROR: TAB-IFS gate cannot run — the staged scripts/lib/tab-ifs-scan.sh does not parse:

$(cat "$tmp/err")

  Failing CLOSED. Fix the scanner (its own probe is
  tests/probes/probe-tab-ifs-field-collapse-lint.sh), then re-stage it.
EOF
    rm -rf "$tmp"; FAIL=1; return 1
  fi
  if [ "$scanner_staged" -eq 1 ]; then
    args+=(--all-allow)
    # A --list-allow failure is not handled here: the full run below fails the same way.
    if out=$(bash "$tmp/scanner.sh" --list-allow 2>/dev/null); then
      while IFS= read -r p; do
        p=${p%%|*}
        { [ -n "$p" ] && [ -z "${seen[$p]:-}" ]; } || continue
        git cat-file -e ":$p" 2>/dev/null || continue   # not in the index: judged 0 hits, STALE
        rel+=("$p"); seen[$p]=1
      done <<< "$out"
    fi
  fi
  for f in "${rel[@]}"; do
    mkdir -p "$tmp/root/$(dirname "$f")"
    git show ":$f" > "$tmp/root/$f" 2>/dev/null || true
  done
  if out=$(bash "$tmp/scanner.sh" --root "$tmp/root" "${args[@]}" -- "${rel[@]}" 2>"$tmp/err"); then rc=0; else rc=$?; fi
  errtxt=$(cat "$tmp/err" 2>/dev/null || true)
  rm -rf "$tmp"
  case "$rc" in
    0) return 0 ;;
    1) ;;
    *) cat >&2 <<EOF
ERROR: TAB-IFS gate cannot run — the staged scripts/lib/tab-ifs-scan.sh exited $rc:

${errtxt:-  (no diagnostic)}

  Failing CLOSED. Fix the scanner (its own probe is
  tests/probes/probe-tab-ifs-field-collapse-lint.sh), then re-stage it.
EOF
       FAIL=1; return 1 ;;
  esac
  while IFS= read -r l; do
    case "$l" in
      "UNALLOWED "*)
        l=${l#UNALLOWED }
        cat >&2 <<EOF
ERROR: ${l%%:*}:$(cut -d: -f2 <<<"$l") assigns IFS a TAB-valued separator.

  $(cut -d: -f3- <<<"$l")

  TAB is IFS whitespace: read collapses an EMPTY field and shifts every later
  field one variable left, silently. Use instead:
    NUL framing      jq -j with "\u0000" after every field, one read -r -d '' per field
    delimiter split  mapfile -t -d \$'\t' F <<<"\$row"
    unit separator   a row joined and split on \x1f
  An exemption needs a fixed-format external producer and a reason, in the ALLOW
  list of scripts/lib/tab-ifs-scan.sh (see its header).
EOF
        FAIL=1; found=1 ;;
      "STALE "*)
        l=${l#STALE }
        cat >&2 <<EOF
ERROR: TAB-IFS ALLOW entry ${l% (matches*} is stale in the staged tree (${l##* (}

  0 hits: its exempt site was converted away — delete the entry from the ALLOW
          list in scripts/lib/tab-ifs-scan.sh in this same commit.
  2+ hits: a second TAB-valued IFS line hides behind the entry's anchor — convert it.
EOF
        FAIL=1; found=1 ;;
    esac
  done <<< "$out"
  [ "$found" -eq 0 ]
}

# D-12 source-time guard: when tests/test-probe-set-flag-lint.sh sources this
# script to import lint_probe_set_flags, return BEFORE running any gate check
# (and before the test wiring below re-invokes the harness — recursion guard).
if [ "${DHX_SKIP_SET_FLAG_LINT_TESTS:-0}" = "1" ]; then
  return 0 2>/dev/null || exit 0
fi

# 1. Collect staged dhx hook files (Added/Copied/Modified only — ignore deletes; a rename is
#    checked at its new path, see staged_whole_files)
STAGED=$(staged_whole_files | grep -E '^dhx/.*\.sh$' || true)

FAIL=0

# 2/3. Per-hook checks
if [ -n "$STAGED" ]; then
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    # Read from the staged blob, not the working tree, so partial stages still work
    STAGED_CONTENT=$(git show ":$f" 2>/dev/null || true)
    if [ -z "$STAGED_CONTENT" ]; then
      continue
    fi

    # Parse ALL '# Patterns:' lines in the file, not just the first. This
    # ensures appended/duplicate header lines (legitimate or malicious) are
    # validated too — the gate is a contract on the entire file.
    PATTERNS_LINES=$(printf '%s\n' "$STAGED_CONTENT" | grep '^# Patterns:' || true)

    if [ -z "$PATTERNS_LINES" ]; then
      cat >&2 <<EOF
ERROR: $f is missing a '# Patterns:' header line.

Every hook in dhx/ must declare its runtime assumptions. Either:
  (a) Reference existing pattern IDs from docs/hook-patterns.md
      (format: # Patterns: HP-001, HP-002, HP-003)
  (b) Write a probe to verify a new assumption, add an HP-NNN entry
      to docs/hook-patterns.md, then reference it here

See docs/hook-dev-guide.md § "Adding a new hook" for the full workflow.
EOF
      FAIL=1
      continue
    fi

    IDS=$(printf '%s\n' "$PATTERNS_LINES" | grep -oE 'HP-[0-9]+' | sort -u || true)
    if [ -z "$IDS" ]; then
      cat >&2 <<EOF
ERROR: $f has a '# Patterns:' header but no HP-NNN IDs were parsed.

The line must reference at least one HP-NNN identifier from
docs/hook-patterns.md. Example:
  # Patterns: HP-001, HP-007, HP-009
EOF
      FAIL=1
      continue
    fi

    for id in $IDS; do
      if ! grep -q "^## $id " "$REGISTRY" 2>/dev/null; then
        cat >&2 <<EOF
ERROR: $f references unknown pattern $id.

Add the pattern to docs/hook-patterns.md first, with verified
evidence (probe, code trace, dry-run, or upstream link). Then
rerun this commit.

If the assumption is novel, write a probe:
  1. Create .inactive/probe-<claim>.sh
  2. Install temporarily via ~/.claude/settings.json
  3. Trigger the scenario, collect /tmp/probe-<claim>.log
  4. Add the HP-NNN entry with the probe as evidence
  5. Remove from settings.json, leave the probe file
EOF
        FAIL=1
      fi
    done
  done <<< "$STAGED"
fi

# 4. If the registry itself is staged, every HP section must carry evidence
REG_STAGED=$(staged_whole_files | grep -E "^${REGISTRY}\$" || true)
if [ -n "$REG_STAGED" ]; then
  REG_BLOB=$(git show ":${REGISTRY}" 2>/dev/null || true)
  if [ -n "$REG_BLOB" ]; then
    # Walk each ## HP-NNN section and confirm a non-empty Evidence bullet exists
    # before the next ## or end of file.
    # Here-strings (<<<) avoid the `printf | awk {exit}` SIGPIPE false-positive that
    # pipefail surfaces once REG_BLOB exceeds the pipe buffer (~64KB). awk reads from
    # a temp file bash creates for the here-string — no pipe, no SIGPIPE.
    SECTION_IDS=$(grep -oE '^## HP-[0-9]+' <<< "$REG_BLOB" | awk '{print $2}' | sort -u)
    for id in $SECTION_IDS; do
      # Extract the section body: from this header up to the next ## header
      SECTION_BODY=$(awk -v id="$id" '
        $0 ~ "^## "id" " {grab=1; next}
        grab && /^## / {exit}
        grab {print}
      ' <<< "$REG_BLOB")
      # Pull the lines following the **Evidence:** marker until a blank-line break
      # or another bold marker, then check at least one bullet exists.
      EVIDENCE_BULLETS=$(awk '
        /^\*\*Evidence:\*\*/ {grab=1; next}
        grab && /^\*\*[A-Za-z]/ {exit}
        grab && /^## / {exit}
        grab && /^- / {print}
      ' <<< "$SECTION_BODY")
      if [ -z "$EVIDENCE_BULLETS" ]; then
        cat >&2 <<EOF
ERROR: docs/hook-patterns.md § $id has no evidence.

Every pattern entry requires at least one evidence link: probe,
code, dry-run, or upstream reference. An unverified claim is not
a pattern — it's an assumption pretending to be one.
EOF
        FAIL=1
      fi
    done
  fi
fi

# 5. HP-028 SIGPIPE+pipefail shapes — body and rationale at lint_hp028_staged above.
lint_hp028_staged || true

# 5b. TAB-valued IFS — body and rationale at lint_tab_ifs_staged above.
lint_tab_ifs_staged || true

# 6. Run sed extraction tests when relevant files are staged
STAGED_HOOKS=$(git diff --cached --name-only -- 'dhx/*.sh' 'tests/' || true)
if [ -n "$STAGED_HOOKS" ] && [ -x "tests/test-sed-extraction.sh" ]; then
  echo "Running sed extraction tests..."
  bash tests/test-sed-extraction.sh || { echo "FAILED: sed extraction tests"; exit 1; }
fi

# 7. Run citation-check tests when relevant files are staged
if [ -n "$STAGED_HOOKS" ] && [ -x "tests/test-citation-check.sh" ]; then
  echo "Running citation-check tests..."
  bash tests/test-citation-check.sh || { echo "FAILED: citation-check tests"; exit 1; }
fi

# 7b. Probe `set +e` discipline lint (CAL-POLISH-05 / D-07). Runs the extracted
#     lint function (defined above) against the staged index. Placed STRICTLY
#     BEFORE the DHX_RED_COMMIT opt-out branch (check #8) — this is a
#     code-quality lint, NOT a probe-suite run, so it must fire even on TDD-RED
#     commits (per the brief, set +e doesn't change probe pass/fail; it just
#     produces misleading no-op code). The function increments FAIL on a hit;
#     the consolidated `exit 1` at the bottom blocks the commit.
lint_probe_set_flags || true
# 7b'. Probe unchecked-mktemp lint (2026-09-25) — same placement argument as #7b:
#     a code-quality lint on added lines, not a suite run, so it fires on TDD-RED
#     commits too. Increments FAIL on a hit; the consolidated `exit 1` blocks.
lint_probe_mktemp_gates || true

# 7c. Run the set-flag lint test harness when probe/test files are staged. The
#     harness is a test-* (not a probe-*), so run-probes.sh won't auto-run it —
#     mirror check #6's shape (the `[ -x ]` guard is why the harness is chmod +x
#     at creation). DHX_SKIP_SET_FLAG_LINT_TESTS guards against recursion: it is
#     set inside the harness, and the source-time guard above honors it so the
#     gate is never re-entered.
if [ "${DHX_SKIP_SET_FLAG_LINT_TESTS:-0}" != "1" ] && [ -n "$STAGED_HOOKS" ] && [ -x "tests/test-probe-set-flag-lint.sh" ]; then
  echo "Running probe set-flag lint tests..."
  bash tests/test-probe-set-flag-lint.sh || { echo "FAILED: set-flag lint tests"; exit 1; }
fi
if [ "${DHX_SKIP_SET_FLAG_LINT_TESTS:-0}" != "1" ] && [ -n "$STAGED_HOOKS" ] && [ -x "tests/test-probe-mktemp-gate-lint.sh" ]; then
  echo "Running probe unchecked-mktemp lint tests..."
  bash tests/test-probe-mktemp-gate-lint.sh || { echo "FAILED: unchecked-mktemp lint tests"; exit 1; }
fi

# 8. Run probe suite when dhx/*.js or tests/probes/* are staged. Catches
#    the silent-red incident class — wrapper require-boundary changes that
#    don't update fake-$HOME fixtures, probe edits that break their own
#    assertions. Companion to the 2026-04-28 fixture centralization in
#    tests/probes/_make-fake-home.js: the helper provides a single fix-point
#    for new wrapper requires; this gate ensures that fix-point is in fact
#    updated before the regression lands. Trigger scoped narrowly: dhx/*.sh
#    edits don't pay the suite cost (#6/#7 cover hook-side regressions).
#
#    DHX_RED_COMMIT=1 (8d, reworked 2026-08-23): the opt-out buys PERMISSION
#    TO BE RED, not a skip. The tier runs as it would unflagged (8a's green
#    token skips it for everyone or for no one). On red it is honoured
#    only when every probe in the `red:` roster is a probe file THIS commit
#    stages — the mechanical form of "a TDD-RED commit is red because of its
#    own new assertion". It also demands DHX_RED_COMMIT_REASON up front and
#    refuses outright if the commit-msg audit hook is not wired.
#
#    It used to be a bare unconditional `skip`, which is a different and much
#    wider contract than its own comment claimed. Audit of all five
#    identifiable uses: f8fbab1, ae2e5db, b7333b4, 3aa2eed (2026-05-01, all
#    probe-only, all genuine TDD-RED — all still ALLOWED under attribution)
#    and 24afeee (2026-08-23), which shipped production hooks under a red it
#    did not cause and concealed a dead drift-detector for four days — REFUSED
#    under attribution, because none of its reds were probes it staged.
#    Still preferred over `--no-verify`, which disables all nine checks and is
#    equally untraceable.
PROBE_TRIGGER=$(git diff --cached --name-only -- 'dhx/*.js' 'tests/probes/' || true)
# 8b arms ON ITS OWN (2026-10-30): any staged live probe file or LIVE_SUBJECT.
# PROBE_TRIGGER is narrower than the subjects 8b judges (5 of 8 live probes
# declared a subject outside it), so a commit staging only such a subject never
# ran the live probe guarding it. A grep over the live probes' headers, so a
# hook-script commit pays milliseconds here, never the hermetic tier: 8a and 8c
# stay on PROBE_TRIGGER. Same fix as 8e's, for the same nesting.
STAGED_ALL=$(git diff --cached --name-only || true)
LIVE_PROBES=$(grep -lE '^(# |// )LIVE_RUNTIME: yes\b' tests/probes/probe-*.js tests/probes/probe-*.sh 2>/dev/null || true)
LIVE_TRIGGER=""
for lp in $LIVE_PROBES; do
  for cand in "$lp" $(sed -nE 's|^(# \|// )LIVE_SUBJECT:[[:space:]]*(.*)$|\2|p' "$lp" || true); do
    if grep -qxF -- "$cand" <<<"$STAGED_ALL"; then LIVE_TRIGGER="$cand"; break 2; fi
  done
done
if { [ -n "$PROBE_TRIGGER" ] || [ -n "$LIVE_TRIGGER" ]; } && [ -x "scripts/run-probes.sh" ]; then
  {

    # ---- 8d. DHX_RED_COMMIT preconditions — CHEAP, before the tier runs ----
    # The opt-out no longer buys SPEED, only PERMISSION TO BE RED. The tier runs
    # exactly as it would without the flag (a green token skips it for everyone
    # or for no one — 8a); DHX_RED_COMMIT=1 changes only what happens when it
    # comes back red. That is a friction increase over the old instant skip and it is the
    # point: the bypass was never meant to be a speed feature, and an unmeasured
    # skip is exactly how 24afeee shipped production hooks under a red it did
    # not cause, hiding a dead drift-detector for four days.
    RED_COMMIT=0
    RD_WROTE=0        # 8d wrote the roster handoff in THIS run (8b merges into it)
    TIER_GREEN_FLAGGED=0  # 1: the tier ran green; 2: only 8b armed (no tier)
    if [ "${DHX_RED_COMMIT:-0}" = "1" ]; then
      RED_COMMIT=1

      # A reason, before anything expensive. The commit-msg hook turns this into
      # a DHX-Red-Commit: trailer so the bypass is greppable in history.
      if [ -z "${DHX_RED_COMMIT_REASON:-}" ]; then
        echo "" >&2
        echo "BLOCKED: DHX_RED_COMMIT=1 requires DHX_RED_COMMIT_REASON." >&2
        echo "" >&2
        echo "  The opt-out leaves no record on its own. Say why, once:" >&2
        echo "    DHX_RED_COMMIT=1 DHX_RED_COMMIT_REASON='<why>' git commit ..." >&2
        echo "" >&2
        echo "  The commit-msg hook writes it into the message as a" >&2
        echo "  'DHX-Red-Commit: <reason>' trailer; you do not type it twice." >&2
        echo "" >&2
        exit 1
      fi

      # FAIL CLOSED on a missing audit hook. `scripts/hooks/commit-msg` existing
      # in the tree is NOT deployment — install-hooks.sh's sweep only wires it
      # when the installer is RUN, and this repo sets core.hooksPath to the fleet
      # dispatcher, which chains to <common-dir>/hooks/<event>. Without this
      # check the very commit that introduces the trailer gate — and every clone
      # until it reruns the installer — could bypass with no trace at all.
      _cdir=$(git rev-parse --git-common-dir 2>/dev/null || echo ".git")
      case "$_cdir" in /*) ;; *) _cdir="$GIT_TOPLEVEL/$_cdir" ;; esac
      if [ ! -e "$_cdir/hooks/commit-msg" ]; then
        echo "" >&2
        echo "BLOCKED: DHX_RED_COMMIT=1 refused — the commit-msg audit hook is not installed." >&2
        echo "  expected: $_cdir/hooks/commit-msg" >&2
        echo "" >&2
        echo "  Without it the opt-out leaves no trace in history, which is half of what" >&2
        echo "  this gate exists to fix. Wire it (idempotent, one command):" >&2
        echo "    bash scripts/install-hooks.sh" >&2
        echo "" >&2
        exit 1
      fi
    fi

    # 8a runs only on check #8's own arming; a commit that arms 8b alone
    # (a live subject outside dhx/*.js and tests/probes/*) skips the tier.
    if [ -n "$PROBE_TRIGGER" ]; then
      # ---- 8a. Hermetic tier ----------------------------------------------
      # Phase 25 D-06 (2026-05-24) re-synced the hooks-side `### Gate 6` doc section
      # to the cross-repo canonical byte-for-byte and retired the
      # DHX_PROBE_ALLOW_CROSS_REPO_DIVERGENCE override that previously masked the
      # by-design divergence here. probe-gate-6-cross-repo-parity.sh now passes
      # plainly; a mismatch again means real drift and blocks (its original
      # REQ-04 contract).
      # GREEN TOKEN (2026-09-14). The tier is ~2.4 min on this machine (measured
      # 2026-09-14: real 142.6s, 128 passed) and 30-deletion-audit.sh, which runs
      # AFTER this leaf, refuses the FIRST attempt of every deletion-carrying
      # commit — so a probe-touching deletion commit paid the tier twice, and on
      # one 2026-09-14 retry the second run went transiently red on an unchanged
      # tree. A green run therefore leaves a token, keyed on everything in-tree
      # the tier can read, and an attempt whose key already has a token inside
      # DHX_PROBE_TIER_TTL (default 900s; 0 or off forces the run) is reported as
      # a hit and NOT re-run.
      #   KEY = sha1(HEAD, candidate write-tree, worktree snapshot, git-meta)
      #     candidate  — `git write-tree` of the index git hands the hook
      #                  (30-deletion-audit.sh keys on exactly this pair);
      #     snapshot   — write-tree of a THROWAWAY index (never the hook's
      #                  GIT_INDEX_FILE, never the real one): read-tree HEAD, then
      #                  `git add -u` of EVERY tracked path (edits and deletions
      #                  anywhere), then `git add -A -f` of the probe INPUT ROOTS
      #                  — tests/probes dhx dhx-plugin scripts config — untracked
      #                  AND ignored, because run-probes.sh globs
      #                  tests/probes/probe-* from the WORKTREE and a probe hidden
      #                  by .git/info/exclude still runs (adversarial pass,
      #                  reports/2026-09-14-hermetic-tier-token-presteer-codex/),
      #                  minus tests/probes/.results/, which the tier WRITES into.
      #                  Untracked files OUTSIDE those roots (reports/, docs/,
      #                  .planning/, tmp/) are deliberately not keyed: no probe
      #                  reads them from the real tree (measured 2026-09-14:
      #                  reports/ and .planning/ appear in probes only under a
      #                  fixture path), and concurrent sessions write there
      #                  constantly — a peer's Codex evidence under reports/ and
      #                  an n9 suite log under docs/research/ each moved a
      #                  whole-worktree key between a refusal and its retry on
      #                  2026-09-14, which is a MISS every time, never a false hit,
      #                  and leaves the token inert on a busy machine. A tracked
      #                  file under those dirs is still keyed via add -u.
      #     git-meta   — `git config --list` plus the hook files in the hooks
      #                  dirs, which two hermetic probes read.
      #   Measured 1.3s per armed attempt, stable across consecutive runs.
      #   Written ONLY by a green run (TIER_RC 0) — never by a red — and honoured
      #   on any attempt with the same key, DHX_RED_COMMIT=1 included: the token
      #   certifies an OBSERVED green on identical in-tree state, so honouring it
      #   hides no red, which is the invariant 8d protects (ruled 2026-09-14 over
      #   the literal "runs either way"; see docs/decisions.md).
      #   NOT covered, and bounded only by the TTL: $HOME, the installed CC, a
      #   chmod under core.fileMode=false, and a change landing between the
      #   snapshot and the hit decision. Any failure below → no key → the tier
      #   runs (fail toward running, never toward skipping).
      TIER_TTL="${DHX_PROBE_TIER_TTL:-900}"
      case "$TIER_TTL" in off|OFF) TIER_TTL=0 ;; ''|*[!0-9]*) TIER_TTL=900 ;; esac
      TIER_TOKEN=""
      TIER_HIT=0
      _tt_snap=""
      if [ "$TIER_TTL" -gt 0 ]; then
        _tt_dir=$(git rev-parse --git-path dhx-probe-tier 2>/dev/null || true)
        _tt_head=$(git rev-parse --verify HEAD 2>/dev/null || true)
        _tt_cand=$(git write-tree 2>/dev/null || true)
        if [ -n "$_tt_dir" ] && [ -n "$_tt_head" ] && [ -n "$_tt_cand" ]; then
          _tt_idx=$(mktemp)
          # Only roots that exist: a missing pathspec aborts `git add`, and that
          # would silently turn every attempt into a run (a checkout or fixture
          # without dhx-plugin/ or config/ must still get a key).
          _tt_roots=()
          for _tt_r in tests/probes dhx dhx-plugin scripts config; do
            [ -d "$_tt_r" ] && _tt_roots+=("$_tt_r")
          done
          if GIT_INDEX_FILE="$_tt_idx" git read-tree HEAD 2>/dev/null \
             && GIT_INDEX_FILE="$_tt_idx" git add -u -- . 2>/dev/null \
             && { [ "${#_tt_roots[@]}" -eq 0 ] || GIT_INDEX_FILE="$_tt_idx" git add -A -f -- "${_tt_roots[@]}" ':(exclude)tests/probes/.results' 2>/dev/null; }; then
            _tt_snap=$(GIT_INDEX_FILE="$_tt_idx" git write-tree 2>/dev/null || true)
          fi
          rm -f "$_tt_idx"
        fi
        if [ -n "$_tt_snap" ]; then
          _tt_meta=$(
            {
              git config --list 2>/dev/null
              for _hd in "$(git rev-parse --git-path hooks 2>/dev/null)" "$(git rev-parse --git-common-dir 2>/dev/null)/hooks"; do
                [ -d "$_hd" ] || continue
                find "$_hd" -maxdepth 1 -type f -print0 2>/dev/null | sort -z | xargs -0 sha1sum 2>/dev/null
              done
            } | sha1sum | cut -d' ' -f1
          )
          _tt_key=$(printf '%s %s %s %s' "$_tt_head" "$_tt_cand" "$_tt_snap" "$_tt_meta" | sha1sum | cut -d' ' -f1)
          if [ -n "$_tt_key" ]; then
            mkdir -p "$_tt_dir" 2>/dev/null || true
            find "$_tt_dir" -maxdepth 1 -type f -mmin "+$(( (TIER_TTL + 59) / 60 ))" -delete 2>/dev/null || true
            TIER_TOKEN="$_tt_dir/$_tt_key"
            [ -f "$TIER_TOKEN" ] && TIER_HIT=1
          fi
        fi
      fi

      if [ "$TIER_HIT" -eq 1 ]; then
        _tt_prev=$(head -c 120 "$TIER_TOKEN" 2>/dev/null | tr -d '\n' || true)
        _tt_when=$(date -r "$TIER_TOKEN" '+%H:%M:%S' 2>/dev/null || echo '?')
        echo "hermetic probe tier: GREEN for this exact candidate + worktree (${_tt_snap:0:8}) at ${_tt_when}${_tt_prev:+ — $_tt_prev}; identical rerun, not re-run. Set DHX_PROBE_TIER_TTL=0 to force."
        TIER_LOG=$(mktemp)
        TIER_RC=0
      else
        echo "Running hermetic probe tier (dhx/*.js or tests/probes/* staged)..."
        TIER_LOG=$(mktemp)
        set +e
        bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=no --filter HERMETIC_TIER=yes 2>&1 | tee "$TIER_LOG"
        TIER_RC=${PIPESTATUS[0]}
        set -e
        # Write-after-emit: the token lands only once the run's output is out and
        # the verdict is GREEN. A red writes nothing, so a red never gets reused.
        if [ "$TIER_RC" -eq 0 ] && [ -n "$TIER_TOKEN" ]; then
          _tt_sum=$(sed -n '/^Probes: /{s/^Probes: //p;q}' "$TIER_LOG" 2>/dev/null || true)
          if printf '%s\n' "$_tt_sum" > "$TIER_TOKEN.tmp.$$" 2>/dev/null; then
            mv -f "$TIER_TOKEN.tmp.$$" "$TIER_TOKEN" 2>/dev/null || rm -f "$TIER_TOKEN.tmp.$$"
          fi
        fi
      fi

      if [ "$TIER_RC" -ne 0 ]; then
        if [ "$RED_COMMIT" -eq 1 ]; then
          # ---- 8d. ATTRIBUTION -------------------------------------------------
          # A TDD-RED commit is red BECAUSE OF ITS OWN NEW ASSERTION. So the opt-out
          # is honoured exactly when every probe in the `red:` roster is a probe
          # file THIS commit stages. Anything else is someone else's red.
          #
          # This replaces the brief's proposed "run the tier against a git archive
          # HEAD export" oracle, which was measured on 2026-08-23 against a live
          # tree that is green and does not work:
          #     git archive HEAD                    -> 4 false reds
          #     git worktree add --detach           -> VETOED by the XR-29 guard
          #     git clone --shared                  -> 2 false reds
          #     git clone --shared + install-hooks  -> 1 false red, IRREDUCIBLE
          # The irreducible one is probe-v1-1-1-gate.sh, which is in this very tier
          # and shells out to verify-hooks.sh, which asserts that ~/.claude/hooks/*
          # resolve into this repo's absolute path. No copy of the repo anywhere
          # else can satisfy it. Every reconstruction has a false-red floor, and a
          # gate that false-reds refuses LEGITIMATE RED halves — which pushes
          # people to --no-verify, wider and equally untraceable. Attribution needs
          # no reconstruction: it reads the roster of the run that just happened.
          #
          # Companion assertions: tests/probes/probe-red-commit-attribution.sh.
          RED_NAMES=$(sed -n 's/^  red: //p' "$TIER_LOG" || true)
          rm -f "$TIER_LOG"

          if [ -z "$RED_NAMES" ]; then
            echo "" >&2
            echo "BLOCKED: DHX_RED_COMMIT=1 refused — the tier failed without naming any probe." >&2
            echo "  Nothing can be attributed to this commit, so the opt-out cannot apply." >&2
            echo "  Read the tier output above; this is a runner-level failure, not a red probe." >&2
            echo "" >&2
            exit 1
          fi

          UNATTRIBUTED=""
          for _rn in $RED_NAMES; do
            if grep -qxF "tests/probes/$_rn" <<<"$STAGED_ALL"; then continue; fi
            UNATTRIBUTED="$UNATTRIBUTED $_rn"
          done

          if [ -n "$UNATTRIBUTED" ]; then
            echo "" >&2
            echo "BLOCKED: DHX_RED_COMMIT=1 refused — the tier is red on probe(s) this commit does not touch." >&2
            echo "" >&2
            for _rn in $UNATTRIBUTED; do echo "  unattributed red: $_rn" >&2; done
            echo "" >&2
            echo "  A TDD-RED commit is red because of its OWN new assertion. These reds are" >&2
            echo "  inherited, so this commit cannot be the RED half of a pair — it would be" >&2
            echo "  committing past a red someone else left. That is exactly how a dead" >&2
            echo "  production guard stayed hidden for four days (24afeee, 2026-08-23)." >&2
            echo "" >&2
            echo "  Diagnose them:" >&2
            for _rn in $UNATTRIBUTED; do echo "    bash tests/probes/$_rn" >&2; done
            echo "" >&2
            exit 1
          fi

          echo "DHX_RED_COMMIT=1 honoured — every red probe is staged in this commit."
          for _rn in $RED_NAMES; do echo "  attributed red: $_rn"; done
          echo "  Pair this with a GREEN commit that closes it."

          # ---- 8d. ROSTER HANDOFF to the commit-msg trailer -------------------
          # "Pair this with a GREEN commit" was, until 2026-08-23, advice with
          # nothing behind it. Check #8e now enforces it — but #8e needs to know
          # WHICH probes were red, and re-running the whole tier to find out costs
          # ~4 min on every commit, which is the kind of tax that pushes people to
          # --no-verify. So the roster is recorded in history, in a DHX-Red-Probes:
          # trailer, and #8e re-checks only those probes (seconds).
          #
          # commit-msg is a SEPARATE process and cannot see $RED_NAMES, but it is
          # the only hook that can write the message (git's order: pre-commit ->
          # prepare-commit-msg -> commit-msg). The handoff is a file under the git
          # dir, stamped with the sha this roster was measured against. The stamp
          # is the load-bearing half: pre-commit can run and commit-msg never
          # follow (an abandoned editor, a failed later check), and an unstamped
          # leftover would then attach a stale roster to an unrelated commit days
          # later. commit-msg refuses any drop whose stamp is not the current HEAD.
          _rd_pending="$(git rev-parse --git-dir 2>/dev/null || echo .git)/dhx-red-probes.pending"
          {
            git rev-parse HEAD 2>/dev/null || echo "none"
            for _rn in $RED_NAMES; do echo "$_rn"; done
          } > "$_rd_pending" 2>/dev/null && RD_WROTE=1 || true
        else
          rm -f "$TIER_LOG"
          echo "FAILED: hermetic probe tier"
          exit 1
        fi
      else
        rm -f "$TIER_LOG"
        # Said after 8b, not here: a green hermetic tier does not make the flag
        # unnecessary when a staged live probe is the red it was set for.
        [ "$RED_COMMIT" -eq 1 ] && TIER_GREEN_FLAGGED=1
      fi
    else
      [ "$RED_COMMIT" -eq 1 ] && TIER_GREEN_FLAGGED=2
    fi

    # ---- 8b. Live probes whose own subject is staged ---------------------
    # A live differential must still gate the file it mirrors. `grep -qxF` reads
    # a herestring, never a pipe — the HP-028 SIGPIPE+pipefail shape check #5
    # blocks is deliberately avoided here too.
    #
    # DHX_RED_COMMIT=1 (2026-10-30). Until then 8b never read the flag, so the
    # RED half of a live probe could not be committed at all: 8d honoured it for
    # the hermetic tier and 8b refused the same commit after it. The honour rule
    # is 8d's restated for a live probe — a red is permitted only when the probe
    # FILE is staged and none of its LIVE_SUBJECT files are. A red live probe
    # whose subject is staged is a fix commit, and a fix commit must be green;
    # one armed by its subject alone is an inherited red. Anything wider re-opens
    # the general bypass the 2026-08-23 brief closed. 8d's preconditions (reason,
    # commit-msg hook wired) already ran above under the same flag. An honoured
    # name joins 8d's roster, so 8e enforces the GREEN pair with no change of its
    # own (its re-run filters SAFE_FOR_LIVE only, never LIVE_RUNTIME).
    # Companion assertions: tests/probes/probe-red-commit-attribution.sh cases
    # 12-17, tests/probes/probe-red-debt-pairing.sh D4. LIVE_PROBES and
    # STAGED_ALL are computed above check #8, where 8b's own arming reads them
    # (cases 21-26).
    LIVE_HONOURED=""
    LIVE_REFUSED=()
    for lp in $LIVE_PROBES; do
      subjects=$(sed -nE 's|^(# \|// )LIVE_SUBJECT:[[:space:]]*(.*)$|\2|p' "$lp" || true)
      hit=""
      for cand in "$lp" $subjects; do
        if grep -qxF -- "$cand" <<<"$STAGED_ALL"; then hit="$cand"; break; fi
      done
      [ -n "$hit" ] || continue
      echo "Running live probe $(basename "$lp") — its subject '$hit' is staged..."
      _lp_rc=0
      case "$lp" in
        *.js) node "$lp" || _lp_rc=$? ;;
        *.sh) bash "$lp" || _lp_rc=$? ;;
      esac
      # A pass here is proof the red is gone (2026-10-30): drop the name from the live-tier
      # record's failing list, on both arming paths — an 8b-only commit never reaches 8c, so
      # clearing only there would leave the red replayed. The lib clears only while the
      # record's key matches the installed one, under the lock --stamp's writer takes, and
      # never writes a red. Best effort: a failed clear only leaves the NOTE showing.
      if [ "$_lp_rc" -eq 0 ]; then
        [ -f "scripts/lib/live-tier-record.sh" ] \
          && { bash scripts/lib/live-tier-record.sh clear "$(basename "$lp")" || true; }
        continue
      fi
      if [ "$RED_COMMIT" -ne 1 ]; then
        echo "FAILED: $(basename "$lp") (staged subject: $hit)"; exit 1
      fi
      _lp_legs=""
      grep -qxF -- "$lp" <<<"$STAGED_ALL" || _lp_legs="probe file not staged"
      _lp_subj=""
      # Every declared subject counts, the probe's own path included: a probe
      # that names itself as its LIVE_SUBJECT can never be RED-committed, which
      # is what its declaration says (close review round 1, 2026-10-30).
      for _s in $subjects; do
        if grep -qxF -- "$_s" <<<"$STAGED_ALL"; then _lp_subj="$_lp_subj $_s"; fi
      done
      [ -n "$_lp_subj" ] && _lp_legs="${_lp_legs:+$_lp_legs; }subject staged"
      # 8e re-checks a rostered name with --filter SAFE_FOR_LIVE=yes, so a probe
      # tagged otherwise would land red with a GREEN pair nothing can enforce
      # (close review round 2, 2026-10-30). Refuse it rather than roster it.
      grep -qE '^(# |// )SAFE_FOR_LIVE: yes\b' "$lp" \
        || _lp_legs="${_lp_legs:+$_lp_legs; }not SAFE_FOR_LIVE: yes, so check 8e could not re-check it"
      if [ -z "$_lp_legs" ]; then
        LIVE_HONOURED="$LIVE_HONOURED $(basename "$lp")"
        continue
      fi
      LIVE_REFUSED+=("$(basename "$lp")|$_lp_legs|$_lp_subj")
    done

    if [ "${#LIVE_REFUSED[@]}" -gt 0 ]; then
      echo "" >&2
      echo "BLOCKED: DHX_RED_COMMIT=1 refused — a red live probe is not this commit's own new assertion." >&2
      echo "" >&2
      for _lr in "${LIVE_REFUSED[@]}"; do
        IFS='|' read -r _ln _ll _ls <<<"$_lr"
        echo "  unattributed red: $_ln ($_ll)" >&2
        for _s in $_ls; do echo "    staged subject: $_s" >&2; done
      done
      echo "" >&2
      echo "  A live probe's RED half stages the probe file and NOT its LIVE_SUBJECT." >&2
      echo "  With the subject staged this is the fix commit, and a fix commit must be" >&2
      echo "  green; without the probe file staged the red is inherited, not authored." >&2
      echo "  Split the commit (probe first, subject second), or make the probe green." >&2
      echo "  A probe check 8e cannot re-run (not SAFE_FOR_LIVE: yes) is never honoured:" >&2
      echo "  its GREEN pair would be unenforceable." >&2
      echo "" >&2
      echo "  Diagnose:" >&2
      for _lr in "${LIVE_REFUSED[@]}"; do
        _ln=${_lr%%|*}
        case "$_ln" in *.js) echo "    node tests/probes/$_ln" >&2 ;; *) echo "    bash tests/probes/$_ln" >&2 ;; esac
      done
      echo "" >&2
      exit 1
    fi

    if [ -n "$LIVE_HONOURED" ]; then
      echo "DHX_RED_COMMIT=1 honoured — every red live probe is staged without its LIVE_SUBJECT."
      for _rn in $LIVE_HONOURED; do echo "  attributed red: $_rn"; done
      echo "  Pair this with a GREEN commit that closes it. Check #8e re-runs a rostered"
      echo "  probe on every commit until it is green, so keep a live probe fast."
      # Merge into 8d's roster, never clobber it: append only to the drop 8d wrote
      # in THIS run (stamp == HEAD); otherwise — the live-only RED, or a leftover
      # from an aborted attempt — write it fresh, stamp line first.
      _rd_pending="$(git rev-parse --git-dir 2>/dev/null || echo .git)/dhx-red-probes.pending"
      _rd_head=$(git rev-parse HEAD 2>/dev/null || echo "none")
      if [ "$RD_WROTE" -eq 1 ] && [ "$(head -1 "$_rd_pending" 2>/dev/null || true)" = "$_rd_head" ]; then
        for _rn in $LIVE_HONOURED; do echo "$_rn"; done >> "$_rd_pending" 2>/dev/null || true
      else
        {
          echo "$_rd_head"
          for _rn in $LIVE_HONOURED; do echo "$_rn"; done
        } > "$_rd_pending" 2>/dev/null || true
      fi
    elif [ "$TIER_GREEN_FLAGGED" -eq 1 ]; then
      echo "DHX_RED_COMMIT=1 was unnecessary — the tier is green. Nothing was skipped."
    elif [ "$TIER_GREEN_FLAGGED" -eq 2 ]; then
      echo "DHX_RED_COMMIT=1 was unnecessary — every staged live probe is green. Nothing was skipped."
    fi

    # ---- 8c. Live-tier freshness against the installed gsd-core ----------
    # The one thing that makes the split safe: a live differential cannot
    # silently stop running, because an install moves VERSION and the stamp
    # does not follow until the live tier is actually executed. The stamp
    # records the RUN, not the verdict (see run-probes.sh --stamp), so a slow
    # live red never deadlocks the repo — it only holds commits that stage the
    # failing probe's own subject, via 8b.
    #
    # Only on check #8's own arming (operator ruling 2026-10-30): a commit that
    # arms 8b alone is not held by a stale stamp, since 8b runs the staged probe
    # directly whatever the stamp says.
    #
    # KEYED ON CLAUDE CODE TOO (2026-10-30): gsd-core VERSION, the installed Claude Code builds
    # and the active one — two live probes are flipped by a CC release, not a gsd-core one.
    # Key, comparison and record format live in scripts/lib/live-tier-record.sh (run, never
    # sourced). Armed when either input exists here; a host with neither still skips 8c. A
    # stale key REFUSES with the one command rather than running the tier inline (steer-point
    # 2026-10-30: commit time is the wrong event for an install-triggered check, and an
    # unlocked inline run is not owed once per change).
    LIVE_VER_FILE="$HOME/.claude/gsd-core/VERSION"
    LIVE_REC_LIB="scripts/lib/live-tier-record.sh"
    if [ -n "$PROBE_TRIGGER" ] \
       && { [ -r "$LIVE_VER_FILE" ] || [ -d "${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}" ]; }; then
      if [ ! -f "$LIVE_REC_LIB" ]; then
        echo "" >&2
        echo "BLOCKED: check 8c cannot read the live-tier record — $LIVE_REC_LIB is missing." >&2
        echo "" >&2
        exit 1
      fi
      rec_state="" rec_installed="" rec_recorded="" stamp_failing=""
      while read -r _rk _rv; do
        case "$_rk" in
          STATE) rec_state=$_rv ;; INSTALLED) rec_installed=$_rv ;;
          RECORDED) rec_recorded=$_rv ;; FAILING) stamp_failing=$_rv ;;
        esac
      done <<<"$(bash "$LIVE_REC_LIB" status 2>/dev/null || true)"
      if [ "$rec_state" != "fresh" ]; then
        echo "" >&2
        echo "BLOCKED: the live-runtime probe tier has not run against the installed gsd-core and Claude Code." >&2
        echo "  installed:          ${rec_installed:-<unreadable>}" >&2
        echo "  live tier last ran: ${rec_recorded:-<never>}" >&2
        echo "" >&2
        echo "  Run it (about 100 s under load) — it clears the block whether it passes or fails:" >&2
        echo "    bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=yes --stamp" >&2
        echo "" >&2
        echo "  Any probe that reds there will then gate only commits staging its own" >&2
        echo "  LIVE_SUBJECT, not this one. See tests/probes/LIVE_RUNTIME.md." >&2
        exit 1
      fi
      if [ -n "$stamp_failing" ]; then
        echo "" >&2
        echo "NOTE: live tier ran against ${rec_recorded} with failures outstanding:" >&2
        printf '  red: %s\n' $stamp_failing >&2
        echo "  These do NOT block this commit — they block only commits staging their" >&2
        echo "  declared LIVE_SUBJECT. Reconcile them before they accumulate." >&2
        echo "" >&2
      fi
    fi
  }
fi

# 8e. Unpaired RED debt — the GREEN half of a TDD-RED pair, enforced.
#
#     DELIBERATELY OUTSIDE check #8's `if [ -n "$PROBE_TRIGGER" ]`. That is the
#     entire point. #8d already makes an ARMED commit unable to inherit a red:
#     it runs the tier unconditionally and refuses by name when a red probe is
#     not one this commit stages. The hole is the arming pathspec — a RED commit
#     followed by any number of commits touching neither dhx/*.js nor
#     tests/probes/* never re-runs the tier, so the red is simply invisible. The
#     harm in 24afeee (2026-08-23) was not the red; it was four days of nobody
#     being told. This check is the telling.
#
#     COST. The common path is one `git log` over a 7-day window that finds
#     nothing — RED commits are rare (5 in this repo's entire history). When one
#     IS outstanding, only its recorded roster re-runs, via run-probes.sh --only
#     so the conclusion taxonomy stays single-sourced (a private re-read of exit
#     codes here would be a fourth consumer, and Convention A probes would be
#     misjudged: exit 2 + supersession_found_* is informational, not a failure).
#
#     WARN-THEN-BLOCK, not block-on-sight. A hard block on the first inherited
#     red freezes the repo on someone else's failure with no escape but
#     --no-verify — the 2026-08-19 blast radius the 2026-08-20 tier split exists
#     to prevent. The grace window leaves room for a genuine multi-hour fix; past
#     it, the four-day-invisible case becomes a hard stop. Reverting the RED
#     commit is always an honest exit and is named in the message.
#
#     Companion assertions: tests/probes/probe-red-debt-pairing.sh.
RED_DEBT_LOOKBACK_DAYS=7
RED_DEBT_GRACE_DAYS=2

_rd_log=$(git log --since="${RED_DEBT_LOOKBACK_DAYS} days ago" \
            --grep='^DHX-Red-Commit:' --format='%H%x09%ct' HEAD 2>/dev/null || true)

if [ -n "$_rd_log" ] && [ -x "scripts/run-probes.sh" ]; then
  declare -A _rd_ct=() _rd_sha=()
  _rd_names=""
  _rd_precontract=""

  # Herestring, never a pipe: the loop must run in THIS shell or the arrays it
  # fills vanish with the subshell (and HP-028's SIGPIPE shape is avoided too).
  while IFS=$'\t' read -r _sha _ct; do
    [ -n "$_sha" ] || continue
    _roster=$(git log -1 --format='%(trailers:key=DHX-Red-Probes,valueonly)' "$_sha" 2>/dev/null | tr '\n' ' ')
    if [ -z "${_roster// /}" ]; then
      # A RED commit from before the trailer existed (or one that bypassed it).
      # Nothing to re-check; say so rather than silently reporting no debt.
      _rd_precontract="$_rd_precontract ${_sha:0:8}"
      continue
    fi
    for _pn in $_roster; do
      # A probe deleted since the RED commit is not an outstanding debt. Filtered
      # HERE and not by run-probes.sh, which treats an unmatched --only as an
      # error precisely so a typo cannot read as "paid".
      [ -f "tests/probes/$_pn" ] || continue
      case " $_rd_names " in *" $_pn "*) ;; *) _rd_names="$_rd_names $_pn" ;; esac
      if [ -z "${_rd_ct[$_pn]:-}" ] || [ "$_ct" -lt "${_rd_ct[$_pn]}" ]; then
        _rd_ct[$_pn]=$_ct
        _rd_sha[$_pn]=$_sha
      fi
    done
  done <<< "$_rd_log"

  if [ -n "$_rd_precontract" ]; then
    echo "NOTE: RED commit(s) with no DHX-Red-Probes: roster —$_rd_precontract" >&2
    echo "  Predate the 2026-08-23 trailer contract; their debt cannot be re-checked." >&2
  fi

  # A rostered probe the re-run below would filter out (not SAFE_FOR_LIVE: yes)
  # is debt 8e cannot measure. Say so by name; never let the filter turn it
  # into silence (close review round 2, 2026-10-30). 8b refuses to roster one,
  # so this reaches only a hand-written DHX-Red-Probes trailer.
  _rd_unverifiable=""
  _rd_check=""
  for _pn in $_rd_names; do
    if grep -qE '^(# |// )SAFE_FOR_LIVE: yes\b' "tests/probes/$_pn" 2>/dev/null; then
      _rd_check="$_rd_check $_pn"
    else
      _rd_unverifiable="$_rd_unverifiable $_pn"
    fi
  done
  _rd_names=$_rd_check
  if [ -n "${_rd_unverifiable// /}" ]; then
    echo "" >&2
    echo "WARNING: a DHX_RED_COMMIT roster names probe(s) check 8e cannot re-run." >&2
    for _pn in $_rd_unverifiable; do
      echo "  unverifiable debt: $_pn (not SAFE_FOR_LIVE: yes; red commit ${_rd_sha[$_pn]:0:8})" >&2
    done
    echo "  Its GREEN pair cannot be checked here. Run it where it is safe to, and" >&2
    echo "  land the fix or revert the RED commit." >&2
    echo "" >&2
  fi

  if [ -n "${_rd_names// /}" ]; then
    _rd_only=()
    for _pn in $_rd_names; do _rd_only+=(--only "$_pn"); done
    _rd_tmp=$(mktemp)
    set +e
    bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes "${_rd_only[@]}" >"$_rd_tmp" 2>&1
    _rd_rc=$?
    set -e
    _rd_still=$(sed -n 's/^  red: //p' "$_rd_tmp" || true)

    if [ "$_rd_rc" -ne 0 ] && [ -z "$_rd_still" ]; then
      # Red without a roster line is a runner-level failure, not a probe verdict.
      # Surface it; do not silently treat an unreadable answer as "paid".
      echo "" >&2
      echo "NOTE: RED-debt re-check could not be resolved (run-probes exited $_rd_rc," >&2
      echo "  naming no probe). Treating the debt as unresolved but NOT blocking." >&2
      echo "  Reproduce: bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes${_rd_only[*]/#/ }" >&2
      echo "" >&2
    fi
    rm -f "$_rd_tmp"

    if [ -n "$_rd_still" ]; then
      _rd_now=$(date +%s)
      _rd_worst=0
      _rd_worst_sha=""
      for _pn in $_rd_still; do
        _c=${_rd_ct[$_pn]:-$_rd_now}
        _d=$(( (_rd_now - _c) / 86400 ))
        if [ "$_d" -ge "$_rd_worst" ]; then
          _rd_worst=$_d
          _rd_worst_sha=${_rd_sha[$_pn]:-}
        fi
      done
      _rd_reason=$(git log -1 --format='%(trailers:key=DHX-Red-Commit,valueonly)' "$_rd_worst_sha" 2>/dev/null | head -1)

      echo "" >&2
      if [ "$_rd_worst" -gt "$RED_DEBT_GRACE_DAYS" ]; then
        echo "BLOCKED: a DHX_RED_COMMIT shipped red ${_rd_worst}d ago and is still red." >&2
      else
        echo "WARNING: a DHX_RED_COMMIT shipped red ${_rd_worst}d ago and is still red." >&2
      fi
      echo "" >&2
      echo "  red commit: ${_rd_worst_sha:0:8}  ($(git log -1 --format='%s' "$_rd_worst_sha" 2>/dev/null | cut -c1-52))" >&2
      [ -n "$_rd_reason" ] && echo "  its reason: $_rd_reason" >&2
      echo "" >&2
      for _pn in $_rd_still; do echo "  still red: $_pn" >&2; done
      echo "" >&2
      echo "  The opt-out buys permission to be red, on the promise of a paired GREEN." >&2
      echo "  That GREEN has not landed. Check #8 is armed only by dhx/*.js and" >&2
      echo "  tests/probes/*, so commits touching neither never re-run the tier —" >&2
      echo "  which is how 24afeee concealed a dead drift-detector for four days." >&2
      echo "" >&2
      echo "  Diagnose:" >&2
      for _pn in $_rd_still; do echo "    bash tests/probes/$_pn" >&2; done
      echo "" >&2
      if [ "$_rd_worst" -gt "$RED_DEBT_GRACE_DAYS" ]; then
        echo "  Past the ${RED_DEBT_GRACE_DAYS}-day grace window, so this now blocks. Land the fix, or" >&2
        echo "  revert ${_rd_worst_sha:0:8} — reverting is an honest exit, --no-verify is not." >&2
        FAIL=1
      else
        echo "  Grace: ${RED_DEBT_GRACE_DAYS} days. This does NOT block yet; past that it will." >&2
      fi
      echo "" >&2
    fi
  fi
fi

# 9. Staged multi-cc corpus cells — validate the INDEX, never the worktree.
#    This is where corpus blocking authority LIVES as of 2026-08-23. It used to
#    live in run-probes.sh, folded into the probe tier's own FAIL counter, so a
#    machine-local side-artifact from a keyless hand-run blocked every
#    probe-touching commit repo-wide under the message "FAILED: hermetic probe
#    tier" — with the tier green (2026-07-09, 2026-08-23). Same ruling as the
#    2026-08-20 tier split: gate at the event that OWNS the invariant. Corpus
#    integrity is owned by PUBLISHING a cell, not by an unrelated probe run.
#
#    Reading the INDEX is the load-bearing half. The cells under
#    tests/probes/.results/v1.3-multi-cc-ver/ are a MIXED surface — 16 are
#    tracked evidence, while a hand-run drops untracked siblings beside them in
#    the live CC-version dir. Validating the worktree conflates the two and
#    re-creates the exact repo-wide block this check exists to remove. Every
#    cell here therefore comes from `git show :<path>`, so an untracked orphan
#    in the same directory is invisible to it.
#    Companion assertions: tests/probes/probe-multi-cc-validator-decoupling.sh (D/E).
STAGED_CELLS=$(staged_whole_files -- 'tests/probes/.results/v1.3-multi-cc-ver/')
if [ -n "$STAGED_CELLS" ] && [ -x "scripts/verify-multi-cc-results.sh" ]; then
  echo "Validating staged multi-cc corpus cells..."
  CORPUS_TMP=$(mktemp -d)
  mkdir -p "$CORPUS_TMP/scripts" "$CORPUS_TMP/docs"
  cp scripts/verify-multi-cc-results.sh "$CORPUS_TMP/scripts/"
  chmod +x "$CORPUS_TMP/scripts/verify-multi-cc-results.sh"
  # decisions.md from the INDEX too — assertion 5 cross-checks non-decisive
  # cells against "Validated stable" rows, and the row that matters is the one
  # being committed, not the one on disk.
  git show :docs/decisions.md > "$CORPUS_TMP/docs/decisions.md" 2>/dev/null || : > "$CORPUS_TMP/docs/decisions.md"
  CORPUS_VERS=""
  while IFS= read -r cell; do
    [ -n "$cell" ] || continue
    case "$cell" in *.json) ;; *) continue ;; esac
    mkdir -p "$CORPUS_TMP/$(dirname "$cell")"
    git show ":$cell" > "$CORPUS_TMP/$cell" 2>/dev/null || continue
    cver=$(basename "$(dirname "$cell")")
    case " $CORPUS_VERS " in *" $cver "*) ;; *) CORPUS_VERS="$CORPUS_VERS $cver" ;; esac
  done <<< "$STAGED_CELLS"
  CORPUS_RC=0
  CORPUS_OUT=""
  for cver in $CORPUS_VERS; do
    vout=$(bash "$CORPUS_TMP/scripts/verify-multi-cc-results.sh" "$cver" 2>&1) || CORPUS_RC=1
    [ -n "$vout" ] && CORPUS_OUT="$CORPUS_OUT$vout"$'\n'
  done
  rm -rf "$CORPUS_TMP"
  if [ "$CORPUS_RC" -ne 0 ]; then
    echo "" >&2
    echo "BLOCKED: a multi-cc corpus cell staged in this commit fails validation." >&2
    echo "" >&2
    printf '%s' "$CORPUS_OUT" | sed 's|^|  |' >&2
    echo "" >&2
    echo "  Staged cells in this commit:" >&2
    printf '%s\n' "$STAGED_CELLS" | sed 's|^|    |' >&2
    echo "" >&2
    echo "  These cells are committed EVIDENCE — fix or unstage them. This is not the" >&2
    echo "  old repo-wide block: an UNSTAGED artifact from a hand-run cannot reach this" >&2
    echo "  check, and never blocks a commit again." >&2
    FAIL=1
  fi
fi

if [ "$FAIL" -ne 0 ]; then
  echo "" >&2
  echo "verify-hook-patterns: commit blocked. Fix the issues above or rerun with --no-verify (be deliberate)." >&2
  exit 1
fi

exit 0
