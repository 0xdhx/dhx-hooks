#!/usr/bin/env bash
# probe-audit-foreign-repo.sh — scripts/audit-probe-fixtures.sh --repo audits ANOTHER repository's
# cases, exactly the ones it is told to, and never one it was told to exclude.
#
# The live audit script is pointed at a planted repo with its own layout (no tests/probes, no
# docs/backlog.md: cases under checks/{unit,int,js}, a shared lib under checks/lib), listed through
# --cases-file with an --exclude-file keyed by basename, the way cross-repo's run-gate.sh keys its
# EXCLUDE list:
#   checks/unit/probe-leaky.sh     cd "$(mktemp -d)" unguarded, then writes            → RED (R)
#   checks/unit/probe-hollow.sh    exit 0, prints nothing                               → RED (R)
#   checks/int/probe-clean.sh      a gated top-level mktemp                             → ok
#   checks/int/probe-libbuilt.sh   X=$(mkfx), mkfx in checks/lib/fx.sh runs mktemp     → RED (T) with
#                                  --src-glob 'checks/lib/*.sh'; ok without it (the seam governs)
#   checks/js/test-node.cjs        node, prints PASS                                    → partial (R only)
#   checks/js/test-hollow.cjs      node, prints nothing, exit 0                         → RED (R)
#   checks/int/probe-excluded.sh   writes into its clone and fails if it ever runs      → never run
# then a second run that is GREEN and names the partial case, the usage refusals (an untracked
# case, a case with no runner, a remapped .sh, a path escaping the repo, an all-excluded list,
# --cases-file without --repo), and --exclude in the default hooks-layout mode.
# Where bwrap cannot run, the audit cannot either: recorded as SKIP, never PASS.
#
# Backs docs/decisions.md 2026-10-15 "audit-probe-fixtures.sh audits a foreign repo" row.
# SAFE_FOR_LIVE: yes   (everything runs in mktemp repos; the audit clones THOSE repos under bwrap)
# HERMETIC_TIER: yes   (~15 s wall, measured 2026-10-15)
set -uo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
AUDIT="$REPO/scripts/audit-probe-fixtures.sh"
PASS=0 FAIL=0
ok()  { echo "OK   $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL $1"; shift; for l in "$@"; do echo "     $l"; done; FAIL=$((FAIL + 1)); }

BW=(bwrap --unshare-pid --die-with-parent --unshare-net --ro-bind / / --dev /dev --proc /proc)
if ! type -P bwrap >/dev/null || ! "${BW[@]}" true 2>/dev/null; then
  echo "SKIP probe-audit-foreign-repo: bwrap cannot run here, so the audit it exercises cannot either"
  exit 0
fi
type -P node >/dev/null || { echo "SKIP probe-audit-foreign-repo: no node on PATH for the .cjs cases"; exit 0; }

