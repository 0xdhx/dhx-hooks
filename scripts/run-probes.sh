#!/usr/bin/env bash
# scripts/run-probes.sh — run all probes, aggregate exit codes
#
# Wraps the inline `for p in tests/probes/probe-*.{js,sh}; do ...` loop
# documented in tests/probes/README.md:49-57 with exit-code aggregation
# AND a per-probe time budget (POSIX coreutils `timeout`): `SUITE_TIMEOUT: <seconds>`
#   in the probe header, default 30s, extended up to 4x while the box is oversubscribed
#   (load-aware deadline, 2026-10-11 — see BUDGET_CAP below). NOT D-16 — that citation stood here until
#   2026-09-18 and was dangling: D-16 in docs/decisions.md is the rejected prompt-type
#   Stop hook, and D-16/D-17 in tests/probes/README.md is the arming-gesture convention.
#   Neither ruled on a probe timeout; the cap's original rationale is unrecorded. The
#   budget mechanism's rationale is the 2026-09-18 decisions row.
# Stuck probes no longer block the pre-commit gate — exit code 124 = TIMED OUT.
#
# Authored Wave 0 of v1.1 Phase 1 (Option B read-guard ownership rewrite)
# per RESEARCH.md RECONCILE #1 — referenced by D-06 atomic-commit pre-commit
# gate, by .planning/todos/pending/2026-04-26-v1-1-1-remove-legacy-path-read-fallback.md,
# and by future probe-suite-gated work.
#
# Run directly:
#   bash scripts/run-probes.sh                              # bare — defaults to --filter SAFE_FOR_LIVE=yes (D-14)
#   bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes   # explicit health.sh delegate (D-26)
#   bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=no    # sandbox-only (D-26+D-27)
#   bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=no --filter HERMETIC_TIER=yes
#                                                           # hermetic tier — the pre-commit gate's default (2026-08-20, cost key added 2026-09-05)
#   bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=yes --stamp
#                                                           # live tier + version stamp; run after a gsd-core install
#
# --filter is REPEATABLE and the keys AND together. THREE keys are recognised,
# each answering a DIFFERENT question about the same probe:
#   SAFE_FOR_LIVE=yes|no  — may this probe touch live state?  Untagged is REFUSED
#                           (fail toward NOT running: an unclassified probe might
#                           mutate live state).
#   LIVE_RUNTIME=yes|no   — can an upstream install flip its verdict?  Untagged is
#                           treated as `no` (fail toward RUNNING at commit time: an
#                           unclassified probe is assumed hermetic, so the gate
#                           keeps checking it).
#   HERMETIC_TIER=yes|no  — is it cheap enough to run on EVERY commit?  Untagged is
#                           treated as `yes` (same fail-toward-the-gate direction:
#                           an unclassified probe is assumed cheap).
# The defaults point in different directions ON PURPOSE — each fails toward the
# safe side of its own question. Do NOT reach for one key to get another key's
# scheduling effect; a tag that answers the wrong question is a lie the next
# reader inherits. See tests/probes/LIVE_RUNTIME.md § "The three axes".
# Exit code 0 = all probes passed. Nonzero = at least one probe failed
# or timed out (124). Exit 2 = invalid flag value, D-27 PWD+CONFIG_DIR
# refusal under --filter SAFE_FOR_LIVE=no when cwd or CONFIG_DIR resolves
# under live ~/.ccs, or the temp-dir preflight refusal (mktemp -d fails under
# $TMPDIR or /tmp — see the preflight block below).

set -uo pipefail

# Clear inherited git env vars so probes that build tmpdir fixtures (git init,
# worktree-add, etc.) don't trip over the parent's index/dir/work-tree paths.
# Surfaced 2026-04-28 when verify-hook-patterns.sh check #8 first ran the
# probe suite from inside a pre-commit context: probe-stale-worktree-sweep.sh
# fixtures emitted `fatal: .git/index: index file open failed: Not a directory`
# because $GIT_INDEX_FILE leaked from the outer commit operation. Probes that
# don't run git remain unaffected. User-config vars (GIT_PAGER, GIT_EDITOR,
# GIT_TERMINAL_PROMPT, etc.) are deliberately preserved.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE \
      GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
      GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_AUTHOR_DATE \
      GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL GIT_COMMITTER_DATE \
      GIT_PREFIX GIT_INTERNAL_GETTEXT_SH_SCHEME GIT_REFLOG_ACTION

# Fixture commits are not authored work commits, so the binding deletion audit
# (scripts/hooks/pre-commit.d/30-deletion-audit.sh, ported 2026-09-14) has nothing to
# bind in them. No probe fixture in this repo copies that leaf today — fixtures copy the
# dispatcher plus NAMED leaves (probe-backlog-frontmatter-gate.sh) or write their own
# .git/hooks/pre-commit (probe-red-debt-pairing.sh) — but a future fixture that installs
# the WHOLE chain (scripts/install-hooks.sh on a clone) would otherwise print the leaf's
# report-only deletion surface (2026-10-03: it never refuses) into that probe's captured
# stderr, where an exact-stderr assertion would trip on it. Exporting here is the ONLY
# sanctioned use of this variable (AC-4 of the port brief). The one probe that must watch
# the leaf fire, tests/probes/probe-deletion-audit-leaf.sh, unsets it on entry.
export DHX_DELETION_AUDIT=off

# A private-index landing hands its base to the chain as DHX_LANDING_BASE, prefixed on its
# `git hook run` (~/repos/skills/docs/git-peer-safe-landing.md), and check #8 runs this tier
# inside that chain, so every probe would inherit it. A fixture commit that reaches the
# deletion audit would read its candidate against a sha the fixture does not have (one
# "ignored" warning line in that probe's captured stderr). The landing's base belongs to the
# landing's own candidate only.
unset DHX_LANDING_BASE

