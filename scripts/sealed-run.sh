#!/usr/bin/env bash
# scripts/sealed-run.sh — run a command against EXACTLY a candidate's bytes, at the real repo path.
#
# The commit-tier design round (reports/2026-10-22-commit-tier-design-round/README.md) found that a copy of
# this repo at any other path false-passes: 22 probes name /home/dhx/repos/hooks/... by absolute path, so a
# clone elsewhere tests the PRIMARY's hooks, not its own (round #1: a plant read 17/0 in a clone, 4/13 when
# mounted over the real path). This runner is the same-path jail that round settled on:
#
#   - a private mount namespace (bwrap) with a fresh repo mounted over the primary's path;
#   - git objects from a READ-ONLY bind of the primary's object store, reached as an alternate at a path
#     inside the jail, so nothing depends on alternates that hiding the primary would break (round #8), and
#     an object a command writes lands in the throwaway repo, never the primary;
#   - HEAD = the base OLD, the index and worktree = the candidate tree (`read-tree -u --reset`). So
#     `git diff --cached HEAD` is the candidate's staged set, exactly as at commit time, and a hook the
#     candidate adds reads PEND, not MISS, in scripts/verify-hooks.sh (round #4). The staged set is also
#     written to a file and exported as DHX_SEALED_STAGED;
#   - .planning/, reports/, docs/prompts/ and docs/research/ left out of the worktree by sparse checkout
#     (still in the index, so `git status` is clean); tests/ and plain docs/ kept;
#   - the repo's git hooks provisioned (pre-commit, pre-merge-commit, commit-msg) pointing at the
#     CANDIDATE's own scripts/hooks/, never reference-transaction, so a probe moving a ref in the jail cannot
#     start a deploy (round #7: probe-backlog-frontmatter-gate.sh is 7/1 without the pre-commit link);
#   - the delivery folder (~/.local/share/dhx-guards, DHX_GUARDS_HOME) replaced by a pinned candidate view:
#     `current` a fixed link to exactly the candidate's dhx/ scripts/ config/ dhx-plugin/, root files copied,
#     older deployments hidden, a stamp and checksums describing that content. So a probe that runs
#     ~/.claude/hooks/<x> runs the candidate's hook, and a deploy during the run cannot reach it (operator
#     ruling 2026-10-31, F3; 29 tier probes read that folder, all green through the view at 1c57f623);
#   - with --trace (an AUDIT, never the per-commit path: strace -f roughly doubled wall time and quadrupled
#     system time on 2026-10-31 and timed out probe-worktree-bash-guard.sh; operator ruling F2), every
#     successful open/exec/chdir whose literal path OR resolved target (realpath, inside the run, so a
#     symlink is judged by where it lands) lies under an escape root fails the run, naming the probe and the
#     path. Inside the jail the primary's path and the delivery folder ARE the candidate, so the roots left
#     are aliases: any --escape-root given (a second mount of the same tree), linked worktrees of the primary
#     outside its path, and /proc/<pid>/root|cwd (bwrap's user namespace already denies those for processes
#     outside it: EACCES, measured 2026-10-31). LIMIT: relative opens are not resolved.
#
# Usage:
#   sealed-run.sh [--primary <path>] (--commit <rev> | --tree <tree> --base <rev>)
#                 [--trace <report-file>] [--escape-root <path>]... [--keep] [-- <command> [args...]]
#   --commit C           candidate = C's tree, base = C's first parent
#   --tree T --base B    candidate = tree T (e.g. `git write-tree` of a commit's index), base = B
#   default command:     bash scripts/run-probes.sh, hermetic tier filters
#   --primary defaults to the checkout the caller is in. In a LINKED WORKTREE that is the worktree itself, and the
#   candidate would be mounted there, where no absolute-path probe looks: use scripts/worktree-tier.sh.
# Exit: the command's status; 3 when --trace found an escape (the command's status is printed);
#       2 on a usage or setup refusal (nothing run).

set -uo pipefail

