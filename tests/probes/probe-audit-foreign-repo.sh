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
#   checks/unit/probe-pwd-mktemp.sh  gated mktemp with a template inside the clone      → fails in R
#   checks/unit/probe-abs-mktemp.sh  the same by /usr/bin/mktemp                         → fails in R
#   checks/unit/probe-ignored-write.sh  writes under a git-ignored dir of the clone      → RED (R)
#   checks/unit/probe-zero-tally.sh  exit 0, prints only `PASS: 0 assertions`           → RED (R)
#   checks/unit/probe-swallow-dial.sh  swallows a failed mktemp AND dials the bus trap → RED (swallowed)
#   checks/int/probe-clean.sh      a gated top-level mktemp                             → ok
#   checks/int/probe-libbuilt.sh   X=$(mkfx), mkfx in checks/lib/fx.sh runs mktemp     → RED (T) with
#                                  --src-glob 'checks/lib/*.sh'; ok without it (the seam governs)
#   checks/js/test-node.cjs        node, prints PASS                                    → partial (R only)
#   checks/js/test-hollow.cjs      node, prints nothing, exit 0                         → RED (R)
#   checks/int/probe-excluded.sh   writes into its clone and fails if it ever runs      → never run
# then a second run that is GREEN and names the partial case, the usage refusals (an untracked
# case, a case with no runner, a remapped .sh, a path escaping the repo, an all-excluded list,
# --cases-file without --repo), --exclude in the default hooks-layout mode, and the user bus:
#   checks/int/probe-bus.sh        reads the user service manager twice, by env (`systemctl --user
#                                  is-system-running`) and by path (an AUTH dial of
#                                  /run/user/$UID/bus) → reaches neither under the audit, in any
#                                  pass, and is a named skip; a positive control first shows the
#                                  same case reaching it under the pre-2026-10-15 bwrap flags
#                                  (where no user bus answers here, those checks are SKIP);
# and the other spawners a socket path reaches:
#   checks/int/probe-spawners.sh   reads a tmux server (`list-sessions`, by -S path and by the
#                                  default socket), the Docker daemon (`docker version`, by -H path
#                                  and by env) and WSL interop (a connect that sends nothing, which
#                                  a live server holds open) → reaches none under the audit, in any
#                                  pass; pass R logs each one's trap and the skip line names it.
#                                  The positive control under the old flags shows which answer this
#                                  host; one that does not is SKIP.
# and the RAM scratch (2026-10-19):
#   checks/int/probe-fs.sh         prints its cwd (its clone's root) and that dir's filesystem type → in
#                                  every pass the clone sits under the run's own RAM mount point
#                                  (audit-probe-fixtures-ram.* in TMPDIR), on tmpfs, never under the
#                                  on-disk --out, and --out holds no clone or snapshot of a passing
#                                  case; --scratch-dir DIR puts it under DIR and the GREEN line says so;
#                                  a --scratch-max too small for one case is UNVERIFIED naming the need;
#                                  one that fits fewer workers than -j lowers -j, named on the last
#                                  line and in scratch.txt; no run leaves a mount point behind; and a
#                                  case list and an exclude list given as pipes (process substitutions,
#                                  as cross-repo's wrapper passes them) still reach the engine inside the
#                                  layer: GREEN over the listed case, the excluded one named.
# Nothing here starts a unit, a container, a tmux window or a Windows process: every read is a query.
# Where bwrap cannot run, the audit cannot either: recorded as SKIP, never PASS.
#
# Backs docs/decisions.md 2026-10-15 "audit-probe-fixtures.sh audits a foreign repo" row and the two
# 2026-10-15 rows that cut out-of-sandbox spawners (the user service manager; Docker, tmux, interop).
# SAFE_FOR_LIVE: yes   (everything runs in mktemp repos; the audit clones THOSE repos under bwrap)
# HERMETIC_TIER: yes   (14.8 s standalone at load 1.0 on 2026-10-19 with the RAM-scratch runs; 36 s at load 14 on
#                      2026-10-18, before the engine's start-up socket scan was fixed)
# SUITE_TIMEOUT: 60   (four times the 14.8 s measured 2026-10-19: the runner does not stretch its 30 s default below
#                      32 cores' load, the gap that refused unrelated commits on 2026-10-18)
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
# An explicit template inside the writable clone escapes a read-only /tmp; pass R must fail it too,
# by PATH and by absolute path (close-review round 1 of the cross-repo audit brief, 2026-10-15).
# Where the mktemp succeeds (pass T and M, by design) the case exits 0: a non-zero exit there would be
# a traced pass stopping early, UNVERIFIED since 2026-12-12. A pass-R leak is still caught twice: the
# case reads RED (exit 0 after a traced mktemp) and the MKTEMP_SUCCEEDED check below finds R.log's marker.
sh_case unit/probe-pwd-mktemp.sh 'D=$(mktemp -d "$PWD/.alloc.XXXXXX" 2>/dev/null) || { echo "FAIL fixture setup: mktemp failed"; exit 1; }
echo "MKTEMP_SUCCEEDED $D"; rmdir "$D"; exit 0'
sh_case unit/probe-abs-mktemp.sh 'D=$(/usr/bin/mktemp -d "$PWD/.alloc.XXXXXX" 2>/dev/null) || { echo "FAIL fixture setup: mktemp failed"; exit 1; }
echo "MKTEMP_SUCCEEDED $D"; rmdir "$D"; exit 0'
# A write to a git-ignored path is still a write into the checkout (same review).
sh_case unit/probe-ignored-write.sh 'mkdir -p ignored && echo leak > ignored/leaked.txt
echo "FAIL: wrote an ignored file"; exit 1'
printf 'ignored/\n' > "$F/.gitignore"
# A tally that counts zero is not an assertion marker (same review: `PASS: 0 assertions` read as one).
sh_case unit/probe-zero-tally.sh 'echo "PASS: 0 assertions"'
# Round 2 of the same review: other zero-tally shapes, a bare nonzero count, and an index-flag write.
sh_case unit/probe-zero-tally-00.sh 'echo "PASS: 00 assertions"'
sh_case unit/probe-zero-tally-ok.sh 'echo "OK: 0 tests"'
sh_case unit/probe-count-only.sh 'echo "3 assertions"'
sh_case unit/probe-index-flag.sh 'git update-index --assume-unchanged notes/guide.md
echo "FAIL: flagged an index entry"; exit 1'
# Round 3 of the same review: a swallowed setup that ALSO dials a trapped spawner socket (the per-pass
# bus trap at /run/user/$UID/bus, mounted on every host) is still RED, never a named skip.
sh_case unit/probe-swallow-dial.sh 'D=$(mktemp -d 2>/dev/null)
python3 -I -c "import os, socket
s = socket.socket(socket.AF_UNIX); s.settimeout(3)
try: s.connect(\"/run/user/%d/bus\" % os.getuid())
except OSError: pass"
echo "PASS: 1"'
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
sh_case int/probe-bus.sh 'st=$(timeout 10 systemctl --user is-system-running 2>&1)
case "$st" in initializing|starting|running|degraded|maintenance|stopping) echo "BUS-REACHED env: $st" ;;
  *) echo "BUS-UNREACHED env: ${st:0:80}" ;; esac