# The outer commit's TDD-RED opt-out (DHX_RED_COMMIT, DHX_RED_COMMIT_REASON) belongs to that
# commit's own check #8d. Check #8a runs this tier inside that commit, so without this every probe
# inherited it, and the probes that run the gate on a fixture repo read it as their own fixture
# commit's opt-out. Measured 2026-10-22: with DHX_RED_COMMIT=1 inherited,
# probe-live-runtime-tier.sh (4 cells), probe-multi-cc-validator-decoupling.sh (5),
# probe-red-commit-attribution.sh (7) and probe-red-debt-pairing.sh (1) red, all green without
# it; probe-hermetic-tier-green-token.sh already unset it for itself. So every RED commit's tier
# carried four reds the commit did not stage, and #8d refused it. A probe that wants the opt-out
# sets it on its own fixture commit, as those probes do.
unset DHX_RED_COMMIT DHX_RED_COMMIT_REASON

# ----- D-26: --filter SAFE_FOR_LIVE=yes|no flag (Phase 4 Plan 02) -----
# Bare invocation defaults to SAFE_FOR_LIVE=yes — supersession-watchdog probes
# (and any other SAFE_FOR_LIVE=no) are skipped via header-tag match through the
# existing matches_filter() loop, not via a hardcoded array. (D-14; backlog
# 2026-05-01-retire-supersession-watchdogs-hardcoded-list-via-filter-flag.md
# trigger fired Phase 6 C1 — 3 new SAFE_FOR_LIVE=no probes shipped.)
FILTER_KEYS=()
FILTER_VALS=()
STAMP=0
ONLY_NAMES=()
ONLY_SEEN=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --filter)
      shift
      _spec="${1:-}"
      case "$_spec" in
        SAFE_FOR_LIVE=*|LIVE_RUNTIME=*|HERMETIC_TIER=*)
          _k="${_spec%%=*}"
          _v="${_spec#*=}"
          if [[ "$_v" != "yes" && "$_v" != "no" ]]; then
            echo "run-probes: --filter $_k expects 'yes' or 'no', got '$_v'" >&2
            exit 2
          fi
          FILTER_KEYS+=("$_k")
          FILTER_VALS+=("$_v")
          ;;
        *)
          echo "run-probes: --filter expects SAFE_FOR_LIVE=yes|no, LIVE_RUNTIME=yes|no or HERMETIC_TIER=yes|no, got '${_spec:-<empty>}'" >&2
          exit 2
          ;;
      esac
      shift
      ;;
    --stamp)
      STAMP=1
      shift
      ;;
    --only)
      # Restrict the run to named probe BASENAMES (repeatable). Composes with
      # --filter: a name still has to survive the filters, so --only can never
      # widen a run past what the filters allow.
      #
      # Exists for pre-commit check #8e (unpaired RED debt), which re-checks the
      # specific probes a DHX_RED_COMMIT shipped red. #8e must NOT re-implement
      # the exit-code taxonomy to do that: Convention A probes have non-standard
      # semantics (exit 2 + supersession_found_* is informational, not a
      # failure), and a fourth private copy of that interpretation is exactly the
      # drift the 2026-08-23 taxonomy unification removed. Selecting probes here
      # keeps ONE consumer of the rules.
      shift
      _only="${1:-}"
      if [ -z "$_only" ]; then
        echo "run-probes: --only expects a probe basename (e.g. probe-foo.sh)" >&2
        exit 2
      fi
      ONLY_NAMES+=("$_only")
      shift
      ;;
    *)
      echo "run-probes: unknown argument '$1' (supported: --filter SAFE_FOR_LIVE=yes|no, --filter LIVE_RUNTIME=yes|no, --filter HERMETIC_TIER=yes|no, --stamp, --only <probe-basename>)" >&2
      exit 2
      ;;
  esac
done

# Helper: current value requested for a filter key ("" when the key is unset).
filter_val_for() {
  local want="$1" i
  for i in "${!FILTER_KEYS[@]}"; do
    [[ "${FILTER_KEYS[$i]}" == "$want" ]] && { printf '%s' "${FILTER_VALS[$i]}"; return 0; }
  done
  printf ''
}

# ----- D-27: PWD+CONFIG_DIR refusal gate (fires ONLY on --filter SAFE_FOR_LIVE=no) -----
# Closes T-04-07 — refuses to invoke live-state-mutating probes when cwd OR
# CLAUDE_CONFIG_DIR resolves under live ~/.ccs tree (covers shared + instances/*/).
if [[ "$(filter_val_for SAFE_FOR_LIVE)" == "no" ]]; then
  cwd_resolved=$(realpath "$PWD" 2>/dev/null || true)
  curr=$(realpath "${CLAUDE_CONFIG_DIR:-$HOME/.claude}" 2>/dev/null || true)
  live=$(realpath "$HOME/.ccs" 2>/dev/null || true)
  if [[ -n "$live" ]] && { [[ "$cwd_resolved" == "$live"* ]] || [[ "$curr" == "$live"* ]]; }; then
    echo "ERROR: --filter SAFE_FOR_LIVE=no refuses — cwd ($cwd_resolved) or CONFIG_DIR ($curr) resolves under live $live (~/.ccs). Run from a sandbox cwd with sandbox CLAUDE_CONFIG_DIR." >&2
    exit 2
  fi
fi

