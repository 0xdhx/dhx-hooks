#!/usr/bin/env bash
# tests/probes/lib/cp-deref-tolerate-dangling.sh
#
# cp_deref_tolerate_dangling SRC DST — `cp -rL SRC DST`, except that a DANGLING
# symlink under SRC is skipped with a NOTE instead of failing the copy.
#
# WHY: the installed-plugins natural-heal probes build their sandbox by
# dereferencing a live lane's plugins/. A stray atomic-write temp file mirrored
# as a symlink whose target is gone (lane b, known_marketplaces.json.tmp.fVFLy9,
# 2026-09-15) made `cp -rL` exit 1, so all three probes reported setup_failure on
# that lane and could never observe anything. GNU cp keeps copying past such a
# link and only reports it, so the copy is complete except for links that have
# nothing to copy.
#
# Contract: returns 0 when cp succeeded, or when EVERY error cp printed is a
# `cannot stat` for a path that is a dangling symlink under SRC (each one named on
# stdout as a NOTE). Any other error — a permission failure, a full disk, a
# symlink loop — returns cp's own rc with its stderr replayed, so a real sandbox
# defect still fails the probe.
cp_deref_tolerate_dangling() {
  local src=$1 dst=$2 err rc line path dangling
  err=$(cp -rL "$src" "$dst" 2>&1 >/dev/null); rc=$?
  [[ $rc -eq 0 ]] && return 0
  # With -L, find reports a link that resolves by its target's type; only a
  # dangling link is still type l.
  dangling=$(find -L "$src" -type l -exec realpath -ms {} + 2>/dev/null)
  if [[ -z "$err" || -z "$dangling" ]]; then
    printf '%s\n' "$err" >&2; return "$rc"
  fi
  while IFS= read -r line; do
    if [[ $line =~ ^cp:\ cannot\ stat\ \'(.*)\':\ No\ such\ file\ or\ directory$ ]]; then
      path=$(realpath -ms "${BASH_REMATCH[1]}")
      if grep -qxF -- "$path" <<<"$dangling"; then
        echo "NOTE: skipped dangling symlink $path"
        continue
      fi
    fi
    printf '%s\n' "$err" >&2; return "$rc"
  done <<<"$err"
  return 0
}
