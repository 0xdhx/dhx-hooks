#!/usr/bin/env bash
# check-mods.sh — the three gates for every mod under mods/ (the dhx-mods managed marketplace
# source, deployed root-owned to /opt/dhx-mods by scripts/deploy-managed-mods.sh):
#   1. claude plugin validate <mod>     what the engine would refuse
#   2. tsc -p <generated tsconfig>      against THIS build's claude-code.d.ts
#   3. claude plugin test <mod>         the mod's *.test.ts(x)
#   4. mutants (only a mod with tests/mod-mutants/<mod>.json): every check the spec removes, one
#      at a time from a scratch copy, must red gate 3's suite (scripts/lib/mod-mutants.py)
#
# usage: scripts/check-mods.sh [<mod-name>...]        (default: every mods/*/ with a plugin.json)
#        scripts/check-mods.sh --tsc-only <mod-name>...   gate 2 alone, on a scratch copy of each mod
#        (2026-12-10: scripts/verify-cache-hold-surface.sh compiles cache-hold against each new build's
#        declarations at update time; exit 0 compiles, 1 a type error, 2 the stage could not run)
#        scripts/check-mods.sh --no-mutants <mod-name>...  gates 1 to 3, about 10 s a mod; the mutants of one
#        mod can take 10 minutes (2026-12-12: scripts/lane-gate.py runs this for a mod a lane changed)
#
# ROOT. DHX_MODS_ROOT names another folder of plugins under the repo to gate the same way (default
# `mods`); scripts/check-mod-examples.sh sets it to `mod-examples`, the never-deployed playground
# examples. Gate 4 reads its specs from tests/mod-mutants/ for `mods`, from <root>/mutants/ otherwise.
#
# TYPES. The engine writes claude-code.d.ts when the plugin-authoring skill loads, into this
# process's bundled-skills folder; there is no command that lays it. Point DHX_CC_TYPES at it, or
# let this script take the newest one written for $CC_VER (default: the newest installed build).
# The tsconfig is generated under a temp dir, never inside a mod folder: a tsconfig in mods/
# would be deployed to /opt and carry a machine-local path.
#
# Exit 0 only when every gate passes for every mod. Read-only on mods/.
set -uo pipefail
TSC_ONLY=0; [[ "${1:-}" == --tsc-only ]] && { TSC_ONLY=1; shift; }
MUTANTS=1; [[ "${1:-}" == --no-mutants ]] && { MUTANTS=0; shift; }
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERS="$HOME/.local/share/claude/versions"
CC_VER="${CC_VER:-$(ls "$VERS" | sort -V | tail -1)}"
BIN="$VERS/$CC_VER"
[[ $TSC_ONLY -eq 1 || -x "$BIN" ]] || { echo "check-mods: no CC build at $BIN" >&2; exit 2; }

TYPES="${DHX_CC_TYPES:-}"
if [[ -z "$TYPES" ]]; then
  TYPES=$(ls -t /tmp/claude-*/claude-*/bundled-skills/"$CC_VER"/*/plugin-authoring/types/claude-code.d.ts 2>/dev/null | head -1)
fi
[[ -f "$TYPES" ]] || { echo "check-mods: no claude-code.d.ts for $CC_VER — load the plugin-authoring skill once, or set DHX_CC_TYPES" >&2; exit 2; }
command -v tsc >/dev/null || { echo "check-mods: tsc not on PATH" >&2; exit 2; }
ROOT="${DHX_MODS_ROOT:-mods}"
[[ "$ROOT" != */* && -d "$REPO/$ROOT" ]] || { echo "check-mods: DHX_MODS_ROOT=$ROOT is not a folder at the repo top" >&2; exit 2; }

mods=("$@")
if [[ ${#mods[@]} -eq 0 ]]; then
  for d in "$REPO/$ROOT"/*/; do [[ -f "$d.claude-plugin/plugin.json" ]] && mods+=("$(basename "$d")"); done
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail=0
for m in "${mods[@]}"; do
  dir="$REPO/$ROOT/$m"
  [[ -d "$dir" ]] || { echo "check-mods: no mod at $dir" >&2; exit 2; }
  if [[ $TSC_ONLY -eq 1 ]]; then
    mkdir -p "$TMP/src" && cp -r "$dir" "$TMP/src/$m" || { echo "check-mods: cannot copy $m to scratch" >&2; exit 2; }
    dir="$TMP/src/$m"
  fi
  echo "== $m (CC $CC_VER)"
  if [[ $TSC_ONLY -eq 1 ]]; then :
  elif out=$("$BIN" plugin validate "$dir" 2>&1); then echo "  validate: pass"; else echo "  validate: FAIL"; echo "$out" | sed 's/^/    /'; fail=1; fi
  paths=("$TYPES" "$dir/hooks"); for sub in types test; do [[ -d "$dir/$sub" ]] && paths+=("$dir/$sub"); done
  inc=$(printf '%s\n' "${paths[@]}" | jq -R . | jq -sc .)
  jq -n --argjson inc "$inc" '{compilerOptions:{target:"es2023",lib:["es2023"],types:[],module:"esnext",moduleResolution:"bundler",
    strict:true,noUncheckedIndexedAccess:true,noEmit:true,skipLibCheck:true,allowImportingTsExtensions:true,
    jsx:"react",jsxFactory:"h",jsxFragmentFactory:"Fragment"},include:$inc}' > "$TMP/tsconfig.$m.json"
  if out=$(tsc -p "$TMP/tsconfig.$m.json" 2>&1); then echo "  tsc: rc=0"; else echo "  tsc: FAIL"; echo "$out" | sed 's/^/    /' | head -40; fail=1; fi
  [[ $TSC_ONLY -eq 1 ]] && continue
  if out=$("$BIN" plugin test "$dir" 2>&1); then echo "  test: $(echo "$out" | tail -1)"; else echo "  test: FAIL"; echo "$out" | sed 's/^/    /' | tail -40; fail=1; fi
  spec="$REPO/tests/mod-mutants/$m.json"; [[ "$ROOT" == mods ]] || spec="$REPO/$ROOT/mutants/$m.json"
  if [[ -f "$spec" && $MUTANTS -eq 1 ]]; then
    if out=$(python3 -I "$REPO/scripts/lib/mod-mutants.py" "$dir" "$spec" "$BIN" 2>&1); then echo "$out" | tail -1 | sed 's/^ *mutants:/  mutants:/'
    else echo "  mutants: FAIL"; echo "$out"; fail=1; fi
  fi
done
exit $fail
