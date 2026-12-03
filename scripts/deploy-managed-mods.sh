#!/usr/bin/env bash
# deploy-managed-mods.sh — deploy and watch the dhx-mods managed marketplace.
#
# WHAT IT DEPLOYS. mods/ (this repo) is the source of the `dhx-mods` marketplace. It is served
# root-owned from /opt/dhx-mods and enabled by drop-ins in /etc/claude-code/managed-settings.d/
# (sources: config/managed-settings.d/). A plugin enabled from managed settings whose marketplace
# those settings declare as a local directory, listing it by a relative path, is "vouched": it
# loads at tier prepend, past allowManagedModsOnly (HP-071; docs/decisions.md "Managed mods
# adopted", 2026-10-02). Whatever can write /opt/dhx-mods therefore runs code above every dhx
# guard, which is why it is root-owned and why this script NEVER runs as root.
#
# WHY IT ONLY PRINTS (operator ruling F3, 2026-10-02). Any bypass-mode session can edit this
# repo, this script included. A script run under sudo hands root to whichever session edited it
# last; a printed `sudo install` line still copies working-tree files a session can change
# between the review and the paste. So deploys come from a COMMIT: the operator reviews
# `git show <sha>`, and the paste line extracts exactly that commit's tree (`git archive`) into
# a fresh root-owned staging dir and swaps it into place. Approval binds to bytes, not paths.
#
# usage:
#   deploy-managed-mods.sh print [<rev>]   the review command and paste-ready sudo lines for
#                                          <rev> (default HEAD); refuses when <rev>'s mods/ does
#                                          not match <rev>'s lock
#   deploy-managed-mods.sh check           drift: /opt vs the lock, the lock vs mods/, each
#                                          /etc drop-in vs config/managed-settings.d/ (no sudo);
#                                          /opt matching an older lock on main reads `opt: OLDER`
#                                          with the newer mods commits, not plain DRIFT
#   deploy-managed-mods.sh lock            rewrite config/managed-mods.lock from mods/
#
# check exits 0 in sync · 1 drift · 2 usage/unreadable. A drop-in not yet installed is reported,
# not drift (the rollout is staged: 51-dhx-opsband.json lands after 50-dhx-mods.json).
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OPT="${DHX_MODS_OPT:-/opt/dhx-mods}"
ETC="${DHX_MODS_ETC:-/etc/claude-code/managed-settings.d}"
LAUNCHER="${DHX_MODS_LAUNCHER:-/usr/local/bin/dhx-mods-install}"   # scripts/dhx-mods-install, root-owned
LOCK="$REPO/config/managed-mods.lock"
SCAN="$REPO/scripts/lib/mods-scan.js"
MKT=dhx-mods

plugins_in() {  # <tree root> → plugin names listed by its marketplace.json
  jq -r '.plugins[].name' "$1/.claude-plugin/marketplace.json"
}

lock_json() {  # <tree root> → the lock document for that tree
  local root=$1 obj='{}' n d
  for n in $(plugins_in "$root"); do
    d=$(node "$SCAN" --digest "$root/$n") || return 1
    obj=$(jq -c --arg k "$n@$MKT" --arg v "$d" '. + {($k): $v}' <<<"$obj")
  done
  jq -n --arg m "$MKT" --arg r /opt/dhx-mods --arg mj "sha256:$(sha256sum < "$root/.claude-plugin/marketplace.json" | cut -d' ' -f1)" \
    --argjson p "$obj" '{version: 1, marketplace: $m, root: $r, marketplace_json: $mj, plugins: $p}'
}

opt_older() {  # <lock document of /opt> → the `opt: OLDER` report and status 0, or nothing and why
  # Names a downgrade from content alone: the newest commit on main whose lock equals /opt's
  # digests. Otherwise the caller prints plain DRIFT with the status's reason: 3 /opt matches
  # main's own lock (the working tree is what differs), 4 no lock on main matches (a lane build,
  # a hand edit), 5 main or /opt's lock is unreadable. This half reaches pins to commits older
  # than the installer's ordering check, because it runs from the working tree (2026-10-21: an
  # older pin's installer rolled /opt back).
  local want h hs m
  want=$(jq -S . <<<"$1") || return 5
  # Read before the loop: a failed log inside `for … in $( )` is an empty list, which reads as 4.
  hs=$(git -C "$REPO" log --format=%H main -- config/managed-mods.lock 2>/dev/null) || return 5
  [[ "$want" != "$(git -C "$REPO" show main:config/managed-mods.lock 2>/dev/null | jq -S . 2>/dev/null)" ]] || return 3
  for h in $hs; do
    [[ "$want" == "$(git -C "$REPO" show "$h:config/managed-mods.lock" 2>/dev/null | jq -S . 2>/dev/null)" ]] || continue
    echo "opt: OLDER — $OPT matches ${h:0:12} ($(git -C "$REPO" log -1 --format=%s "$h")); newer mods commits on main:"
    git -C "$REPO" log --format='%h %s' "$h"..main -- mods config/managed-settings.d config/managed-mods.lock | sed 's/^/  /'
    m=$(git -C "$REPO" rev-parse --short=12 main)
    if [[ -x "$LAUNCHER" ]]; then echo "  install main: $LAUNCHER $m"
    else echo "  install main: bash <(git -C $REPO show $m:scripts/install-managed-mods.sh) $m"; fi
    # One line, not the digest diff: the commit list above is the detail, and the diff ran 18 rows
    # at 72 columns with every plugin changed, pushing the fix command off screen. /opt equals
    # $h's lock, so `git diff $h` (that commit against the working tree) compares exactly what
    # this check compares, the full digest diff, on request.
    echo "  differs: $(jq -rn --slurpfile a "$LOCK" --argjson b "$1" '$a[0] as $a
      | [($a.plugins + $b.plugins | keys[]) as $k | select($a.plugins[$k] != $b.plugins[$k]) | $k]
        + (if $a.marketplace_json != $b.marketplace_json then ["marketplace.json"] else [] end)
      | join(", ")')"
    echo "  full digest diff: git -C $REPO diff ${h:0:12} -- config/managed-mods.lock"
    return 0
  done
  return 4
}

