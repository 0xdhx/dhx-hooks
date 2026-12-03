#!/usr/bin/env bash
# install-managed-mods.sh — the operator's install of the dhx-mods managed marketplace from ONE
# commit: what `deploy-managed-mods.sh print <sha>` prints as paste lines, as one script, so a
# terminal that wraps a long line cannot split a sudo command in two (2026-10-19: a wrapped paste
# ran `sudo mktemp -d` on its own and broke the next line's parse).
#
# RUN IT FROM THE COMMIT, never the working tree. Any bypass-mode session can edit this file; a
# commit's bytes it cannot change. So review and run read the same blob (ruling F3, 2026-10-02):
#
#   S=<sha>
#   git -C ~/repos/hooks show $S:scripts/install-managed-mods.sh    # review, with git show $S
#   bash <(git -C ~/repos/hooks show $S:scripts/install-managed-mods.sh) $S
#
# Once installed, the short form runs the same commit's bytes: `/usr/local/bin/dhx-mods-install <sha>`
# (scripts/dhx-mods-install, which step 3 below installs root-owned; under 70 characters for a phone
# paste, a fixed PATH and its own `sudo`). Always by its absolute path.
#
# Run as yourself: it calls sudo for each step and refuses to start as root. What root installs
# comes from <sha> only: /opt/dhx-mods from `git archive <sha> mods`, each drop-in from
# `git show <sha>:config/managed-settings.d/<name>`. The checks run unprivileged from the working
# tree, as the printed lines do: `deploy-managed-mods.sh print <sha>` refuses a commit whose mods/
# does not match its own lock, `mod-policy.js` reads the policy after each drop-in, and
# `deploy-managed-mods.sh check` reports the end state.
#
# Steps:
#   0. Ordering, before any sudo: refused when local main carries a mods commit <sha> lacks
#      (`git log <sha>..main` over mods/, config/managed-settings.d/, config/managed-mods.lock), so
#      a runbook pinned before a peer's mods commit cannot roll /opt back (2026-10-21: one did).
#      A range, not ancestry: a diverged lane commit missing a main mods commit is refused, one
#      ahead of main is not. Path-filtered: later docs-only commits leave a pin current. Local main,
#      never a fetch. `--rollback` after <sha> skips it, for a downgrade that cannot be a revert
#      commit on main. It guards only pins to commits that carry it; check's `opt: OLDER` line,
#      read from the working tree, is what names a downgrade made by an older copy of this script.
#   1. /opt/dhx-mods, staged beside it, swapped in, the previous copy restored on failure. Skipped
#      when /opt already matches the lock.
#   2. Each drop-in that is missing from /etc/claude-code/managed-settings.d or differs from <sha>'s:
#      validated as a JSON object, installed 0644, removed again if the policy stops reading 'on'.
#      A drop-in already identical is left alone; one installed but absent from <sha> is reported by
#      check, never removed.
#   3. The launcher: <sha>'s scripts/dhx-mods-install copied to /usr/local/bin/dhx-mods-install,
#      root-owned 0755, staged beside it and moved into place, when missing or different. A commit
#      without the file leaves an installed one alone (check reports it).
#   4. deploy-managed-mods.sh check.
#
# Exit 0 installed and check clean · 1 refused (step 0 included), a step failed, or check reports
# drift · 2 usage.
set -uo pipefail
REPO="${DHX_HOOKS_REPO:-$HOME/repos/hooks}"
# Seams shared with deploy-managed-mods.sh (scratch roots for a no-root test).
OPT="${DHX_MODS_OPT:-/opt/dhx-mods}"
P="$(dirname "$OPT")/.$(basename "$OPT")"   # staging + previous copy sit beside $OPT
ETC="${DHX_MODS_ETC:-/etc/claude-code/managed-settings.d}"
LAUNCHER="${DHX_MODS_LAUNCHER:-/usr/local/bin/dhx-mods-install}"
DEPLOY="$REPO/scripts/deploy-managed-mods.sh"