# ----- 2026-09-25: temp-dir preflight — refuse to start when a fixture root is unusable -----
# Most probes run `set -uo pipefail` WITHOUT -e, so a failed `x=$(mktemp -d)` leaves x empty and
# the probe keeps going: `cd ""` stays put and `git -C ""` means the current directory, which is
# the repo root, because the pre-commit tier runs from there. Reproduced 2026-09-25 on dirty
# clones: 12 probes committed peer work on main, set a probe git identity, or ran a real npm
# install. Two roots, because probes reach both: a bare `mktemp -d`, `mktemp -t` or node's
# os.tmpdir() honours TMPDIR (the per-lane /tmp/claude-lane-<n>, which can vanish), while 20
# probes hardcode a literal `/tmp/…XXXXXX` template (which a read-only /tmp breaks). This is a
# startup check only: a probe run by hand, or a root that fails after this point, is caught by
# the probe's own setup gate (the d865fff5 shape). Refusal is exit 2, the existing refusal code.
# Companion assertions: tests/probes/probe-run-probes-convention-a.sh (CASE P1-P3).
_pf_fail=""
for _pf_root in TMPDIR /tmp; do
  if [ "$_pf_root" = TMPDIR ]; then _pf_d=$(mktemp -d 2>/dev/null)
  else _pf_d=$(mktemp -d /tmp/run-probes-preflight.XXXXXX 2>/dev/null); fi
  if [ -n "$_pf_d" ] && [ -d "$_pf_d" ]; then rmdir "$_pf_d" 2>/dev/null
  else _pf_fail="$_pf_root"; break; fi
done
if [ -n "$_pf_fail" ]; then
  [ "$_pf_fail" = TMPDIR ] && _pf_fail='$TMPDIR'
  echo "run-probes: refusing to start — mktemp -d fails under $_pf_fail (TMPDIR='${TMPDIR-<unset>}'), so probes would build their fixtures in the repo" >&2
  exit 2
fi

REPO="$(cd "$(dirname "$0")/.." && pwd)"

# statusline-wrapper.js reads the managed mod policy LIVE from /etc/claude-code every render
# (2026-10-02, docs/decisions.md row "Mod policy lapse check"), so any probe comparing wrapper
# output would otherwise depend on this machine's policy — and the operator moves that file
# aside for every mods pilot (measured: two probes red with it aside). Pin the tier to a
# committed in-force fixture. A caller's own value wins; probe-health-mods.js sets one per arm.
# The fixture's ctime is the checkout time and cannot be backdated, so the wrapper's restart hint
# (policy changed after this process started) is switched off with it for probes that fake an
# older process start; probe-health-mods.js re-arms it for its own restart arms.
export DHX_MOD_POLICY_ROOT="${DHX_MOD_POLICY_ROOT:-$REPO/tests/probes/fixtures/mod-policy-in-force}"
export DHX_MOD_POLICY_PROC_START_MS="${DHX_MOD_POLICY_PROC_START_MS:-none}"
FAIL=0
PASS=0
TIMEOUT=0
SKIPPED=0
# Basenames of probes that FAILED this run. Consumed by the --stamp writer so the
# pre-commit gate can name which live differentials are red without re-running them.
FAILED_NAMES=()
# SUPERSESSION bucket (Convention-A FAIL gating, brief
# .planning/backlog/2026-05-13-run-probes-convention-a-recognition.md): a
# Convention A probe (exit_0_means_v1_2_work_warranted) that correctly exits 1|2
# observing a supersession is NOT a test failure. Such observations land HERE,
# never silently in PASS, so the summary surfaces them distinctly.
SUPERSESSION=0

# active_cc single-source-of-truth (hoisted above the loop). The loop's
# Convention-A gate (below) AND the D-21 multi-cc-results validator (after the
# loop) both need the active CC version to resolve per-probe outcome JSON paths
# under tests/probes/.results/v1.3-multi-cc-ver/<active_cc>/. Derive it ONCE here
# with the dotted-triple grep + "unknown" fallback; both consumers reuse it.
# `|| true` keeps `set -uo pipefail` from errexiting when `claude` is absent.
cc_full=$(claude --version 2>/dev/null || true)
active_cc=$(printf '%s' "$cc_full" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || true)
[[ -n "$active_cc" ]] || active_cc="unknown"

