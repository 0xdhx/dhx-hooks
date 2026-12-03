#!/usr/bin/env bash
# probe-dhx-mods-install.sh — the short deploy paste, scripts/dhx-mods-install <sha>, runs only commit
# <sha>'s install-managed-mods.sh, with a fixed PATH, no BASH_ENV and a sudo of its own, and refuses
# anything but a commit id.
#
# Backs: docs/decisions.md 2026-12-02 "dhx-mods-install: the deploy paste under 70 characters" row.
#
# A fixture repo holds commit C, whose scripts/install-managed-mods.sh reports what it was run with,
# and a working-tree copy that differs. A planted folder first on the caller's PATH holds `git`,
# `sudo` and `bash` that leave a marker, and BASH_ENV names a file that leaves one too. Cells:
#   [1] the launcher runs C's bytes, never the working tree's, with <sha> (and --rollback) passed on
#   [2] inside, PATH is the fixed system list, BASH_ENV is unset, and `sudo` is the launcher's
#       function: /usr/bin/sudo, with -A when there is no terminal
#   [3] no planted git, sudo or bash ran, no exported `git` function ran (in the installer or a
#       child shell it starts), and BASH_ENV's file was not read, by the launcher or the installer
#   [4] refusals, exit 2 and nothing run: no argument, three, an unknown second one, a branch name,
#       11 and 41 hex digits, upper-case hex
#   [5] a commit with no installer: exit 2, named
#   [N] NEGATIVE CONTROLS: the working-tree copy is what a direct run prints (so [1] tells them
#       apart); the planted git, the exported function and BASH_ENV do fire for a shell that uses the
#       caller's PATH and environment, and a plain `#!/bin/bash` script reads BASH_ENV (so [3]'s
#       silence is the launcher's)
#
# Run: bash tests/probes/probe-dhx-mods-install.sh
# SAFE_FOR_LIVE: yes   (fixture repo, plants and markers under one mktemp root, removed on exit; no
#                       sudo runs: the fixture installer only prints, and every GIT_* is unset first)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes  (a handful of launcher runs, under a second)
# CC-STDERR-EXEMPT: spawns no Claude Code child.
set -uo pipefail

for v in $(compgen -e); do case "$v" in GIT_*) unset "$v" ;; esac; done

