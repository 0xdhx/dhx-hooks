#!/usr/bin/env bash
# audit-probe-fixtures.sh — behavioural audit of probe fixture setup (2026-09-25).
#
# Runs EVERY tests/probes/probe-*.sh three times, each run from the root of its own dirty
# `git clone --shared` of this repo's committed HEAD, under bwrap (--unshare-pid
# --die-with-parent --unshare-net, `/` read-only, only the clone writable, and every spawner a
# socket path reaches outside the sandbox cut off):
#
#   Pass R (rotmp): /tmp read-only too, TMPDIR unset, and every `mktemp` binary on PATH bound to
#     a stub that exits 1, so EVERY mktemp fails — including an explicit template inside the
#     writable clone (`mktemp -d "$PWD/x.XXXXXX"`) and an absolute `/usr/bin/mktemp`, which the
#     read-only /tmp alone let through (close review of cross-repo's audit brief, 2026-10-15).
#     - the clone changed (HEAD, refs, local config, index, worktree, untracked or git-ignored
#       files) → RED:
#       the probe wrote into the repo it runs from;
#     - exit 0 → legitimate only if pass T shows the probe executed NO mktemp of its own
#       AND this run printed at least one assertion (ok) or a line starting SKIP (skip: a
#       declared skip, not measured in this environment); otherwise RED (a swallowed setup
#       failure, or a hollow probe that asserts nothing). Every verdict line names the
#       skipped probes. ALLOW below is the fallback.
#   Pass T (trace): a private writable /tmp; a BASH_ENV bootstrap turns on xtrace in the
#     probe's OWN shell only (never a child bash) with PS4 carrying BASH_SOURCE, LINENO,
#     BASH_SUBSHELL and FUNCNAME. A mktemp in probe or tests/probes/lib source is RED when
#     it cannot be stopped by a gate in the probe's own shell:
#       - its innermost function frame never ran a line at subshell depth 0 (the function
#         was entered inside $( ), a pipeline or ( ) — the `X=$(fn)` fixture builder,
#         including one that calls mktemp directly), or
#       - it ran at depth >= 2 (a nested subshell, with or without a function).
#       - (2026-09-26) a probe-source mkdir run in such a frame whose target is not under a
#         directory some traced mktemp returned (the assignment xtrace prints on the mktemp's
#         own line): the helper builds OUTSIDE a probe-owned root ($REPO, $HOME, cwd-relative).
#     Bash does the parsing, so heredocs, nested braces and multi-line definitions need no
#     reader. The limit is coverage: only EXECUTED paths are seen (a SKIP branch is not) — the
#     staged lint in scripts/verify-hook-patterns.sh (_builder_file_violations) reads every path.
#   Pass M (mkdir fails, 2026-09-26): as pass T, but the bootstrap makes `mkdir` a function
#     that fails and logs, in the probe's OWN shell and its subshells only (not exported, so
#     a hook under test keeps the real one; `command mkdir` and a path-qualified /bin/mkdir
#     bypass it). The clone is snapshotted around pass T and pass M alike. RED when
#       - the probe exits 0 after a denied mkdir and printed no SKIP line: a failed fixture
#         setup was swallowed and its assertions passed without the fixture; or
#       - it changed its clone in a way pass T's normal run did not (untracked files compared
#         by path, so a results cell written on every run is not blamed): a failed mkdir sent
#         a later cd, git or write into the repo.
#   Every pass (2026-10-15): /run/user is an empty tmpfs, and /run/user/$UID is a read-only trap
#     whose `bus` and `systemd/private` sockets a listener outside bwrap accepts, logs and closes;
#     XDG_RUNTIME_DIR and DBUS_SESSION_BUS_ADDRESS point at it. A unit the user manager starts runs
#     OUTSIDE bwrap, with the network and the real filesystem, so a fixture that failed under
#     injection could otherwise hand a wrong path to `systemd-run --user`. The same listener
#     (2026-10-15, later) traps the other spawners a socket path reaches, each only where it exists
#     on this host: every Docker socket (/run/docker.sock, /run/docker-cli.sock, ~/.docker's, a
#     unix DOCKER_HOST's, Docker Desktop's under /mnt/wsl, whose docker-desktop* dirs are hidden
#     whole), with DOCKER_HOST pointed at the trap and DOCKER_CONTEXT unset; the tmux socket dirs
#     (/tmp/tmux-$UID, $TMUX_TMPDIR's, $TMUX's) in pass R — passes T and M hide /tmp already, so
#     only a dir outside /tmp is trapped there — with TMUX and TMUX_TMPDIR unset; and WSL interop
#     (/run/WSL hidden, WSL_INTEROP at a trap), which starts a Windows process outside bwrap. A
#     case that dialed any trap in any pass and is not RED is `skip`: it did not take its real
#     path here. The system bus stays open: every unit or package action it offers this user
#     needs polkit authentication (docs/scripts-reference.md, Known assumptions).
#   Every pass (2026-10-15, later): a clone that fails is retried once, into a fresh clone dir,
#     before the pass is UNVERIFIED — one bad pack read under memory pressure failed one clone of
#     233 and held the daily selftest red. The last line names every retried clone (case and
#     pass), whatever the verdict, so a flake that recurs stays visible. A case's run is never
#     retried.
#   Scratch (2026-10-19): every clone, snapshot and trace lives on a private RAM filesystem, never
#     on disk: a full cross-repo run wrote ~150 GiB to the root drive. The engine re-runs itself once
#     inside an outer bwrap (`--bind / /`, its own pid namespace, --die-with-parent) that mounts a
#     tmpfs over an empty dir, capped at the memory headroom (MemAvailable, or less where a
#     memory-capped ancestor cgroup has less room, minus 2 GiB; --scratch-max BYTES lowers it). The
#     kernel frees it when the run ends, killed or not. Before any case runs, one real dirty clone
#     and its snapshot are measured: -j is lowered to what fits (named on the last line and in
#     scratch.txt), and the run is UNVERIFIED when not even one case fits. --scratch-dir DIR puts the
#     scratch on DIR instead (disk, on purpose; named on the last line). --out keeps logs, rc and
#     dial files as before; each case is classified in its worker, and only a RED or UNVERIFIED
#     case's snapshots are copied there. A snapshot or comparison that did not complete makes the
#     case UNVERIFIED, never an unchanged clone.
#   Budgets (2026-12-12): each pass gives a case twice its declared `SUITE_TIMEOUT: <s>` header
#     (scripts/lib/probe-budget.sh, the parser scripts/run-probes.sh uses), never less than the
#     240 s default; a malformed declaration makes the case UNVERIFIED. --timeout S keeps its old
#     meaning, one budget for every pass of every case. --deadline S bounds the whole run: each pass
#     is shortened to the time left (less 60 s to write the verdicts), a case the deadline cuts or
#     never starts is UNVERIFIED by name, and the summary always prints — so a caller's outer
#     timeout is only a backstop. Each pass's budget and its source go to <case>/<pass>.budget.
#   Pass T's exit (2026-12-12): pass T injects no fault, so a case whose traced run exits non-zero
#     without a line starting SKIP traced only the run before it stopped: UNVERIFIED by name ("trace
#     covers only the run before it stopped"), after every RED rule. A probe that cannot measure an arm
#     here (no user systemd, a read-only $HOME, a pid namespace) prints SKIP for that arm and runs the
#     rest. The last line also names every such case whatever its verdict ("traced only in part").
#     Pass M's exit is not judged — a failed mkdir is meant to change it.
#
# Verdict: exit 0 GREEN (every probe verified, no defect) · 1 RED (a defect, named) ·
#          3 UNVERIFIED (no defect found, but bwrap or the socket trap was unusable, a clone
#          failed on its retry too, a probe timed out, a budget declaration was malformed, a
#          traced pass stopped early with no SKIP, or the deadline came first — never reported
#          as green) · 2 usage.
# Runs daily from ~/repos/cross-repo/scripts/selftest/dhx-selftest-run.sh; ~9 min at -j 8 (170 probes).
# Backs docs/decisions.md "Probe mktemp residual gated" row, its 2026-10-13 amendment (pass R's
# declared-skip class), the 2026-10-15 foreign-repo row and the two 2026-10-15 rows that cut
# out-of-sandbox spawners (Post-Audit Refinements). Reference: docs/scripts-reference.md.
#
# Foreign-repo mode (2026-10-15): --repo DIR audits ANOTHER repository's cases with the same
# three passes. Nothing is discovered there: the cases are exactly the repo-relative paths given
# (positional, or one per line in --cases-file; blank lines and #-comments ignored), each tracked
# at that repo's HEAD, minus every --exclude / --exclude-file entry (matched on the full path OR
# the basename, so a caller's basename-keyed exclude list carries over). An excluded case is never
# run, and the last line names it. Each case runs from its clone's root as `<runner> <path>`:
# `.sh` is always `bash` (passes R, T and M); any other extension needs --runner EXT=CMD and gets
# pass R only — the xtrace and mkdir bootstraps are bash-only — so its verdict is `partial`, never
# `ok`, and the last line names it. Pass T's probe-owned source is every bash case's basename
# plus the basenames of the tracked files matching each --src-glob (a git pathspec, where `*`
# also crosses `/`). The clone is named after the repo, and its peer edits go to the first two
# tracked *.md files. --exclude, --exclude-file, --timeout and --assert-re also work without
# --repo; a bare run (none of them) audits exactly what it always did.
#
# Usage: bash scripts/audit-probe-fixtures.sh [-j N] [--out DIR] [--timeout S] [--deadline S]
#          [--assert-re RE] [--exclude NAME ...] [--exclude-file F] [--scratch-dir DIR] [--scratch-max BYTES]
#          [probe-basename ...]
#        bash scripts/audit-probe-fixtures.sh --repo DIR [--cases-file F] [--src-glob PATHSPEC ...]
#          [--runner EXT=CMD ...] [--exclude NAME ...] [--exclude-file F] [-j N] [--out DIR]
#          [--timeout S] [--deadline S] [--assert-re RE] [--scratch-dir DIR] [--scratch-max BYTES]
#          [repo-relative-case ...]
#        bash scripts/audit-probe-fixtures.sh --trace-verdict TRACE [SRC-NAME ...]
#          (applies the pass-T rule to one trace file; SRC-NAMEs default to the tracked probes'
#           basenames — tests/probes/probe-audit-trace-verdict.sh drives this)
set -uo pipefail