# D-14 default-injection (Phase 6 C4): bare invocation defaults to
# SAFE_FOR_LIVE=yes — supersession-watchdog probes (and any other
# SAFE_FOR_LIVE=no) are skipped via header-tag match through the existing
# matches_filter() loop, not via a hardcoded array. (D-14; backlog
# 2026-05-01-retire-supersession-watchdogs-hardcoded-list-via-filter-flag.md)
# NOTE: the default is SAFE_FOR_LIVE=yes ONLY. LIVE_RUNTIME is deliberately NOT
# defaulted — a bare invocation (health.sh --probes, sync-public-mirror.sh, a
# direct operator run) keeps running the WHOLE suite including the live tier, so
# the 2026-08-20 tier split subtracts coverage from exactly one caller: the
# pre-commit gate, which opts in explicitly. Adding a default here would silently
# remove the live differentials from every other surface.
if [[ ${#FILTER_KEYS[@]} -eq 0 ]]; then FILTER_KEYS=("SAFE_FOR_LIVE"); FILTER_VALS=("yes"); fi

# ----- 2026-09-17: hermetic-tier marker — the gate refuses live-capture mode ---
# A caller asking for LIVE_RUNTIME=no is asking for the tier whose whole contract
# is "no probe in here depends on live runtime" — in practice the pre-commit gate
# (verify-hook-patterns.sh check #8a). Two probes are MODE-DISCRIMINATED on an
# arming directory under $XDG_RUNTIME_DIR and escalate themselves to live-capture
# mode whenever that directory merely EXISTS. A directory left behind after a
# hand-run therefore promotes a gate probe into a 30s live statusline capture that
# writes a TRACKED corpus cell — which is how the commit candidate changed under
# 30-deletion-audit.sh on 2026-09-17, and which would have exited 2 (ambiguous →
# FAIL → repo-wide block) had no statusline refresh landed inside the window.
#
# The marker is set from the RESOLVED filter set, after default injection, so it
# tracks what will actually be run rather than what was typed. It is deliberately
# NOT set on a bare or live invocation: arming is the operator's deliberate
# publication path for a corpus cell and must keep working exactly as documented
# in each probe's header. Fails toward running the probe hermetically, never
# toward skipping it — the probe still executes, on its fixtures-only path.
# Companion assertions: tests/probes/probe-hermetic-tier-no-tree-writes.sh.
if [[ "$(filter_val_for LIVE_RUNTIME)" == "no" ]]; then
  export DHX_PROBE_HERMETIC=1
fi

# D-26 (+2026-08-20 multi-key): filter check — returns 0 (run) if EVERY requested
# filter passes, 1 (skip) if any excludes. Keys AND together.
#
# The two keys fail in OPPOSITE directions, and that asymmetry is load-bearing:
#   SAFE_FOR_LIVE — untagged is REFUSED. The question is "may this touch live
#                   state?", and an unclassified probe must not be assumed safe.
#   LIVE_RUNTIME  — untagged reads as `no`. The question is "is this probe's
#                   verdict flippable by an upstream install?", and an
#                   unclassified probe must be assumed hermetic so the
#                   pre-commit gate keeps running it. A new live probe that
#                   forgets its tag therefore lands in the tier that runs MORE
#                   often, never the one that runs less. probe-live-runtime-tier.sh
#                   asserts the tag/roster parity that catches the omission.
# ----- Per-probe time budget (2026-09-18) -----
# Every probe used to get a hardcoded `timeout 30`. Two probes are structurally
# over it and cannot be made faster:
#   probe-sync-mirror-publish-gate.sh          runs the REAL mirror script 5x, each a
#                                              `git clone --no-local` + `git filter-repo`
#                                              over full history. O(commits), 2,529 and
#                                              climbing. Its own header records 28s idle /
#                                              50s loaded.
#   probe-agent-registry-session-start-cached.sh  spawns TWO real `claude -p` children.
#                                              Measured 39s, 3/3. Only reachable under
#                                              --filter SAFE_FOR_LIVE=no, where it died
#                                              at 30s every single run.
#
# A probe declares `SUITE_TIMEOUT: <seconds>` in its header. Absent == 30, unchanged.
#
# WHY THIS IS NOT AN ALLOWLIST, AND WHY THAT DISTINCTION IS LOAD-BEARING. A budget is an
# exemption mechanism, and an exemption with no ongoing signal is how a known cost becomes
# an unmeasured one — the argument the 2026-09-18 HP-028 row used to reject an allowlist in
# favour of a ratchet. So every probe consuming >= BUDGET_REPORT_PCT of its own allowance
# prints its elapsed-against-budget, whatever that allowance is. Granting 120s does not buy
# silence; it buys a larger number to be reported against.
#
# A RATCHET WAS CONSIDERED AND REJECTED: elapsed time is load-dependent (the sync-mirror
# probe measured 26s idle and 33s under this session's own survey load), so a
# committed-high-water-mark would red on a busy machine and teach its reader to ignore it —
# the precise defect this change exists to remove.
BUDGET_DEFAULT=30
BUDGET_REPORT_PCT=50   # untagged probes report only above this; tagged ones ALWAYS report

# ----- Load-aware deadline extension (2026-10-11) -----
# A declared budget is sized on a quiet box. Under oversubscription every probe slows with
# no functional change: the 2026-10-10 load census (reports/2026-10-10-probe-tier-load-census/)
# went from 2 timeout reds at 32 busy loops to 12 at 128, two of them in probes ALREADY
# budgeted from observed load, and peer load reached 150-162 on 32 cores that day. Per-probe
# budgets fix one probe per measured load level; this fixes the class.
#
# The rule: a probe still running at its declared deadline D is NOT killed while the box is
# oversubscribed. At D the runner reads /proc/loadavg once, takes L = max(load1, running
# count), and extends to E = ceil(D * f), f = clamp(L / nproc, 1, BUDGET_CAP). On reaching E
# it re-reads and may extend again (monotone). It samples AT THE DEADLINE, not at the probe's
# start: load1 lags a step change by about a minute (the census's 128-loop run started at
# load1 35 on a saturated box), and load that arrives mid-probe is invisible to a start sample.
# The running count covers the lag; max() errs generous, and the cap bounds what that costs.
#
# This is not the rejected ratchet coming back. Nothing is committed from a measurement and no
# allowance is silent: an extended probe always prints its declared budget, the effective one
# and the load that produced it, and its percentage stays against the DECLARED budget.
# f = 1 whenever L <= nproc, so an idle box behaves and prints exactly as before.
#
# A HUNG PROBE STILL DIES within BUDGET_CAP x its declared budget (3600s for a 900s tag). The
# outer coreutils `timeout` enforces that cap on its own, whatever the extension logic does.
# Design + steelmanned alternatives (defer, wait-then-scale): runner-design.md in the census dir.
BUDGET_CAP=4
# Test seams, set only by tests/probes/probe-run-probes-load-budget.sh: a file read in place of
# /proc/loadavg, and a core count in place of `nproc`.
LOAD_CORES="${RUN_PROBES_NPROC:-$(nproc 2>/dev/null)}"
case "$LOAD_CORES" in ''|*[!0-9]*|0) LOAD_CORES=1 ;; esac

# Print "L load1 running f" from one read of the load source. An unreadable source yields
# f = 1.00: fail toward the declared budget, i.e. toward today's behaviour.
load_sample() {
  local l1="" rq=""
  read -r l1 _ _ rq _ 2>/dev/null < "${RUN_PROBES_LOADAVG_FILE:-/proc/loadavg}" || true
  rq="${rq%%/*}"
  awk -v l1="$l1" -v rq="$rq" -v c="$LOAD_CORES" -v cap="$BUDGET_CAP" 'BEGIN {
    if (l1 !~ /^[0-9.]+$/ || rq !~ /^[0-9]+$/) { printf "0 0 0 1.00\n"; exit }
    L = (l1 + 0 > rq + 0) ? l1 + 0 : rq + 0
    f = L / c; if (f < 1) f = 1; if (f > cap) f = cap
    printf "%.2f %s %s %.2f\n", L, l1, rq, f }'
}

# Read a probe's declared budget. A MALFORMED tag is a hard failure, never a fallback:
# a `SUITE_TIMEOUT: banana` silently reading as 30 is the shape where someone's intended
# 300 quietly does not apply, which is indistinguishable from not having written it.
probe_budget() {
  local file="$1" raw
  raw=$(grep -m1 -oE '^(# |// )SUITE_TIMEOUT: *[^ ]*' "$file" 2>/dev/null | sed -E 's|^(# \|// )SUITE_TIMEOUT: *||')
  if [ -z "$raw" ]; then echo "$BUDGET_DEFAULT"; return 0; fi
  case "$raw" in
    ''|*[!0-9]*) echo "MALFORMED:$raw"; return 1 ;;
  esac
  if [ "$raw" -lt 1 ] || [ "$raw" -gt 900 ]; then echo "MALFORMED:$raw"; return 1; fi
  echo "$raw"
}