REAL="$(cd "$(dirname "$0")/../.." && pwd -P)"
LAUNCHER="$REAL/scripts/dhx-mods-install"
PASS=0
FAIL=0
ok()    { echo "OK   $1"; PASS=$((PASS + 1)); }
bad()   { echo "FAIL $1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; FAIL=$((FAIL + 1)); }
ck()    { if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "expected [$1] got [$2]"; fi; }
has()   { if grep -qF -- "$2" <<<"$1"; then ok "$3"; else bad "$3" "no [$2] in output"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$1"; then bad "$3" "[$2] in output"; else ok "$3"; fi; }
finish() { echo; echo "$PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dhx-mods-install-probe.XXXXXX")
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT
[ -x "$LAUNCHER" ] || { bad "the launcher is executable" "$LAUNCHER"; finish; }

R="$T/repo"; P="$T/plant"; M="$T/marks"
mkdir -p "$R/scripts" "$P" "$M" || { echo "FAIL fixture setup: mkdir"; exit 1; }
export GIT_AUTHOR_NAME=probe GIT_AUTHOR_EMAIL=probe@invalid GIT_COMMITTER_NAME=probe GIT_COMMITTER_EMAIL=probe@invalid
cat > "$R/scripts/install-managed-mods.sh" <<'EOF'
echo "RAN-COMMIT args=[$*]"
echo "PATH=[$PATH]"
echo "BASH_ENV=[${BASH_ENV-unset}]"
echo "sudo-is=[$(type -t sudo)]"
declare -f sudo
git --version >/dev/null 2>&1
bash -c 'git --version' >/dev/null 2>&1
echo "child-git-is=[$(bash -c 'type -t git')]"
EOF
git -C "$R" init -q -b main && git -C "$R" add scripts && git -C "$R" commit -qm "C" || { echo "FAIL fixture setup: commit C"; exit 1; }
C=$(git -C "$R" rev-parse HEAD)
echo 'echo RAN-WORKTREE' > "$R/scripts/install-managed-mods.sh"
echo docs > "$R/README" && git -C "$R" add README && git -C "$R" rm -q --cached scripts/install-managed-mods.sh \
  && git -C "$R" commit -qm "E: no installer" || { echo "FAIL fixture setup: commit E"; exit 1; }
E=$(git -C "$R" rev-parse HEAD)
for tool in git sudo bash; do
  printf '#!/bin/sh\necho planted >> "%s/%s"\nexit 0\n' "$M" "$tool" > "$P/$tool" && chmod 755 "$P/$tool"
done
printf 'echo read >> "%s/bash_env"\n' "$M" > "$T/bash_env.sh"
# An exported function, as `export -f git` in the operator's shell leaves it in the environment.
FN="() { echo planted >> $M/fn_git; }"

run() {  # <args…> → $out, $rc: the launcher as the operator's shell would run it, plants first on PATH
  out=$(env DHX_HOOKS_REPO="$R" PATH="$P:$PATH" BASH_ENV="$T/bash_env.sh" "BASH_FUNC_git%%=$FN" "$LAUNCHER" "$@" 2>&1 </dev/null); rc=$?
}
marks() { ls "$M" | tr '\n' ' '; }

echo "--- [N] negative controls"
out=$(bash "$R/scripts/install-managed-mods.sh"); ck "RAN-WORKTREE" "$out" "[N] the working-tree copy prints RAN-WORKTREE"
env PATH="$P:$PATH" BASH_ENV="$T/bash_env.sh" /bin/bash -c 'git --version' >/dev/null 2>&1
has "$(marks)" "git" "[N] a shell on the caller's PATH runs the planted git"
has "$(marks)" "bash_env" "[N] and reads BASH_ENV's file"
env "BASH_FUNC_git%%=$FN" /bin/bash -c 'git --version' >/dev/null 2>&1
has "$(marks)" "fn_git" "[N] and imports an exported git function"
rm -f "$M"/*
printf '#!/bin/bash\ntrue\n' > "$T/plain.sh" && chmod 755 "$T/plain.sh"
env BASH_ENV="$T/bash_env.sh" "$T/plain.sh"
has "$(marks)" "bash_env" "[N] a plain #!/bin/bash script reads BASH_ENV before its first line"
rm -f "$M"/*

echo "--- [1] runs commit C's installer"
run "${C:0:12}"
ck 0 "$rc" "[1] exit 0"
has "$out" "RAN-COMMIT args=[${C:0:12}]" "[1] commit C's bytes ran, with the commit id"
hasnt "$out" "RAN-WORKTREE" "[1] the working-tree copy did not"
run "$C" --rollback
has "$out" "RAN-COMMIT args=[$C --rollback]" "[1] a full id and --rollback are passed on"

echo "--- [2] the environment inside"
run "${C:0:12}"
has "$out" "PATH=[/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin]" "[2] PATH is the fixed system list"
has "$out" "BASH_ENV=[unset]" "[2] BASH_ENV is unset"
has "$out" "sudo-is=[function]" "[2] sudo is the launcher's function"
has "$out" '/usr/bin/sudo -A "$@"' "[2] it adds -A where there is no terminal"
has "$out" '/usr/bin/sudo "$@"' "[2] and is plain /usr/bin/sudo with one"

echo "--- [3] nothing planted ran"
ck "" "$(marks)" "[3] no planted git, sudo or bash, no exported function, and BASH_ENV's file unread"
has "$out" "child-git-is=[file]" "[3] the installer's child shells see git as a file, not a function"

echo "--- [4] refusals"
for args in "" "main" "${C:0:11}" "${C}a" "$(tr a-f A-F <<<"${C:0:12}")" "${C:0:12} --force" "${C:0:12} --rollback extra"; do
  # shellcheck disable=SC2086  # word-split on purpose: each case is an argument list
  run $args
  ck 2 "$rc" "[4] exit 2 for [$args]"
  hasnt "$out" "RAN-" "[4] nothing ran for [$args]"
done

echo "--- [5] a commit without the installer"
run "${E:0:12}"
ck 2 "$rc" "[5] exit 2"
has "$out" "has no scripts/install-managed-mods.sh" "[5] says so"
finish
