#!/usr/bin/env bash
# check-mod-examples.sh — gates for mod-examples/, the NEVER-DEPLOYED playground example plugins.
#   1-4. scripts/check-mods.sh with DHX_MODS_ROOT=mod-examples: validate, tsc against this build's
#        claude-code.d.ts, claude plugin test, and the mutants under mod-examples/mutants/
#   5.   scripts/lib/mod-examples-check.py: mod-examples/manifest.json against the tree, the guide's
#        covers keys and the survey's idea rows (cross-repo), and each example's passing test titles
#
# usage: scripts/check-mod-examples.sh [--record] [--no-cross-repo]
#   --record         also write mod-examples/results/<CC version>.json (what each test asserted, on
#                    which surface, on which build)
#   --no-cross-repo  skip the guide and survey link checks, saying so
#
# Same TYPES / CC_VER resolution as check-mods.sh (DHX_CC_TYPES, CC_VER). Nothing here deploys:
# deploy-managed-mods.sh archives mods/ alone. Exit 0 every gate passes · 1 a gate failed · 2 not run.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERS="$HOME/.local/share/claude/versions"
CC_VER="${CC_VER:-$(ls "$VERS" | sort -V | tail -1)}"
BIN="$VERS/$CC_VER"
TYPES="${DHX_CC_TYPES:-}"
if [[ -z "$TYPES" ]]; then
  TYPES=$(ls -t /tmp/claude-*/claude-*/bundled-skills/"$CC_VER"/*/plugin-authoring/types/claude-code.d.ts 2>/dev/null | head -1)
fi
for a in "$@"; do [[ "$a" == --record || "$a" == --no-cross-repo ]] || { echo "check-mod-examples: unknown argument $a" >&2; exit 2; }; done

DHX_MODS_ROOT=mod-examples CC_VER="$CC_VER" DHX_CC_TYPES="$TYPES" bash "$REPO/scripts/check-mods.sh"
rc=$?
[[ $rc -eq 0 ]] || { echo "check-mod-examples: check-mods.sh rc=$rc; manifest check not run" >&2; exit $rc; }
echo "== manifest (CC $CC_VER)"
python3 -I "$REPO/scripts/lib/mod-examples-check.py" "$REPO" "$BIN" "$CC_VER" "$TYPES" "$@"