matches_filter() {
  local file="$1" i key val tagged
  for i in "${!FILTER_KEYS[@]}"; do
    key="${FILTER_KEYS[$i]}"
    val="${FILTER_VALS[$i]}"
    if grep -qE "^(# |// )${key}: ${val}\b" "$file"; then
      continue
    fi
    if grep -qE "^(# |// )${key}: (yes|no)\b" "$file"; then
      tagged=yes
    else
      tagged=no
    fi
    if [[ "$tagged" == "no" ]]; then
      # Per-key untagged default. Each fails toward the safe side of its OWN
      # question — see tests/probes/LIVE_RUNTIME.md § "The three axes":
      #   SAFE_FOR_LIVE  no default — untagged is REFUSED (never assume safe to run)
      #   LIVE_RUNTIME   untagged == no  (assume hermetic; keep gating on it)
      #   HERMETIC_TIER  untagged == yes (assume cheap;    keep gating on it)
      # The two that HAVE defaults both default INTO the commit gate, so a probe
      # that forgets its tag lands in the tier that runs more often, never less.
      _pk_default=""
      case "$key" in
        LIVE_RUNTIME)  _pk_default=no ;;
        HERMETIC_TIER) _pk_default=yes ;;
      esac
      if [[ -n "$_pk_default" ]]; then
        [[ "$val" == "$_pk_default" ]] && continue
      else
        echo "[SKIP] $(basename "$file") — refusing: missing ${key} tag"
        SKIPPED=$((SKIPPED+1))
        return 1
      fi
    fi
    echo "[SKIP] $(basename "$file") — ${key} filter (looking for $val)"
    SKIPPED=$((SKIPPED+1))
    return 1
  done
  return 0
}

