#!/usr/bin/env bash
# dhx-node-run.sh — runs a JS hook under the first node that can actually start.
# Patterns: HP-088
#
# Usage (hooks.json command): bash "$HOME/.claude/hooks/dhx-node-run.sh" "$HOME/.claude/hooks/<hook>.js"
#
# Exists for hooks registered with `onFailure: "block"` (HP-088). Under that setting a hook that
# cannot start DENIES the tool call, so a bare `node` that stops resolving (an nvm version removed,
# nvm's default alias pointing at an uninstalled version) would deny every matched call in every
# session. Candidates, first hit wins:
#   1. `node` on PATH, if it is a native binary
#   2. nvm's default alias, $NVM_DIR/versions/node/v<alias>*/bin/node
#   3. the newest installed $NVM_DIR/versions/node/*/bin/node
#   4. /usr/bin/node
#   5. `node` on PATH even if it is a script (e.g. /usr/local/bin/node, the nvm shim)
# A script is tried last because the host's /usr/local/bin/node shim is executable yet exits 127
# when nvm's default alias is broken — an existence check alone would pick it over a working
# binary (2026-10-13 pre-steer review). Nothing resolves → stderr + exit 127, which under
# `onFailure: "block"` denies: the guard fails closed, never silently open.
#
# Hot path: two builtins and an exec — no fork. stdin passes through untouched (exec).
set -u

native() {  # native <path> — executable regular file that is not a #! script
  [[ -n "$1" && "$1" == /* && -f "$1" && -x "$1" ]] || return 1
  local magic=''
  LC_ALL=C read -r -n 2 magic < "$1" 2>/dev/null || true
  [[ "$magic" != '#!' ]]
}

path_node=''
IFS=: read -r -a dirs <<<"${PATH:-}"
for d in "${dirs[@]}"; do
  [[ "$d" == /* && -x "$d/node" && -f "$d/node" ]] || continue
  path_node="$d/node"; break
done
native "$path_node" && exec "$path_node" "$@"

nvm=${NVM_DIR:-$HOME/.nvm}
if [[ -r "$nvm/alias/default" ]]; then
  want=$(<"$nvm/alias/default")
  for c in "$nvm/versions/node/v${want#v}"*/bin/node; do
    native "$c" && exec "$c" "$@"
  done
fi

newest=$(ls -1d "$nvm"/versions/node/v*/bin/node 2>/dev/null | sort -V | tail -n 1)
native "$newest" && exec "$newest" "$@"

native /usr/bin/node && exec /usr/bin/node "$@"

[[ -n "$path_node" && -x "$path_node" ]] && exec "$path_node" "$@"

echo "dhx-node-run: no runnable node (PATH, $nvm, /usr/bin) — fix node from a terminal; see hooks docs/troubleshooting.md § A fail-closed guard denies every call" >&2
exit 127
