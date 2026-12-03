#!/usr/bin/env bash
# probe-install-managed-mods-ordering.sh — the managed-mods install refuses a commit older than
# main's mods (scripts/install-managed-mods.sh step 0, `--rollback`), and `deploy-managed-mods.sh
# check` names a downgrade (`opt: OLDER`) instead of plain DRIFT.
#
# Backs: docs/decisions.md 2026-10-22 "The managed-mods install refuses a commit older than main's
# mods" row; brief .planning/backlog/2026-10-21-install-managed-mods-installs-an-older-commit-over-newer-dep.md.
#
# A fixture repo carries the code under test (copied from this tree) and a one-plugin marketplace
# cut as mods commit A, then mods commit B (plugin bytes, lock and drop-in all change), then a
# docs-only commit D on main. Every install runs as the operator would, with a logging `sudo` shim
# first on PATH and scratch /opt, /etc and policy roots. Cells:
#   [1] install at A over a B deploy: exit 1, zero sudo calls, /opt + /etc byte-identical, B named
#   [2] install at A --rollback: installs A, and says the check was skipped
#   [3] install at B, one docs-only commit behind main: installs (the path filter's positive control)
#   [4] install at D (main): installs
#   [5] main unreadable (branch renamed), [5b] main naming a missing object: refused, zero sudo
#       calls, /opt + /etc byte-identical
#   [6] usage: an unknown second argument, or three arguments, exits 2
#   [7] check with /opt from A: `opt: OLDER` naming A and listing B (not D), the corrective
#       command for main, one `differs:` line and no digest lines, the `git diff` hint that is the
#       full digest diff (and it is), exit 1
#   [8] check with /opt matching no lock (hand-edited): plain DRIFT, no OLDER, exit 1
#   [9] check with /opt from main: "matches the lock", neither OLDER nor DRIFT
#  [10] a second fixture (m1; m2 added; m2 removed with the marketplace owner renamed): `differs:`
#       names an added plugin, a removed plugin, and a marketplace-only change
#  [11] the launcher (scripts/dhx-mods-install), committed on main: print says this install puts it
#       in place and prints its long form on one line; step 3 installs the commit's bytes 0755 under
#       sudo, and leaves an identical copy alone with zero sudo calls; print then ends with the short
#       paste; check reads it as matching, not root-owned, DIFFERS or not installed (only the last
#       is not drift: the fixture's /opt is not root-owned, so check exits 1 here whatever the
#       launcher says, and the cell reads the lines); a refusal names the short paste as its
#       corrective command
#   [N] NEGATIVE CONTROL: the pre-change installer (f576132f, vendored byte-exact under
#       tests/probes/fixtures/install-managed-mods/, sha256-pinned) run as cell [1] installs A over
#       B — the fixture reproduces the 2026-10-21 rollback, so cell [1]'s refusal is the change's.
#       It runs against the fixture's CURRENT helpers, as the incident did (an old pinned installer,
#       the working tree's check), so the same run also shows check's `opt: OLDER` reaching an
#       install made by a pre-guard copy of the installer.
#
# Run: bash tests/probes/probe-install-managed-mods-ordering.sh
# SAFE_FOR_LIVE: yes   (fixture repo, /opt, /etc, policy root and CLAUDE_CONFIG_DIR all under one
#                       mktemp root, removed on exit; `sudo` is a shim that runs unprivileged and is
#                       asserted first on PATH, and every seam is asserted under that root, before
#                       any install runs; every GIT_* variable is unset first)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (~12 installs of a one-plugin fixture, a few seconds)
# CC-STDERR-EXEMPT: spawns no Claude Code child.
set -uo pipefail

for v in $(compgen -e); do case "$v" in GIT_*) unset "$v" ;; esac; done