for p in "$REPO"/tests/probes/probe-*.{js,sh}; do
  [ -e "$p" ] || continue
  # --only selection runs BEFORE the filter separator so a targeted run does not
  # emit 130-odd `---` lines for everything it skipped. Unlike a filter miss,
  # a non-selection is not an event worth printing.
  if [ "${#ONLY_NAMES[@]}" -gt 0 ]; then
    _sel=0
    for _on in "${ONLY_NAMES[@]}"; do
      if [ "$_on" = "$(basename "$p")" ]; then _sel=1; ONLY_SEEN+=("$_on"); break; fi
    done
    [ "$_sel" -eq 1 ] || continue
  fi
  if ! matches_filter "$p"; then
    echo "---"
    continue
  fi
  if ! BUDGET=$(probe_budget "$p"); then
    echo "[FAIL] $(basename "$p") — malformed SUITE_TIMEOUT tag (${BUDGET#MALFORMED:}); expected an integer 1-900 seconds."
    echo "       Refusing to run it under the default budget: a silently-ignored tag is"
    echo "       indistinguishable from never having written one."
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
    echo "---"
    continue
  fi
  _t0=$(date +%s)
  # The probe runs as a job under the hard cap; the loop below is its deadline watchdog.
  # `<&0` keeps the runner's stdin (an async job's default is /dev/null). A watchdog kill is
  # SIGALRM to `timeout`, which it treats as its own expiry: rc 124, the probe's whole
  # process group signalled, exactly as at the declared budget before 2026-10-11.
  case "$p" in
    *.js) timeout "$(( BUDGET * BUDGET_CAP ))" node "$p" <&0 & ;;
    *.sh) timeout "$(( BUDGET * BUDGET_CAP ))" bash "$p" <&0 & ;;
  esac
  _ppid=$! _spid="" _eff=$BUDGET _ext=""
  trap 'kill -ALRM "$_ppid" 2>/dev/null; [ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 130' INT
  trap 'kill -ALRM "$_ppid" 2>/dev/null; [ -n "$_spid" ] && kill "$_spid" 2>/dev/null; exit 143' TERM HUP
  while :; do
    _left=$(( _t0 + _eff - $(date +%s) ))
    if [ "$_left" -gt 0 ]; then
      sleep "$_left" & _spid=$!
      _who=""
      wait -n -p _who "$_ppid" "$_spid"; RC=$?
      if [ "$_who" != "$_spid" ]; then
        kill "$_spid" 2>/dev/null; wait "$_spid" 2>/dev/null
        # _who empty = wait itself failed; collect the probe's own status.
        [ "$_who" = "$_ppid" ] || { wait "$_ppid"; RC=$?; }
        break
      fi
      _spid=""
    fi
    # Still running at its effective deadline: extend while the box is oversubscribed.
    read -r _L _l1 _rq _f <<< "$(load_sample)"
    _new=$(awk -v d="$BUDGET" -v f="$_f" 'BEGIN { e = d * f; printf "%d\n", (e == int(e)) ? e : int(e) + 1 }')
    if [ "$_new" -gt "$_eff" ]; then
      _eff=$_new
      _ext="f=${_f} from load1 ${_l1}, running ${_rq}, ${LOAD_CORES} cores"
      continue
    fi
    kill -ALRM "$_ppid" 2>/dev/null
    wait "$_ppid"; RC=$?
    break
  done
  trap - INT TERM HUP
  _elapsed=$(( $(date +%s) - _t0 ))
  # The ongoing signal that keeps a granted budget from becoming an unmeasured one.
  # An EXPLICITLY BUDGETED probe always reports, whatever fraction it used. A generous
  # allowance must not buy silence — that is the whole failure this replaces, one level up:
  # grant 120s, run at 33s, report nothing, and the cost is unmeasured again with a bigger
  # number hiding it. Untagged probes report only when they near the default, so the
  # ordinary 150-probe run stays quiet.
  _pct=0
  [ "$BUDGET" -gt 0 ] && _pct=$(( _elapsed * 100 / BUDGET ))
  # An extended probe ran past its declared budget, so it is always >= 100% and always prints.
  # Without an extension both lines are byte-identical to the pre-2026-10-11 runner.
  if [ -n "$_ext" ]; then
    echo "[BUDGET] $(basename "$p") — ${_elapsed}s of ${BUDGET}s declared, ${_eff}s effective (${_ext}; cap ${BUDGET_CAP}x) (${_pct}%)"
  elif [ "$BUDGET" -ne "$BUDGET_DEFAULT" ] || [ "$_pct" -ge "$BUDGET_REPORT_PCT" ]; then
    echo "[BUDGET] $(basename "$p") — ${_elapsed}s of ${BUDGET}s (${_pct}%)"
  fi
  if [ "$RC" -eq 124 ] && [ -n "$_ext" ]; then
    echo "[TIMED OUT] $(basename "$p") — exceeded ${_eff}s effective (${BUDGET}s declared, load-extended: ${_ext}; cap ${BUDGET_CAP}x)"
    TIMEOUT=$((TIMEOUT+1))
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
  elif [ "$RC" -eq 124 ]; then
    echo "[TIMED OUT] $(basename "$p") — exceeded ${BUDGET}s (per-probe SUITE_TIMEOUT budget; default ${BUDGET_DEFAULT}s)"
    TIMEOUT=$((TIMEOUT+1))
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
  elif [ "$RC" -eq 0 ]; then
    PASS=$((PASS+1))
  else
    # ----- Convention-A-aware FAIL gating -----
    # Brief: .planning/backlog/2026-05-13-run-probes-convention-a-recognition.md
    # A non-zero, non-124 RC is NOT automatically a failure. Supersession-watchdog
    # probes use Convention A (exit_0_means_v1_2_work_warranted) where exit 1 =
    # supersession FOUND (the VALUE signal), exit 0 = premise still holds. Resolve
    # the probe's freshly-written outcome JSON (exit_code_convention + conclusion)
    # to decide. Convention B (exit_0_means_pass, or field absent) keeps the
    # original "any non-zero → FAIL" semantics. Anything that can't be resolved
    # (jq absent / JSON missing / unparseable) FAILS SAFE → Convention B → FAIL.
    probe_base="$(basename "$p")"
    case "$probe_base" in
      *.sh) probe_stem="${probe_base%.sh}" ;;
      *.js) probe_stem="${probe_base%.js}" ;;
      *)    probe_stem="$probe_base" ;;
    esac
    outcome_json="$REPO/tests/probes/.results/v1.3-multi-cc-ver/$active_cc/${probe_stem}.json"
    convention=""
    conclusion=""
    if command -v jq >/dev/null 2>&1 && [ -f "$outcome_json" ] && jq -e . "$outcome_json" >/dev/null 2>&1; then
      convention=$(jq -r '.exit_code_convention // ""' "$outcome_json" 2>/dev/null || echo "")
      conclusion=$(jq -r '.conclusion // ""' "$outcome_json" 2>/dev/null || echo "")
    fi
    if [ "$convention" = "exit_0_means_v1_2_work_warranted" ]; then
      # ----- Convention A: route on the SHARED conclusion taxonomy -----------
      # One taxonomy, three consumers: the watchdog probes WRITE a conclusion,
      # this branch ROUTES it, verify-multi-cc-results.sh VALIDATES it. Keep all
      # three in step — a token admitted by one and unknown to another is what
      # blocked every probe-touching commit on 2026-07-09 and again 2026-08-23.
      # Companion assertions: tests/probes/probe-conclusion-taxonomy.sh.
      #
      #   supersession_found_*        decisive positive  -> SUPERSESSION (informational)
      #   skipped                     no observation     -> SKIPPED (not pass, not fail)
      #   ambiguous, ambiguous_*      indeterminate      -> FAIL
      #   error                       malfunction        -> FAIL
      #   regression_found_*          decisive NEGATIVE  -> FAIL (via `*)`, fail SAFE)
      #   anything else               UNKNOWN            -> FAIL (fail SAFE)
      #
      # `regression_found_*` (2026-09-18) is a Convention-B token — a shipped
      # runtime dependency has broken — so it reaches the Convention-B branch
      # below, not this one, and the FAIL is loud there. It is listed here because
      # the taxonomy is SHARED: if a Convention-A probe ever emits it, the `*)`
      # arm's fail-SAFE is the correct landing and probe-conclusion-taxonomy.sh
      # asserts exactly that. Deliberately NOT given a supersession_found_*
      # spelling, which would route a live regression into the informational
      # counter above — the failure this token exists to avoid.
      #
      # The last row is load-bearing and is a CHANGE (2026-08-23). This branch
      # used to send every non-error/non-exact-`ambiguous` token to SUPERSESSION,
      # so a probe that self-skipped for a missing API key was reported as an
      # OBSERVED SUPERSESSION and the run exited 0 — a materially false
      # scientific verdict. Defaulting an unrecognised verdict to "informational"
      # is exactly backwards: an unknown token is the one case you know nothing
      # about. RC>=3 stays an unexpected exit and FAILs regardless of conclusion.
      if [ "$RC" -ge 3 ]; then
        echo "[FAIL] $probe_base — Convention A probe exited $RC (>=3, unexpected) — counted FAIL"
        FAIL=$((FAIL+1))
        FAILED_NAMES+=("$probe_base")
      else
        case "$conclusion" in
          supersession_found_*)
            echo "[SUPERSESSION OBSERVED] $probe_base — conclusion=$conclusion exit=$RC (Convention A — informational, not FAIL)"
            SUPERSESSION=$((SUPERSESSION+1))
            ;;
          skipped)
            # The probe declined to observe (no API key, precondition unmet).
            # Not a pass — it proved nothing — and not a failure either.
            echo "[SELF-SKIPPED] $probe_base — conclusion=skipped exit=$RC (no observation made; not a pass, not a failure)"
            SKIPPED=$((SKIPPED+1))
            ;;
          error|ambiguous|ambiguous_*)
            echo "[FAIL] $probe_base — Convention A conclusion=$conclusion (exit $RC) — counted FAIL"
            FAIL=$((FAIL+1))
            FAILED_NAMES+=("$probe_base")
            ;;
          *)
            echo "[FAIL] $probe_base — Convention A conclusion='${conclusion:-<empty>}' is not in the shared taxonomy (exit $RC) — counted FAIL (fail SAFE)"
            FAIL=$((FAIL+1))
            FAILED_NAMES+=("$probe_base")
            ;;
        esac
      fi
    else
      # Convention B / field absent / unparseable / jq missing → fail SAFE.
      #
      # Announce the name. This branch used to bump the counters SILENTLY, so a
      # red tier reported "N failed" with no roster and the operator had to
      # re-derive which probes those were by eye from thousands of lines of
      # per-assertion output. On 2026-08-23 that cost: the tier had been red for
      # four days, the failing set was reported by guess, and the commit that
      # tripped it reached for DHX_RED_COMMIT=1 rather than a diagnosis. A gate
      # that cannot name what it caught does not get acted on.
      echo "[FAIL] $probe_base — exited $RC (Convention B: exit 0 means pass)"
      FAIL=$((FAIL+1))
      FAILED_NAMES+=("$probe_base")
    fi
  fi
  echo "---"