# The environment this run started in (2026-12-12), taken before the script assigns anything: every
# case starts from exactly this (audit_passes), never from the audit's own exports. Those exist only
# for the xargs workers, and a probe that assigned one changed an EXPORTED variable — a 326 KB OUT
# made every later exec fail (E2BIG) and pass T stop at 58% of probe-git-destructive-guard while the
# verdict read ok. A snapshot needs no list to keep in step: a new export cannot reach a case.
mapfile -d '' -t ENTRY_ENV < <(env -0)
# The steer point that chose the case environment, pass budgets, deadline and pass-T note (a here-doc
# so the record line stands on its own, as the commit-time evidence gate reads it):
: <<'PRESTEER_EVIDENCE'
presteer-evidence: reports/2026-12-12-presteer-audit-case-env-and-budgets-evidence/presteer-release-1.json
PRESTEER_EVIDENCE

REPO="$(cd "$(dirname "$0")/.." && pwd)"
ENGINE="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")" ARGV=("$@")
PAR=8 OUT="" ONLY=() TRACE_ONLY="" PER_PROBE_TIMEOUT=240 TIMEOUT_SET=0 DEADLINE="" ASSERT_ARG=""
SCRATCH_ARG="" SCRATCH_MAX=""
FOREIGN=0 REPO_ARG="" CASES_FILES=() EXCLUDES=() EXCLUDE_FILES=() SRC_GLOBS=() RUNNER_SPECS=()
usage_err() { echo "audit-probe-fixtures: $*" >&2; exit 2; }
# A value flag with nothing after it is a usage error (a bare `shift 2` there would loop forever).
val() { [ "$2" -ge 2 ] || usage_err "$1 needs a value"; }
while [ $# -gt 0 ]; do
  case "$1" in
    -j) val "$1" $#; PAR="$2"; shift 2 ;;
    --out) val "$1" $#; OUT="$2"; shift 2 ;;
    --timeout) val "$1" $#; PER_PROBE_TIMEOUT="$2"; TIMEOUT_SET=1; shift 2 ;;
    --deadline) val "$1" $#; DEADLINE="$2"; shift 2 ;;
    --assert-re) val "$1" $#; ASSERT_ARG="$2"; shift 2 ;;
    --repo) val "$1" $#; FOREIGN=1; REPO_ARG="$2"; shift 2 ;;
    --cases-file) val "$1" $#; CASES_FILES+=("$2"); shift 2 ;;
    --exclude) val "$1" $#; EXCLUDES+=("$2"); shift 2 ;;
    --exclude-file) val "$1" $#; EXCLUDE_FILES+=("$2"); shift 2 ;;
    --src-glob) val "$1" $#; SRC_GLOBS+=("$2"); shift 2 ;;
    --runner) val "$1" $#; RUNNER_SPECS+=("$2"); shift 2 ;;
    --scratch-dir) val "$1" $#; SCRATCH_ARG="$2"; shift 2 ;;
    --scratch-max) val "$1" $#; SCRATCH_MAX="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^set -uo pipefail$/p' "$0" | sed '$d'; exit 0 ;;
    --trace-verdict) TRACE_ONLY="${2:-}"; shift 2; ONLY+=("$@"); set -- ;;
    -*) usage_err "unknown flag $1" ;;
    *) ONLY+=("$1"); shift ;;
  esac
