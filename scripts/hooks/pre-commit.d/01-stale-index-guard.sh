#!/usr/bin/env bash
# ── THIS IS A PORT (2026-10-15), NOT A SHARED FILE ─────────────────────────────────
# Copied from ~/repos/skills/scripts/hooks/pre-commit.d/01-stale-index-guard.sh (canonical, skills
# 86d21dfd9). Each repo owns its pre-commit chain, so this is a COPY: no symlink, no vendor-sync.
# Below the `set -uo pipefail` line the BODY IS BYTE-IDENTICAL to the skills leaf, and
# tests/probes/probe-pre-commit-stale-index-guard.sh reds on any difference. A body change lands in
# the skills canonical first and is then re-ported here; never edit the body in this copy.
# scripts/hooks/pre-commit.d/01-stale-index-guard.sh — refuse a commit that would carry STALE
# SHARED-INDEX RESIDUE: entries a private-index landing left behind, which revert landed commits.
#
# WHY THIS EXISTS. A commit landed through a private index (GIT_INDEX_FILE + commit-tree +
# update-ref CAS — ~/repos/skills/docs/git-peer-safe-landing.md) never writes the SHARED index.
# Until something re-syncs it, the shared index still holds the pre-landing entries: an `M` whose staged blob is an
# OLDER committed version of the path (git status `MM`), a `D` for every path the landing added
# (`D ` + `??`), an `A` for a path it deleted or renamed away. Scoped commits never see them; any
# whole-index commit commits them, reverting the landing. Measured (git 2.54.0, research §2): a bare
# `git commit` reverts landed edits, deletes landed adds and resurrects landed deletions; `-a`
# still commits the `D` rows; `-i` and `--allow-empty` commit all of it; `git commit -- <paths>` is
# immune for unnamed paths. Several whole-index committers exist in the fleet (gsd-core's executor,
# undo, ship; `gsd-tools commit` without --files). The re-sync itself is dhx-index-heal (the
# recipe's last step, and the fleet reference-transaction dispatcher after a forward move); this
# leaf is the BACKSTOP for when that heal was deferred, died, or never ran. Design record:
# ~/repos/cross-repo/docs/research/2026-10-14-stale-shared-index-residue.md §§2-6.
#
# THE PREDICATE, per staged entry vs HEAD (`git diff-index --cached --no-renames HEAD`):
#   (a) an M, A or T entry whose (mode, blob) appears in that PATH's history but is not HEAD's,
#       AND whose staged (mode, blob) differs from the worktree file (a missing file differs).
#       The worktree clause is what spares REVERT flows: `git revert --no-commit`, `git checkout
#       <rev> -- p`, a conflict resolved by `git add` all stage exactly what is on disk. Without it
#       gsd `undo.md` (revert --no-commit, then a bare commit) is refused 100% of the time, and a
#       guard that is wrong every time teaches agents to set its override. Mode is part of the
#       entry: mode-only residue (a landed chmod) is caught.
#   (b) a staged D whose path is on disk as a file or symlink — ANY content, so a landed add edited
#       afterwards is still caught.
#
# KNOWN LIMITS, stated:
#   - WINDOW: the history scan is ONE `git log -n 500` over the staged paths — the 500 most recent
#     commits touching any of them. Residue older than that window passes (a)'s history test.
#   - FALSE POSITIVES, each cleared by the exact-path override: `git rm --cached <p>` to stop
#     tracking a file kept on disk (b); `git reset <old-rev> -- <p>` or `git restore --staged
#     --source=<old-rev>` staging an old version while disk holds another (a); an `--amend` that
#     takes a path's change back out of HEAD with `git reset HEAD~ -- <p>` (a — the baseline is the
#     current HEAD, the commit being amended).
#   - FALSE NEGATIVES: a staged blob that was never committed (a three-way merge the old recipe's
#     carry() wrote) has no history to match; an M/A residue entry whose disk file holds the very
#     same old bytes is spared, because it is indistinguishable from a revert. Gitlinks (mode
#     160000) are skipped. Override paths are colon-separated, so a path holding `:` cannot be named.
#   - COMMITS THAT RUN NO pre-commit are outside it: commit-tree/update-ref landings, sequencer
#     cherry-picks/reverts/rebases, stash. A private-index landing that runs `git hook run
#     pre-commit` IS covered (it reads the private index).
#
# READS THE CANDIDATE. Every git command here honours GIT_INDEX_FILE, so it sees exactly the index
# the commit form hands the hook: .git/index (bare), .git/index.lock (-a/-i), the --only temp index
# (`git commit -- <paths>`: HEAD + the named paths, so unnamed residue is correctly invisible), or a
# landing's private index.
#
# FAIL-OPEN. If git itself errors (unreadable repo, broken object store) the leaf warns on stderr
# and exits 0. A broken guard must not brick every commit in a shared tree (fleet GUARD-01
# precedent); a refusal is issued only on a positive finding.
#
# THE OVERRIDE. DHX_STALE_INDEX_OK holds exact repo-relative paths, colon-separated. There is
# deliberately NO blanket switch: a switch gets set by reflex and then waves residue through
# (Astra review, research §6.4). Naming each path keeps the decision per-file and visible.
#
# ORDERING. 01- runs first, before every other leaf — in this repo that means before
# 05-verify-hook-patterns.sh, whose hermetic probe tier takes minutes when tests/probes/* or dhx/*.js
# is staged: a residue refusal must not wait behind it, nor the 30- deletion audit report on it.
#
# Probe: tests/probes/probe-pre-commit-stale-index-guard.sh (body parity + this chain's wiring)
# Ruling: ~/repos/skills/docs/decisions/2026-10-15-stale-index-guard-and-recipe-heal.md
# Port row: docs/decisions.md 2026-10-15 stale-index guard port