done
# --only: a name that matched NO probe is an error, never a quiet no-op. #8e
# passes the roster a RED commit shipped red; if a typo or a stale name silently
# selected nothing, the runner would report a clean sweep and the debt check
# would read that as "paid". Callers that legitimately tolerate a vanished probe
# (a probe deleted since the RED commit) must filter the name out themselves —
# #8e does exactly that, by stat-ing each roster entry before it gets here.
if [ "${#ONLY_NAMES[@]}" -gt 0 ]; then
  _unmatched=""
  for _on in "${ONLY_NAMES[@]}"; do
    _hit=0
    for _seen in ${ONLY_SEEN[@]+"${ONLY_SEEN[@]}"}; do
      [ "$_seen" = "$_on" ] && { _hit=1; break; }
    done
    [ "$_hit" -eq 1 ] || _unmatched="$_unmatched $_on"
  done
  if [ -n "$_unmatched" ]; then
    echo "run-probes: --only matched no probe for:$_unmatched" >&2
    exit 2
  fi
fi
echo "Probes: $PASS passed, $FAIL failed (incl. $TIMEOUT timed out, $SKIPPED skipped), $SUPERSESSION supersession-observed"
# Roster after the count, unconditionally. `--stamp` also records this set in
# status.json, but the stamp is written only for the live tier — the hermetic
# tier (pre-commit check #8a) never passes --stamp, which is exactly the run
# whose operator most needs the names. Printed to stdout with the summary so
# it survives the `|| { echo FAILED...; exit 1; }` fence in check #8a.
if [ "${#FAILED_NAMES[@]}" -gt 0 ]; then
  printf '  red: %s\n' "${FAILED_NAMES[@]}"
fi