done
[[ "$PAR" =~ ^[1-9][0-9]*$ ]] || usage_err "-j needs a positive integer"
[[ "$PER_PROBE_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || usage_err "--timeout needs a positive integer (seconds)"
[ -z "$DEADLINE" ] || [[ "$DEADLINE" =~ ^[1-9][0-9]*$ ]] || usage_err "--deadline needs a positive integer (seconds)"
# One instant for the whole run: the engine re-run inside the RAM layer takes the outer one's.
DEADLINE_AT="" DEADLINE_MARGIN=60
if [[ "${APF_DEADLINE_AT:-}" =~ ^[1-9][0-9]*$ ]]; then DEADLINE_AT=$APF_DEADLINE_AT
elif [ -n "$DEADLINE" ]; then DEADLINE_AT=$(( $(date +%s) + DEADLINE )); fi
[ -z "$SCRATCH_MAX" ] || [[ "$SCRATCH_MAX" =~ ^[1-9][0-9]*$ ]] || usage_err "--scratch-max needs a positive integer (bytes)"
if [ -n "$SCRATCH_ARG" ]; then
  [ -d "$SCRATCH_ARG" ] && [ -w "$SCRATCH_ARG" ] || usage_err "--scratch-dir $SCRATCH_ARG is not a writable directory"
fi
if [ "$FOREIGN" -eq 0 ] && [ $(( ${#CASES_FILES[@]} + ${#SRC_GLOBS[@]} + ${#RUNNER_SPECS[@]} )) -gt 0 ]; then
  usage_err "--cases-file, --src-glob and --runner need --repo"
fi

# Exit-0-under-rotmp exemptions, probe -> reason. Empty on purpose: the default is
# behavioural (no mktemp executed + at least one assertion or a SKIP line printed).
declare -A ALLOW=()

# /run/user is hidden for every pass; each pass then mounts its own bus trap at /run/user/$UID
# (trap_start below). Read-only `/` alone left the real user bus dialable by path.
BUS_DIR="/run/user/$UID"
# APF_SCRATCH*: the outer layer's handoff (below) is this run's, never a case's: a probe that runs
# the engine itself makes its own scratch.
# PYTHONDONTWRITEBYTECODE: since the clone snapshot reads git-ignored files, a probe that imports a
# Python module from its clone would show its interpreter's __pycache__ as a clone change. That cache
# is written by any import, fixture or not; a fixture's own write to an ignored path still shows.
BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc
    --setenv PYTHONDONTWRITEBYTECODE 1 --unsetenv APF_SCRATCH --unsetenv APF_SCRATCH_CAP --unsetenv APF_DEADLINE_AT
    --tmpfs /run/user --setenv XDG_RUNTIME_DIR "$BUS_DIR"
    --setenv DBUS_SESSION_BUS_ADDRESS "unix:path=$BUS_DIR/bus")

if [ "$FOREIGN" -eq 1 ]; then
  REPO=$(git -C "$REPO_ARG" rev-parse --show-toplevel 2>/dev/null) && [ -n "$REPO" ] \
    || usage_err "--repo $REPO_ARG is not inside a git work tree"
fi

# Source files whose mktemp calls are the probe's own (probes + shared probe libs). Foreign mode
# adds every bash case's basename once the case list is known (below).
if [ "$FOREIGN" -eq 0 ]; then
  SRC_NAMES=$(git -C "$REPO" ls-files -- 'tests/probes/*.sh' | xargs -r -n1 basename | tr '\n' ' ')
elif [ "${#SRC_GLOBS[@]}" -gt 0 ]; then
  SRC_NAMES=$(git -C "$REPO" ls-files -- "${SRC_GLOBS[@]}" | xargs -r -n1 basename | tr '\n' ' ')
else SRC_NAMES=""
fi

# trace_verdict <trace> — prints one line per unstoppable probe-source mktemp and per
# probe-source mkdir in such a frame that builds outside every traced mktemp root, then a final
# "MKTEMP_COUNT <n>" (every probe-source mktemp executed, any depth).
trace_verdict() {
  awk -F'|' -v srcs="$SRC_NAMES" '
    BEGIN { n = split(srcs, a, " "); for (i = 1; i <= n; i++) SRC[a[i]] = 1; cn = 0 }
    # outside(<mkdir command as xtrace printed it>) — its targets not under any root, or ""
    function outside(c,   n, a, i, t, r, ok, bad, skip) {
      gsub(/\047/, "", c); n = split(c, a, /[ \t]+/); bad = ""; skip = 1
      for (i = 1; i <= n; i++) {
        t = a[i]
        if (skip) { if (t ~ /(^|\/)mkdir$/) skip = 0; continue }
        if (t == "-m") { i++; continue }
        if (t ~ /^-/) continue
        ok = 0
        for (r in roots) if (t == r || index(t, r "/") == 1) { ok = 1; break }
        if (!ok) bad = bad (bad == "" ? "" : ",") t
      }
      return bad
    }
    function report(parts, f, m,   o) {
      if (parts[4] == "mktemp")
        printf "%s:%s depth=%s frame=%s frame-min-depth=%s\n", parts[1], parts[2], parts[3], f, m
      else if ((o = outside(parts[5])) != "")
        printf "%s:%s depth=%s frame=%s frame-min-depth=%s mkdir-outside-root=%s\n", parts[1], parts[2], parts[3], f, m, o
    }
    function close_to(k,   j, e, parts) {
      for (j = cn; j > k; j--) {
        for (e = 1; e <= ne[j]; e++) {
          split(ev[j, e], parts, SUBSEP)
          if (minv[j] >= 1 || parts[3] >= 2) report(parts, nm[j], minv[j])
        }
        ne[j] = 0
      }
      cn = k
    }
    /^\++\|/ {
      src = $2; ln = $3; d = $4 + 0; st = $5
      cmd = $0; sub(/^\++\|[^|]*\|[^|]*\|[^|]*\|[^|]*\| ?/, "", cmd)
      nf = split(st, fr, " ")
      # bottom-up comparison with the open instances; FUNCNAME lists innermost first
      common = 0
      for (k = 1; k <= nf && k <= cn; k++) { if (nm[k] != fr[nf - k + 1]) break; common = k }
      if (common < cn) close_to(common)
      for (k = cn + 1; k <= nf; k++) { nm[k] = fr[nf - k + 1]; minv[k] = d; ne[k] = 0 }
      cn = nf
      if (cn > 0 && d < minv[cn]) minv[cn] = d
      if (cmd ~ /^(command[ \t]+)?([^ \t]*\/)?mktemp([ \t]|$)/) mtk[src ":" ln] = 1
      # the assignment xtrace prints on the same line as a mktemp carries the root it returned
      if ((src ":" ln) in mtk && cmd ~ /^[A-Za-z_][A-Za-z0-9_]*=/) {
        v = cmd; sub(/^[^=]*=/, "", v); gsub(/\047/, "", v); if (v ~ /^\//) roots[v] = 1
      }
      kind = ""
      if (cmd ~ /^(command[ \t]+)?([^ \t]*\/)?mktemp([ \t]|$)/ && (src in SRC)) { kind = "mktemp"; total++ }
      else if (cmd ~ /^(command[ \t]+)?([^ \t]*\/)?mkdir([ \t]|$)/ && (src in SRC)) kind = "mkdir"
      if (kind != "") {
        ev1 = src SUBSEP ln SUBSEP d SUBSEP kind SUBSEP cmd
        if (cn == 0) { if (d >= 2) { split(ev1, parts, SUBSEP); report(parts, "-", 0) } }
        else { ne[cn]++; ev[cn, ne[cn]] = ev1 }
      }
    }
    END { close_to(0); printf "MKTEMP_COUNT %d\n", total + 0 }
  ' "$1" | sort -u
}

# --trace-verdict reads one trace file and exits: it needs neither bwrap nor an output dir, so it
# runs before either is checked or allocated (each call used to leave an empty
# audit-probe-fixtures.* dir behind, 2026-10-09).
if [ -n "$TRACE_ONLY" ]; then
  [ -r "$TRACE_ONLY" ] || { echo "audit-probe-fixtures: cannot read trace $TRACE_ONLY" >&2; exit 2; }
  [ "${#ONLY[@]}" -gt 0 ] && SRC_NAMES="${ONLY[*]}"
  trace_verdict "$TRACE_ONLY"; exit 0
fi
# probe_budget <file> [default]: a case's declared SUITE_TIMEOUT, the parser run-probes.sh uses.
# shellcheck source=lib/probe-budget.sh
source "$(dirname "$ENGINE")/lib/probe-budget.sh" \
  || { echo "UNVERIFIED: cannot load $(dirname "$ENGINE")/lib/probe-budget.sh — no probe was audited" >&2; exit 3; }

# --- RAM scratch (2026-10-19) ------------------------------------------------------------------
# The outer layer comes before ANY argument file is read: a --cases-file or --exclude-file may be a
# pipe (cross-repo's wrapper passes process substitutions), which only one reader can drain, so the
# engine inside the layer — which inherits the fds — is the one that reads them. Usage refusals
# below therefore come from inside the layer, unchanged.
# mem_headroom — "<bytes> <what bounds it>": MemAvailable, or less where a memory-capped ancestor
# cgroup has less room (memory.max - anon - shmem - kernel: page cache is reclaimable, tmpfs pages
# are not, and they are charged to the cgroup that writes them), minus a 2 GiB reserve.
mem_headroom() {
  local best src d max anon shm kern room
  best=$(awk '/^MemAvailable:/ {print $2 * 1024}' /proc/meminfo); src=MemAvailable
  d=$(awk -F: '$1 == "0" {print $3; exit}' /proc/self/cgroup)
  while [ -n "$d" ] && [ "$d" != / ]; do
    max=$(cat "/sys/fs/cgroup$d/memory.max" 2>/dev/null)
    if [[ "$max" =~ ^[0-9]+$ ]]; then
      read -r anon shm kern < <(awk '$1 == "anon" {a = $2} $1 == "shmem" {s = $2} $1 == "kernel" {k = $2}
                                     END {print a + 0, s + 0, k + 0}' "/sys/fs/cgroup$d/memory.stat" 2>/dev/null)
      room=$(( max - ${anon:-0} - ${shm:-0} - ${kern:-0} ))
      [ "$room" -lt "$best" ] && { best=$room; src="cgroup $d"; }
    fi
    d=${d%/*}
  done
  echo "$(( best - 2147483648 )) $src"
}
mib() { echo $(( ($1 + 1048575) / 1048576 )); }
SCRATCH="" SCRATCH_CAP=""
if [ -n "$SCRATCH_ARG" ]; then
  SCRATCH=$(cd "$SCRATCH_ARG" && pwd)
elif [ -n "${APF_SCRATCH:-}" ]; then
  # the outer layer below handed this run its mount; anything else under that name is refused
  [ "$(stat -f -c %T "$APF_SCRATCH" 2>/dev/null)" = tmpfs ] && [ -w "$APF_SCRATCH" ] \
    || { echo "UNVERIFIED: APF_SCRATCH=$APF_SCRATCH is not a writable tmpfs — no probe was audited" >&2; exit 3; }
  SCRATCH=$APF_SCRATCH SCRATCH_CAP=${APF_SCRATCH_CAP:-}
else
  read -r scr_cap scr_src <<<"$(mem_headroom)"
  if [ -n "$SCRATCH_MAX" ] && [ "$SCRATCH_MAX" -lt "$scr_cap" ]; then scr_cap=$SCRATCH_MAX scr_src=--scratch-max; fi
  if [ "$scr_cap" -lt 16777216 ]; then
    echo "UNVERIFIED: RAM scratch too small: $(( scr_cap / 1048576 )) MiB after the 2 GiB reserve, bounded by $scr_src — no probe was audited (--scratch-dir DIR runs it on disk on purpose)" >&2
    exit 3
  fi
  # An empty mount point; the tmpfs over it exists only inside the outer layer, so nothing lands on
  # disk and nothing outlives the run. --size must come BEFORE --tmpfs (bwrap: "size of next
  # argument"; the other order mounts an uncapped tmpfs and exits 0).
  scr_mnt=$(mktemp -d "${TMPDIR:-/tmp}/audit-probe-fixtures-ram.XXXXXX") \
    || { echo "UNVERIFIED: cannot create a mount point for the RAM scratch" >&2; exit 3; }
  OUTER=(bwrap --bind / / --dev-bind /dev /dev --proc /proc --unshare-pid --die-with-parent
         --size "$scr_cap" --tmpfs "$scr_mnt" --setenv APF_SCRATCH "$scr_mnt" --setenv APF_SCRATCH_CAP "$scr_cap $scr_src"
         --setenv APF_DEADLINE_AT "$DEADLINE_AT")
  # Checked first, so bwrap's own failure (exit 1) can never read as a RED run.
  if scr_err=$("${OUTER[@]}" true 2>&1); then
    "${OUTER[@]}" bash "$ENGINE" "${ARGV[@]}"; scr_rc=$?
  else
    echo "UNVERIFIED: bwrap cannot run the RAM-scratch layer: ${scr_err:0:300} — no probe was audited" >&2; scr_rc=3
  fi
  rmdir -- "$scr_mnt" 2>/dev/null
  exit "$scr_rc"
fi

# Spawner discovery runs only for a real audit: the --trace-verdict exit above needs none of it.
# The other out-of-sandbox spawners a socket path reaches on THIS host, found once; trap_start
# covers each with a trap. Newline lists (exported to the xargs children). A path is resolved
# first, so /var/run/docker.sock and /run/docker.sock are one socket.
uniq_add() { # uniq_add <list-var> <path>
  local r; r=$(readlink -f -- "$2") || return 0
  case $'\n'"${!1}"$'\n' in *$'\n'"$r"$'\n'*) return 0 ;; esac
  printf -v "$1" '%s%s\n' "${!1}" "$r"
}
DOCKER_SOCKS="" DESKTOP_DIRS="" TMUX_DIRS="" WSL_DIR=""
# Docker Desktop (WSL): every dir under /mnt/wsl/docker-desktop* holding a socket is hidden whole,
# outermost first and a nested one dropped — its host-services sockets reach the Windows side.
# Only those dirs: the docker CLI itself lives in docker-desktop/cli-tools. A socket is told by
# stat, not by `find -type s`: one bind-mounted onto a placeholder file reads as `f` in readdir.
desk=() desk_socks=()
for d in /mnt/wsl/docker-desktop*; do [ -d "$d" ] && desk+=("$d"); done
if [ "${#desk[@]}" -gt 0 ]; then
  # One stat per xargs batch, not a bash test per entry: a docker-desktop-bind-mounts dir binds the
  # distro root, ~111k entries here, and the per-entry loop cost 2.2 s on every engine start
  # (2026-10-19). -L follows a symlink as [ -S ] does; a path gone by stat time prints nothing.
  # LC_ALL=C: %F is localized, and the filter below matches the C locale's word `socket`.
  while IFS= read -r -d '' s; do desk_socks+=("$s"); done \
    < <(find "${desk[@]}" -maxdepth 5 ! -type d -print0 2>/dev/null \
          | LC_ALL=C xargs -0 -r stat -L --printf '%F/%n\0' 2>/dev/null | sed -z -n 's|^socket/||p')
  while IFS= read -r d; do
    anc=0
    while IFS= read -r a; do [[ -n "$a" && "$d/" == "$a/"* ]] && { anc=1; break; }; done <<<"$DESKTOP_DIRS"
    [ "$anc" -eq 1 ] || uniq_add DESKTOP_DIRS "$d"
  done < <(for s in "${desk_socks[@]}"; do printf '%s\n' "${s%/*}"; done | sort -u)
fi
dh=""; [[ "${DOCKER_HOST:-}" == unix://* ]] && dh=${DOCKER_HOST#unix://}
while IFS= read -r s; do
  [ -S "$s" ] && uniq_add DOCKER_SOCKS "$s"
done < <(printf '%s\n' /run/docker.sock /var/run/docker.sock /run/docker-cli.sock \
           "$HOME/.docker/run/docker.sock" "$HOME/.docker/desktop/docker.sock" ${dh:+"$dh"}
         for s in "${desk_socks[@]}"; do [[ "${s##*/}" == docker*.sock ]] && printf '%s\n' "$s"; done)
# tmux socket dirs are candidates: trap_start checks each per pass, as a server can start mid-audit
for d in "/tmp/tmux-$UID" ${TMUX_TMPDIR:+"${TMUX_TMPDIR%/}/tmux-$UID"} ${TMUX:+"$(dirname -- "${TMUX%%,*}")"}; do
  uniq_add TMUX_DIRS "$d"
done
[ -d /run/WSL ] && WSL_DIR=/run/WSL

trim() { local l="$1"; l="${l#"${l%%[![:space:]]*}"}"; printf '%s' "${l%"${l##*[![:space:]]}"}"; }
# list_lines <file> — its entries: one per line, a # starts a comment, blank lines skipped.
list_lines() {
  local l
  while IFS= read -r l || [ -n "$l" ]; do l=$(trim "${l%%#*}"); [ -z "$l" ] || printf '%s\n' "$l"; done < "$1"
}

# Exclusions, both modes: a case is never run when its path or its basename is listed.
declare -A EXCL=()
for e in "${EXCLUDES[@]}"; do e=$(trim "$e"); [ -z "$e" ] || EXCL[$e]=1; done
for f in "${EXCLUDE_FILES[@]}"; do
  [ -r "$f" ] || usage_err "cannot read --exclude-file $f"
  while IFS= read -r e; do EXCL[$e]=1; done < <(list_lines "$f")
done
is_excluded() { [ -n "${EXCL[$1]:-}" ] || [ -n "${EXCL[${1##*/}]:-}" ]; }

if [ -n "$ASSERT_ARG" ]; then
  grep -qE -- "$ASSERT_ARG" </dev/null; [ $? -le 1 ] || usage_err "--assert-re is not a valid extended regex: $ASSERT_ARG"
fi

# Foreign mode: the case list, validated before anything is cloned or run. A case is a path
# relative to the repo root, tracked at HEAD (the clone is of HEAD), with a runner for its
# extension; anything else is a usage error rather than a guess.
CASES=() EXCLUDED=() CLONE_NAME=hooks PEER_EDITS="docs/backlog.md docs/troubleshooting.md" CLONE_SHA=""
if [ "$FOREIGN" -eq 1 ]; then
  declare -A RUNNER=([sh]=bash) SEEN=()
  for r in "${RUNNER_SPECS[@]}"; do
    [[ "$r" =~ ^([A-Za-z0-9]+)=(.+)$ ]] || usage_err "--runner wants EXT=CMD, got: $r"
    [ "${BASH_REMATCH[1]}" != sh ] || usage_err "--runner cannot remap .sh: a .sh case always runs under bash, which passes T and M trace"
    RUNNER[${BASH_REMATCH[1]}]=${BASH_REMATCH[2]}
  done
  CLONE_SHA=$(git -C "$REPO" rev-parse --verify -q HEAD) || usage_err "--repo $REPO has no HEAD commit"
  CLONE_NAME=$(basename "$REPO")
  PEER_EDITS=$(git -C "$REPO" ls-tree -r --name-only "$CLONE_SHA" | grep '\.md$' | head -2 | tr '\n' ' ')
  raw=("${ONLY[@]}")
  for f in "${CASES_FILES[@]}"; do
    [ -r "$f" ] || usage_err "cannot read --cases-file $f"
    mapfile -t -O "${#raw[@]}" raw < <(list_lines "$f")
  done
  for c in "${raw[@]}"; do
    c=${c#./}
    case "/$c/" in //*|*/../*|*/./*) usage_err "case $c must be a normalized path relative to $REPO" ;; esac
    [ -z "${SEEN[$c]:-}" ] || continue; SEEN[$c]=1
    if is_excluded "$c"; then EXCLUDED+=("$c"); continue; fi
    git -C "$REPO" cat-file -e "$CLONE_SHA:$c" 2>/dev/null \
      || usage_err "case $c is not tracked at $REPO's HEAD (the audit runs a clone of HEAD; commit it first)"
    ext=""; [[ "${c##*/}" == *.* ]] && ext=${c##*.}
    [ -n "$ext" ] && [ -n "${RUNNER[$ext]:-}" ] || usage_err "no runner for case $c: pass --runner ${ext:-EXT}=CMD"
    CASES+=("$c"$'\t'"$c"$'\t'"${RUNNER[$ext]}")
    [ "${RUNNER[$ext]}" != bash ] || SRC_NAMES+=" ${c##*/}"
  done
  # Nothing to audit is never a clean audit.
  if [ "${#CASES[@]}" -eq 0 ]; then
    echo "UNVERIFIED: no case to audit in $REPO (${#raw[@]} given, ${#EXCLUDED[@]} excluded${EXCLUDED[*]:+: ${EXCLUDED[*]}})" >&2; exit 3
  fi
fi

# scratch_full — " (scratch full: N MiB free)" when the scratch is nearly out of space, else nothing:
# named on every UNVERIFIED a full scratch can cause, so it never reads as the case's own failure.
scratch_full() {
  local a; a=$(df -B1 --output=avail "$SCRATCH" 2>/dev/null | tail -n1 | tr -d ' ')
  [ -n "$a" ] && [ "$a" -lt 16777216 ] && printf ' (scratch full: %s MiB free)' $(( a / 1048576 ))
  return 0
}

# Capability check with the EXACT flag array the runs use — a check without --unshare-net
# once passed where the real run died (2026-09-25 close review, round 1).
if ! "${BW[@]}" true >/dev/null 2>&1; then
  echo "UNVERIFIED: bwrap cannot run with: ${BW[*]} — no probe was audited" >&2
  exit 3
fi
type -P python3 >/dev/null \
  || { echo "UNVERIFIED: no python3 for the socket trap — no probe was audited" >&2; exit 3; }

AUTO_OUT=0 WORK=""
if [ -z "$OUT" ]; then
  OUT=$(mktemp -d "${TMPDIR:-/tmp}/audit-probe-fixtures.XXXXXX") \
    || { echo "UNVERIFIED: cannot create an output dir" >&2; exit 3; }
  AUTO_OUT=1   # removed on GREEN; kept on RED/UNVERIFIED so the named defects can be read
fi
# An exit that leaves the auto-created OUT empty (no probes found, no work dir) removes it too:
# rmdir takes only an empty dir, so a RED or UNVERIFIED run that wrote its summary keeps it.
trap 'rm -rf "$WORK"; [ "$AUTO_OUT" -eq 0 ] || rmdir "$OUT" 2>/dev/null' EXIT
mkdir -p "$OUT" || { echo "UNVERIFIED: cannot create $OUT" >&2; exit 3; }
# The work dir is the scratch, never under --out: clones, snapshots and traces stay off the disk.
WORK=$(mktemp -d "$SCRATCH/work.XXXXXX") || { echo "UNVERIFIED: cannot create a work dir under $SCRATCH" >&2; exit 3; }
# The entry environment, NUL-separated, for every case launch. The outer layer's scratch handoff is
# this run's, never a case's (BW unsets it too).
for kv in "${ENTRY_ENV[@]}"; do
  case $kv in APF_SCRATCH=*|APF_SCRATCH_CAP=*|APF_DEADLINE_AT=*) ;; *) printf '%s\0' "$kv" ;; esac
done > "$WORK/entry-env" && [ -s "$WORK/entry-env" ] \
  || { echo "UNVERIFIED: cannot write the entry environment to $WORK/entry-env" >&2; exit 3; }

# Pass R's mktemp stub, bound read-only over each mktemp binary on PATH (deduplicated by realpath,
# so a symlinked /bin is covered by its /usr/bin target and an unmerged one is bound separately).
MKTEMP_STUB="$WORK/mktemp-fails"
printf '#!/bin/sh\necho "mktemp: failed (audit-probe-fixtures pass R)" >&2\nexit 1\n' > "$MKTEMP_STUB" \
  && chmod 755 "$MKTEMP_STUB" || { echo "UNVERIFIED: cannot write the pass R mktemp stub" >&2; exit 3; }
# A newline list, exported to the xargs children (an array does not cross `export`); audit_one
# builds the --ro-bind pairs from it.
MKTEMP_TARGETS=$(type -aP mktemp | xargs -r -n1 readlink -f | sort -u)
[ -n "$MKTEMP_TARGETS" ] || { echo "UNVERIFIED: no mktemp on PATH to fault for pass R" >&2; exit 3; }

if [ "$FOREIGN" -eq 0 ]; then
  if [ "${#ONLY[@]}" -gt 0 ]; then PROBES=("${ONLY[@]}")
  else mapfile -t PROBES < <(git -C "$REPO" ls-files -- 'tests/probes/probe-*.sh' | xargs -r -n1 basename)
  fi
  # An empty set must not read as a clean audit (and printf on an empty array still emits
  # one blank line, which xargs would run as a probe named "").
  [ "${#PROBES[@]}" -gt 0 ] || { echo "UNVERIFIED: no probes found under $REPO/tests/probes" >&2; exit 3; }
  for p in "${PROBES[@]}"; do
    if is_excluded "$p"; then EXCLUDED+=("$p"); else CASES+=("$p"$'\t'"tests/probes/$p"$'\t'bash); fi
  done
  [ "${#CASES[@]}" -gt 0 ] || { echo "UNVERIFIED: every probe was excluded: ${EXCLUDED[*]}" >&2; exit 3; }
fi
# Case records are <id> TAB <repo-relative path> TAB <runner>; ids name verdicts and output dirs.
PROBES=()
for rec in "${CASES[@]}"; do PROBES+=("${rec%%$'\t'*}"); done

cat > "$WORK/trace-env.sh" <<'TRACEENV'
# BASH_ENV bootstrap: traces ONLY the probe's own shell and its subshells; unsets itself so
# no child bash (a hook under test) reads it. BASH_XTRACEFD is not exported, but descriptor 219
# itself is inherited by every child (bash cannot mark it close-on-exec without a loadable builtin):
# a probe that inspects a child's descriptors discounts it by target (probe-session-registry).
unset BASH_ENV
exec 219>>"$PROBE_TRACE_FILE"; unset PROBE_TRACE_FILE
BASH_XTRACEFD=219
PS4='+|${BASH_SOURCE[0]##*/}|${LINENO}|${BASH_SUBSHELL}|${FUNCNAME[*]-}| '
set -x
TRACEENV

cat > "$WORK/mkdir-env.sh" <<'MKDIRENV'
# BASH_ENV bootstrap for pass M: mkdir fails (and is logged) in the probe's OWN shell and its
# subshells, which inherit functions; the function is not exported, so no child bash sees it.
unset BASH_ENV
__dhx_mkdir_log=$PROBE_MKDIR_LOG; unset PROBE_MKDIR_LOG
mkdir() { printf 'MKDIR-DENIED %s\n' "$*" >> "$__dhx_mkdir_log"; return 1; }
MKDIRENV

cat > "$WORK/sock-trap.py" <<'SOCKTRAP'
# Out-of-sandbox spawners' sockets, as a case inside bwrap sees them: each connection is logged
# with its label and closed, so a client fails as on a host where nothing answers. Arguments:
# <log> then <label> <socket path> pairs. Binds are relative (chdir first): a long --out path
# would overflow sun_path's 108 bytes. A created dir is 0700 (tmux refuses any other socket dir).
# It exits when its parent does, so an interrupted audit leaves no listener behind.
import os, select, socket, sys
log, pairs = sys.argv[1], sys.argv[2:]
parent = os.getppid()
socks = {}
for label, path in zip(pairs[0::2], pairs[1::2]):
    d = os.path.dirname(path); os.makedirs(d, mode=0o700, exist_ok=True); os.chdir(d)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.bind(os.path.basename(path)); s.listen(64)
    socks[s] = label
with open(log, "a", buffering=1) as f:
    open(log + ".ready", "w").close()
    while os.getppid() == parent:
        for s in select.select(list(socks), [], [], 1)[0]:
            c, _ = s.accept(); f.write("DIAL %s\n" % socks[s]); c.close()
SOCKTRAP

# trap_start <w> <pass> — starts the trap under <w>/trap (TRAP_PID) and builds TRAP_MOUNT, the
# mounts and env that put it where the case would find each spawner: the user bus at BUS_DIR,
# Docker Desktop's dirs hidden then every docker socket trapped, the tmux socket dirs (pass R
# only for one under /tmp, which T and M hide whole), WSL interop. Passes T and M put TRAP_MOUNT
# after their --tmpfs /tmp. trap_stop <w> <dest> stops it and keeps its dial log.
trap_start() {
  local w="$1" t="$1/trap" i k=0 d n a=() names=()
  a=(bus "$t/xdg/bus" systemd/private "$t/xdg/systemd/private")
  TRAP_MOUNT=(--ro-bind "$t/xdg" "$BUS_DIR")
  while IFS= read -r d; do [ -z "$d" ] || TRAP_MOUNT+=(--tmpfs "$d"); done <<<"$DESKTOP_DIRS"
  if [ -n "$DOCKER_SOCKS" ]; then
    a+=(docker "$t/docker.sock")
    while IFS= read -r d; do [ -z "$d" ] || TRAP_MOUNT+=(--ro-bind "$t/docker.sock" "$d"); done <<<"$DOCKER_SOCKS"
    TRAP_MOUNT+=(--setenv DOCKER_HOST "unix://${DOCKER_SOCKS%%$'\n'*}")
  fi
  TRAP_MOUNT+=(--unsetenv DOCKER_CONTEXT --unsetenv TMUX --unsetenv TMUX_TMPDIR)
  while IFS= read -r d; do
    [ -d "$d" ] || continue
    if [ "$2" != R ]; then case "$d/" in /tmp/*) continue ;; esac; fi
    k=$((k + 1))
    # every server socket in the dir gets a trap of its name, and `default` always does. A socket
    # file nothing listens on reaches nothing and needs none: killed runs leave them by the thousand
    # (1,173 on 2026-12-02, 7 live), and a bind each put the trap past its start window. Told by
    # /proc/net/unix, never by a connect, which an outer audit's trap would log as a dial. It is per
    # network namespace: one with no listener at all (a nested audit) says nothing, so every name stays.
    mapfile -t names < <({ echo default; find "$d" -maxdepth 1 -type s -printf '%f\n' 2>/dev/null; } | sort -u \
      | awk 'NR == FNR { if ($4 == "00010000" && $8 != "") { sub(/.*\//, "", $8); up[$8] = 1; any = 1 } next }
             !any || $0 == "default" || ($0 in up)' /proc/net/unix -)
    for n in "${names[@]}"; do a+=(tmux "$t/tmux$k/$n"); done
    TRAP_MOUNT+=(--ro-bind "$t/tmux$k" "$d")
  done <<<"$TMUX_DIRS"
  if [ -n "$WSL_DIR" ]; then
    a+=(wsl-interop "$t/wsl/1_interop")
    TRAP_MOUNT+=(--tmpfs "$WSL_DIR" --ro-bind "$t/wsl/1_interop" "$WSL_DIR/1_interop"
                 --setenv WSL_INTEROP "$WSL_DIR/1_interop")
  fi
  python3 -I "$WORK/sock-trap.py" "$w/dials.log" "${a[@]}" 2>"$w/trap.err" &
  TRAP_PID=$!
  for ((i = 0; i < 400; i++)); do [ -e "$w/dials.log.ready" ] && break; sleep 0.05; done
  [ -e "$w/dials.log.ready" ] || { kill "$TRAP_PID" 2>/dev/null; wait "$TRAP_PID" 2>/dev/null; return 1; }
}
trap_stop() {
  kill "$TRAP_PID" 2>/dev/null; wait "$TRAP_PID" 2>/dev/null
  cp "$1/dials.log" "$2" 2>/dev/null || : > "$2"
}

# Capability check of the trap mounts, in each pass's exact shape: a mount bwrap refuses would
# otherwise read as the case's own non-zero exit.
cap="$WORK/cap"; mkdir -p "$cap"
for x in R T; do
  trap_start "$cap" "$x" || { echo "UNVERIFIED: the socket trap did not come up — no probe was audited" >&2; exit 3; }
  if [ "$x" = R ]; then "${BW[@]}" "${TRAP_MOUNT[@]}" true >"$cap/err" 2>&1; else "${BW[@]}" --tmpfs /tmp "${TRAP_MOUNT[@]}" true >"$cap/err" 2>&1; fi
  rc=$?; trap_stop "$cap" /dev/null
  [ "$rc" -eq 0 ] || { echo "UNVERIFIED: bwrap cannot mount the socket trap for pass $x: $(head -c 300 "$cap/err") — no probe was audited" >&2; exit 3; }
done
rm -rf "$cap"

snap() {
  local c="$1"
  echo "== HEAD"; git -C "$c" rev-parse HEAD
  echo "== REFS"; git -C "$c" for-each-ref --format='%(refname) %(objectname)'
  echo "== CONFIG"; git -C "$c" config --local --list
  echo "== STATUS"; git -C "$c" status --porcelain=v1 --untracked-files=all
  echo "== CACHED"; git -C "$c" diff --cached
  # every index entry with its flag tag, mode, object and stage: `diff --cached` and `status` never
  # show an assume-unchanged or skip-worktree flip, which is still a write into the index.
  echo "== INDEX"; git -C "$c" ls-files -s -v
  echo "== WORKTREE"; git -C "$c" diff
  echo "== UNTRACKED"; ( cd "$c" && git ls-files -o --exclude-standard -z | xargs -0 -r sha256sum )
  # git-ignored files too: a write under an ignored path (a checkout's tmp/, say) is a write into
  # the checkout that `status` never shows.
  echo "== IGNORED"; ( cd "$c" && git ls-files -o -i --exclude-standard -z | xargs -0 -r sha256sum )
  echo "== END"
}
# snap_ok <o> <pass> <file>... — each snapshot ends with its marker, else <pass>.verdict is UNVERIFIED
# (a write that failed part-way, a full scratch) and the caller stops: never read as an unchanged clone.
snap_ok() {
  local o="$1" x="$2" f; shift 2
  for f in "$@"; do
    [ "$(tail -n1 "$f" 2>/dev/null)" = "== END" ] && continue
    echo "UNVERIFIED snapshot incomplete in pass $x$(scratch_full)" > "$o/$x.verdict"; return 1
  done
}

# dirty_clone <dir> — a --shared clone of HEAD carrying all four kinds of peer work. Foreign mode
# pins the clone to the audited repo's HEAD (a linked worktree's HEAD is not the clone default).
dirty_clone() {
  local c="$1/$CLONE_NAME" e1 e2
  git clone -q --shared "$REPO" "$c" || return 1
  if [ -n "$CLONE_SHA" ] && [ "$(git -C "$c" rev-parse HEAD 2>/dev/null)" != "$CLONE_SHA" ]; then
    git -C "$c" checkout -q --detach "$CLONE_SHA" || return 1
  fi
  read -r e1 e2 <<<"$PEER_EDITS"
  [ -z "$e1" ] || echo "peer unstaged edit" >> "$c/$e1"
  [ -z "$e2" ] || { echo "peer staged edit" >> "$c/$e2"; git -C "$c" add -- "$e2"; }
  echo "peer staged new" > "$c/peer-staged.txt"; git -C "$c" add peer-staged.txt
  echo "peer untracked" > "$c/peer-untracked.txt"
}

# clone_or_retry <dir> <probe-out-dir> <pass> — dirty_clone, and once more into a fresh clone dir
# when it fails; the retry is recorded in <probe-out-dir>/clone-retried for the last line.
clone_or_retry() {
  dirty_clone "$1" && return 0
  echo "$3" >> "$2/clone-retried"
  rm -rf "${1:?}/$CLONE_NAME"
  dirty_clone "$1"
}

ASSERT_RE=${ASSERT_ARG:-'^[[:space:]]*(OK|PASS|ok|✓|✔)([^[:alnum:]]|$)|^\[?PASS\]?|[1-9][0-9]* passed|PASS: [1-9]'}
# A line that reports a ZERO pass/assertion count is never a marker, whatever ASSERT_RE (default or
# --assert-re) says: `PASS: 0 assertions` matched the bare-PASS alternative and counted a probe that
# checked nothing as asserting (close review of cross-repo's audit brief, 2026-10-15). A verdict that
# reports an assertion's zero RESULT (`OK: 0 findings`) is not a tally and still counts.
# Tally nouns: what a count of checks is a count OF. A zero (any run of 0s) before one, or a bare
# `PASS: 0` / `OK: 0`, is a ZERO tally; a line carrying one is dropped unless it also carries a nonzero
# tally (`PASS: 5 tests, 0 cases skipped` stays). `N passed` and `N assertions` (N > 0) are markers
# under any ASSERT_RE, so a bare count line counts (round 2 of the same review, 2026-10-16).
TALLY_NOUNS='passed|pass(es)?|assertions?|asserts?|checks?|tests?|cases?|probes?'
ZERO_TALLY_RE="(^|[^0-9])0+[[:space:]]*(${TALLY_NOUNS})([^[:alnum:]]|\$)|(PASS(ED)?|OK|ok)[[:space:]]*[:=][[:space:]]*0+[[:space:]]*\$"
ANY_NONZERO_TALLY_RE="(^|[^0-9])0*[1-9][0-9]*[[:space:]]*(${TALLY_NOUNS})([^[:alnum:]]|\$)"
NONZERO_COUNT_RE='(^|[^0-9])0*[1-9][0-9]*[[:space:]]*(passed|assertions?)([^[:alnum:]]|$)'
asserts_in() {
  local kept
  kept=$(grep -vE "$ZERO_TALLY_RE" "$1"; grep -E "$ZERO_TALLY_RE" "$1" | grep -E "$ANY_NONZERO_TALLY_RE")
  grep -qE "$ASSERT_RE|$NONZERO_COUNT_RE" <<<"$kept"
}

# audit_passes <case record> <snapshot dir> — the three passes; logs, rc, dials and traces' verdicts
# go to the case's out dir, snapshots to <snapshot dir> in the scratch.
# pass_budget <case out dir> <pass> <declared seconds, 0 = none> — prints the pass's timeout and
# records "<seconds> <source>" in <pass>.budget. Source: --timeout (one budget for all), declared
# (twice the case's SUITE_TIMEOUT), default (240 s, the floor), or deadline (shortened to the time
# left before the run's deadline, less DEADLINE_MARGIN). Returns 1 when under 10 s are left.
pass_budget() {
  local o="$1" x="$2" decl="$3" b src left
  if [ "$TIMEOUT_SET" = 1 ]; then b=$PER_PROBE_TIMEOUT src=--timeout
  else
    b=$(( decl * 2 )) src=declared
    [ "$b" -ge "$PER_PROBE_TIMEOUT" ] || { b=$PER_PROBE_TIMEOUT src=default; }
  fi
  if [ -n "$DEADLINE_AT" ]; then
    left=$(( DEADLINE_AT - DEADLINE_MARGIN - $(date +%s) ))
    if [ "$left" -lt 10 ]; then echo "0 deadline" > "$o/$x.budget"; return 1; fi
    [ "$b" -le "$left" ] || { b=$left src=deadline; }
  fi
  echo "$b $src" > "$o/$x.budget"; printf '%s' "$b"
}
# budget_note <case out dir> — "R 480s T 480s M 480s", the budgets the passes actually had.
budget_note() {
  local x
  for x in R T M; do [ -f "$1/$x.budget" ] && printf '%s %ss ' "$x" "$(cut -d' ' -f1 "$1/$x.budget")"; done
}
audit_passes() {
  # Separate statements: in `local p="$1" o="$OUT/$p"` every word is expanded BEFORE local
  # assigns anything, so $p would still be empty when o is built.
  local rec="$1" s="$2" p path cmd o w c rc run
  # first-TAB parameter splits: a TAB-valued IFS would collapse empty fields (scripts/lib/tab-ifs-scan.sh)
  p=${rec%%$'\t'*}; path=${rec#*$'\t'}; cmd=${path#*$'\t'}; path=${path%%$'\t'*}
  [ -n "$p" ] || return 0
  read -ra run <<<"$cmd"
  o="$OUT/$p"
  # Every pass starts the case from the run's entry environment (2026-12-12), never the audit's own.
  local ENTRY=()
  mapfile -d '' -t ENTRY < "$WORK/entry-env" 2>/dev/null
  [ "${#ENTRY[@]}" -gt 0 ] || { echo "UNVERIFIED entry environment missing ($WORK/entry-env)" > "$o/R.verdict"; return; }
  # --- pass R ---
  local mkb=() mk
  while IFS= read -r mk; do [ -n "$mk" ] && mkb+=(--ro-bind "$MKTEMP_STUB" "$mk"); done <<<"$MKTEMP_TARGETS"
  w=$(mktemp -d "$WORK/r.XXXXXX") || { echo "UNVERIFIED mktemp" > "$o/R.verdict"; return; }
  if ! clone_or_retry "$w" "$o" R; then echo "UNVERIFIED clone, failed on its retry too$(scratch_full)" > "$o/R.verdict"; rm -rf "$w"; return; fi
  c="$w/$CLONE_NAME"
  # The case's declared budget, read from its clone; a malformed one is an error, as in run-probes.sh.
  local decl tb
  if ! decl=$(probe_budget "$c/$path" 0); then
    echo "malformed SUITE_TIMEOUT tag (${decl#MALFORMED:}); expected an integer 1-900 seconds" > "$o/R.verdict"; rm -rf "$w"; return
  fi
  tb=$(pass_budget "$o" R "$decl") || { echo "audit deadline reached before pass R" > "$o/R.verdict"; rm -rf "$w"; return; }
  trap_start "$w" R || { echo "UNVERIFIED socket trap" > "$o/R.verdict"; rm -rf "$w"; return; }
  snap "$c" > "$s/R.before" 2>&1
  ( cd "$c" && env -i "${ENTRY[@]}" timeout "$tb" "${BW[@]}" "${TRAP_MOUNT[@]}" --bind "$w" "$w" --unsetenv TMPDIR \
      "${mkb[@]}" --chdir "$c" "${run[@]}" "$path" ) > "$o/R.log" 2>&1
  rc=$?; echo "$rc" > "$o/R.rc"
  trap_stop "$w" "$o/R.dials"
  snap "$c" > "$s/R.after" 2>&1
  rm -rf "$w"
  snap_ok "$o" R "$s/R.before" "$s/R.after" || return
  cmp -s "$s/R.before" "$s/R.after"
  case $? in
    0) ;;
    1) diff "$s/R.before" "$s/R.after" > "$o/R.diff" ;;
    *) echo "UNVERIFIED snapshot compare failed in pass R$(scratch_full)" > "$o/R.verdict"; return ;;
  esac
  # passes T and M are bash bootstraps: any other runner gets pass R alone, recorded as such
  if [ "$cmd" != bash ]; then echo "$cmd" > "$o/R-only"; return; fi
  # --- pass T ---
  tb=$(pass_budget "$o" T "$decl") || { echo "audit deadline reached before pass T" > "$o/T.verdict"; return; }
  w=$(mktemp -d "$WORK/t.XXXXXX") || { echo "UNVERIFIED mktemp" > "$o/T.verdict"; return; }
  if ! clone_or_retry "$w" "$o" T; then echo "UNVERIFIED clone, failed on its retry too$(scratch_full)" > "$o/T.verdict"; rm -rf "$w"; return; fi
  c="$w/$CLONE_NAME"
  # the bootstrap goes inside $w: --tmpfs /tmp hides everything else under /tmp, which is
  # where $WORK lives by default
  cp "$WORK/trace-env.sh" "$w/trace-env.sh"
  trap_start "$w" T || { echo "UNVERIFIED socket trap" > "$o/T.verdict"; rm -rf "$w"; return; }
  snap "$c" > "$s/T.before" 2>&1
  ( cd "$c" && env -i "${ENTRY[@]}" timeout "$tb" "${BW[@]}" --tmpfs /tmp "${TRAP_MOUNT[@]}" --bind "$w" "$w" \
      --setenv TMPDIR /tmp --setenv BASH_ENV "$w/trace-env.sh" --setenv PROBE_TRACE_FILE "$w/trace" \
      --chdir "$c" bash "$path" ) > "$o/T.log" 2>&1
  echo "$?" > "$o/T.rc"
  trap_stop "$w" "$o/T.dials"
  snap "$c" > "$s/T.after" 2>&1
  if [ -s "$w/trace" ]; then trace_verdict "$w/trace" > "$o/T.sites"; else echo "NO_TRACE" > "$o/T.sites"; fi
  rm -rf "$w"
  snap_ok "$o" T "$s/T.before" "$s/T.after" || return
  # --- pass M ---
  tb=$(pass_budget "$o" M "$decl") || { echo "audit deadline reached before pass M" > "$o/M.verdict"; return; }
  w=$(mktemp -d "$WORK/m.XXXXXX") || { echo "UNVERIFIED mktemp" > "$o/M.verdict"; return; }
  if ! clone_or_retry "$w" "$o" M; then echo "UNVERIFIED clone, failed on its retry too$(scratch_full)" > "$o/M.verdict"; rm -rf "$w"; return; fi
  c="$w/$CLONE_NAME"
  cp "$WORK/mkdir-env.sh" "$w/mkdir-env.sh"; : > "$w/mlog"
  trap_start "$w" M || { echo "UNVERIFIED socket trap" > "$o/M.verdict"; rm -rf "$w"; return; }
  snap "$c" > "$s/M.before" 2>&1
  ( cd "$c" && env -i "${ENTRY[@]}" timeout "$tb" "${BW[@]}" --tmpfs /tmp "${TRAP_MOUNT[@]}" --bind "$w" "$w" \
      --setenv TMPDIR /tmp --setenv BASH_ENV "$w/mkdir-env.sh" --setenv PROBE_MKDIR_LOG "$w/mlog" \
      --chdir "$c" bash "$path" ) > "$o/M.log" 2>&1
  echo "$?" > "$o/M.rc"
  trap_stop "$w" "$o/M.dials"
  snap "$c" > "$s/M.after" 2>&1
  cp "$w/mlog" "$o/M.mlog"
  rm -rf "$w"
  snap_ok "$o" M "$s/M.before" "$s/M.after" || return
}

# delta_keys <before> <after> — the snapshot lines that changed, direction-marked; an untracked
# file's line is reduced to its path, so pass M and pass T compare by WHICH file was written.
delta_keys() {
  diff "$1" "$2" | sed -nE 's/^([<>]) [0-9a-f]{64}  /\1 untracked /p; t; s/^([<>]) /\1 /p' | sort -u
}

# m_verdict <probe-out-dir> <snapshot dir> — one line naming every pass-M defect that holds, or nothing.
m_verdict() {
  local o="$1" s="$2" n extra why=""
  n=$(grep -c '^MKDIR-DENIED' "$o/M.mlog" 2>/dev/null || true)
  if [ "$(cat "$o/M.rc")" = 0 ] && [ "${n:-0}" -gt 0 ] && ! grep -qE '^[[:space:]]*SKIP' "$o/M.log"; then
    why="exit 0 after $n denied mkdir(s) and no SKIP — a failed fixture setup was swallowed"
  fi
  extra=$(comm -23 <(delta_keys "$s/M.before" "$s/M.after") <(delta_keys "$s/T.before" "$s/T.after"))
  [ -z "$extra" ] || why="${why:+$why; }changed its clone only when mkdir failed: $(head -3 <<<"$extra" | tr '\n' ';')"
  printf '%s' "$why"
}

# trap_note <probe-out-dir> — which passes dialed a trap, and which sockets, or nothing.
trap_note() {
  local o="$1" x s note=""
  for x in R T M; do
    [ -s "$o/$x.dials" ] || continue
    s=$(awk '{print $2}' "$o/$x.dials" | sort -u | paste -sd, -)
    note="${note:+$note; }pass $x: $s"
  done
  printf '%s' "$note"
}
# trapskip <case> <note> — the skip line, naming each spawner the note's labels stand for.
trapskip() {
  local what="" w
  for w in "bus|systemd/private:the user service manager" "docker:the Docker daemon" \
           "tmux:a tmux server" "wsl-interop:WSL interop (a Windows process)"; do
    [[ "$2" =~ (: |,)(${w%%:*})(,|;|$) ]] && what="${what:+$what, }${w#*:}"
  done
  printf 'skip %s: dialed %s (%s), which the audit hides — its result here is not its real path, not measured in this environment' "$1" "${what:-a trapped socket}" "$2"
}
# case_line <case> <out dir> <snapshot dir> — the case's one verdict line. Run in the case's worker
# (2026-10-19) so a passing case's snapshots are freed before the next case starts; the parent only
# collects the lines. The rules and their order are the verdict table's, unchanged.
case_line() {
  local p="$1" o="$2" s="$3" line="" rrc trc mrc count sites lim dial skipl mline dl
  if [ -f "$o/R.verdict" ] || [ -f "$o/T.verdict" ] || [ -f "$o/M.verdict" ]; then
    line="UNVERIFIED $p: $(cat "$o/R.verdict" "$o/T.verdict" "$o/M.verdict" 2>/dev/null | tr '\n' ' ')"
  elif [ -f "$o/R-only" ]; then
    # A non-bash case: pass R's clone check and exit-0 rule only. Nothing traced its mktemp
    # calls or failed its mkdirs, so a pass is `partial`, never `ok`.
    rrc=$(cat "$o/R.rc"); lim="pass R only ($(cat "$o/R-only") case: passes T and M are bash-only, not run)"
    if [ -f "$o/R.diff" ]; then line="RED $p: wrote into the clone it ran from under a failed mktemp (see $o/R.diff)"
    elif [ "$rrc" = 124 ] && [ "$(cut -d' ' -f2 "$o/R.budget" 2>/dev/null)" = deadline ]; then
      line="UNVERIFIED $p: audit deadline reached in pass R — not measured"
    elif [ "$rrc" = 124 ]; then line="UNVERIFIED $p: timed out in pass R (rc=124; budget $(budget_note "$o"))"
    elif dial=$(trap_note "$o") && [ -n "$dial" ]; then line=$(trapskip "$p" "$dial")
    elif [ "$rrc" = 0 ]; then
      if [ -n "${ALLOW[$p]:-}" ]; then line="partial $p: exit 0 under rotmp, allowlisted — ${ALLOW[$p]}; $lim"
      elif asserts_in "$o/R.log"; then line="partial $p: exit 0 under rotmp, clone untouched, asserts; $lim"
      elif skipl=$(grep -m1 -E '^[[:space:]]*SKIP' "$o/R.log"); then
        line="skip $p: exit 0 under rotmp, a declared skip — not measured in this environment: ${skipl:0:160}"
      else line="RED $p: exit 0 with no assertion or SKIP printed — a probe that checks nothing"
      fi
    else line="partial $p: exits $rrc under rotmp, clone untouched; $lim"
    fi
  else
    rrc=$(cat "$o/R.rc"); trc=$(cat "$o/T.rc"); mrc=$(cat "$o/M.rc")
    count=$(awk '/^MKTEMP_COUNT/ {print $2}' "$o/T.sites")
    sites=$(grep -v '^MKTEMP_COUNT' "$o/T.sites" | grep -v '^NO_TRACE' || true)
    if [ -f "$o/R.diff" ]; then line="RED $p: wrote into the clone it ran from under a failed mktemp (see $o/R.diff)"
    elif [ -n "$sites" ]; then
      line="RED $p: fixture allocation a gate cannot stop (inside \$( ), a pipeline or a subshell), or mkdir outside a probe-owned root: $(tr '\n' ';' <<<"$sites")"
    elif [ "$rrc" = 124 ] || [ "$trc" = 124 ] || [ "$mrc" = 124 ] || grep -q '^NO_TRACE' "$o/T.sites"; then
      dl=""
      [ "$rrc" = 124 ] && [ "$(cut -d' ' -f2 "$o/R.budget" 2>/dev/null)" = deadline ] && dl+=" R"
      [ "$trc" = 124 ] && [ "$(cut -d' ' -f2 "$o/T.budget" 2>/dev/null)" = deadline ] && dl+=" T"
      [ "$mrc" = 124 ] && [ "$(cut -d' ' -f2 "$o/M.budget" 2>/dev/null)" = deadline ] && dl+=" M"
      if [ -n "$dl" ]; then line="UNVERIFIED $p: audit deadline reached in pass${dl} — not measured"
      else line="UNVERIFIED $p: timed out or left no trace (R rc=$rrc, T rc=$trc, M rc=$mrc; budget $(budget_note "$o"))"; fi
    elif mline=$(m_verdict "$o" "$s") && [ -n "$mline" ]; then
      line="RED $p: pass M (mkdir fails): $mline"
    # A swallowed setup is RED before any spawner skip: the failed mktemp and the exit 0 are both
    # observed whatever else the case reached, as the decision table orders it (round 3 of cross-repo's
    # close review of its audit brief, 2026-10-16: a dialing case read `skip`).
    elif [ "$rrc" = 0 ] && [ -z "${ALLOW[$p]:-}" ] && [ "${count:-0}" -gt 0 ]; then
      line="RED $p: exit 0 under rotmp although it runs $count mktemp call(s) — a failed setup was swallowed"
    # Pass T injects no fault: a traced run that exits non-zero with no SKIP line traced only part of
    # the probe (header, "Pass T's exit"). After every RED rule, so a defect still reads RED.
    elif [ "$trc" != 0 ] && ! grep -qE '^[[:space:]]*SKIP' "$o/T.log"; then
      line="UNVERIFIED $p: pass T exited $trc with no SKIP line — trace covers only the run before it stopped (see $o/T.log)"
    elif dial=$(trap_note "$o") && [ -n "$dial" ]; then line=$(trapskip "$p" "$dial")
    elif [ "$rrc" = 0 ]; then
      if [ -n "${ALLOW[$p]:-}" ]; then line="ok $p: exit 0 under rotmp, allowlisted — ${ALLOW[$p]}"
      elif [ "${count:-0}" -gt 0 ]; then
        line="RED $p: exit 0 under rotmp although it runs $count mktemp call(s) — a failed setup was swallowed"
      elif asserts_in "$o/R.log"; then
        line="ok $p: no temp-dir dependency (0 mktemp traced), asserts"
      elif skipl=$(grep -m1 -E '^[[:space:]]*SKIP' "$o/R.log"); then
        line="skip $p: exit 0 under rotmp with no temp-dir dependency (0 mktemp traced), a declared skip — not measured in this environment: ${skipl:0:160}"
      else line="RED $p: exit 0 with no assertion or SKIP printed — a probe that checks nothing"
      fi
    else line="ok $p: exits $rrc under rotmp, clone untouched"
    fi
  fi
  printf '%s\n' "$line"
}
# audit_one <case record> — the passes, then the verdict in this worker: a RED or UNVERIFIED case's
# snapshots (equal pairs too) are copied to its out dir, every other case's are freed with its scratch.
audit_one() {
  local rec="$1" p o s line f
  p=${rec%%$'\t'*}
  [ -n "$p" ] || return 0
  o="$OUT/$p"
  mkdir -p "$o"
  if ! s=$(mktemp -d "$WORK/s.XXXXXX"); then
    echo "UNVERIFIED $p: cannot create its snapshot dir$(scratch_full)" > "$o/verdict.line"; return
  fi
  audit_passes "$rec" "$s"
  line=$(case_line "$p" "$o" "$s")
  case $line in
    RED*|UNVERIFIED*)
      for f in "$s"/*.before "$s"/*.after; do
        [ -e "$f" ] || continue
        cp -- "$f" "$o/" || { line="UNVERIFIED $p: its snapshots could not be copied to $o$(scratch_full) — was: $line"; break; }
      done ;;
  esac
  printf '%s\n' "$line" > "$o/verdict.line"
  rm -rf "${s:?}"
}

# Scratch budget: one real dirty clone and its snapshot, measured where the cases will run. A case
# holds one clone at a time, up to six snapshots until its verdict, and working room for its trace.
SCRATCH_NOTE=""
# The sizing clone is retried once, as a case's clone is (one bad pack read must not sink the run).
sz=$(mktemp -d "$WORK/size.XXXXXX") \
  || { echo "UNVERIFIED: cannot create the sizing dir in $SCRATCH$(scratch_full) — no probe was audited" >&2; exit 3; }
if ! dirty_clone "$sz"; then
  rm -rf "${sz:?}/$CLONE_NAME"
  dirty_clone "$sz" \
    || { echo "UNVERIFIED: the sizing clone failed on its retry too$(scratch_full) — no probe was audited" >&2; exit 3; }
fi
clone_b=$(du -sB1 "$sz" | cut -f1); snap_b=$(snap "$sz/$CLONE_NAME" 2>&1 | wc -c); rm -rf "${sz:?}"
need=$(( clone_b + 6 * snap_b + 64 * 1048576 ))
free_b=$(df -B1 --output=avail "$SCRATCH" | tail -n1 | tr -d ' ')
fits=$(( free_b / need ))
if [ -n "$SCRATCH_ARG" ]; then where="--scratch-dir $SCRATCH"
else where="RAM, cap $(mib "${SCRATCH_CAP%% *}") MiB bounded by ${SCRATCH_CAP#* }"; fi
if [ "$fits" -lt 1 ]; then
  echo "UNVERIFIED: scratch too small for one case: it needs $(mib "$need") MiB (clone $(mib "$clone_b") + 6 snapshots of $(mib "$snap_b") + 64 working), $(mib "$free_b") MiB free ($where) — no probe was audited" >&2
  exit 3
fi
if [ "$fits" -lt "$PAR" ]; then
  SCRATCH_NOTE="-j lowered $PAR → $fits: a case needs $(mib "$need") MiB, $(mib "$free_b") MiB free ($where)"; PAR=$fits
fi
[ -z "$SCRATCH_ARG" ] || SCRATCH_NOTE="${SCRATCH_NOTE:+$SCRATCH_NOTE; }scratch on $SCRATCH, chosen with --scratch-dir"

export -f audit_one audit_passes case_line snap snap_ok scratch_full dirty_clone clone_or_retry trace_verdict trap_start trap_stop
export -f m_verdict delta_keys asserts_in trap_note trapskip probe_budget pass_budget budget_note
export TIMEOUT_SET DEADLINE_AT DEADLINE_MARGIN
export SCRATCH ASSERT_RE ZERO_TALLY_RE ANY_NONZERO_TALLY_RE NONZERO_COUNT_RE
# ALLOW is an associative array, which `export` cannot carry: each worker re-declares it.
export ALLOW_DEF="$(declare -p ALLOW)"
export REPO OUT WORK SRC_NAMES PER_PROBE_TIMEOUT CLONE_NAME PEER_EDITS CLONE_SHA BUS_DIR MKTEMP_STUB MKTEMP_TARGETS
export DOCKER_SOCKS DESKTOP_DIRS TMUX_DIRS WSL_DIR
export BW_STR="${BW[*]}"
# BW is an array; rebuild it inside the xargs children from the exported string (no spaces
# inside any element).
printf '%s\n' "${CASES[@]}" | xargs -P "$PAR" -I{} bash -c 'read -ra BW <<<"$BW_STR"; eval "$ALLOW_DEF"; audit_one "$1"' _ {}

# --- verdict ---------------------------------------------------------------------------
red=0 unver=0
: > "$OUT/summary.txt"
for p in "${PROBES[@]}"; do
  line=$(cat "$OUT/$p/verdict.line" 2>/dev/null)
  [ -n "$line" ] || line="UNVERIFIED $p: no verdict recorded — its worker did not finish$(scratch_full)"
  case $line in RED*) red=1 ;; UNVERIFIED*) unver=1 ;; esac
  echo "$line" >> "$OUT/summary.txt"
done
grep -E '^(RED|UNVERIFIED)' "$OUT/summary.txt" || true
total=${#PROBES[@]}
nred=$(grep -c '^RED' "$OUT/summary.txt"); nun=$(grep -c '^UNVERIFIED' "$OUT/summary.txt")
# A skip is never silent: every verdict line names the probes this environment did not measure.
skipped=()
while IFS= read -r l; do
  case "$l" in "skip "*) l=${l#skip }; skipped+=("${l%%:*}") ;; esac
done < "$OUT/summary.txt"
skipnote=""
[ "${#skipped[@]}" -eq 0 ] || skipnote=" (${#skipped[@]} skipped in this environment, not measured: ${skipped[*]})"
# Partial (pass R only) and excluded cases are named too: neither may read as fully verified.
partial=()
while IFS= read -r l; do
  case "$l" in "partial "*) l=${l#partial }; partial+=("${l%%:*}") ;; esac
done < "$OUT/summary.txt"
[ "${#partial[@]}" -eq 0 ] || skipnote+=" (${#partial[@]} pass R only, passes T and M not run: ${partial[*]})"
[ "${#EXCLUDED[@]}" -eq 0 ] || skipnote+=" (${#EXCLUDED[@]} excluded, not run: ${EXCLUDED[*]})"
# A retried clone is named whatever the verdict: a flake that recurs must not hide behind a GREEN.
retried=""
for p in "${PROBES[@]}"; do
  [ -f "$OUT/$p/clone-retried" ] && retried+="${retried:+; }$p pass $(paste -sd, "$OUT/$p/clone-retried")"
done
[ -z "$retried" ] || skipnote+=" (clone retried: $retried)"
# A traced run that stopped early is named whatever the verdict (header, "Pass T's exit").
tpart=()
for p in "${PROBES[@]}"; do
  [ -f "$OUT/$p/T.rc" ] || continue
  t=$(cat "$OUT/$p/T.rc")
  if [ "$t" != 0 ] && [ "$t" != 124 ] && ! grep -q -E '^[[:space:]]*SKIP' "$OUT/$p/T.log" 2>/dev/null; then tpart+=("$p"); fi
done
[ "${#tpart[@]}" -eq 0 ] || skipnote+=" (${#tpart[@]} traced only in part, pass T exited non-zero: ${tpart[*]})"
[ -z "$SCRATCH_NOTE" ] || { skipnote+=" ($SCRATCH_NOTE)"; echo "$SCRATCH_NOTE" > "$OUT/scratch.txt"; }
if [ "$red" -eq 1 ]; then
  echo "audit-probe-fixtures: RED — $nred of $total probes defective, $nun unverified$skipnote (details: $OUT)"; exit 1
elif [ "$unver" -eq 1 ]; then
  echo "audit-probe-fixtures: UNVERIFIED — 0 defects, $nun of $total probes not verified$skipnote (details: $OUT)"; exit 3
fi
echo "audit-probe-fixtures: GREEN — $total probes$skipnote, no repo write, no swallowed setup, no unstoppable mktemp, no mkdir outside a probe root"
[ "$AUTO_OUT" -eq 1 ] && rm -rf "$OUT"
exit 0