PRIMARY="" COMMIT="" TREE="" BASE="" TRACE_OUT="" KEEP=0
ESC_ROOTS=()
usage() { echo "sealed-run: $1" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --primary) PRIMARY="${2:-}"; shift 2 ;;
    --commit) COMMIT="${2:-}"; shift 2 ;;
    --tree) TREE="${2:-}"; shift 2 ;;
    --base) BASE="${2:-}"; shift 2 ;;
    --trace) TRACE_OUT="${2:-}"; shift 2 ;;
    --escape-root) ESC_ROOTS+=("${2:-}"); shift 2 ;;
    --keep) KEEP=1; shift ;;
    --) shift; break ;;
    *) usage "unknown argument '$1'" ;;
  esac
done
[ $# -gt 0 ] || set -- bash scripts/run-probes.sh --filter SAFE_FOR_LIVE=yes --filter LIVE_RUNTIME=no --filter HERMETIC_TIER=yes

command -v bwrap >/dev/null 2>&1 || usage "bwrap not found — a same-path jail needs it"
[ -z "$TRACE_OUT" ] || command -v strace >/dev/null 2>&1 || usage "--trace needs strace"

# Same env hygiene as run-probes.sh: an outer commit's GIT_* would point the jail's git at the primary.
unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES \
      GIT_COMMON_DIR GIT_PREFIX GIT_REFLOG_ACTION

[ -n "$PRIMARY" ] || PRIMARY="$(git rev-parse --show-toplevel 2>/dev/null)" || usage "not in a git repo; pass --primary"
PRIMARY="$(cd "$PRIMARY" 2>/dev/null && pwd -P)" || usage "--primary is not a directory"
OBJ="$(git -C "$PRIMARY" rev-parse --path-format=absolute --git-path objects 2>/dev/null)" \
  || usage "$PRIMARY is not a git repo"
[ -d "$OBJ" ] || usage "object store $OBJ missing"

if [ -n "$COMMIT" ]; then
  [ -z "$TREE" ] || usage "--commit and --tree are exclusive"
  TREE="$(git -C "$PRIMARY" rev-parse --verify -q "$COMMIT^{tree}")" || usage "--commit $COMMIT does not resolve"
  [ -n "$BASE" ] || BASE="$(git -C "$PRIMARY" rev-parse --verify -q "$COMMIT^1")" || usage "--commit $COMMIT has no parent; pass --base"
fi
[ -n "$TREE" ] && [ -n "$BASE" ] || usage "need --commit, or --tree with --base"
TREE="$(git -C "$PRIMARY" rev-parse --verify -q "$TREE^{tree}")" || usage "tree does not resolve"
BASE="$(git -C "$PRIMARY" rev-parse --verify -q "$BASE^{commit}")" || usage "base does not resolve to a commit"

W="$(mktemp -d -t sealed-run.XXXXXX 2>/dev/null)" && [ -d "$W" ] || usage "mktemp -d failed under TMPDIR"
cleanup() { [ "$KEEP" -eq 1 ] && echo "sealed-run: kept $W" >&2 || rm -rf "$W"; }
trap cleanup EXIT
C="$W/repo"
fail_setup() { echo "sealed-run: setup failed — $1" >&2; exit 2; }

git init -q -b main "$C" || fail_setup "git init"
G="$C/.git"
# Setup reads objects through the primary's real path; the jail rewrites this below.
printf '%s\n' "$OBJ" > "$G/objects/info/alternates"
# Refs: the primary's, so probes that name origin/main or a branch see them; then main = BASE.
git -C "$PRIMARY" for-each-ref --format='create %(refname) %(objectname)' \
  | grep -v -e ' refs/stash ' -e '^create refs/heads/main ' \
  | git -C "$C" update-ref --stdin 2>/dev/null || true
git -C "$C" update-ref refs/heads/main "$BASE" || fail_setup "update-ref main"
_url="$(git -C "$PRIMARY" config --get remote.origin.url 2>/dev/null)" \
  && git -C "$C" config remote.origin.url "$_url" \
  && git -C "$C" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
# Sparse checkout: the four non-code folders stay in the index but not on disk. JAIL_ABSENT is the ONE
# source of that list: the validation worker parses this exact line (one array, one line) to decide that a
# commit changing only these folders cannot change any probe's input and carries its base's verdict
# (scripts/deploy-dhx-hooks.sh jail_absent; reports/2026-11-08-validation-carry-for-jail-absent-commits/).
JAIL_ABSENT=(.planning reports docs/prompts docs/research)
git -C "$C" config core.sparseCheckout true
{ printf '%s\n' '/*'; printf '!/%s/\n' "${JAIL_ABSENT[@]}"; } > "$G/info/sparse-checkout"
git -C "$C" read-tree -u --reset "$TREE" || fail_setup "read-tree $TREE"
git -C "$C" diff --cached --name-only HEAD > "$W/staged.txt" || fail_setup "staged set"
# Git hooks: the candidate's own, at the jail path (never reference-transaction: no deploy from a jail).
for h in pre-commit pre-merge-commit commit-msg; do
  [ -f "$C/scripts/hooks/$( [ "$h" = pre-merge-commit ] && echo pre-commit || echo "$h")" ] || continue
  ln -s "$PRIMARY/scripts/hooks/$( [ "$h" = pre-merge-commit ] && echo pre-commit || echo "$h")" "$G/hooks/$h"
done
# The jail sees the primary's objects read-only at a path inside its own .git.
mkdir -p "$G/sealed-objects"
printf '%s\n' "$PRIMARY/.git/sealed-objects" > "$G/objects/info/alternates"

BW=(bwrap --dev-bind / / --bind "$C" "$PRIMARY" --ro-bind "$OBJ" "$PRIMARY/.git/sealed-objects" --chdir "$PRIMARY"
    --setenv DHX_SEALED_JAIL 1 --setenv DHX_SEALED_BASE "$BASE" --setenv DHX_SEALED_TREE "$TREE"
    --setenv DHX_SEALED_STAGED "$W/staged.txt")

# ----- The pinned delivery view (operator ruling 2026-10-31, F3) -----
# Hook bodies reached through the deployed copy (~/.claude/hooks links, the dhx-local marketplace) must be the
# candidate's, or a probe that runs ~/.claude/hooks/<x> tests the last deployed main (round #1's false-pass class).
# Inside the run the WHOLE delivery folder (scripts/lib/dhx-delivery.sh DD_HOME) is replaced by a private view:
# its root files copied (cutover.tsv says delivery is active), `current` a fixed link to a folder holding exactly
# the candidate's DD_TREES (a tree or file the candidate lacks is absent), older deployment folders hidden, and a
# stamp + checksum file describing the content the view holds. A deploy repointing the real `current` during the
# run cannot reach it, and writes into the view land in this run's scratch dir.
DD="${DHX_GUARDS_HOME:-${HOME:-}/.local/share/dhx-guards}"
DD_TREES=(dhx scripts config dhx-plugin)
if [ -d "$DD" ]; then
  V="$W/delivery" VN="sealed-$TREE"
  mkdir -p "$V/$VN" || fail_setup "delivery view dir"
  find "$DD" -maxdepth 1 -type f -exec cp -p {} "$V/" \; 2>/dev/null
  ln -s "$VN" "$V/current"
  _present=() _ids=()
  for _t in "${DD_TREES[@]}"; do
    [ -d "$C/$_t" ] && { mkdir "$V/$VN/$_t"; _present+=("$_t"); }
    _ids+=("$TREE:$_t")
  done
  _key="$(git -C "$C" rev-parse "${_ids[@]}" 2>/dev/null | sha1sum | cut -c1-40)"
  printf 'sha=%s\nrepo=%s\ncontent_key=%s\ndeployed_at=%s\ntrees=%s\nsealed_base=%s\n' \
    "$TREE" "$PRIMARY" "$_key" "$(date -u +%FT%TZ)" "${DD_TREES[*]}" "$BASE" > "$V/$VN/.dhx-deploy"
  { (cd "$V/$VN" && sha256sum ./.dhx-deploy)
    [ "${#_present[@]}" -gt 0 ] && (cd "$C" && find "${_present[@]/#/./}" -type f -print0 | xargs -0 -r sha256sum)
  } | sort -k2 > "$V/$VN/.dhx-deploy.sha256"
  BW+=(--bind "$V" "$DD")
  for _t in "${_present[@]+"${_present[@]}"}"; do BW+=(--ro-bind "$C/$_t" "$DD/$VN/$_t"); done
fi
BW+=(--)

if [ -z "$TRACE_OUT" ]; then
  "${BW[@]}" "$@"
  exit $?
fi

# ----- --trace: an AUDIT, never the per-commit path (operator ruling 2026-10-31, F2) -----
# Inside the run, after the traced command, every absolute path the trace names is resolved to its real target
# (realpath -m), so a read through a symlink (~/.claude/hooks/<x>) is judged by where it lands. A path counts as
# an escape when its literal OR resolved form lies under an escape root. LIMIT: a relative open (AT_FDCWD with a
# relative name, or a dirfd-relative openat) is not resolved, so a route that only ever uses relative names is
# not seen. With the delivery view above, the deployed copy holds candidate bytes and is not an escape root.
INNER='out="$1"; shift
strace -f -qq -s 512 -o "$out" -e trace=execve,execveat,open,openat,openat2,chdir,clone,clone3,fork,vfork "$@"
rc=$?
grep -o "\"/[^\"]*\"" "$out" | sort -u | while IFS= read -r q; do
  p=${q#\"}; p=${p%\"}; printf "%s\t%s\n" "$p" "$(realpath -m -- "$p" 2>/dev/null)"
done > "$out.resolved"
exit $rc'
"${BW[@]}" bash -c "$INNER" sealed-trace "$W/trace" "$@"
RC=$?
# Default escape roots: other worktrees of the primary outside its own path (other bytes of the same repo).
while IFS= read -r _wt; do
  case "$_wt" in "$PRIMARY"|"$PRIMARY"/*) ;; *) ESC_ROOTS+=("$_wt") ;; esac
done < <(git -C "$PRIMARY" worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
ROOTS="$(printf '%s\n' "${ESC_ROOTS[@]+"${ESC_ROOTS[@]}"}")"
awk -v roots="$ROOTS" -F'\n' '
  BEGIN { n = split(roots, R, "\n") }
  function label(p) { while (p in par && !(p in probe)) p = par[p]; return (p in probe) ? probe[p] : "(runner)" }
  function under(path,   i) {
    if (path == "") return 0
    if (path ~ /^\/proc\/[0-9]+\/(root|cwd)(\/|$)/) return 1
    for (i = 1; i <= n; i++) if (R[i] != "" && (path == R[i] || index(path, R[i] "/") == 1)) return 1
    return 0
  }
  FILENAME ~ /\.resolved$/ { t = index($0, "\t"); res[substr($0, 1, t - 1)] = substr($0, t + 1); next }
  pass == 1 {
    split($0, f, " "); pid = f[1]
    if ($0 ~ /(clone3?|v?fork)\(/ || $0 ~ /<\.\.\. (clone3?|v?fork) resumed>/) {
      if (match($0, /= [0-9]+$/)) { c = substr($0, RSTART + 2); par[c] = pid }
    } else if ($0 ~ /execve(at)?\(/ && $0 ~ /= 0$/ && match($0, /tests\/probes\/probe-[A-Za-z0-9._-]+/)) {
      if (!(pid in probe)) probe[pid] = substr($0, RSTART + 12, RLENGTH - 12)
    }
    next
  }
  {
    if ($0 ~ / = -1 /) next
    split($0, f, " ")
    if (match($0, /(execve|execveat|open|openat|openat2|chdir)\((AT_FDCWD, |[0-9]+, )?"[^"]*"/)) {
      s = substr($0, RSTART, RLENGTH); sub(/^[^"]*"/, "", s); sub(/"$/, "", s)
      if (under(s) || under(res[s])) print "[ESCAPE] " label(f[1]) " — " s ((s in res && res[s] != s) ? " -> " res[s] : "")
    }
  }' "$W/trace.resolved" pass=1 "$W/trace" pass=2 "$W/trace" | sort -u > "$TRACE_OUT"
if [ -s "$TRACE_OUT" ]; then
  echo "sealed-run: $(wc -l < "$TRACE_OUT") read(s) reached files outside the candidate (command exited $RC):" >&2
  cat "$TRACE_OUT" >&2
  exit 3
fi
exit "$RC"