W=$(mktemp -d)
[[ -n "$W" && -d "$W" ]] || { echo "FAIL fixture setup: mktemp -d failed for W (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$W"' EXIT
F="$W/foreign"
mkdir -p "$F/checks/unit" "$F/checks/int" "$F/checks/js" "$F/checks/lib" "$F/notes" \
  || { echo "FAIL fixture setup: could not lay out $F"; exit 1; }

printf '# foreign\n' > "$F/README.md"; printf 'guide\n' > "$F/notes/guide.md"
sh_case() { printf '#!/usr/bin/env bash\nset -uo pipefail\n%s\n' "$2" > "$F/checks/$1"; }
sh_case unit/probe-leaky.sh 'D=$(mktemp -d 2>/dev/null)
cd "$D"; echo leak > leaked-into-clone.txt
echo "PASS: 1"'
sh_case unit/probe-hollow.sh 'true'
sh_case int/probe-clean.sh 'T=$(mktemp -d) || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap '"'"'rm -rf "$T"'"'"' EXIT
echo x > "$T/f" && echo "PASS: 1"'
printf 'mkfx() { mktemp -d; }\n' > "$F/checks/lib/fx.sh"
sh_case int/probe-libbuilt.sh '. "$(dirname "$0")/../lib/fx.sh"
X=$(mkfx)
[[ -n "$X" && -d "$X" ]] || { echo "FAIL fixture setup: mkfx"; exit 1; }
echo "PASS: 1"'
sh_case int/probe-excluded.sh 'echo ran > excluded-case-ran.txt
echo "FAIL: an excluded case ran"; exit 1'
printf 'console.log("  PASS: node case");\n' > "$F/checks/js/test-node.cjs"
printf 'process.exitCode = 0;\n' > "$F/checks/js/test-hollow.cjs"
( cd "$F" && git init -q && git config user.email probe@example.invalid && git config user.name probe \
  && git add -A && git commit -q -m planted ) || { echo "FAIL fixture setup: could not commit $F"; exit 1; }
F_HEAD=$(git -C "$F" rev-parse HEAD)

printf '%s\n' '# cases, as a caller would discover them' checks/unit/probe-leaky.sh checks/unit/probe-hollow.sh \
  '' checks/int/probe-clean.sh checks/int/probe-libbuilt.sh checks/int/probe-excluded.sh \
  checks/js/test-node.cjs checks/js/test-hollow.cjs > "$W/cases.txt"
printf '%s\n' 'probe-excluded.sh   # basename-keyed, like run-gate.sh EXCLUDE' > "$W/exclude.txt"

OUT="$W/out"
bash "$AUDIT" --repo "$F" --cases-file "$W/cases.txt" --exclude-file "$W/exclude.txt" \
  --src-glob 'checks/lib/*.sh' --runner cjs=node -j 6 --out "$OUT" > "$W/audit.log" 2>&1
rc=$?
[[ -s "$OUT/summary.txt" ]] || { echo "FAIL fixture setup: the audit wrote no summary (rc $rc)"; sed 's/^/     /' "$W/audit.log"; exit 1; }

verdict() { grep -E "^(ok|skip|partial|RED|UNVERIFIED) $1:" "$2" || true; }
expect() { # expect <case> <class> <substring> <label> [summary]
  local v; v=$(verdict "$1" "${5:-$OUT/summary.txt}")
  if [[ "$v" == "$2 "* && "$v" == *"$3"* ]]; then ok "[${1##*/}] $4"
  else bad "[${1##*/}] $4" "want: $2 … $3" "got:  ${v:-<no verdict line>}"; fi
}
[[ "$rc" -eq 1 ]] && ok "the audit exits 1 (RED) over the planted foreign repo" || bad "the audit exit code" "want 1, got $rc" "$(tail -n3 "$W/audit.log")"
expect checks/unit/probe-leaky.sh   RED     "wrote into the clone"      "an unguarded cd into a failed mktemp writes into the clone: RED"
expect checks/unit/probe-hollow.sh  RED     "a probe that checks nothing" "exit 0 asserting nothing: reported, not a pass"
expect checks/int/probe-clean.sh    ok      "clone untouched"           "a gated mktemp: ok"
expect checks/int/probe-libbuilt.sh RED     "fx.sh:1"                   "--src-glob makes a lib's \$( ) builder probe-owned: pass T reds it"
expect checks/js/test-node.cjs      partial "pass R only (node case"    "a node case: pass R only, its limitation stated, never ok"
expect checks/js/test-hollow.cjs    RED     "a probe that checks nothing" "a node case that asserts nothing: RED"
if [[ -z "$(verdict checks/int/probe-excluded.sh "$OUT/summary.txt")" && ! -e "$OUT/checks/int/probe-excluded.sh" ]] \
   && ! grep -rqs 'excluded case ran' "$OUT"; then
  ok "[probe-excluded.sh] the excluded case never ran: no verdict, no output dir, no trace of its run"
else bad "[probe-excluded.sh] the excluded case ran" "$(verdict checks/int/probe-excluded.sh "$OUT/summary.txt")"; fi
last=$(tail -n1 "$W/audit.log")
[[ "$last" == "audit-probe-fixtures: RED — 4 of 6 probes defective"*"(1 pass R only, passes T and M not run: checks/js/test-node.cjs)"*"(1 excluded, not run: checks/int/probe-excluded.sh)"* ]] \
  && ok "the RED line counts six cases and names the partial and the excluded one" || bad "the RED line names partial + excluded" "got: $last"
if [[ "$(git -C "$F" rev-parse HEAD)" == "$F_HEAD" && -z "$(git -C "$F" status --porcelain)" ]]; then
  ok "the audited repo itself is untouched (same HEAD, clean status)"
else bad "the audited repo changed" "$(git -C "$F" status --porcelain | head -3)"; fi

# Run 2: no --src-glob, so the lib is not probe-owned; clean + libbuilt + node → GREEN naming the partial.
OUT2="$W/out2"
bash "$AUDIT" --repo "$F" --runner cjs=node -j 3 --out "$OUT2" \
  checks/int/probe-clean.sh checks/int/probe-libbuilt.sh checks/js/test-node.cjs > "$W/audit2.log" 2>&1
rc2=$?; last2=$(tail -n1 "$W/audit2.log")
expect checks/int/probe-libbuilt.sh ok "clone untouched" "without --src-glob the lib's mktemp is not probe source: ok" "$OUT2/summary.txt"
if [[ "$rc2" -eq 0 && "$last2" == "audit-probe-fixtures: GREEN — 3 probes (1 pass R only, passes T and M not run: checks/js/test-node.cjs), "* ]]; then
  ok "clean + partial: GREEN (exit 0), the GREEN line names the pass-R-only case"
else bad "clean + partial: GREEN naming the partial" "got: rc $rc2, $last2"; fi

# Usage refusals: each exits 2 (or 3 for nothing left to audit) before anything is cloned or run.
refuse() { # refuse <want-rc> <substring> <label> <args...>
  local want="$1" sub="$2" label="$3" v r; shift 3
  v=$(TMPDIR="$W" bash "$AUDIT" "$@" 2>&1); r=$?
  if [[ "$r" -eq "$want" && "$v" == *"$sub"* ]]; then ok "[usage] $label"
  else bad "[usage] $label" "want rc $want … $sub" "got rc $r: $v"; fi
}
refuse 2 "not tracked"            "an untracked case is refused"            --repo "$F" checks/unit/nope.sh
refuse 2 "no runner for case"     "a .cjs case with no --runner is refused" --repo "$F" checks/js/test-node.cjs
refuse 2 "cannot remap .sh"       "--runner sh=… is refused"                --repo "$F" --runner sh=dash checks/int/probe-clean.sh
refuse 2 "normalized path"        "a path escaping the repo is refused"     --repo "$F" ../foreign/checks/int/probe-clean.sh
refuse 3 "no case to audit"       "an all-excluded list is UNVERIFIED"      --repo "$F" --exclude probe-clean.sh checks/int/probe-clean.sh
refuse 2 "need --repo"            "--cases-file without --repo is refused"  --cases-file "$W/cases.txt"
shopt -s nullglob; left=("$W"/audit-probe-fixtures.*); shopt -u nullglob
[[ "${#left[@]}" -eq 0 ]] && ok "[usage] no refusal left an output dir" || bad "[usage] refusals left output dirs" "${left[@]##*/}"

# --exclude in the default (hooks-layout) mode: a copy of the live script in a repo of its own.
L="$W/legacy"
mkdir -p "$L/scripts" "$L/tests/probes" "$L/docs" || { echo "FAIL fixture setup: could not lay out $L"; exit 1; }
cp "$AUDIT" "$L/scripts/" || { echo "FAIL fixture setup: could not copy $AUDIT"; exit 1; }
printf 'x\n' > "$L/docs/backlog.md"; printf 'x\n' > "$L/docs/troubleshooting.md"
printf '#!/usr/bin/env bash\necho "PASS: 1"\n' > "$L/tests/probes/probe-a.sh"
printf '#!/usr/bin/env bash\necho ran > excluded-ran.txt\nexit 1\n' > "$L/tests/probes/probe-x.sh"
( cd "$L" && git init -q && git config user.email probe@example.invalid && git config user.name probe \
  && git add -A && git commit -q -m planted ) || { echo "FAIL fixture setup: could not commit $L"; exit 1; }
( cd "$L" && bash scripts/audit-probe-fixtures.sh --exclude probe-x.sh --out "$W/out3" ) > "$W/audit3.log" 2>&1
rc3=$?; last3=$(tail -n1 "$W/audit3.log")
if [[ "$rc3" -eq 0 && "$last3" == "audit-probe-fixtures: GREEN — 1 probes (1 excluded, not run: probe-x.sh), "* && ! -e "$W/out3/probe-x.sh" ]]; then
  ok "[default mode] --exclude drops a discovered probe unrun, and the GREEN line names it"
else bad "[default mode] --exclude" "got: rc $rc3, $last3"; fi

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
