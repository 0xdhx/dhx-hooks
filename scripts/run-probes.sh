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
# AND (2026-10-22) a per-probe memory cap and a hard kill: every probe runs in its own
#   dhx-cap-probe-<stem>-<pid>-<rand>.scope (dhx/dhx-cgroup-cap.sh), MemoryMax 4G plus
#   MemorySwapMax=0, `SUITE_MEMORY_MAX: <N>M|<N>G` in the probe header to change it (at most
#   12G). An OOM kill is a [FAIL] whatever exit status it surfaced as, 0 included (HP-045).
#   A probe still running KILL_GRACE (10s) after its SIGTERM is SIGKILLed with every process
#   in its scope, a setsid'd descendant included. With no systemd --user manager, or no lib,
#   the run goes on uncapped and says so in ONE [WARN] line, which never fails it by itself.
#   On a host that CAN cap, a probe whose scope prefix is refused or whose scope does not
#   start is a [FAIL] and never runs uncapped (operator ruling 2026-10-22). See "Per-probe memory cap and hard kill" below.
#   A probe that starts its own transient unit (systemd-run, busctl StartTransientUnit,
#   dhx-cgroup-selfscope, the cap lib's dhx_cgroup_prefix_tokens) moves that work outside the
#   cap and the kill, so it must say so: `NESTED_SCOPE: <why, and the cap it applies>` in its
#   header, else it is a [FAIL] and never runs (operator ruling 2026-11-11). See "Nested
#   transient units" below.
# Stuck probes no longer block the pre-commit gate — exit code 124 = TIMED OUT (137 once the
#   watchdog's SIGKILL was needed).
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

# RUN_PROBES_REPO (2026-10-31, validated activation): the repo whose probes run, when this runner is
# NOT that repo's own copy. The validation worker judges a candidate with the VALIDATED runner (copied
# out of ~/.local/share/dhx-guards/current before it enters the sealed jail), never the candidate's, so
# a candidate that breaks the runner into always passing cannot validate itself — the commit gate's
# base-snapshot rule (operator ruling 2026-10-31, F1) applied to the worker. Unset: this file's repo.
REPO="${RUN_PROBES_REPO:-$(cd "$(dirname "$0")/.." && pwd)}"
# Never inherited by the probes: a probe that runs its own fixture copy of this runner must judge its
# fixture, not this repo (measured 2026-10-31: left exported, seven runner probes ran the whole real
# suite nested and timed out).
unset RUN_PROBES_REPO

# ----- --stamp: capture the live-tier key BEFORE any probe runs (2026-10-30) -----
# The record is keyed on gsd-core, the installed Claude Code builds and the active one, and it
# records the key as it was when the run STARTED: an install landing mid-run then leaves the
# record stale, so the gate asks again instead of crediting this run to builds it never saw.
# The key, the lock and the merge live in scripts/lib/live-tier-record.sh (run, never sourced).
STAMP_LIB="$REPO/scripts/lib/live-tier-record.sh"
STAMP_KEY="" STAMP_STARTED=""
if [ "$STAMP" -eq 1 ]; then
  [ -f "$STAMP_LIB" ] || { echo "run-probes: --stamp needs $STAMP_LIB (missing) — nothing run" >&2; exit 2; }
  STAMP_KEY="$(bash "$STAMP_LIB" key)" && STAMP_STARTED="$(bash "$STAMP_LIB" now)" \
    || { echo "run-probes: --stamp could not read the live-tier key — nothing run" >&2; exit 2; }
fi

# ----- Per-probe memory cap: load the shared scope factory (2026-10-22) -----
# The cap reuses dhx/dhx-cgroup-cap.sh (the same factory the test gate and the pytest
# interceptor use), so probe scopes carry the dhx-cap- prefix, MemorySwapMax=0 and
# CollectMode exactly as theirs do, and land in the same slice. The lib is defense in
# depth, never a hard dependency (its own header): missing, truncated, or on a host with no
# systemd --user manager, the run goes on uncapped and says so ONCE (see the block at
# "Per-probe memory cap and hard kill" below for the rest of the rationale).
CAPPED=0
CAP_CAUSE=""
if [ -r "$REPO/dhx/dhx-cgroup-cap.sh" ] && . "$REPO/dhx/dhx-cgroup-cap.sh" 2>/dev/null \
   && declare -F dhx_cgroup_available >/dev/null \
   && declare -F dhx_cgroup_prefix_tokens >/dev/null \
   && declare -F dhx_cgroup_unit_label >/dev/null; then
  if dhx_cgroup_available; then CAPPED=1; else CAP_CAUSE="no systemd --user manager"; fi
else
  CAP_CAUSE="dhx/dhx-cgroup-cap.sh missing or truncated"
fi
# One runner-owned dir for the in-scope wrapper's start marker and memory report. Created
# after the temp-dir preflight above, so a failure here is a root that broke since then.
SCOPE_DIR=""
if [ "$CAPPED" -eq 1 ]; then
  SCOPE_DIR=$(mktemp -d -t run-probes-scope.XXXXXX 2>/dev/null)
  if [ -z "$SCOPE_DIR" ] || [ ! -d "$SCOPE_DIR" ]; then
    SCOPE_DIR="" CAPPED=0 CAP_CAUSE="cannot create its scope report dir under TMPDIR"
  fi
fi

# ----- Host-memory kills: name them, never change a verdict (operator ruling 2026-10-31, F4) -----
# earlyoom ranks the whole host by oom_score, so under host memory pressure any probe process can be its victim,
# and a kill reads as a plain `exited 143` (reports/2026-10-28-tier-mass-sigterm/README.md: 322 SIGTERMs to probe
# processes in 2.6 min, while the runner still raised every probe's oom_score_adj; see SCOPE_WRAP). While a capped
# probe runs, hm_sample records its scope's pids every 0.2 s; after the loop, hm_report reads earlyoom's journal
# ONCE for the run window and prints a [HOST-MEMORY] line per affected probe: a kill is named as the probe's only
# when the killed pid was recorded in its scope, otherwise it is "overlapped" (a short-lived child can vanish
# between samples), and an unreadable journal, or an exit-143 probe with no kill on record, is inconclusive.
# The block touches no counter, roster or exit status. RUN_PROBES_HOSTMEM=off disables it;
# RUN_PROBES_EARLYOOM_JOURNAL_CMD (run as `bash -c CMD _ <since> <until>`) stands in for journalctl in tests.
# Companion assertions: tests/probes/probe-run-probes-hostmem.sh.
HM_DIR="" HM_N=0 HM_T0=$(date +%s)
if [ "$CAPPED" -eq 1 ] && [ "${RUN_PROBES_HOSTMEM:-on}" != off ] && mkdir "$SCOPE_DIR/hostmem" 2>/dev/null; then
  HM_DIR="$SCOPE_DIR/hostmem"
