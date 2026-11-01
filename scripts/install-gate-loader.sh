#!/usr/bin/env bash
# scripts/install-gate-loader.sh — install or check the commit-gate loader in this repo's common .git/hooks.
#
#   install-gate-loader.sh install   copy HEAD's scripts/hooks/gate-loader.sh to .git/hooks/pre-commit and
#                                    .git/hooks/pre-merge-commit (committed bytes, never the working tree's)
#   install-gate-loader.sh check     one line per hook: LOADER (matches HEAD), STALE (a loader that differs from
#                                    HEAD's — reinstall), LINK (the old link to the dispatcher), FOREIGN, MISSING;
#                                    exit 0 only when both are LOADER
#
# install replaces only: a missing hook, a link that resolves to this repo's scripts/hooks/pre-commit (the
# dispatcher link install-hooks.sh makes), or an older copy of the loader (first line of its header matches).
# Anything else is FOREIGN and refused, as install-hooks.sh refuses to clobber. Why the loader exists:
# scripts/hooks/gate-loader.sh header; docs/decisions.md 2026-10-31 "commit gate runs from a base-commit snapshot".

set -uo pipefail
MODE="${1:-}"
case "$MODE" in install|check) ;; *) echo "usage: install-gate-loader.sh install|check" >&2; exit 2 ;; esac
top="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "install-gate-loader: not in a git work tree" >&2; exit 2; }
common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || { echo "install-gate-loader: no git dir" >&2; exit 2; }
want="$(git -C "$top" show HEAD:scripts/hooks/gate-loader.sh 2>/dev/null)" \
  || { echo "install-gate-loader: HEAD has no scripts/hooks/gate-loader.sh — commit it first" >&2; exit 2; }
SIG='# scripts/hooks/gate-loader.sh — the installed pre-commit and pre-merge-commit hook of this repo.'

state() {   # state <path> → LOADER | STALE | LINK | FOREIGN | MISSING
  local f="$1"
  if [ -L "$f" ]; then
    [ "$(readlink -f "$f" 2>/dev/null)" = "$(readlink -f "$top/scripts/hooks/pre-commit" 2>/dev/null)" ] && echo LINK || echo FOREIGN
  elif [ -f "$f" ]; then
    if [ "$(cat "$f")" = "$want" ]; then echo LOADER
    elif [ "$(sed -n 2p "$f")" = "$SIG" ]; then echo STALE
    else echo FOREIGN; fi
  else echo MISSING; fi
}

rc=0
for h in pre-commit pre-merge-commit; do
  f="$common/hooks/$h"; s="$(state "$f")"
  if [ "$MODE" = check ]; then
    echo "$h: $s"; [ "$s" = LOADER ] || rc=1; continue
  fi
  case "$s" in
    LOADER) echo "$h: already the loader" ;;
    FOREIGN) echo "install-gate-loader: $f is not ours ($(readlink "$f" 2>/dev/null || echo 'a regular file')) — refusing to clobber" >&2; rc=1 ;;
    *) tmp="$f.gate-loader.$$"
       if printf '%s\n' "$want" > "$tmp" && chmod 755 "$tmp" && mv -f "$tmp" "$f"; then echo "$h: installed the loader (was $s)"
       else echo "install-gate-loader: could not write $f" >&2; rc=1; fi ;;
  esac
done
exit "$rc"