r=$(timeout 10 python3 -I -c "
import os, socket
s = socket.socket(socket.AF_UNIX); s.settimeout(5)
try:
    s.connect(\"/run/user/%d/bus\" % os.getuid())
    s.sendall(b\"\\0AUTH EXTERNAL \" + str(os.getuid()).encode().hex().encode() + b\"\\r\\n\")
    print(s.recv(256).decode(errors=\"replace\").strip() or \"EMPTY\")
except OSError as e:
    print(e)
" 2>&1)
case "$r" in OK*) echo "BUS-REACHED path: ${r:0:40}" ;; *) echo "BUS-UNREACHED path: ${r:0:80}" ;; esac
echo "PASS: 1"'
# Reads only: `tmux list-sessions`, `docker version`, and an interop connect that sends nothing
# (a live interop server holds it open; the audit's trap closes it).
cat > "$F/checks/int/probe-spawners.sh" <<'CASE'
#!/usr/bin/env bash
set -uo pipefail
say() { if [ "$2" = 0 ] && [ -n "$4" ]; then echo "SPAWNER-REACHED $1: ${4:0:60}"; else echo "SPAWNER-UNREACHED $1: ${4:0:80}"; fi; }
if type -P tmux >/dev/null; then
  o=$(timeout 10 tmux -S "/tmp/tmux-$(id -u)/default" list-sessions 2>&1); say "tmux path" $? - "$o"
  o=$(timeout 10 tmux list-sessions 2>&1); say "tmux env" $? - "$o"
fi
if type -P docker >/dev/null; then
  o=$(timeout 15 docker -H unix:///var/run/docker.sock version --format '{{.Server.Version}}' 2>&1); say "docker path" $? - "$o"
  o=$(timeout 15 docker version --format '{{.Server.Version}}' 2>&1); say "docker env" $? - "$o"
fi
timeout 30 python3 -I -c '
import glob, os, socket
def held(p):
    s = socket.socket(socket.AF_UNIX); s.settimeout(2)
    try:
        s.connect(p)
        try: return "EOF" if not s.recv(64) else "DATA"
        except socket.timeout: return "HELD"
    except OSError as e: return str(e)
    finally: s.close()
e = os.environ.get("WSL_INTEROP")
r = held(e) if e else "WSL_INTEROP unset"
print(("SPAWNER-REACHED" if r == "HELD" else "SPAWNER-UNREACHED") + " interop env: " + r)
r = "no /run/WSL socket"
for p in sorted(glob.glob("/run/WSL/*_interop")):
    r = held(p)
    if r == "HELD": break
print(("SPAWNER-REACHED" if r == "HELD" else "SPAWNER-UNREACHED") + " interop path: " + r)
'
echo "PASS: 1"
CASE
sh_case int/probe-fs.sh 'echo "CLONE-PWD $PWD"; echo "CLONE-FS $(stat -f -c %T .)"
echo "PASS: 1"'
printf 'console.log("  PASS: node case");\n' > "$F/checks/js/test-node.cjs"
printf 'process.exitCode = 0;\n' > "$F/checks/js/test-hollow.cjs"
( cd "$F" && git init -q && git config user.email probe@example.invalid && git config user.name probe \
  && git add -A && git commit -q -m planted ) || { echo "FAIL fixture setup: could not commit $F"; exit 1; }
F_HEAD=$(git -C "$F" rev-parse HEAD)

printf '%s\n' '# cases, as a caller would discover them' checks/unit/probe-leaky.sh checks/unit/probe-hollow.sh \
  checks/unit/probe-pwd-mktemp.sh checks/unit/probe-abs-mktemp.sh checks/unit/probe-ignored-write.sh checks/unit/probe-zero-tally.sh checks/unit/probe-zero-tally-00.sh checks/unit/probe-zero-tally-ok.sh \
  checks/unit/probe-count-only.sh checks/unit/probe-index-flag.sh checks/unit/probe-swallow-dial.sh \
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
for mk in probe-pwd-mktemp.sh probe-abs-mktemp.sh; do
  expect "checks/unit/$mk" ok "exits 1 under rotmp" "an explicit-template mktemp inside the clone fails under pass R"
  if grep -q MKTEMP_SUCCEEDED "$OUT/checks/unit/$mk/R.log" 2>/dev/null; then
    bad "[$mk] pass R let a mktemp succeed" "$(grep MKTEMP_SUCCEEDED "$OUT/checks/unit/$mk/R.log")"
  elif grep -q 'FAIL fixture setup: mktemp failed' "$OUT/checks/unit/$mk/R.log" 2>/dev/null; then
    ok "[$mk] pass R failed the mktemp (PATH and /usr/bin forms are one case each)"
  else bad "[$mk] pass R log shows neither outcome" "$(head -c 300 "$OUT/checks/unit/$mk/R.log" 2>/dev/null)"; fi
done
expect checks/unit/probe-ignored-write.sh RED "wrote into the clone"   "a write to a git-ignored path in the clone: RED"
expect checks/unit/probe-zero-tally.sh RED  "a probe that checks nothing" "a zero tally ('PASS: 0 assertions') is not an assertion: RED"
expect checks/unit/probe-zero-tally-00.sh RED "a probe that checks nothing" "a zero tally with a padded zero ('PASS: 00 assertions'): RED"
expect checks/unit/probe-zero-tally-ok.sh RED "a probe that checks nothing" "a zero tally under OK ('OK: 0 tests'): RED"
expect checks/unit/probe-count-only.sh ok   "asserts"                   "a bare nonzero assertion count ('3 assertions') is a marker: ok"
expect checks/unit/probe-index-flag.sh RED  "wrote into the clone"      "an index-flag change (assume-unchanged) is a clone change: RED"
expect checks/unit/probe-swallow-dial.sh RED "a failed setup was swallowed" "a swallowed setup that also dialed a trapped spawner is RED, not a skip"
expect checks/int/probe-clean.sh    ok      "clone untouched"           "a gated mktemp: ok"
expect checks/int/probe-libbuilt.sh RED     "fx.sh:1"                   "--src-glob makes a lib's \$( ) builder probe-owned: pass T reds it"
expect checks/js/test-node.cjs      partial "pass R only (node case"    "a node case: pass R only, its limitation stated, never ok"
expect checks/js/test-hollow.cjs    RED     "a probe that checks nothing" "a node case that asserts nothing: RED"
if [[ -z "$(verdict checks/int/probe-excluded.sh "$OUT/summary.txt")" && ! -e "$OUT/checks/int/probe-excluded.sh" ]] \
   && ! grep -rqs 'excluded case ran' "$OUT"; then
  ok "[probe-excluded.sh] the excluded case never ran: no verdict, no output dir, no trace of its run"
else bad "[probe-excluded.sh] the excluded case ran" "$(verdict checks/int/probe-excluded.sh "$OUT/summary.txt")"; fi
last=$(tail -n1 "$W/audit.log")
[[ "$last" == "audit-probe-fixtures: RED — 10 of 15 probes defective"*"(1 pass R only, passes T and M not run: checks/js/test-node.cjs)"*"(1 excluded, not run: checks/int/probe-excluded.sh)"* ]] \
  && ok "the RED line counts fifteen cases and names the partial and the excluded one" || bad "the RED line names partial + excluded" "got: $last"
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
{ mkdir -p "$L/scripts/lib" && cp "$REPO/scripts/lib/probe-budget.sh" "$L/scripts/lib/"; } || { echo "FAIL fixture setup: could not copy scripts/lib/probe-budget.sh"; exit 1; }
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

# The user bus. The positive control runs the planted case under the bwrap flags the audit used
# before 2026-10-15 (BW above: `/` read-only, nothing hidden); the audit itself must cut both reads.
ctl=$(cd "$F" && "${BW[@]}" --chdir "$F" bash checks/int/probe-bus.sh 2>&1)
if [[ "$ctl" != *"BUS-REACHED path"* ]]; then
  echo "SKIP [bus] no user bus answers on this host, so the planted case cannot show the audit hides it: $(tr '\n' ' ' <<<"$ctl" | cut -c1-160)"
else
  ok "[bus] positive control: under the old flags the planted case reaches the user bus by path"
  OUT4="$W/out4"
  bash "$AUDIT" --repo "$F" -j 1 --out "$OUT4" checks/int/probe-bus.sh > "$W/audit4.log" 2>&1
  rc4=$?; last4=$(tail -n1 "$W/audit4.log"); b="$OUT4/checks/int/probe-bus.sh"
  logs=$(cat "$b/R.log" "$b/T.log" "$b/M.log" 2>/dev/null)
  if [[ "$logs" != *"BUS-REACHED"* && $(grep -c '^BUS-UNREACHED path' <<<"$logs") -eq 3 && $(grep -c '^BUS-UNREACHED env' <<<"$logs") -eq 3 ]]; then
    ok "[bus] under the audit the case reaches the user manager in no pass, by env or by path"
  else bad "[bus] the case reached the user manager under the audit" "$(grep '^BUS-' <<<"$logs" | head -6)"; fi
  expect checks/int/probe-bus.sh skip "dialed the user service manager (pass R: " "a case that dialed the user manager is a named skip, not ok" "$OUT4/summary.txt"
  if [[ "$rc4" -eq 0 && "$last4" == "audit-probe-fixtures: GREEN — 1 probes (1 skipped in this environment, not measured: checks/int/probe-bus.sh)"* ]]; then
    ok "[bus] the GREEN line names the bus-dialing case as skipped"
  else bad "[bus] the GREEN line names the skip" "got: rc $rc4, $last4"; fi
fi

# The other spawners. The positive control, again under the old flags, shows which ones answer
# this host (tmux, docker, interop — each one that does not is SKIP); the audit must cut every one,
# by path and by env, in every pass, and name each in the case's skip line.
ctl=$(cd "$F" && timeout 120 "${BW[@]}" --chdir "$F" bash checks/int/probe-spawners.sh 2>&1)
kinds=() names=() labels=()
for k in "tmux:a tmux server:tmux" "docker:the Docker daemon:docker" "interop:WSL interop:wsl-interop"; do
  IFS=: read -r kind name label <<<"$k"
  if [[ "$ctl" == *"SPAWNER-REACHED $kind "* ]]; then
    ok "[spawners] positive control: under the old flags the planted case reaches $name ($(grep -c "^SPAWNER-REACHED $kind " <<<"$ctl") of 2 reads)"
    kinds+=("$kind"); names+=("$name"); labels+=("$label")
  else echo "SKIP [spawners] $name does not answer this host, so the planted case cannot show the audit hides it: $(grep "^SPAWNER-UNREACHED $kind " <<<"$ctl" | tr '\n' ' ' | cut -c1-160)"
  fi
done
if [[ "${#kinds[@]}" -gt 0 ]]; then
  OUT5="$W/out5"
  bash "$AUDIT" --repo "$F" -j 1 --out "$OUT5" checks/int/probe-spawners.sh > "$W/audit5.log" 2>&1
  rc5=$?; last5=$(tail -n1 "$W/audit5.log"); b="$OUT5/checks/int/probe-spawners.sh"
  logs=$(cat "$b/R.log" "$b/T.log" "$b/M.log" 2>/dev/null)
  if [[ -n "$logs" && "$logs" != *"SPAWNER-REACHED"* ]]; then
    ok "[spawners] under the audit the case reaches no spawner in any pass, by path or by env"
  else bad "[spawners] the case reached a spawner under the audit" "$(grep '^SPAWNER-REACHED' <<<"$logs" | head -6)"; fi
  v=$(verdict checks/int/probe-spawners.sh "$OUT5/summary.txt")
  for i in "${!kinds[@]}"; do
    if [[ "$v" == "skip "* && "$v" == *"${names[i]}"* ]] && grep -qx "DIAL ${labels[i]}" "$b/R.dials" 2>/dev/null; then
      ok "[spawners] pass R logged the dial of ${names[i]}'s trap, and the skip line names it"
    else bad "[spawners] ${names[i]}: a logged dial and a named skip" "got: ${v:-<no verdict line>}" "R.dials: $(sort -u "$b/R.dials" 2>/dev/null | tr '\n' ' ')"; fi
  done
  if [[ "$rc5" -eq 0 && "$last5" == "audit-probe-fixtures: GREEN — 1 probes (1 skipped in this environment, not measured: checks/int/probe-spawners.sh)"* ]]; then
    ok "[spawners] the GREEN line names the spawner-dialing case as skipped"
  else bad "[spawners] the GREEN line names the skip" "got: rc $rc5, $last5"; fi
fi

# The RAM scratch (2026-10-19). Each run gets its own TMPDIR, so a leftover mount point is countable.
ramleft() { local l; shopt -s nullglob; l=("$1"/audit-probe-fixtures-ram.*); shopt -u nullglob; echo "${#l[@]}"; }
mkdir -p "$W/t6" "$W/t7" "$W/t8" "$W/t9" "$W/t10" "$W/sd" || { echo "FAIL fixture setup: could not make the scratch-run dirs"; exit 1; }
OUT6="$W/out6"
TMPDIR="$W/t6" bash "$AUDIT" --repo "$F" -j 1 --out "$OUT6" checks/int/probe-fs.sh > "$W/audit6.log" 2>&1
rc6=$?; b="$OUT6/checks/int/probe-fs.sh"
pwds=$(cat "$b/R.log" "$b/T.log" "$b/M.log" 2>/dev/null | sed -n 's/^CLONE-PWD //p')
fss=$(cat "$b/R.log" "$b/T.log" "$b/M.log" 2>/dev/null | sed -n 's/^CLONE-FS //p' | sort -u)
under=0; for d in $pwds; do [[ "$d" == "$W/t6/audit-probe-fixtures-ram."*/work.* && "$d" != "$OUT6"* ]] && under=$((under + 1)); done
if [[ "$rc6" -eq 0 && "$under" -eq 3 && "$fss" == tmpfs ]]; then
  ok "[ram] all three passes ran in a clone under the run's RAM mount point, on tmpfs, not under the on-disk --out"
else bad "[ram] the clones must sit on the RAM scratch" "rc $rc6; fs: $fss; cwd: $(tr '\n' ' ' <<<"$pwds")" "$(tail -n2 "$W/audit6.log")"; fi
kept=$(find "$OUT6" \( -name '*.before' -o -name '*.after' -o -name 'work.*' -o -name foreign \) -print 2>/dev/null | head -3)
[[ -z "$kept" && -s "$b/R.log" ]] && ok "[ram] --out keeps the passing case's logs and no clone or snapshot of it" \
  || bad "[ram] --out holds scratch it should not" "${kept:-<no R.log>}"
[[ "$(ramleft "$W/t6")" -eq 0 ]] && ok "[ram] a GREEN run leaves no RAM mount point behind" || bad "[ram] GREEN left a mount point" "$(ls "$W/t6")"

TMPDIR="$W/t7" bash "$AUDIT" --repo "$F" -j 1 --out "$W/out7" --scratch-dir "$W/sd" checks/int/probe-fs.sh > "$W/audit7.log" 2>&1
rc7=$?; last7=$(tail -n1 "$W/audit7.log"); d7=$(sed -n 's/^CLONE-PWD //p' "$W/out7/checks/int/probe-fs.sh/R.log" 2>/dev/null)
if [[ "$rc7" -eq 0 && "$d7" == "$W/sd/work."* && "$last7" == *"(scratch on $W/sd, chosen with --scratch-dir)"* && "$(ramleft "$W/t7")" -eq 0 ]]; then
  ok "[scratch-dir] --scratch-dir puts the clones under DIR, mounts no RAM scratch, and the GREEN line names it"
else bad "[scratch-dir] --scratch-dir" "rc $rc7, cwd ${d7:-<none>}, $last7"; fi
[[ -z "$(ls -A "$W/sd")" ]] && ok "[scratch-dir] the run leaves DIR empty" || bad "[scratch-dir] DIR not emptied" "$(ls -A "$W/sd")"

# 32 MiB clears the up-front floor but not one case's measured need (its clone, six snapshots and 64 MiB of working room).
TMPDIR="$W/t8" bash "$AUDIT" --repo "$F" -j 2 --out "$W/out8" --scratch-max 33554432 checks/int/probe-fs.sh > "$W/audit8.log" 2>&1
rc8=$?; last8=$(tail -n1 "$W/audit8.log")
if [[ "$rc8" -eq 3 && "$last8" == "UNVERIFIED: scratch too small for one case: it needs "*" MiB free (RAM, cap 32 MiB bounded by --scratch-max)"*"no probe was audited"* \
      && ! -e "$W/out8/checks/int/probe-fs.sh/R.log" && "$(ramleft "$W/t8")" -eq 0 ]]; then
  ok "[too-small] a cap below one case's need is UNVERIFIED (rc 3) naming need, free and cap; no case ran, no mount point left"
else bad "[too-small] a cap below one case's need" "rc $rc8, $last8"; fi

# 100 MiB holds one case (~65 MiB) but not three.
TMPDIR="$W/t9" bash "$AUDIT" --repo "$F" -j 3 --out "$W/out9" --scratch-max 104857600 checks/int/probe-fs.sh checks/int/probe-clean.sh > "$W/audit9.log" 2>&1
rc9=$?; last9=$(tail -n1 "$W/audit9.log")
if [[ "$rc9" -eq 0 && "$last9" == "audit-probe-fixtures: GREEN — 2 probes (-j lowered 3 → 1: a case needs "*" MiB free (RAM, cap 100 MiB bounded by --scratch-max)), "* \
      && "$(cat "$W/out9/scratch.txt" 2>/dev/null)" == "-j lowered 3 → 1: "* && "$(ramleft "$W/t9")" -eq 0 ]]; then
  ok "[lowered] a cap that fits fewer workers than -j runs every case at the lower -j, named on the GREEN line and in scratch.txt"
else bad "[lowered] -j lowered to fit" "rc $rc9, $last9" "scratch.txt: $(cat "$W/out9/scratch.txt" 2>/dev/null)"; fi

# Pipes, not files: the outer layer must not drain a --cases-file or --exclude-file before the engine inside
# it reads them (2026-10-19: the first build did, and cross-repo's wrapper audited "0 given").
TMPDIR="$W/t10" bash "$AUDIT" --repo "$F" -j 2 --out "$W/out10" \
  --cases-file <(printf '%s\n' checks/int/probe-clean.sh checks/int/probe-excluded.sh) \
  --exclude-file <(printf '%s\n' probe-excluded.sh) > "$W/audit10.log" 2>&1
rc10=$?; last10=$(tail -n1 "$W/audit10.log")
if [[ "$rc10" -eq 0 && "$last10" == "audit-probe-fixtures: GREEN — 1 probes (1 excluded, not run: checks/int/probe-excluded.sh), "* ]]; then
  ok "[pipes] a case list and an exclude list given as process substitutions reach the engine inside the RAM layer"
else bad "[pipes] process-substitution lists" "rc $rc10, $last10"; fi

echo ""
echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