case "${1:-}" in
  lock)
    lock_json "$REPO/mods" > "$LOCK.tmp" && mv "$LOCK.tmp" "$LOCK" && cat "$LOCK"
    ;;

  print)
    rev="${2:-HEAD}"
    sha=$(git -C "$REPO" rev-parse --verify "$rev^{commit}" 2>/dev/null) || { echo "print: no commit $rev" >&2; exit 2; }
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    git -C "$REPO" archive "$sha" mods | tar -x -C "$T" || { echo "print: $sha has no mods/" >&2; exit 2; }
    want=$(git -C "$REPO" show "$sha:config/managed-mods.lock" 2>/dev/null) || { echo "print: $sha has no config/managed-mods.lock" >&2; exit 2; }
    have=$(lock_json "$T/mods") || exit 2
    if [[ "$(jq -S . <<<"$want")" != "$(jq -S . <<<"$have")" ]]; then
      echo "print: REFUSED — $sha's mods/ does not match its own lock; run '$0 lock' and commit first" >&2
      diff <(jq -S . <<<"$want") <(jq -S . <<<"$have") >&2
      exit 1
    fi
    short=${sha:0:12}
    echo "# 1. Review exactly what root will install (commit $short):"
    echo "git -C $REPO show $short --stat -- mods config/managed-settings.d config/managed-mods.lock"
    echo
    echo "# 2. Deploy $OPT from that commit (staged, swapped in, previous copy restored on failure):"
    P="$(dirname "$OPT")/.$(basename "$OPT")"   # staging + previous copy sit beside $OPT
    echo "S=$sha; [ ! -e $P.prev ] && T=\$(sudo mktemp -d $P.new.XXXXXX) && git -C $REPO -c tar.umask=0022 archive \"\$S\" mods | sudo tar -x -C \"\$T\" --strip-components=1 --no-same-owner --no-same-permissions && sudo chmod 755 \"\$T\" && { [ ! -e $OPT ] || sudo mv $OPT $P.prev; } && sudo mv \"\$T\" $OPT && sudo rm -rf $P.prev; [ -d $OPT ] || { [ -d $P.prev ] && sudo mv $P.prev $OPT; }; sudo rm -rf $P.new.*; bash $REPO/scripts/deploy-managed-mods.sh check"
    for f in $(git -C "$REPO" ls-tree --name-only "$sha" config/managed-settings.d/ | sort); do
      b=$(basename "$f")
      if [[ -f "$ETC/$b" ]] && cmp -s "$ETC/$b" <(git -C "$REPO" show "$sha:$f"); then state="installed, unchanged"
      elif [[ -f "$ETC/$b" ]]; then state="installed, DIFFERS"; else state="not installed"; fi
      echo
      echo "# 3. Drop-in $b ($state). Validated before it lands; removed again if the policy stops reading 'on':"
      echo "git -C $REPO show $short:$f | jq -e 'type==\"object\"' >/dev/null && sudo install -d -m 755 $ETC && git -C $REPO show $short:$f | sudo tee $ETC/$b >/dev/null && sudo chmod 644 $ETC/$b && { node $REPO/scripts/lib/mod-policy.js | grep -q '\"state\":\"on\"' || { sudo rm -f $ETC/$b; echo 'REVERTED: mod policy not on with $b'; }; }"
      echo "#    undo: sudo rm -f $ETC/$b   (stops future loads; running sessions keep the mod until restart)"
    done
    # The same steps as one script, read from the same commit: nothing to paste that a terminal
    # can wrap. Offered only for a commit that carries it.
    if git -C "$REPO" cat-file -e "$sha:scripts/install-managed-mods.sh" 2>/dev/null; then
      echo
      echo "# Or steps 2-3 as one script, from the same commit (review: git -C $REPO show $short:scripts/install-managed-mods.sh):"
      echo "bash <(git -C $REPO show $short:scripts/install-managed-mods.sh) $short"
    fi
    # The phone paste (global AGENTS.md: under 70 characters): the root-owned launcher, by its
    # absolute path, running the same commit's install script.
    if [[ -x "$LAUNCHER" ]]; then
      echo
      echo "# Or the same, short (the launcher runs $short's install script; review that as above):"
      echo "$LAUNCHER $short"
    elif git -C "$REPO" cat-file -e "$sha:scripts/dhx-mods-install" 2>/dev/null; then
      echo
      echo "# This install puts the launcher at $LAUNCHER; later deploys paste: $LAUNCHER <sha>"
    fi
    ;;

  check)
    rc=0
    [[ -f "$LOCK" ]] || { echo "check: no $LOCK" >&2; exit 2; }
    repo_lock=$(lock_json "$REPO/mods") || exit 2
    if [[ "$(jq -S . "$LOCK")" == "$(jq -S . <<<"$repo_lock")" ]]; then echo "lock: matches mods/"
    else echo "lock: DRIFT — mods/ changed since the lock was cut ('$0 lock', commit, redeploy)"; rc=1; fi
    if [[ -d "$OPT" ]]; then
      opt_lock=$(lock_json "$OPT") || { echo "opt: UNREADABLE $OPT" >&2; exit 2; }
      if [[ "$(jq -S . "$LOCK")" == "$(jq -S . <<<"$opt_lock")" ]]; then
        # A working tree behind main (a lane checked out behind it) holds an older lock, so matching
        # it is not "current": ask main too. A lane build ahead of main matches no lock on main and
        # still reads as matching.
        older=$(opt_older "$opt_lock"); why=$?
        if [[ $why -eq 0 && -n "$older" ]]; then
          echo "$older"; echo "  the working tree's lock matches $OPT too; main's is newer"; rc=1
        else echo "opt: $OPT matches the lock"; fi
      else
        older=$(opt_older "$opt_lock"); why=$?
        if [[ $why -eq 0 && -n "$older" ]]; then
          echo "$older"
        else
          echo "opt: DRIFT — $OPT differs from the lock:"
          case $why in
            3) echo "  $OPT matches main's lock; the working tree's lock is what differs" ;;
            4) echo "  no lock on main matches $OPT (a lane build or a hand edit)" ;;
            *) echo "  cannot tell whether a lock on main matches $OPT: main or its lock is unreadable" ;;
          esac
          diff <(jq -S . "$LOCK") <(jq -S . <<<"$opt_lock") | sed 's/^/  /'
        fi
        rc=1
      fi
      own=$(find "$OPT" \( ! -user root -o -perm /022 \) -printf '%u %m %P\n' 2>/dev/null | head -5)
      if [[ -n "$own" ]]; then echo "opt: NOT ROOT-ONLY-WRITABLE:"; echo "$own" | sed 's/^/  /'; rc=1; else echo "opt: root-owned, not group/other-writable"; fi
    else
      echo "opt: $OPT not deployed"
    fi
    for f in "$REPO"/config/managed-settings.d/*.json; do
      b=$(basename "$f")
      if [[ ! -f "$ETC/$b" ]]; then echo "etc: $b not installed"
      elif cmp -s "$f" "$ETC/$b"; then echo "etc: $b matches"
      else echo "etc: $b DIFFERS from config/managed-settings.d/$b"; rc=1; fi
    done
    for f in "$ETC"/*.json; do
      [[ -f "$f" ]] || continue
      [[ -f "$REPO/config/managed-settings.d/$(basename "$f")" ]] || { echo "etc: $(basename "$f") installed but not in config/managed-settings.d/"; rc=1; }
    done
    # The launcher the short paste runs. Missing is not drift: the next install puts it there.
    if [[ ! -e "$LAUNCHER" ]]; then echo "launcher: $LAUNCHER not installed (the next install puts it there)"
    elif ! cmp -s "$LAUNCHER" "$REPO/scripts/dhx-mods-install"; then echo "launcher: $LAUNCHER DIFFERS from scripts/dhx-mods-install"; rc=1
    elif [[ "$(stat -c '%u' "$LAUNCHER")" != "${DHX_MODS_LAUNCHER_UID:-0}" ]] || [[ -n "$(find "$LAUNCHER" -perm /022 2>/dev/null)" ]]; then
      echo "launcher: $LAUNCHER NOT ROOT-ONLY-WRITABLE ($(stat -c '%U %a' "$LAUNCHER"))"; rc=1
    else echo "launcher: $LAUNCHER matches, root-owned"; fi
    exit $rc
    ;;

  *)
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