set -uo pipefail

SG_ME="pre-commit: stale-index guard"
sg_open() { echo "$SG_ME: $* — commit NOT checked for stale-index residue (fail-open)" >&2; exit 0; }

git rev-parse --verify -q HEAD >/dev/null 2>&1 || exit 0          # unborn branch: no history to be stale against
SG_TOP=$(git rev-parse --show-toplevel 2>/dev/null) || sg_open "git rev-parse --show-toplevel failed"
[ -n "$SG_TOP" ] || exit 0                                         # bare repository: no worktree, no residue shape
cd "$SG_TOP" || sg_open "cannot cd to $SG_TOP"
if ! SG_UNMERGED=$(git ls-files --unmerged 2>/dev/null); then sg_open "git ls-files --unmerged failed"; fi
[ -z "$SG_UNMERGED" ] || exit 0                                    # a conflicted merge cannot commit anyway

SG_TMP=$(mktemp -d 2>/dev/null) || sg_open "mktemp failed"
trap 'rm -rf "$SG_TMP"' EXIT

# --- 1. the candidate vs HEAD: ":<hmode> <smode> <hsha> <ssha> <st>\0<path>\0" per entry -----------
git diff-index --cached --no-renames --no-abbrev -z HEAD > "$SG_TMP/cand" 2>/dev/null \
  || sg_open "git diff-index --cached HEAD failed"
[ -s "$SG_TMP/cand" ] || exit 0

declare -A SG_WANT=()       # "<path>\t<mode> <sha>" -> 1 for every staged M/A/T entry to look up
declare -a SG_P=() SG_ST=() SG_SM=() SG_SB=() SG_HIST=()
sg_meta=""
while IFS= read -r -d '' sg_tok; do
  if [ -z "$sg_meta" ]; then
    case $sg_tok in :*) sg_meta=$sg_tok ;; esac
    continue
  fi
  read -r _hm sg_sm _hb sg_sb sg_st <<< "${sg_meta#:}"
  sg_meta=""
  case $sg_st in
    D) SG_P+=("$sg_tok"); SG_ST+=(D); SG_SM+=(""); SG_SB+=("") ;;
    M|A|T)
      [ "$sg_sm" = 160000 ] && continue                            # gitlink: out of scope
      SG_P+=("$sg_tok"); SG_ST+=("$sg_st"); SG_SM+=("$sg_sm"); SG_SB+=("$sg_sb")
      SG_HIST+=("$sg_tok"); SG_WANT["$sg_tok"$'\t'"$sg_sm $sg_sb"]=1 ;;
  esac
done < "$SG_TMP/cand"

# --- 2. ONE batched history scan over the M/A/T paths ---------------------------------------------
# Both sides of every raw row count: the old side carries a version the path held before that commit.
# --diff-merges=first-parent also lists the blobs a merge itself introduced.
declare -A SG_SEEN=()
if [ "${#SG_HIST[@]}" -gt 0 ]; then
  git --literal-pathspecs log -n 500 --format= --raw --no-abbrev --no-renames -z \
      --diff-merges=first-parent HEAD -- "${SG_HIST[@]}" > "$SG_TMP/hist" 2>/dev/null \
    || sg_open "git log over the staged paths failed"
  sg_meta=""
  while IFS= read -r -d '' sg_tok; do
    if [ -z "$sg_meta" ]; then
      case $sg_tok in :*) sg_meta=$sg_tok ;; esac
      continue
    fi
    read -r sg_om sg_nm sg_ob sg_nb _st <<< "${sg_meta#:}"
    sg_meta=""
    for sg_k in "$sg_tok"$'\t'"$sg_om $sg_ob" "$sg_tok"$'\t'"$sg_nm $sg_nb"; do
      [ -n "${SG_WANT[$sg_k]:-}" ] && SG_SEEN[$sg_k]=1
    done
  done < "$SG_TMP/hist"
fi