fi
# hm_sample PPID OUT — while PPID lives, append the probe scope's pids (cgroup.procs) to OUT every 0.2 s.
hm_sample() {
  local cg="" n=0
  while [ ! -s "$SCOPE_DIR/start" ]; do
    kill -0 "$1" 2>/dev/null || return 0
    n=$((n + 1)); [ "$n" -gt 200 ] && return 0
    sleep 0.05
  done
  read -r cg < "$SCOPE_DIR/start" 2>/dev/null || return 0
  [ -n "$cg" ] || return 0
  while kill -0 "$1" 2>/dev/null; do
    cat "/sys/fs/cgroup$cg/cgroup.procs" 2>/dev/null
    sleep 0.2
  done >> "$2"
}
# hm_report — one bounded journal read for the whole run; [HOST-MEMORY] lines only, never a verdict.
hm_report() {
  local jl="" jrc=0 until=$(( $(date +%s) + 1 ))
  if [ -n "${RUN_PROBES_EARLYOOM_JOURNAL_CMD:-}" ]; then
    jl=$(bash -c "$RUN_PROBES_EARLYOOM_JOURNAL_CMD" _ "$HM_T0" "$until" 2>/dev/null) || jrc=$?
  elif command -v journalctl >/dev/null 2>&1; then
    jl=$(timeout 10 journalctl -q -t earlyoom --since "@$HM_T0" --until "@$until" -o short-unix --no-pager 2>/dev/null) || jrc=$?
  else
    jrc=127
  fi
  printf '%s\n' "$jl" | awk -v jrc="$jrc" -v dir="$HM_DIR" '
    FNR == NR { name[++n] = $1; t0[n] = $2; t1[n] = $3; rc[n] = $4
                f = dir "/pids." $5
                while ((getline q < f) > 0) if (q != "") own[q] = n
                close(f); next }
    /sending SIGTERM to process/ {
      ts = $1 + 0; pid = ""
      for (i = 1; i <= NF; i++) if ($i == "process") { pid = $(i + 1); break }
      if (pid == "") next
      if (pid in own) { k = own[pid]; conf[k]++; cp[k] = cp[k] (cp[k] == "" ? "" : " ") pid; next }
      for (k = 1; k <= n; k++) if (ts >= t0[k] && ts <= t1[k] + 1) { over[k]++; op[k] = op[k] (op[k] == "" ? "" : " ") pid }
    }
    END {
      for (k = 1; k <= n; k++) {
        if (conf[k]) printf "[HOST-MEMORY] %s — earlyoom SIGTERMed %d of its processes (pid %s) while host memory was low; its verdict above is unchanged\n", name[k], conf[k], cp[k]
        else if (over[k]) printf "[HOST-MEMORY] %s — earlyoom sent %d SIGTERM(s) during its run to pid(s) not recorded in its scope (%s): a short-lived child of it, or another process — inconclusive; its verdict above is unchanged\n", name[k], over[k], op[k]
        else if (rc[k] == 143 && jrc != 0) printf "[HOST-MEMORY] %s — exited 143 and earlyoom'"'"'s journal could not be read (exit %s): whether host memory pressure killed it is inconclusive\n", name[k], jrc
        else if (rc[k] == 143) printf "[HOST-MEMORY] %s — exited 143 and earlyoom'"'"'s journal shows no kill in its run (the journal may lag): inconclusive\n", name[k]
      }
    }' "$HM_DIR/windows" -
}
# Removed explicitly (the end of the run, the --only refusal, the INT/TERM/HUP traps), NOT by
# an EXIT trap: measured 2026-10-22, with an EXIT trap set the deadline watchdog's
# `wait -n -p _who "$_ppid" "$_spid"` sometimes missed a probe that exited at once and sat out
# its whole budget (14 of 80 runs of four `exit 0` probes stalled; 0 of 40 without the trap).
scope_dir_cleanup() { [ -z "$SCOPE_DIR" ] || rm -rf "$SCOPE_DIR"; }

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
# count), and extends to E = ceil(D * f), f = clamp(L / (nproc / 2), 1, BUDGET_CAP). On reaching E
# it re-reads and may extend again (monotone). It samples AT THE DEADLINE, not at the probe's
# start: load1 lags a step change by about a minute (the census's 128-loop run started at
# load1 35 on a saturated box), and load that arrives mid-probe is invisible to a start sample.
# The running count covers the lag; max() errs generous, and the cap bounds what that costs.
#
# This is not the rejected ratchet coming back. Nothing is committed from a measurement and no
# allowance is silent: an extended probe always prints its declared budget, the effective one
# and the load that produced it, and its percentage stays against the DECLARED budget.
# f = 1 whenever L <= nproc / 2, so a lightly loaded box behaves and prints exactly as before.
#
# THE LOAD LINE IS HALF THE CORES (2026-10-31, operator ruling F6, commit-tier step 4). It was nproc
# until then, and f = 1 below it, yet on 2026-10-31 two probes timed out at load ~37 on 32 cores
# (about 40 s against 30 s: probe-duplicate-launch.sh 3 of 3 runs, probe-worktree-bash-guard.sh 2 of
# 3; reports/2026-10-31-commit-tier-hinge-measurement/) while at load ~80 none did. Peer load slows
# probes well before the run queue passes the core count (I/O, memory bandwidth, interpreter start
# storms). A calibration, not a model of free CPU; BUDGET_CAP still bounds what a hung probe costs.
#
# PROBES SEE THE SAME READING (2026-10-31, the load brief's AC-2). Each probe starts with
# DHX_PROBE_LOAD_FACTOR set to f sampled at its launch, so a cell that asserts its own wall-clock
# bound can scale it by the runner's reading (tests/probes/lib/load-factor.sh / load-factor.js)
# instead of assuming a quiet host. Sampled at launch, not at the deadline: a cell's bound is fixed
# when it starts timing.
#
# A HUNG PROBE STILL DIES within BUDGET_CAP x its declared budget (3600s for a 900s tag). The
# outer coreutils `timeout` enforces that cap on its own, whatever the extension logic does.
# Design + steelmanned alternatives (defer, wait-then-scale): runner-design.md in the census dir.
BUDGET_CAP=4
# Test seams: a file read in place of /proc/loadavg, and a core count in place of `nproc`.
# Their setters are tests/probes/probe-run-probes-load-budget.sh (the load cases),
# tests/probes/probe-run-probes-convention-a.sh (an idle pin, so its timing cases never extend)
# and tests/probes/probe-run-probes-bounds.sh (an idle pin, so every deadline is the declared
# budget). RUN_PROBES_KILL_GRACE, the hard-kill grace, is a seam too; see its own block below.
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
    ln = c / 2; if (ln < 1) ln = 1
    f = L / ln; if (f < 1) f = 1; if (f > cap) f = cap
    printf "%.2f %s %s %.2f\n", L, l1, rq, f }'
}