REAL="$(cd "$(dirname "$0")/../.." && pwd -P)"
OLD_INSTALLER="$REAL/tests/probes/fixtures/install-managed-mods/install-managed-mods.f576132f.sh"
OLD_SHA256=ccd6928ed890c998c1ccd653738faa5b32d1dfe738bcabab720f15713183af1b
PASS=0
FAIL=0
ok()   { echo "OK   $1"; PASS=$((PASS + 1)); }
bad()  { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
ck()   { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "expected [$1] got [$2]"; fi; }
has()  { if grep -qF -- "$2" <<<"$1"; then ok "$3"; else bad "$3" "no [$2] in output"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$1"; then bad "$3" "[$2] in output"; else ok "$3"; fi; }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-mods-order-probe.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d under ${TMPDIR:-/tmp}"; exit 1; }
trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT

for tool in git jq node tar sha256sum; do
  command -v "$tool" >/dev/null 2>&1 || { bad "capability: $tool on PATH" "the scripts cannot run without it, so this is a FAIL, not a SKIP"; finish; }
done

R="$T/repo"
mkdir -p "$R/scripts/lib" "$R/mods/.claude-plugin" "$R/mods/m1" "$R/config/managed-settings.d" \
         "$T/bin" "$T/etc/managed-settings.d" "$T/opt" "$T/cfg" || { echo "FAIL fixture setup: mkdir"; exit 1; }
cp -p "$REAL/scripts/install-managed-mods.sh" "$REAL/scripts/deploy-managed-mods.sh" "$R/scripts/" \
  && cp -p "$REAL/scripts/lib/mods-scan.js" "$REAL/scripts/lib/mod-policy.js" "$R/scripts/lib/" \
  || { echo "FAIL fixture setup: copying the code under test"; exit 1; }
printf 'scripts/\n' > "$R/.gitignore"

export GIT_AUTHOR_NAME=probe GIT_AUTHOR_EMAIL=probe@invalid GIT_COMMITTER_NAME=probe GIT_COMMITTER_EMAIL=probe@invalid
export DHX_HOOKS_REPO="$R" DHX_MODS_OPT="$T/opt/dhx-mods" DHX_MODS_ETC="$T/etc/managed-settings.d" \
       DHX_MOD_POLICY_ROOT="$T/etc" CLAUDE_CONFIG_DIR="$T/cfg" SUDO_LOG="$T/sudo.log" \
       DHX_MODS_LAUNCHER="$T/launcher/dhx-mods-install"
OPT=$DHX_MODS_OPT ETC=$DHX_MODS_ETC
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "$SUDO_LOG"\nexec "$@"\n' > "$T/bin/sudo" && chmod 755 "$T/bin/sudo" \
  || { echo "FAIL fixture setup: sudo shim"; exit 1; }
export PATH="$T/bin:$PATH"
# The managed policy reads 'on' from the scratch root, so a drop-in install is not reverted.
echo '{"pluginConfigs":{"cc-plugin-sec-default@builtin":{"options":{"allowManagedModsOnly":true}}}}' > "$T/etc/managed-settings.json"

# Every seam under $T and the shim first on PATH — checked before any install, and before each.
seams_ok() {
  local v
  for v in "$DHX_HOOKS_REPO" "$DHX_MODS_OPT" "$DHX_MODS_ETC" "$DHX_MOD_POLICY_ROOT" "$CLAUDE_CONFIG_DIR" "$DHX_MODS_LAUNCHER"; do
    case "$v" in "$T"/*) ;; *) return 1 ;; esac
  done
  [ "$(command -v sudo)" = "$T/bin/sudo" ]
}
seams_ok || { bad "fixture setup: every seam under $T and the sudo shim first on PATH" "refusing to run an install"; finish; }

g() { git -C "$R" "$@"; }
cut_commit() {  # <plugin bytes> <drop-in value> <subject>
  printf '%s\n' "$1" > "$R/mods/m1/hook.txt"
  echo "{\"fixture\": \"$2\"}" > "$R/config/managed-settings.d/50-fixture.json"
  bash "$R/scripts/deploy-managed-mods.sh" lock >/dev/null && g add mods config && g commit -qm "$3"
}
echo '{"name": "dhx-mods", "owner": {"name": "probe"}, "plugins": [{"name": "m1", "source": "./m1"}]}' > "$R/mods/.claude-plugin/marketplace.json"
g init -q -b main && g add .gitignore && cut_commit v1 A "mods: fixture A" && A=$(g rev-parse HEAD) \
  && cut_commit v2 B "mods: fixture B" && B=$(g rev-parse HEAD) \
  && echo docs > "$R/README.md" && g add README.md && g commit -qm "docs: fixture D" && D=$(g rev-parse HEAD) \
  || { echo "FAIL fixture setup: cutting commits A, B, D"; exit 1; }
[ "$(g rev-parse --abbrev-ref HEAD)" = main ] || { echo "FAIL fixture setup: fixture HEAD is not main"; exit 1; }
BH=$(g log -1 --format=%h "$B")

extract() {  # <sha> <dir> — <sha>'s mods/ as the installer lays it out
  rm -rf "$2" && mkdir -p "$2" && g archive "$1" mods | tar -x -C "$2" --strip-components=1
}
for c in A B D; do extract "${!c}" "$T/tree-$c" || { echo "FAIL fixture setup: extracting $c"; exit 1; }; done
seed() {  # <A|B|D> — /opt and /etc as if that commit had been deployed
  rm -rf "$OPT" "$ETC" && cp -a "$T/tree-$1" "$OPT" && mkdir -p "$ETC" \
    && g show "${!1}:config/managed-settings.d/50-fixture.json" > "$ETC/50-fixture.json"
}
snap() { (cd "$T" && find opt etc -print0 | sort -z | xargs -0 sh -c 'for f; do [ -f "$f" ] && printf "%s %s\n" "$f" "$(sha256sum < "$f")" || printf "%s %s\n" "$f" "$(stat -c %a "$f")"; done' _); }
opt_is() { if diff -r "$T/tree-$1" "$OPT" >/dev/null 2>&1; then ok "$2"; else bad "$2" "/opt is not commit $1's mods/"; fi; }
etc_is() { if g show "${!1}:config/managed-settings.d/50-fixture.json" | cmp -s - "$ETC/50-fixture.json"; then ok "$2"; else bad "$2" "/etc drop-in is not commit $1's"; fi; }
sudo_calls() { [ -f "$SUDO_LOG" ] && wc -l < "$SUDO_LOG" | tr -d ' ' || echo 0; }
install() {  # <installer> <args…> → $out, $rc; the sudo log starts empty
  local s=$1; shift
  seams_ok || { bad "seams before install $*" "refusing to run it"; finish; }
  rm -f "$SUDO_LOG"
  out=$(bash "$s" "$@" 2>&1); rc=$?
}
NEW="$R/scripts/install-managed-mods.sh"

echo "--- [1] install at A over a B deploy"
seed B; before=$(snap)
install "$NEW" "$A"
ck 1 "$rc" "[1] exit 1"
ck 0 "$(sudo_calls)" "[1] zero sudo calls"
ck "$before" "$(snap)" "[1] /opt and /etc byte-identical"
has "$out" "REFUSED" "[1] says REFUSED"
has "$out" "$BH mods: fixture B" "[1] names the missing mods commit B"
hasnt "$out" "fixture D" "[1] does not list the docs-only commit D"
has "$out" "install main instead: bash <(git -C $R show ${D:0:12}:scripts/install-managed-mods.sh) ${D:0:12}" "[1] prints the corrective command for main, one line"
hasnt "$out" "step 1:" "[1] reaches no step"

echo "--- [2] install at A --rollback"
seed B
install "$NEW" "$A" --rollback
has "$out" "--rollback — the check for newer mods commits on main is skipped" "[2] says the check was skipped"
has "$out" "step 1: installing" "[2] step 1 installs"
opt_is A "[2] /opt is A"
etc_is A "[2] /etc drop-in is A's"

echo "--- [3] install at B (main is D, docs only)"
seed A
install "$NEW" "$B"
hasnt "$out" "REFUSED" "[3] not refused"
has "$out" "step 1: installing" "[3] step 1 installs"
opt_is B "[3] /opt is B"
etc_is B "[3] /etc drop-in is B's"

echo "--- [4] install at D (main)"
seed A
install "$NEW" "$D"
hasnt "$out" "REFUSED" "[4] not refused"
opt_is D "[4] /opt is D"

echo "--- [5] main unreadable"
seed A; before=$(snap)
g branch -m main trunk
install "$NEW" "$B"
g branch -m trunk main
ck 1 "$rc" "[5] exit 1"
ck 0 "$(sudo_calls)" "[5] zero sudo calls"
has "$out" "cannot compare" "[5] says it cannot compare with main"
ck "$before" "$(snap)" "[5] /opt and /etc byte-identical"
echo "--- [5b] main names a missing object"
seed A; before=$(snap)
printf '%s\n' 0123456789abcdef0123456789abcdef01234567 > "$R/.git/refs/heads/main"
install "$NEW" "$B"
printf '%s\n' "$D" > "$R/.git/refs/heads/main"
ck 1 "$rc" "[5b] exit 1"
ck 0 "$(sudo_calls)" "[5b] zero sudo calls"
has "$out" "cannot compare" "[5b] says it cannot compare with main"
hasnt "$out" "step 1:" "[5b] reaches no step"
ck "$before" "$(snap)" "[5b] /opt and /etc byte-identical"
ck "$D" "$(g rev-parse main)" "[5b] fixture main restored"

echo "--- [6] usage"
install "$NEW" "$A" --force; ck 2 "$rc" "[6] unknown second argument exits 2"
install "$NEW" "$A" --rollback extra; ck 2 "$rc" "[6] three arguments exit 2"

echo "--- [7] check, /opt from A"
seed A
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
ck 1 "$rc" "[7] exit 1"
has "$out" "opt: OLDER — $OPT matches ${A:0:12} (mods: fixture A); newer mods commits on main:" "[7] OLDER names A"
has "$out" "  $BH mods: fixture B" "[7] lists B"
hasnt "$out" "fixture D" "[7] does not list D"
has "$out" "install main: bash <(git -C $R show ${D:0:12}:scripts/install-managed-mods.sh) ${D:0:12}" "[7] corrective command for main, one line"
has "$out" "  differs: m1@dhx-mods" "[7] one line names the differing plugin"
hasnt "$out" "sha256:" "[7] no digest lines under OLDER"
has "$out" "  full digest diff: git -C $R diff ${A:0:12} -- config/managed-mods.lock" "[7] names the git diff that is the full digest diff"
# Captured, never piped into grep -q: under pipefail an early-exiting grep can SIGPIPE git (HP-028).
full=$(g diff "${A:0:12}" -- config/managed-mods.lock)
if grep -q '^+.*"m1@dhx-mods": "sha256:' <<<"$full"; then ok "[7] that git diff carries the digest lines"; else bad "[7] that git diff carries the digest lines"; fi
hasnt "$out" "opt: DRIFT" "[7] not plain DRIFT"

echo "--- [7b] check, /opt from A, the working tree behind main at A (a lane checked out behind main)"
seed A; g checkout -q "$A" -- mods config
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
g checkout -q HEAD -- mods config
ck 1 "$rc" "[7b] exit 1"
has "$out" "opt: OLDER — $OPT matches ${A:0:12} (mods: fixture A); newer mods commits on main:" "[7b] OLDER names A"
has "$out" "  $BH mods: fixture B" "[7b] lists B"
has "$out" "  the working tree's lock matches $OPT too; main's is newer" "[7b] says the working tree is behind main"
hasnt "$out" "opt: $OPT matches the lock" "[7b] does not vouch for /opt"

echo "--- [7c] check, /opt from a working tree ahead of main (a lane build before merge)"
printf 'v3\n' > "$R/mods/m1/hook.txt"; bash "$R/scripts/deploy-managed-mods.sh" lock >/dev/null
rm -rf "$OPT" && cp -a "$R/mods" "$OPT"
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1)
g checkout -q HEAD -- mods config
has "$out" "opt: $OPT matches the lock" "[7c] matches the lock"
hasnt "$out" "OLDER" "[7c] no OLDER"

echo "--- [8] check, /opt matching no lock"
seed B; echo tampered >> "$OPT/m1/hook.txt"
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
ck 1 "$rc" "[8] exit 1"
has "$out" "opt: DRIFT — $OPT differs from the lock:" "[8] plain DRIFT"
has "$out" "  no lock on main matches $OPT" "[8] says no lock on main matches"
hasnt "$out" "OLDER" "[8] no OLDER"

echo "--- [8b] check, /opt matching main's lock, the working-tree lock changed"
seed D; printf 'v3\n' > "$R/mods/m1/hook.txt"; bash "$R/scripts/deploy-managed-mods.sh" lock >/dev/null
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
g checkout -q -- mods config
ck 1 "$rc" "[8b] exit 1"
has "$out" "opt: DRIFT — $OPT differs from the lock:" "[8b] plain DRIFT"
has "$out" "  $OPT matches main's lock; the working tree's lock is what differs" "[8b] says /opt matches main's lock"
hasnt "$out" "no lock on main matches" "[8b] does not say no lock matches"

echo "--- [8c] check, main unreadable"
seed A; g branch -m main trunk
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
g branch -m trunk main
ck 1 "$rc" "[8c] exit 1"
has "$out" "  cannot tell whether a lock on main matches $OPT" "[8c] says it cannot tell"
hasnt "$out" "no lock on main matches" "[8c] does not claim no lock matches"

echo "--- [9] check, /opt from main"
seed D
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1)
has "$out" "opt: $OPT matches the lock" "[9] matches the lock"
hasnt "$out" "OLDER" "[9] no OLDER"
hasnt "$out" "opt: DRIFT" "[9] no DRIFT"

echo "--- [10] the differs: line on a plugin added, removed, and a marketplace-only change"
R2="$T/repo2"
mkdir -p "$R2/scripts/lib" "$R2/mods/.claude-plugin" "$R2/mods/m1" "$R2/mods/m2" "$R2/config/managed-settings.d" \
  && cp -p "$R/scripts/deploy-managed-mods.sh" "$R2/scripts/" && cp -p "$R/scripts/lib/"*.js "$R2/scripts/lib/" \
  && printf 'scripts/\n' > "$R2/.gitignore" && echo 'v1' > "$R2/mods/m1/hook.txt" && echo 'v1' > "$R2/mods/m2/hook.txt" \
  && echo '{}' > "$R2/config/managed-settings.d/50-fixture.json" || { bad "[10] fixture setup"; finish; }
g2() { git -C "$R2" "$@"; }
mkt2() { echo "{\"name\": \"dhx-mods\", \"owner\": {\"name\": \"$1\"}, \"plugins\": [$2]}" > "$R2/mods/.claude-plugin/marketplace.json"; }
cut2() { bash "$R2/scripts/deploy-managed-mods.sh" lock >/dev/null && g2 add -A .gitignore mods config && g2 commit -qm "$1" && g2 rev-parse HEAD; }
P1='{"name": "m1", "source": "./m1"}' P2='{"name": "m2", "source": "./m2"}'
mkt2 probe "$P1"; g2 init -q -b main && PA=$(cut2 "mods: m1 only") || { bad "[10] fixture commit P"; finish; }
mkt2 probe "$P1, $P2"; PQ=$(cut2 "mods: m2 added") || { bad "[10] fixture commit Q"; finish; }
check2() {  # <commit whose mods/ is deployed> → $out
  rm -rf "$OPT" && mkdir -p "$OPT" && g2 archive "$1" mods | tar -x -C "$OPT" --strip-components=1
  out=$(bash "$R2/scripts/deploy-managed-mods.sh" check 2>&1)
}
check2 "$PA"; has "$out" "  differs: m2@dhx-mods, marketplace.json" "[10] a plugin added on main is named, with marketplace.json"
rm -rf "$R2/mods/m2"; mkt2 renamed "$P1"; PR=$(cut2 "mods: m2 removed, owner renamed") || { bad "[10] fixture commit R"; finish; }
check2 "$PQ"; has "$out" "  differs: m2@dhx-mods, marketplace.json" "[10] a plugin removed on main is named, with marketplace.json"
check2 "$PA"; has "$out" "  differs: marketplace.json" "[10] a marketplace-only change names marketplace.json alone"
has "$out" "opt: OLDER — $OPT matches ${PA:0:12}" "[10] and still reads OLDER"

echo "--- [11] the launcher: installed from the commit, idempotent, reported by check, offered by print"
L=$DHX_MODS_LAUNCHER; mkdir -p "$(dirname "$L")"
cp -p "$REAL/scripts/dhx-mods-install" "$R/scripts/dhx-mods-install" \
  && g add -f scripts/dhx-mods-install && g commit -qm "scripts: the launcher" && LE=$(g rev-parse HEAD) \
  || { bad "[11] fixture commit with the launcher"; finish; }
seed D
out=$(bash "$R/scripts/deploy-managed-mods.sh" print "$LE" 2>&1)
has "$out" "# This install puts the launcher at $L; later deploys paste: $L <sha>" "[11] print, no launcher yet: says this install puts it there"
if grep -qxE 'S=[0-9a-f]+' <<<"$out"; then bad "[11] print's long form is one line, no S= line of its own"; else ok "[11] print's long form is one line, no S= line of its own"; fi
install "$NEW" "$LE"
has "$out" "step 3: installing $L" "[11] step 3 installs the launcher"
if cmp -s "$L" "$REAL/scripts/dhx-mods-install"; then ok "[11] the installed launcher is the commit's bytes"; else bad "[11] the installed launcher is the commit's bytes"; fi
ck 755 "$(stat -c %a "$L")" "[11] mode 755"
if grep -q "^mv -f .*/\.dhx-mods-install\..* $L\$" "$SUDO_LOG"; then ok "[11] moved into place under sudo"; else bad "[11] moved into place under sudo" "$(cat "$SUDO_LOG")"; fi
install "$NEW" "$LE"
has "$out" "step 3: $L already installed, unchanged" "[11] a second install leaves it alone"
ck 0 "$(sudo_calls)" "[11] with zero sudo calls"
out=$(bash "$R/scripts/deploy-managed-mods.sh" print "$LE" 2>&1)
ck "$L ${LE:0:12}" "$(tail -1 <<<"$out")" "[11] print ends with the short paste"
out=$(DHX_MODS_LAUNCHER_UID=$(id -u) bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
has "$out" "launcher: $L matches, root-owned" "[11] check: matches (owner seam set to this uid)"
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1)
has "$out" "launcher: $L NOT ROOT-ONLY-WRITABLE" "[11] check: a launcher not owned by root is drift"
echo '# tampered' >> "$L"
out=$(DHX_MODS_LAUNCHER_UID=$(id -u) bash "$R/scripts/deploy-managed-mods.sh" check 2>&1); rc=$?
has "$out" "launcher: $L DIFFERS from scripts/dhx-mods-install" "[11] check: a changed launcher DIFFERS"
seed B
install "$NEW" "$A"
has "$out" "install main instead: $L ${LE:0:12}" "[11] a refusal's corrective command is the short paste once the launcher exists"
rm -f "$L"
out=$(bash "$R/scripts/deploy-managed-mods.sh" check 2>&1)
has "$out" "launcher: $L not installed (the next install puts it there)" "[11] check: missing is reported"

echo "--- [N] negative control: the pre-change installer"
if [ "$(sha256sum < "$OLD_INSTALLER" 2>/dev/null | cut -d' ' -f1)" != "$OLD_SHA256" ]; then
  bad "[N] vendored pre-change installer is byte-exact" "sha256 of $OLD_INSTALLER is not $OLD_SHA256"
else
  seed B
  opt_is B "[N] the deploy starts at B"
  install "$OLD_INSTALLER" "$A"
  has "$out" "step 1: installing" "[N] the pre-change installer reaches step 1 at A"
  opt_is A "[N] and rolls /opt back from B to A (the bug cell [1] refuses)"
  has "$out" "opt: OLDER — $OPT matches ${A:0:12}" "[N] the working-tree check names that downgrade OLDER"
fi

finish