# --- 3. the worktree clause, batched: hash every candidate regular file in one process --------------
SG_FM=$(git config --type=bool core.fileMode 2>/dev/null) || SG_FM=true
declare -a SG_HASHP=()
declare -A SG_DISK=()       # path -> "<mode> <sha>" of the worktree file
for sg_i in "${!SG_P[@]}"; do
  sg_p=${SG_P[$sg_i]}
  [ "${SG_ST[$sg_i]}" = D ] && continue
  [ -n "${SG_SEEN[$sg_p$'\t'"${SG_SM[$sg_i]} ${SG_SB[$sg_i]}"]:-}" ] || continue
  if [ -L "$sg_p" ]; then
    sg_h=$(printf '%s' "$(readlink -- "$sg_p")" | git hash-object --stdin 2>/dev/null) \
      || sg_open "git hash-object failed on a symlink"
    SG_DISK[$sg_p]="120000 $sg_h"
  elif [ -f "$sg_p" ]; then
    case $sg_p in
      *$'\n'*) sg_h=$(git hash-object -- "$sg_p" 2>/dev/null) || sg_open "git hash-object failed"
               SG_DISK[$sg_p]="? $sg_h" ;;
      *) SG_HASHP+=("$sg_p") ;;
    esac
  fi
done
if [ "${#SG_HASHP[@]}" -gt 0 ]; then
  printf '%s\n' "${SG_HASHP[@]}" > "$SG_TMP/hpaths"
  git hash-object --stdin-paths < "$SG_TMP/hpaths" > "$SG_TMP/hashes" 2>/dev/null \
    || sg_open "git hash-object --stdin-paths failed"
  mapfile -t SG_HASHES < "$SG_TMP/hashes"
  [ "${#SG_HASHES[@]}" -eq "${#SG_HASHP[@]}" ] || sg_open "git hash-object returned a short list"
  for sg_i in "${!SG_HASHP[@]}"; do SG_DISK[${SG_HASHP[$sg_i]}]="? ${SG_HASHES[$sg_i]}"; done
fi

# --- 4. the verdict ---------------------------------------------------------------------------------
sg_ok() {   # sg_ok <path> — exact match against the colon-separated DHX_STALE_INDEX_OK
  local want=$1 e
  local -a list=()
  IFS=: read -r -a list <<< "${DHX_STALE_INDEX_OK:-}"
  for e in ${list[@]+"${list[@]}"}; do [ "$e" = "$want" ] && return 0; done
  return 1
}
declare -a SG_HITS=()
for sg_i in "${!SG_P[@]}"; do
  sg_p=${SG_P[$sg_i]}
  if [ "${SG_ST[$sg_i]}" = D ]; then
    { [ -f "$sg_p" ] || [ -L "$sg_p" ]; } || continue
    sg_ok "$sg_p" && continue
    SG_HITS+=("$(printf '(b) %q — staged as DELETED, but the file is on disk' "$sg_p")")
    continue
  fi
  sg_sm=${SG_SM[$sg_i]}; sg_sb=${SG_SB[$sg_i]}
  [ -n "${SG_SEEN[$sg_p$'\t'"$sg_sm $sg_sb"]:-}" ] || continue    # never committed at this path: not residue
  sg_d=${SG_DISK[$sg_p]:-}
  if [ -n "$sg_d" ]; then
    sg_dm=${sg_d%% *}; sg_db=${sg_d#* }
    if [ "$sg_dm" = "?" ]; then
      if [ "$SG_FM" = true ] && [ "$sg_sm" != 120000 ]; then
        [ -x "$sg_p" ] && sg_dm=100755 || sg_dm=100644
      else
        sg_dm=$sg_sm                                               # mode not observable on disk: compare content only
      fi
    fi
    [ "$sg_dm $sg_db" = "$sg_sm $sg_sb" ] && continue               # staged == disk: a revert flow, not residue
  fi
  sg_ok "$sg_p" && continue
  SG_HITS+=("$(printf '(a) %q — staged %s is an OLDER committed version (not HEAD'"'"'s), and %s' \
    "$sg_p" "${SG_ST[$sg_i]}" "$([ -n "$sg_d" ] && echo 'differs from disk' || echo 'the file is not on disk')")")
done

[ "${#SG_HITS[@]}" -gt 0 ] || exit 0

{
  echo
  echo "pre-commit: STALE-INDEX GUARD — this commit would carry stale shared-index residue:"
  printf '  %s\n' "${SG_HITS[@]}"
  echo
  echo "These are the entries a private-index landing (commit-tree + update-ref) leaves in a shared"
  echo "index nobody re-synced. Committed, they REVERT the landed commits: edits undone, added files"
  echo "deleted, deleted files resurrected. Scoped commits (git commit -- <paths>) never see them."
  echo
  echo "Heal the shared index, then retry:"
  echo "  ~/.claude/dhx-tools/dhx-index-heal --drain      applies any heal a landing deferred"
  echo "  git restore --staged -- <path>                  per path, if nothing was pending — this"
  echo "      DISCARDS that path's staged entry: check \`git diff --cached -- <path>\` is not a peer's"
  echo "      staged work first. Never \`git read-tree HEAD\`: it discards every peer's staging."
  echo "Or commit only your own paths: git commit -- <your paths>."
  echo "Intended (e.g. git rm --cached of a file you keep)? Name each path:"
  echo "  DHX_STALE_INDEX_OK='<path>[:<path>...]' <the same commit>"
} >&2
exit 1