# Read a probe's declared budget. A MALFORMED tag is a hard failure, never a fallback:
# a `SUITE_TIMEOUT: banana` silently reading as 30 is the shape where someone's intended
# 300 quietly does not apply, which is indistinguishable from not having written it.
# probe_budget <file> [default] lives in scripts/lib/probe-budget.sh (2026-12-12), shared with the
# fixture audit so a declaration means the same to both. A copy of this runner in a sandbox tree
# carries the lib beside it; without it the runner stops here rather than read every budget as 30.
# shellcheck source=lib/probe-budget.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/probe-budget.sh" \
  || { echo "run-probes: cannot load $(dirname "${BASH_SOURCE[0]}")/lib/probe-budget.sh" >&2; exit 2; }

# ----- Per-probe memory cap and hard kill (2026-10-22) -----
# WHAT. Every probe runs in its own transient scope, built by dhx/dhx-cgroup-cap.sh's
# dhx_cgroup_prefix_tokens and named dhx-cap-probe-<stem>-<pid>-<rand>.scope: MemoryMax 4G by
# default, `SUITE_MEMORY_MAX: <N>M|<N>G` in the header to change it (at most 12G), and
# MemorySwapMax=0, which is load-bearing (MemoryMax alone is advisory on a swap-enabled host;
# lib header). A probe still running KILL_GRACE seconds after its SIGTERM is SIGKILLed with
# every process in its scope (`systemctl --user kill --signal=SIGKILL -- <unit>.scope`), a
# setsid'd descendant in another process group included.
#
# WHY. On 2026-10-21 one per-commit probe put ~9.5 GiB of node workers into the shared Claude
# memory group (31,227 MiB against a 30,720 MiB soft limit), and one worker survived its
# SIGTERM: `timeout` signals only its own process group, and nothing came after the TERM. Any
# heavy or TERM-ignoring probe could do the same inside any session's `git commit`.
#
# MEASURED (2026-10-22, systemd 255.4, bash 5.2.21, kernel 6.18, cgroup v2):
#   - `systemctl --user kill --signal=SIGKILL -- <unit>.scope` killed a TERM-ignoring parent
#     AND a setsid'd TERM-ignoring child in a different process group. Spell `.scope`: a bare
#     name is mangled to `.service` (the lib header documents the same trap for journalctl).
#   - `timeout -k` SIGKILLs only its own process group (timeout's pgid is its own pid), so it
#     cannot reach a setsid'd descendant; it is the uncapped backstop, not the kill.
#   - Launch overhead is about 10 ms per probe (10 scoped `bash -c true` in 0.10 s, 0.009 s bare).
#   - An OOM kill's exit status is not evidence (HP-045): with the lib's default OOMPolicy=stop,
#     systemd SIGTERMs the survivors, and a probe whose child was the victim can exit 0. So
#     the verdict comes from the scope's own memory.events, read IN the scope by the wrapper
#     below after the probe exits. A wrapper that forked there (`$( )`, cut, tr) was itself
#     SIGKILLed 4 of 4 and wrote nothing; a builtin-only wrapper with no TERM handler was
#     SIGTERMed by systemd and wrote nothing; builtin-only WITH a no-op TERM handler wrote
#     its report 4 of 4 (`oom_kill=1 oom_group_kill=0`, memory.peak at the cap).
#
# PLACEMENT. The scopes land in app.slice like every other dhx-cap scope, under the
# 2026-10-06 F3 ruling (docs/decisions.md, "`dhx-pytest-cgroup-cap.sh` rewrites to a self-scope
# PREFIX", bullet "Slice: `app.slice`, unchanged"). app.slice sits outside the claude.slice
# fleet cap; .planning/backlog/2026-10-06-pytest-cap-scopes-sit-outside-the-claude-slice-fleet-cap.md
# owns that question and its eventual ruling governs these scopes too. The runner adds no
# systemd-run property of its own, so a future `Slice=` change in the lib reaches probe scopes
# without an edit here.
#
# HP-051. The prefix is taken through `$( )`, never `mapfile < <( )`, so a refusal from the
# lib is a visible nonzero status rather than an empty prefix that runs the probe uncapped.
#
# REJECTED. `/usr/bin/time -v` reports one child's peak, not the tree's. `timeout -k` alone
# reaches only its own process group. A per-probe `journalctl` UNIT_RESULT lookup is
# asynchronous and costs a journal read per probe. Adding `OOMPolicy=continue` to the lib is
# unneeded given the TERM-handler wrapper, and would change the gate's and the interceptor's
# scopes too. `RuntimeMaxSec` would add a second clock racing the load-aware extension below.
#
# RESIDUALS. A probe that itself starts a transient unit moves that work into a unit of its
# own, outside this cap and outside the scope kill: a declared exception since 2026-11-11, made
# visible by the NESTED_SCOPE lint ("Nested transient units" below). A SIGKILLed probe cannot clean its
# scratch root (.planning/backlog/2026-10-15-probe-shell-oracle-leaks-its-scratch-root-when-the-runner-ti.md
# AC2). An interrupted runner (INT/TERM/HUP) relies on `timeout -k`, which reaches the probe's
# process group but not a setsid'd straggler. The uncapped path (no lib, no manager) has the
# same reach and says so in its one [WARN] line.
MEMORY_DEFAULT=4G
MEMORY_CEILING_MIB=12288
MEMORY_REPORT_PCT=50   # undeclared probes report their peak only at or above this; declared ones ALWAYS
KILL_GRACE=10
# Test seam, set only by tests/probes/probe-run-probes-bounds.sh: the grace in seconds, 1-60.
case "${RUN_PROBES_KILL_GRACE:-}" in
  [0-9]|[0-9][0-9])
    _kg=$(( 10#$RUN_PROBES_KILL_GRACE ))
    [ "$_kg" -ge 1 ] && [ "$_kg" -le 60 ] && KILL_GRACE=$_kg ;;
esac
# timeout's own -k lands 2 s after the watchdog's kill, so the runner's kill (which reaches the
# whole scope, and reports itself) always acts first; -k is the backstop for an interrupted
# runner and for timeout's own cap expiry.
KILL_K=$(( KILL_GRACE + 2 ))

# Read a probe's declared memory cap, mirroring probe_budget: a malformed or over-ceiling tag is
# a hard failure, never a fallback. Accepted: [1-9][0-9]{0,4}M or [1-9][0-9]?G, at most 12288
# MiB. The bounded-digit grammar makes overflow impossible, and it is a strict subset of the
# lib's dhx_cgroup_mem_token_valid. The default and the ceiling are runner policy (the lib keeps
# policy with its callers), and the rule is the same on a capped and an uncapped host, so a tag
# never means one thing here and another there.
probe_memory_max() {
  local file="$1" raw mib
  raw=$(grep -m1 -oE '^(# |// )SUITE_MEMORY_MAX: *[^ ]*' "$file" 2>/dev/null | sed -E 's|^(# \|// )SUITE_MEMORY_MAX: *||')
  if [ -z "$raw" ]; then echo "$MEMORY_DEFAULT"; return 0; fi
  if [[ "$raw" =~ ^[1-9][0-9]{0,4}M$ ]]; then mib=${raw%M}
  elif [[ "$raw" =~ ^[1-9][0-9]?G$ ]]; then mib=$(( ${raw%G} * 1024 ))
  else echo "MALFORMED:$raw"; return 1; fi
  if [ "$mib" -gt "$MEMORY_CEILING_MIB" ]; then echo "MALFORMED:$raw"; return 1; fi
  echo "$raw"
}

# MiB value of an accepted cap token.
mem_mib() { case "$1" in *G) echo $(( ${1%G} * 1024 )) ;; *M) echo "${1%M}" ;; esac; }