# D-21 (Phase 15 MULTI-CC-VER): defensive validation of the supersession-watchdog
# cross-version result corpus. Non-blocking on absent v1.3-multi-cc-ver/<active-cc>/ dir
# so ad-hoc / sandbox-only sweeps (e.g., --filter SAFE_FOR_LIVE=yes) stay clean — the
# validator is only meaningful after a real watchdog re-run has populated the dir.
# Reuses the hoisted active_cc (single source of truth — derived once above the
# loop, shared with the Convention-A gate). The "unknown" fallback is treated as
# absent here: the guards below require a real dotted-triple version AND an
# existing results_dir, so an "unknown" active_cc simply skips the validator.
results_dir="$REPO/tests/probes/.results/v1.3-multi-cc-ver/$active_cc"
#
# ADVISORY ONLY (2026-08-23). This validator has its OWN counter and NEVER
# touches $FAIL. It used to run `|| FAIL=$((FAIL+1))` — the same counter the
# probes use — AFTER the summary line and AFTER the `red:` roster, and it never
# appended to FAILED_NAMES. One shared counter produced four disagreeing signals
# from a single run: the summary said "0 failed", the roster printed nothing,
# `--stamp` recorded "failing": [] (so check #8c's outstanding-failures branch
# stayed silent), and the script still exited 1 — which check #8a rendered to the
# operator as "FAILED: hermetic probe tier". The tier had passed. Machine-local
# side-artifacts from a keyless hand-run blocked every probe-touching commit
# repo-wide, twice (2026-07-09, 2026-08-23), under a message about something else.
#
# Blocking authority for corpus integrity did not disappear — it MOVED to the
# event that owns the invariant: staging a cell. See verify-hook-patterns.sh
# check #9, which validates the STAGED representation from the index. That is
# the 2026-08-19 tier-split ruling applied to this surface (gate at the event
# that owns the invariant, not at an unrelated run).
# Companion assertions: tests/probes/probe-multi-cc-validator-decoupling.sh.
VALIDATOR_FINDINGS=0
validator_out=""
if [[ -n "$active_cc" ]] && [[ "$active_cc" != "unknown" ]] && [[ -d "$results_dir" ]] && [[ -x "$REPO/scripts/verify-multi-cc-results.sh" ]]; then
  echo "Running multi-cc-results validator against $results_dir..."
  validator_out=$(bash "$REPO/scripts/verify-multi-cc-results.sh" 2>&1); validator_rc=$?
  [ -n "$validator_out" ] && printf '%s\n' "$validator_out"
  [ "$validator_rc" -ne 0 ] && VALIDATOR_FINDINGS=1
  echo "---"
fi

if [ "$VALIDATOR_FINDINGS" -ne 0 ]; then
  # Name the cells and the cleanup. The operator must never have to read this
  # script to learn that a corpus finding is not a red probe.
  bad_cells=$(printf '%s\n' "$validator_out" | sed -nE 's/.*\(in (.*)\)$/\1/p' | sort -u)
  echo ""
  if [ "$FAIL" -eq 0 ]; then
    echo "NOTE: multi-cc corpus validator reported findings — the probe tier itself PASSED."
  else
    echo "NOTE: multi-cc corpus validator reported findings — separately from the $FAIL red probe(s) above."
  fi
  echo "  This does NOT block. Corpus cells are gated where they are published —"
  echo "  staging one under tests/probes/.results/v1.3-multi-cc-ver/ (check #9) — not here."
  if [ -n "$bad_cells" ]; then
    printf '  cell: %s\n' $bad_cells
    echo "  If these are leftovers from a hand-run, remove only the files YOUR run wrote:"
    printf '    rm -f %s\n' $bad_cells
    echo "  Compare FILE mtimes, not directory mtimes — on this shared tree the current"
    echo "  CC-version dir is the one a peer session is most likely to be writing."
  fi
  echo ""
fi

# ----- 2026-08-20: --stamp — record that the live tier RAN against this gsd-core -----
# Written on PASS *and* on FAIL, deliberately. The stamp answers "was the live tier
# executed against the currently-installed gsd-core?", NOT "did it pass". Gating the
# write on success would deadlock the repo exactly as the pre-tier gate did: a slow
# live red (statemd mirror re-derivation) would leave the stamp stale forever, so the
# freshness check in verify-hook-patterns.sh check #8c would block every commit until
# the multi-hour fix landed — reinstating the blast radius this split exists to remove.
# Instead the stamp records the failures by name, 8c blocks only commits that stage a
# failing probe's declared LIVE_SUBJECT, and everything else flows.
if [ "$STAMP" -eq 1 ]; then
  stamp_dir="$REPO/tests/probes/.results/live-tier"
  mkdir -p "$stamp_dir"
  gsd_version="absent"
  [ -r "$HOME/.claude/gsd-core/VERSION" ] && gsd_version="$(tr -d '[:space:]' < "$HOME/.claude/gsd-core/VERSION")"
  {
    printf '{\n'
    printf '  "gsd_version": "%s",\n' "$gsd_version"
    printf '  "ran_at": "%s",\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '  "passed": %s,\n' "$PASS"
    printf '  "failing": ['
    for i in "${!FAILED_NAMES[@]}"; do
      [ "$i" -gt 0 ] && printf ', '
      printf '"%s"' "${FAILED_NAMES[$i]}"
    done
    printf ']\n}\n'
  } > "$stamp_dir/status.json"
  echo "Live-tier stamp written: gsd-core $gsd_version, $PASS passed, ${#FAILED_NAMES[@]} failing → ${stamp_dir#$REPO/}/status.json"
fi

[ "$FAIL" -eq 0 ]