[ "$(id -u)" -ne 0 ] || { echo "install: run as yourself, not root; it calls sudo per step" >&2; exit 2; }
[ $# -eq 1 ] || { [ $# -eq 2 ] && [ "$2" = --rollback ]; } \
  || { echo "usage: bash <(git -C $REPO show <sha>:scripts/install-managed-mods.sh) <sha> [--rollback]" >&2; exit 2; }
sha=$(git -C "$REPO" rev-parse --verify "$1^{commit}" 2>/dev/null) || { echo "install: no commit $1" >&2; exit 2; }
echo "install: commit ${sha:0:12} — $(git -C "$REPO" log -1 --format=%s "$sha")"

# 0. Ordering. An unreadable main refuses too: an empty log is the "nothing newer" answer, so a
#    failed read must not pass for one. The status decides, never the output; git's error is read
#    by a second run so it can never land in the commit list.
if [ "${2:-}" = --rollback ]; then
  echo "install: --rollback — the check for newer mods commits on main is skipped"
else
  range=("$sha"..main -- mods config/managed-settings.d config/managed-mods.lock)
  if ! newer=$(git -C "$REPO" log --format='%h %s' "${range[@]}" 2>/dev/null); then
    { echo "install: REFUSED — cannot compare ${sha:0:12} with local main:"
      git -C "$REPO" log --format=%h "${range[@]}" 2>&1 >/dev/null | sed 's/^/  /'
      echo "  to install ${sha:0:12} without that check, append --rollback"; } >&2
    exit 1
  fi
  if [ -n "$newer" ]; then
    m=$(git -C "$REPO" rev-parse --short=12 main)
    { echo "install: REFUSED — local main carries mods commits that ${sha:0:12} lacks:"; sed 's/^/  /' <<<"$newer"
      if git -C "$REPO" cat-file -e "$m:scripts/dhx-mods-install" 2>/dev/null && [ -x "$LAUNCHER" ]; then
        echo "  install main instead: $LAUNCHER $m"
      else
        echo "  install main instead: bash <(git -C $REPO show $m:scripts/install-managed-mods.sh) $m"
      fi
      echo "  to install ${sha:0:12} on purpose (a downgrade), append --rollback"; } >&2
    exit 1
  fi
fi

# The lock refusal is print's own; its output (the paste lines) is not needed here.
bash "$DEPLOY" print "$sha" >/dev/null || { echo "install: REFUSED by deploy-managed-mods.sh print $sha (above)" >&2; exit 1; }

# 1. /opt. "matches the lock" is check's own line, read from the working tree's lock: install
#    unconditionally when the working tree's lock is not <sha>'s.
# Output captured, never piped into grep -q: under pipefail check's own exit 1 (any drift) or a
# SIGPIPE from an early-exiting grep would read as "no match".
state=$(bash "$DEPLOY" check 2>/dev/null)
if cmp -s "$REPO/config/managed-mods.lock" <(git -C "$REPO" show "$sha:config/managed-mods.lock") \
   && grep -qxF -- "opt: $OPT matches the lock" <<<"$state"; then
  echo "step 1: $OPT already matches the lock, left alone"
else
  echo "step 1: installing $OPT from ${sha:0:12}"
  [ ! -e "$P.prev" ] || { echo "install: $P.prev exists (an earlier install stopped midway); inspect it, then sudo rm -rf $P.prev" >&2; exit 1; }
  T=$(sudo mktemp -d "$P.new.XXXXXX") || { echo "install: sudo mktemp failed" >&2; exit 1; }
  if git -C "$REPO" -c tar.umask=0022 archive "$sha" mods \
       | sudo tar -x -C "$T" --strip-components=1 --no-same-owner --no-same-permissions \
     && sudo chmod 755 "$T" \
     && { [ ! -e "$OPT" ] || sudo mv "$OPT" "$P.prev"; } \
     && sudo mv "$T" "$OPT"; then
    sudo rm -rf "$P.prev"
  else
    echo "install: step 1 failed" >&2
    [ -d "$OPT" ] || { [ -d "$P.prev" ] && sudo mv "$P.prev" "$OPT" && echo "install: previous $OPT restored" >&2; }
    sudo rm -rf "$P".new.*
    exit 1
  fi
  sudo rm -rf "$P".new.*
fi

# 2. Drop-ins.
fail=0
for f in $(git -C "$REPO" ls-tree --name-only "$sha" config/managed-settings.d/ | sort); do
  b=$(basename "$f")
  if [ -f "$ETC/$b" ] && cmp -s "$ETC/$b" <(git -C "$REPO" show "$sha:$f"); then
    echo "step 2: $b already installed, unchanged"
    continue
  fi
  echo "step 2: installing $b"
  if git -C "$REPO" show "$sha:$f" | jq -e 'type=="object"' >/dev/null \
     && sudo install -d -m 755 "$ETC" \
     && git -C "$REPO" show "$sha:$f" | sudo tee "$ETC/$b" >/dev/null \
     && sudo chmod 644 "$ETC/$b"; then
    policy=$(node "$REPO/scripts/lib/mod-policy.js" 2>/dev/null)
    if ! grep -qF '"state":"on"' <<<"$policy"; then
      sudo rm -f "$ETC/$b"
      echo "install: REVERTED $b — the mod policy did not read 'on' with it" >&2
      fail=1
    fi
  else
    echo "install: $b failed to install" >&2
    fail=1
  fi
done

# 3. The launcher, from the same commit, staged beside it so the move into place is atomic.
if git -C "$REPO" cat-file -e "$sha:scripts/dhx-mods-install" 2>/dev/null; then
  if [ -f "$LAUNCHER" ] && cmp -s "$LAUNCHER" <(git -C "$REPO" show "$sha:scripts/dhx-mods-install"); then
    echo "step 3: $LAUNCHER already installed, unchanged"
  else
    echo "step 3: installing $LAUNCHER"
    L=$(sudo mktemp "$(dirname "$LAUNCHER")/.dhx-mods-install.XXXXXX") \
      && git -C "$REPO" show "$sha:scripts/dhx-mods-install" | sudo tee "$L" >/dev/null \
      && sudo chmod 755 "$L" \
      && sudo mv -f "$L" "$LAUNCHER" \
      || { echo "install: $LAUNCHER failed to install" >&2; [ -z "${L:-}" ] || sudo rm -f "$L"; fail=1; }
  fi
fi

# 4. End state.
echo "step 4: deploy-managed-mods.sh check"
bash "$DEPLOY" check || fail=1
[ "$fail" -eq 0 ] && echo "install: done. Run /reload-plugins in open sessions; new sessions load the mods at start."
exit "$fail"