# ----- Nested transient units: a declared exception, enforced by a header lint (2026-11-11) -----
# Any process that can reach the user bus can ask the user manager to start a unit anywhere in
# the user's tree, and a nested `systemd-run --scope` ignores the caller's cgroup: a scope has no
# child units. So work a probe deliberately moves into its own transient unit is outside this
# runner's memory cap and its scope kill, on the validation worker too (its jail is
# `bwrap --dev-bind / /`, the bus included). Operator ruling 2026-11-11, at the probe-runner-bounds
# close: that is a stated exception, like the no-manager host, and the runner makes every such
# escape visible. A probe that starts one must carry `NESTED_SCOPE: <why, and the cap it applies>`
# in its header (`# ` or `// `), else it is a [FAIL] and never runs; an empty tag is a [FAIL] too.
# What counts as starting one (lexical): in a .sh probe, a command-position `systemd-run` (any
# path), `dhx-cgroup-selfscope[.sh]` run directly or through bash/sh/source/., a call to
# `dhx_cgroup_prefix_tokens`, or busctl/gdbus/dbus-send with StartTransientUnit in the same
# command; comments, quoted strings holding a space, heredoc bodies, `command -v`, `for … in`
# lists and function definitions (PATH stubs) do not count, and `$( )` / backticks inside
# double quotes do. In a .js probe, one of those names as the first argument of
# spawn/exec/execFile/fork (sync or not), matched line by line: a call split across lines
# (`spawnSync(` then the name on the next line) is not seen, and a string holding call-shaped
# text is refused like a call (tag the probe or reword the string). Both found by close-review
# round 2. A grep prefilter keeps the awk pass off every probe that never names them. RESIDUALS
# (stated with the ruling): a call built at run time (a name in a variable, an eval, an array
# expansion of a prefix) and an indirect one (the probe runs a script or hook that starts the
# unit — dhx-pytest-cgroup-cap.sh, the nul-zero-fill harness) are invisible to a per-file lint.
NESTED_SCOPE_RX='systemd-run|StartTransientUnit|dhx-cgroup-selfscope|dhx_cgroup_prefix_tokens'
NESTED_SCOPE_JS_RX="(spawn|spawnSync|exec|execSync|execFile|execFileSync|fork)[[:space:]]*\\([[:space:]]*['\"\`]([^'\"\`]*/)?(systemd-run|dhx-cgroup-selfscope(\\.sh)?)([^A-Za-z0-9_.-]|\$)"
NESTED_SCOPE_AWK=$(cat <<'AWK'
# nested-scope lint: prints "LINE<TAB>text" for the first command-position launch of a transient unit.
function emitq(   b) { b = qbuf; qbuf = ""; if (b ~ /[ \t\n]/) out = out " Q "; else out = out b }
function analyze(text, ln,   t, segs, n, i) {
  t = text
  gsub(/function[ \t]+[A-Za-z0-9_.:-]+/, " FNDEF ", t)
  gsub(/[A-Za-z0-9_.:-]+[ \t]*\([ \t]*\)/, " FNDEF ", t)
  gsub(/&&|\|\||[;&|(){}`]/, "\n", t)
  n = split(t, segs, "\n")
  for (i = 1; i <= n; i++) if (seg_hit(segs[i])) { print ln "\t" text; found = 1; exit 0 }
}
function base(w) { sub(/.*\//, "", w); return w }
function seg_hit(s,   w, n, i, b, nb) {
  n = split(s, w, /[ \t]+/)
  i = 1; if (w[i] == "") i++
  while (i <= n) {
    if (w[i] ~ /^(!|if|then|do|else|elif|while|until|time|exec|nohup|setsid|sudo|nice)$/) { i++; continue }
    if (w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/) { i++; continue }
    if (w[i] == "env") { i++; while (i <= n && (w[i] ~ /^-/ || w[i] ~ /^[A-Za-z_][A-Za-z0-9_]*=/)) { if (w[i] ~ /^-[uCS]$/) i++; i++ } continue }
    if (w[i] == "timeout") { i++; while (i <= n && w[i] ~ /^-/) { if (w[i] ~ /^-[ks]$/) i++; i++ } i++; continue }
    if (w[i] == "command") { if (w[i+1] ~ /^-[vV]/) return 0; i++; if (w[i] == "-p") i++; continue }
    break
  }
  if (i > n) return 0
  b = base(w[i]); nb = base(w[i+1])
  if (b == "systemd-run" || b ~ /^dhx-cgroup-selfscope(\.sh)?$/ || b == "dhx_cgroup_prefix_tokens") return 1
  if (b ~ /^(bash|sh|source|\.)$/ && nb ~ /^dhx-cgroup-selfscope(\.sh)?$/) return 1
  if (b ~ /^(busctl|gdbus|dbus-send)$/ && s ~ /StartTransientUnit/) return 1
  return 0
}
BEGIN { sp = 1; st[1] = "U"; dep[1] = 0; out = ""; qbuf = ""; hd = ""; startln = 1 }
{
  line = $0
  if (hd != "") { l = line; if (hdtab) sub(/^\t+/, "", l); if (l == hd) hd = ""; next }
  if (out == "" && st[sp] == "U" && sp == 1) startln = NR
  L = length(line); prev = ""
  for (k = 1; k <= L; k++) {
    c = substr(line, k, 1); ctx = st[sp]
    if (ctx == "S") { if (c == "'") { sp--; if (st[sp] == "D") qbuf = qbuf "x"; else emitq() } else qbuf = qbuf c; prev = c; continue }
    if (ctx == "D") {
      if (c == "\\") { qbuf = qbuf substr(line, k, 2); k++; prev = ""; continue }
      if (c == "\"") { sp--; emitq(); prev = c; continue }
      if (c == "$" && substr(line, k+1, 1) == "(" && substr(line, k+2, 1) != "(") { qbuf = qbuf "x"; out = out " ; "; sp++; st[sp] = "U"; dep[sp] = 0; bt[sp] = 0; k++; prev = ""; continue }
      if (c == "`") { qbuf = qbuf "x"; out = out " ; "; sp++; st[sp] = "U"; dep[sp] = 0; bt[sp] = 1; prev = ""; continue }
      qbuf = qbuf c; prev = c; continue
    }
    # U context
    if (c == "\\") { if (k == L) { prev = " "; continue } out = out "_"; k++; prev = "_"; continue }
    if (c == "#" && (prev == "" || prev ~ /[ \t;&|()]/)) break
    if (c == "'") { sp++; st[sp] = "S"; if (st[sp-1] != "D") qbuf = ""; prev = c; continue }
    if (c == "\"") { sp++; st[sp] = "D"; qbuf = ""; prev = c; continue }
    if (sp > 1 && bt[sp] == 0 && c == "(") dep[sp]++
    if (sp > 1 && bt[sp] == 0 && c == ")") { if (dep[sp] == 0) { sp--; out = out " ; "; prev = c; continue } dep[sp]-- }
    if (sp > 1 && bt[sp] == 1 && c == "`") { sp--; out = out " ; "; prev = c; continue }
    if (c == "<" && substr(line, k, 2) == "<<" && substr(line, k, 3) != "<<<") {
      r = substr(line, k+2); hdtab = (r ~ /^-/); sub(/^-/, "", r); sub(/^[ \t]*/, "", r)
      if (match(r, /^['"]?[A-Za-z_][A-Za-z0-9_]*/)) { hd = substr(r, RSTART, RLENGTH); gsub(/['"]/, "", hd) }
    }
    out = out c; prev = c
  }
  if (sp == 1) { analyze(out, startln); out = "" } else out = out "\n"
}
END { exit found ? 0 : 1 }
AWK
)
# nested_scope_check PROBE — status 0 when the probe declares NESTED_SCOPE or starts no transient
# unit of its own; else status 1 with the [FAIL] reason on stdout. A lint that cannot run fails
# closed: an unread probe is not a clean one.
nested_scope_check() {
  local file="$1" tag hit rc
  tag=$(grep -m1 -E '^(# |// )NESTED_SCOPE:' "$file" 2>/dev/null)
  if [ -n "$tag" ]; then
    tag=${tag#*NESTED_SCOPE:}; tag=${tag//[[:space:]]/}
    [ -n "$tag" ] && return 0
    echo "empty NESTED_SCOPE tag; it must say why the probe starts its own transient unit and the cap it applies"
    return 1
  fi
  grep -qE "$NESTED_SCOPE_RX" "$file" 2>/dev/null || return 0
  case "$file" in
    *.sh)
      hit=$(awk "$NESTED_SCOPE_AWK" "$file" 2>&1); rc=$?
      [ "$rc" -eq 1 ] && return 0
      if [ "$rc" -ne 0 ]; then echo "the nested-transient-unit lint could not read it (awk exit $rc)"; return 1; fi
      hit="${hit%%$'\t'*}:${hit#*$'\t'}" ;;
    *.js)
      hit=$(grep -nE "$NESTED_SCOPE_JS_RX" "$file" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*(//|\*)' | head -1)
      [ -z "$hit" ] && return 0 ;;
    *) return 0 ;;
  esac
  hit=$(printf '%s' "$hit" | tr -s ' \t\n' ' ')
  echo "starts its own transient unit without a NESTED_SCOPE tag (line ${hit%%:*}: ${hit#*:}" | cut -c1-200 | sed 's/ *$/)/'
  return 1
}

: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-11-13-presteer-run-probes-adj-raise-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

# The in-scope wrapper, a constant run as
#   bash -c "$SCOPE_WRAP" run-probes-scope <start-marker> <report> <interp> <probe>
# Positional arguments only, nothing interpolated. It (1) sets a no-op TERM handler, so it
# survives the SIGTERM systemd sends the scope's survivors after an OOM kill (handlers reset on
# exec, so the probe keeps the default TERM); (2) points its own stderr at /dev/null, keeping
# the original on a bash-allocated fd (10 or above, so no fd the probe inherits is touched)
# for the probe, so bash's Killed/Terminated notices never reach output;
# (3) writes its cgroup path to the start marker; (4) runs the probe, its stderr on that saved
# fd and the fd itself closed in the probe; (5) with bash builtins
# ONLY reads memory.events and memory.peak and writes one report line (measured: a fork after
# an OOM kill got the wrapper itself SIGKILLed); (6) exits with the probe's status.
# The probe inherits the wrapper's oom_score_adj unchanged: the runner adds no bias of its own
# (operator ruling 2026-11-13, docs/decisions.md). Inherited adjustments, a probe's own setter and
# earlyoom's --prefer/--avoid still apply; only the runner-added bias is gone. The runner used to
# raise each probe 500 (2026-10-22), then 100 (2026-10-31) above the wrapper, so that a SECOND OOM
# kill in the same scope took the probe's tree, never the wrapper. Every probe descendant inherited
# that raise, and earlyoom and the kernel's global OOM killer rank the whole host by the same score:
# +100 is 100 per mille of RAM+swap, about 4.7 GiB of RSS-equivalent on this host, so a 3 MiB probe
# shell outranked every unraised process under that size. Probe trees were the host's first victims
# at +500 on 2026-10-28 (322 SIGTERMs while a 7.7 GiB process ran on, reports/2026-10-28-tier-mass-sigterm/)
# and again at +100 on 2026-11-11 (cross-repo docs/research/2026-11-13-oom-score-adj-setter.md).
# The record behind the raise: measured 2026-10-22 at load ~20, 64M scope, a multi-threaded node
# child's OOM kill was followed by a second kill every time (oom_kill=2; node's worker threads
# allocate on after the victim is reaped); with equal scores that second kill took the wrapper in 5
# of 6 runs, so no report; with the probe raised 500, 6 of 6 reports were written; a single-threaded
# allocator (python, `node --single-threaded`) drew one kill, 8 of 8. On 2026-10-31 (kernel 6.18) the
# second-kill pattern did not reproduce: raise 0 kept the report 12 of 12 runs.
# Accepted cost: if a second in-scope kill does take the wrapper, no report is written, so the probe
# counts [FAIL] "… its scope wrote no memory report" (the -z "$_rep" verdict arm), never a pass;
# probe-run-probes-bounds.sh's OOM-text cells can red; and scripts/tier-run.sh classifies it a
# blocking oom, with no retry. To tell it apart: the kernel's memcg OOM line for that kill names the
# probe's dhx-cap-probe-<name> scope and task=bash (the wrapper; a .sh probe's own shell is also
# bash, so pair it with that FAIL line). cross-repo's harvester keeps those lines in
# ~/.local/state/wsl-stack/oom-kills.log. Probe: probe-run-probes-bounds.sh cell (i).
SCOPE_WRAP='trap ":" TERM
exec {efd}>&2 2>/dev/null
cg=""
read -r cg < /proc/self/cgroup
cg=${cg#0::}
printf "%s\n" "$cg" > "$1"
"$3" "$4" 2>&"$efd" {efd}>&-
rc=$?
ok="" og="" pk="" k="" v=""
if [ -n "$cg" ]; then
  while read -r k v; do
    case $k in oom_kill) ok=$v ;; oom_group_kill) og=$v ;; esac
  done < "/sys/fs/cgroup$cg/memory.events"
  read -r pk < "/sys/fs/cgroup$cg/memory.peak"
fi
if [ -n "$ok" ]; then
  printf "oom_kill=%s oom_group_kill=%s peak=%s\n" "$ok" "${og:-0}" "${pk:-unknown}" > "$2"
else
  printf "unreadable\n" > "$2"
fi
exit "$rc"'

# 0 iff this probe's scope still lists a process. Zombies are not listed.
scope_has_procs() {
  local -a _sp=()
  [ -n "$_cg" ] || read -r _cg 2>/dev/null < "$SCOPE_DIR/start" || return 1
  [ -n "$_cg" ] || return 1
  mapfile -t _sp 2>/dev/null < "/sys/fs/cgroup$_cg/cgroup.procs" || return 1
  [ "${#_sp[@]}" -gt 0 ]
}

# Poll up to N tenths of a second for the scope to empty; 0 iff it is still occupied after.
scope_still_occupied() {
  local n="$1"
  while scope_has_procs; do
    [ "$n" -gt 0 ] || return 0
    sleep 0.1; n=$(( n - 1 ))
  done
  return 1
}

# run_probe MODE — launch $p under its deadline watchdog, capped (in this probe's scope, from
# SCOPE_TOKS) or uncapped. Sets RC, _t0, _eff, _ext, _fired (the watchdog sent its kill) and
# _killed (scope | pgrp | empty: whether a SIGKILL was needed after the grace).
run_probe() {
  local mode="$1" interp
  case "$p" in *.js) interp=node ;; *) interp=bash ;; esac
  _cg="" _fired=0 _killed=""
  [ "$mode" = capped ] && rm -f "$SCOPE_DIR/start" "$SCOPE_DIR/report"
  _t0=$(date +%s)
  # The probe runs as a job under the hard cap; the loop below is its deadline watchdog.
  # `<&0` keeps the runner's stdin (an async job's default is /dev/null). A watchdog kill is
  # SIGALRM to `timeout`, which it treats as its own expiry: SIGTERM to the probe's process
  # group, then rc 124 if the probe exits. A probe still running KILL_GRACE later is SIGKILLed
  # (its scope, or uncapped its process group), and timeout then exits 137. So a timeout is
  # rc 124, or rc 137 once the watchdog fired; one that fired at a probe which had already
  # exited 0 stays a pass.
  # AC-2: the probe's own timing cells scale by the reading the runner uses (see the load block).
  read -r _ _ _ DHX_PROBE_LOAD_FACTOR <<< "$(load_sample)"
  export DHX_PROBE_LOAD_FACTOR
  if [ "$mode" = capped ]; then
    timeout -k "$KILL_K" "$(( BUDGET * BUDGET_CAP ))" "${SCOPE_TOKS[@]}" \
      bash -c "$SCOPE_WRAP" run-probes-scope "$SCOPE_DIR/start" "$SCOPE_DIR/report" "$interp" "$p" <&0 &
  else
    timeout -k "$KILL_K" "$(( BUDGET * BUDGET_CAP ))" "$interp" "$p" <&0 &
  fi
  _ppid=$! _spid="" _eff=$BUDGET _ext="" _hmpid=""
  if [ "$mode" = capped ] && [ -n "$HM_DIR" ]; then
    HM_N=$((HM_N + 1))
    hm_sample "$_ppid" "$HM_DIR/pids.$HM_N" & _hmpid=$!
  fi
  trap 'kill -ALRM "$_ppid" 2>/dev/null; [ -n "$_spid" ] && kill "$_spid" 2>/dev/null; scope_dir_cleanup; exit 130' INT
  trap 'kill -ALRM "$_ppid" 2>/dev/null; [ -n "$_spid" ] && kill "$_spid" 2>/dev/null; scope_dir_cleanup; exit 143' TERM HUP
  while :; do
    _left=$(( _t0 + _eff - $(date +%s) ))
    if [ "$_left" -gt 0 ]; then
      sleep "$_left" & _spid=$!
      _who=""
      wait -n -p _who "$_ppid" "$_spid" 2>/dev/null; RC=$?
      if [ "$_who" != "$_spid" ]; then
        kill "$_spid" 2>/dev/null; wait "$_spid" 2>/dev/null
        # _who empty = wait itself failed; collect the probe's own status.
        [ "$_who" = "$_ppid" ] || { wait "$_ppid" 2>/dev/null; RC=$?; }
        break
      fi
      _spid=""
      # The deadline sleep won, but a `wait -n` can miss a job that was already reaped when it
      # was entered (see the EXIT-trap note above). A probe that is gone is collected, never
      # signalled or extended.
      kill -0 "$_ppid" 2>/dev/null || { wait "$_ppid" 2>/dev/null; RC=$?; break; }
    fi
    # Still running at its effective deadline: extend while the box is oversubscribed.
    read -r _L _l1 _rq _f <<< "$(load_sample)"
    _new=$(awk -v d="$BUDGET" -v f="$_f" 'BEGIN { e = d * f; printf "%d\n", (e == int(e)) ? e : int(e) + 1 }')
    if [ "$_new" -gt "$_eff" ]; then
      _eff=$_new
      _ext="f=${_f} from load1 ${_l1}, running ${_rq}, ${LOAD_CORES} cores (line $(( LOAD_CORES > 1 ? LOAD_CORES / 2 : 1 )))"
      continue
    fi
    kill -ALRM "$_ppid" 2>/dev/null
    _fired=1
    hard_kill "$mode"
    break
  done
  if [ -n "$_hmpid" ]; then
    kill "$_hmpid" 2>/dev/null; wait "$_hmpid" 2>/dev/null
    printf '%s %s %s %s %s\n' "$(basename "$p")" "$_t0" "$(date +%s)" "$RC" "$HM_N" >> "$HM_DIR/windows"
  fi
  trap - INT TERM HUP
}

