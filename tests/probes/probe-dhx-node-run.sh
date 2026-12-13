#!/usr/bin/env bash
# probe-dhx-node-run.sh — dhx/dhx-node-run.sh picks the first node that can actually start, and
# fails with exit 127 (a denial under onFailure:"block") only when none can.
# Backs: docs/decisions.md 2026-10-13 row "dhx-key-read-guard fails closed"; HP-088.
# Run: bash tests/probes/probe-dhx-node-run.sh
# SAFE_FOR_LIVE: yes   (mktemp fixture dirs only: fake nvm trees of symlinks to the real node, a fake shim; runs the launcher under env -i with fixture PATH/NVM_DIR/HOME; writes nothing outside the mktemp dir)
set -u
HERE=$(cd "$(dirname "$0")/../.." && pwd -P)
RUN="$HERE/dhx/dhx-node-run.sh"
pass=0 fail=0
ok()  { echo "OK   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1"; fail=$((fail + 1)); }

T=$(mktemp -d "${TMPDIR:-/tmp}/probe-node-run.XXXXXX") || { echo "FAIL fixture setup: mktemp"; exit 1; }
[ -n "$T" ] && [ -d "$T" ] || { echo "FAIL fixture setup: mktemp dir"; exit 1; }
trap 'rm -rf "$T"' EXIT

REAL=$(readlink -f "$(command -v node)")
# A shim first on PATH (the daily selftest timer's PATH resolves /usr/local/bin/node, a script that
# execs nvm's default) is not the binary; ask the node it starts for its own path (2026-12-13).
if [ -n "$REAL" ] && [ "$(head -c 4 "$REAL" | od -An -c | tr -d ' ')" != '177ELF' ]; then
  N=$("$REAL" -p process.execPath 2>/dev/null) && [ -n "$N" ] && REAL=$(readlink -f "$N")
fi
if [ -z "$REAL" ] || [ "$(head -c 4 "$REAL" | od -An -c | tr -d ' ')" != '177ELF' ]; then
  echo "FAIL fixture setup: no native node binary on PATH ($REAL)"; exit 1
fi
if [ -e /usr/bin/node ]; then
  echo "FAIL fixture setup: /usr/bin/node exists, so the no-node cases cannot be built"; exit 1
fi
BASH_BIN=$(command -v bash)
SYS=/usr/bin:/bin

mkdir -p "$T/real" "$T/shim" "$T/empty"
ln -s "$REAL" "$T/real/node"
printf '#!/bin/sh\necho "shim: alias broken" >&2\nexit 127\n' > "$T/shim/node"; chmod +x "$T/shim/node"
printf 'process.stdout.write(process.argv0 + "|" + require("fs").readFileSync(0, "utf8"))\n' > "$T/t.js"
mk_nvm() {  # mk_nvm <dir> <alias> <version>...
  local d=$1 a=$2; shift 2
  mkdir -p "$d/alias"; printf '%s\n' "$a" > "$d/alias/default"
  local v; for v in "$@"; do mkdir -p "$d/versions/node/$v/bin"; ln -s "$REAL" "$d/versions/node/$v/bin/node"; done
}
mk_nvm "$T/nvm1" 24 v20.1.0 v24.0.0
mk_nvm "$T/nvm2" 99 v9.0.0 v10.0.0 v24.0.0

run() {  # run <PATH> <NVM_DIR> — sets OUT, ERR, RC
  OUT=$(printf 'payload' | env -i HOME="$T/empty" PATH="$1" NVM_DIR="$2" "$BASH_BIN" "$RUN" "$T/t.js" 2>"$T/err"); RC=$?
  ERR=$(cat "$T/err")
}

run "$T/real:$SYS" "$T/empty"
[ "$RC" = 0 ] && [ "$OUT" = "$T/real/node|payload" ] && ok "native node on PATH runs, stdin passes through" \
  || bad "native node on PATH: rc=$RC out=$OUT err=$ERR"

run "$T/shim:$SYS" "$T/nvm1"
[ "$RC" = 0 ] && [ "$OUT" = "$T/nvm1/versions/node/v24.0.0/bin/node|payload" ] \
  && ok "broken shim first on PATH is skipped for nvm's default alias" \
  || bad "shim + nvm alias: rc=$RC out=$OUT err=$ERR"

run "$T/shim:$SYS" "$T/nvm2"
[ "$RC" = 0 ] && [ "$OUT" = "$T/nvm2/versions/node/v24.0.0/bin/node|payload" ] \
  && ok "alias names an uninstalled version → newest installed by version order (v24 over v9)" \
  || bad "broken alias → newest: rc=$RC out=$OUT err=$ERR"

run "$T/shim:$SYS" "$T/empty"
[ "$RC" = 127 ] && [[ "$ERR" == *"shim: alias broken"* ]] \
  && ok "no native candidate → the script on PATH is still tried last" \
  || bad "last-resort script: rc=$RC err=$ERR"

run "$SYS" "$T/empty"
[ "$RC" = 127 ] && [[ "$ERR" == *"dhx-node-run: no runnable node"* ]] \
  && ok "no node anywhere → exit 127 with the recovery pointer" \
  || bad "no node: rc=$RC err=$ERR"

# Negative control: without the native check, the shim on PATH would win the second case.
sed 's/^native "\$path_node" && exec/[[ -x "$path_node" ]] \&\& exec/' "$RUN" > "$T/mutant.sh"
if cmp -s "$RUN" "$T/mutant.sh"; then bad "negative control: mutation did not apply"
else
  OUT=$(printf 'payload' | env -i HOME="$T/empty" PATH="$T/shim:$SYS" NVM_DIR="$T/nvm1" "$BASH_BIN" "$T/mutant.sh" "$T/t.js" 2>/dev/null); RC=$?
  [ "$RC" = 127 ] && ok "negative control: an existence-only check picks the broken shim (rc 127)" \
    || bad "negative control: mutant rc=$RC out=$OUT"
fi

echo "$pass passed, $fail failed"
[ "$fail" = 0 ]