# hard_kill MODE — after the watchdog's SIGTERM: give the probe KILL_GRACE seconds, then
# SIGKILL whatever is left. Capped, that is every process in the scope (a setsid'd straggler
# left after the main process exited included); uncapped, timeout's process group.
hard_kill() {
  local mode="$1" still=1 n
  # Polled, not `sleep & wait -n`: right after the SIGTERM a TERM-honouring probe exits within
  # milliseconds, and a `wait -n` entered after that missed it once in a load-budget run and sat
  # out the whole grace. `kill -0` fails once bash has reaped the job; `wait` below collects it.
  n=$(( KILL_GRACE * 10 ))
  while [ "$n" -gt 0 ] && kill -0 "$_ppid" 2>/dev/null; do
    sleep 0.1; n=$(( n - 1 ))
  done
  kill -0 "$_ppid" 2>/dev/null || still=0
  if [ "$mode" = capped ]; then
    # Still running: kill the whole scope. The main process exited inside the grace: the
    # scope's other processes (a setsid'd child, say) get the rest of it, then the same kill.
    if [ "$still" -eq 1 ] || scope_still_occupied "$n"; then
      systemctl --user kill --signal=SIGKILL -- "$SCOPE_UNIT.scope" >/dev/null 2>&1 && _killed=scope
    fi
  fi
  if [ "$still" -eq 1 ]; then
    kill -KILL -- -"$_ppid" 2>/dev/null && [ -z "$_killed" ] && _killed=pgrp
  fi
  wait "$_ppid" 2>/dev/null; RC=$?
  return 0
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

# D-5: an uncapped run says so once, and that alone never changes the exit status.
if [ "$CAPPED" -ne 1 ]; then
  echo "[WARN] run-probes: $CAP_CAUSE — every probe runs WITHOUT a memory cap this run; a timed-out probe is SIGKILLed with its process group only (a setsid'd descendant is not reached)"
fi
# On a host that CAN cap, a probe the runner cannot put in its scope is a FAIL and never runs.
# Operator ruling 2026-10-22, at the brief's close: the uncapped re-run this replaced put that
# probe in the caller's own slice with no bound, which is the 2026-10-21 incident's shape, behind
# one [WARN] line in commit-gate output nobody reads. The cost accepted with it: a rare
# systemd-run start hiccup now fails a commit instead of passing it unbounded. A host that
# cannot cap at all (no manager, no lib) stays the stated exception above: uncapped, ONE [WARN].
# scope_prefix PROBE — build this probe's capped-scope prefix into SCOPE_TOKS / SCOPE_UNIT; status 1
# when the lib refuses or returns a malformed prefix. Each call mints a fresh --unit (the lib's
# <label>-<pid>-<rand>), so a relaunch never reuses the unit name of a launch that failed.
scope_prefix() {
  local stem toks tk
  SCOPE_TOKS=() SCOPE_UNIT=""
  stem=$(basename "$1"); stem=${stem%.*}
  # `$( )`, not `mapfile < <( )`: a refusal must be a visible status (HP-051).
  if toks=$(dhx_cgroup_prefix_tokens "$MEM" "" "probe-${stem#probe-}") && [ -n "$toks" ]; then
    mapfile -t SCOPE_TOKS <<< "$toks"
    for tk in "${SCOPE_TOKS[@]}"; do
      case "$tk" in --unit=*) SCOPE_UNIT=${tk#--unit=} ;; esac
    done
  fi
  [ "${#SCOPE_TOKS[@]}" -ge 2 ] && [ "${SCOPE_TOKS[0]}" = systemd-run ] \
    && [ "${SCOPE_TOKS[${#SCOPE_TOKS[@]}-1]}" = -- ] && [ -n "$SCOPE_UNIT" ]
}
# Seconds between a capped launch whose scope never started and its one relaunch.
RELAUNCH_PAUSE=2
cap_refused() {
  echo "[FAIL] $(basename "$1") — $2; refusing to run it uncapped on a host that can cap."
  echo "       Uncapped, it would run in the caller's own slice with no memory bound."
  FAIL=$((FAIL+1))
  FAILED_NAMES+=("$(basename "$1")")
  echo "---"
}
# Probes whose scope still held processes after they exited (SIGKILLed; verdict unchanged),
# and probes whose scope had no readable memory.events (no OOM verdict was possible).
LEFTOVER_NAMES=()
NOACCT_NAMES=()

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
  if ! BUDGET=$(probe_budget "$p" "$BUDGET_DEFAULT"); then
    echo "[FAIL] $(basename "$p") — malformed SUITE_TIMEOUT tag (${BUDGET#MALFORMED:}); expected an integer 1-900 seconds."
    echo "       Refusing to run it under the default budget: a silently-ignored tag is"
    echo "       indistinguishable from never having written one."
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
    echo "---"
    continue
  fi
  if ! MEM=$(probe_memory_max "$p"); then
    echo "[FAIL] $(basename "$p") — malformed SUITE_MEMORY_MAX tag (${MEM#MALFORMED:}); expected <N>M or <N>G, at most 12G."
    echo "       Refusing to run it under the default cap: a silently-ignored tag is"
    echo "       indistinguishable from never having written one."
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
    echo "---"
    continue
  fi
  if ! _ns=$(nested_scope_check "$p"); then
    echo "[FAIL] $(basename "$p") — $_ns"
    echo "       Work it moves into its own transient unit runs outside this runner's memory cap and"
    echo "       timeout kill. Declare it in the header: NESTED_SCOPE: <why, and the cap it applies>."
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
    echo "---"
    continue
  fi
  _mode=uncapped
  if [ "$CAPPED" -eq 1 ]; then
    if scope_prefix "$p"; then
      _mode=capped
    else
      cap_refused "$p" "the memory-capped scope prefix was refused or malformed"
      continue
    fi
  fi
  run_probe "$_mode"
  # Fail-closed launch: rc 1 from systemd-run means the workload never ran (lib header). A capped
  # run that finished without the wrapper's start marker never started. It is relaunched ONCE, capped,
  # in a new scope (fresh --unit) after RELAUNCH_PAUSE, and a second miss is a FAIL; it is never
  # re-run uncapped (cap_refused above has the why). Operator ruling 2026-11-08, option (d) of
  # .planning/backlog/2026-11-01-validation-worker-classes-a-probe-scope-that-never-started-as-an-assertion-red.md:
  # the worker's scope-start reds were a transient user-bus fault (6 of 202 attempts, a different
  # probe each time, every other probe in the run starting), and a probe that never ran a line
  # loses nothing by a second launch. It replaces the 2026-10-22 ruling's accepted cost that one
  # start hiccup fails the run; F2's failure kinds are unchanged.
  if [ "$_mode" = capped ] && [ "$_fired" -eq 0 ] && [ ! -s "$SCOPE_DIR/start" ]; then
    _rc1=$RC
    echo "[RELAUNCH] $(basename "$p") — its memory-capped scope did not start (exit $_rc1); relaunching it once, capped, in a new scope."
    sleep "$RELAUNCH_PAUSE"
    if ! scope_prefix "$p"; then
      cap_refused "$p" "its memory-capped scope did not start (exit $_rc1), and the prefix for its relaunch was refused or malformed"
      continue
    fi
    run_probe capped
    if [ "$_fired" -eq 0 ] && [ ! -s "$SCOPE_DIR/start" ]; then
      cap_refused "$p" "its memory-capped scope did not start (exit $_rc1), nor on its one relaunch (exit $RC)"
      continue
    fi
  fi
  _elapsed=$(( $(date +%s) - _t0 ))
  _timed=0
  if [ "$RC" -eq 124 ] || { [ "$_fired" -eq 1 ] && [ "$RC" -eq 137 ]; }; then _timed=1; fi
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
  # ----- Memory: the scope's own report decides an OOM, never the exit status (HP-045) -----
  _rep="" _ook=0 _oog=0 _peak="" _pmib=""
  if [ "$_mode" = capped ]; then
    [ -f "$SCOPE_DIR/report" ] && read -r _rep 2>/dev/null < "$SCOPE_DIR/report"
    if [[ "$_rep" =~ ^oom_kill=([0-9]+)\ oom_group_kill=([0-9]+)\ peak=([0-9]+|unknown)$ ]]; then
      _ook=${BASH_REMATCH[1]} _oog=${BASH_REMATCH[2]} _peak=${BASH_REMATCH[3]}
      [ "$_peak" = unknown ] && _peak=""
    fi
    if [ -n "$_peak" ]; then
      _capmib=$(mem_mib "$MEM")
      _pmib=$(( _peak / 1048576 ))
      _mpct=$(( _peak * 100 / (_capmib * 1048576) ))
      # The memory analogue of [BUDGET]: a granted cap must not buy silence.
      if [ "$MEM" != "$MEMORY_DEFAULT" ] || [ "$_mpct" -ge "$MEMORY_REPORT_PCT" ]; then
        echo "[MEMORY] $(basename "$p") — peak ${_pmib} MiB of ${MEM} (${_mpct}%)"
      fi
    fi
    # Leftovers after a normal exit: the runner owns the probe's lifetime, so a process its
    # gate run leaves behind is SIGKILLed (verdict unchanged; named in one line after the loop).
    if [ "$_timed" -eq 0 ] && scope_still_occupied 10; then
      systemctl --user kill --signal=SIGKILL -- "$SCOPE_UNIT.scope" >/dev/null 2>&1
      LEFTOVER_NAMES+=("$(basename "$p")")
    fi
  fi
  _killed_line=""
  if [ "$_killed" = scope ]; then
    _killed_line="[KILLED] $(basename "$p") — still running ${KILL_GRACE}s after SIGTERM; SIGKILLed every process in its scope ${SCOPE_UNIT}.scope"
  elif [ "$_killed" = pgrp ] && [ "$_mode" = capped ]; then
    _killed_line="[KILLED] $(basename "$p") — still running ${KILL_GRACE}s after SIGTERM; SIGKILLed its process group only: the kill of its scope ${SCOPE_UNIT}.scope failed, so a setsid'd descendant may survive"
  elif [ "$_killed" = pgrp ]; then
    _killed_line="[KILLED] $(basename "$p") — still running ${KILL_GRACE}s after SIGTERM; SIGKILLed its process group (no scope this run: a setsid'd descendant is not reached)"
  fi
  if [ "$_ook" -gt 0 ] || [ "$_oog" -gt 0 ]; then
    echo "[FAIL] $(basename "$p") — OOM-killed under its ${MEM} memory cap (oom_kill=${_ook}, oom_group_kill=${_oog}, peak ${_pmib:-?} MiB); exited $RC — counted FAIL (HP-045: an OOM kill can surface as any exit status, 0 included)"
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
  elif [ "$_mode" = capped ] && [ -z "$_rep" ] && [ "$_timed" -eq 0 ]; then
    echo "[FAIL] $(basename "$p") — exited $RC but its scope wrote no memory report; an OOM kill cannot be ruled out (HP-045) — counted FAIL"
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
  elif [ "$_timed" -eq 1 ] && [ -n "$_ext" ]; then
    [ "$_rep" = unreadable ] && NOACCT_NAMES+=("$(basename "$p")")
    echo "[TIMED OUT] $(basename "$p") — exceeded ${_eff}s effective (${BUDGET}s declared, load-extended: ${_ext}; cap ${BUDGET_CAP}x)"
    TIMEOUT=$((TIMEOUT+1))
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
  elif [ "$_timed" -eq 1 ]; then
    echo "[TIMED OUT] $(basename "$p") — exceeded ${BUDGET}s (per-probe SUITE_TIMEOUT budget; default ${BUDGET_DEFAULT}s)"
    TIMEOUT=$((TIMEOUT+1))
    FAIL=$((FAIL+1))
    FAILED_NAMES+=("$(basename "$p")")
  elif [ "$RC" -eq 0 ]; then
    [ "$_rep" = unreadable ] && NOACCT_NAMES+=("$(basename "$p")")
    PASS=$((PASS+1))
  else
    [ "$_rep" = unreadable ] && NOACCT_NAMES+=("$(basename "$p")")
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
  [ -n "$_killed_line" ] && echo "$_killed_line"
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
    scope_dir_cleanup
    exit 2
  fi
fi
if [ "${#LEFTOVER_NAMES[@]}" -gt 0 ]; then
  echo "[WARN] run-probes: ${#LEFTOVER_NAMES[@]} probe(s) left processes running in their scope after exiting (SIGKILLed): ${LEFTOVER_NAMES[*]}"
fi
if [ "${#NOACCT_NAMES[@]}" -gt 0 ]; then
  echo "[WARN] run-probes: ${#NOACCT_NAMES[@]} probe(s) ran in a scope whose memory.events was unreadable, so no OOM verdict was possible: ${NOACCT_NAMES[*]}"
fi
[ -n "$HM_DIR" ] && [ -s "$HM_DIR/windows" ] && hm_report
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

# ----- 2026-08-20: --stamp — record that the live tier RAN against these inputs -----
# Written on PASS *and* on FAIL, deliberately. The stamp answers "was the live tier
# executed against the currently-installed gsd-core and Claude Code?", NOT "did it pass".
# Gating the write on success would deadlock the repo exactly as the pre-tier gate did: a
# slow live red (statemd mirror re-derivation) would leave the stamp stale forever, so the
# freshness check in verify-hook-patterns.sh check #8c would block every commit until
# the multi-hour fix landed — reinstating the blast radius this split exists to remove.
# Instead the stamp records the failures by name, 8b blocks only commits that stage a
# failing probe's declared LIVE_SUBJECT, and everything else flows. Since 2026-10-30 the
# write is atomic and locked, keyed on the inputs captured at the run's start, and keeps out
# of `failing` any probe that passed under the gate after this run began
# (scripts/lib/live-tier-record.sh header).
if [ "$STAMP" -eq 1 ]; then
  if bash "$STAMP_LIB" write --key "$STAMP_KEY" --started "$STAMP_STARTED" --passed "$PASS" -- "${FAILED_NAMES[@]}"; then
    _sk_gsd=$(sed -E 's/.*"gsd_version":"([^"]*)".*/\1/' <<<"$STAMP_KEY")
    _sk_cc=$(sed -E 's/.*"cc_active":"([^"]*)".*/\1/' <<<"$STAMP_KEY")
    echo "Live-tier stamp written: gsd-core $_sk_gsd, Claude Code $_sk_cc (+ installed set), $PASS passed, ${#FAILED_NAMES[@]} failing → the primary checkout's tests/probes/.results/live-tier/status.json"
  else
    echo "run-probes: the live-tier stamp was NOT written — the next probe-touching commit still asks for this run" >&2
    FAIL=$((FAIL + 1))
  fi
fi

scope_dir_cleanup
[ "$FAIL" -eq 0 ]
