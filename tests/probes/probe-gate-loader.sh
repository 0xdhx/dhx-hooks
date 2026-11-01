#!/bin/bash
# probe-gate-loader.sh
#
# SAFE_FOR_LIVE: yes  (every cell runs in a mktemp fixture git repo holding copies of
#                      scripts/hooks/gate-loader.sh, scripts/install-gate-loader.sh,
#                      scripts/hooks/pre-commit and 05-verify-hook-patterns.sh; fixture commits only;
#                      never reads or writes the live repo's .git/hooks, ~/.claude or ~/.ccs)
# LIVE_RUNTIME: no
# HERMETIC_TIER: yes
# RUNTIME: ~2s idle (about ten fixture commits)
#
# INVARIANT: the commit gate runs from a snapshot of the commit's base, through a loader COPIED into
# .git/hooks (2026-10-31, commit-tier arc step 1, fork F1):
#   (a) a check edited in the working tree but not committed does not run: a dirty `exit 1` check
#       lets the commit land, because the base's version runs;
#   (b) a check committed red at the base does run and refuses the commit;
#   (c) the dispatcher, its checks and the verifier come from the snapshot: the real
#       05-verify-hook-patterns.sh execs the verifier beside itself (a stub recording its own path),
#       never the working tree's; DHX_GATE_SNAPSHOT names that root and is gone after the commit;
#   (d) staged-content checks still read the commit's index;
#   (e) fail-closed: a base with no dispatcher refuses the commit with a gate-loader: setup error;
#   (f) the installer replaces the dispatcher link with HEAD's loader, `check` reads LOADER and exits 0,
#       an older loader reads STALE and is upgraded, and a foreign hook is refused and left alone;
#   (g) pre-merge-commit is installed too.
#
# Backs: docs/decisions.md 2026-10-31 "commit gate runs from a base-commit snapshot"; brief
#        .planning/backlog/2026-10-16-hermetic-tier-reds-under-peer-load-below-the-oversubscription-line.md AC-4
#        (the gate-script half: the probe suite itself waits for the commit-time ruling).
#
# DHX_PROBE_GATE_LOADER / DHX_PROBE_GATE_INSTALLER / DHX_PROBE_GATE_LEAF05 run the cells against scratch
# candidates (AGENTS.md: probe the scratch copy before the mv). Red before the change: the loader and
# installer do not exist, so every cell fails.
#
# Run: bash tests/probes/probe-gate-loader.sh
#
# CC-STDERR-EXEMPT: spawns no Claude Code child; every capture is git or fixture-script output.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
LOADER="${DHX_PROBE_GATE_LOADER:-$REPO_DIR/scripts/hooks/gate-loader.sh}"
INSTALLER="${DHX_PROBE_GATE_INSTALLER:-$REPO_DIR/scripts/install-gate-loader.sh}"
LEAF05="${DHX_PROBE_GATE_LEAF05:-$REPO_DIR/scripts/hooks/pre-commit.d/05-verify-hook-patterns.sh}"
DISPATCHER="${DHX_PROBE_GATE_DISPATCHER:-$REPO_DIR/scripts/hooks/pre-commit}"
PASS=0
FAIL=0
assert() {
  if [[ "$2" == "true" ]]; then echo "OK   $1"; PASS=$((PASS+1)); else echo "FAIL $1"; FAIL=$((FAIL+1)); fi
}
# Static command words only (the fixture-builder lint treats a function that runs "$@" as a builder).
tt() { if test "$@"; then echo true; else echo false; fi; }
tg() { if grep "$@"; then echo true; else echo false; fi; }
tc() { if cmp "$@"; then echo true; else echo false; fi; }

unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
ROOT=$(mktemp -d -t probe-gate-loader.XXXXXX) || { echo "FAIL fixture setup: mktemp"; exit 1; }
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT
for f in "$LOADER" "$INSTALLER" "$LEAF05" "$DISPATCHER"; do
  [[ -f "$f" ]] || echo "(missing $f — the cells below are red)"
done

R="$ROOT/repo"
g() { git -C "$R" -c user.name=probe -c user.email=probe@invalid -c commit.gpgsign=false "$@"; }
mkdir -p "$R/scripts/hooks/pre-commit.d"
git init -q -b main "$R"
cp "$LOADER" "$R/scripts/hooks/gate-loader.sh" 2>/dev/null
cp "$INSTALLER" "$R/scripts/install-gate-loader.sh" 2>/dev/null
cp "$DISPATCHER" "$R/scripts/hooks/pre-commit"
cp "$LEAF05" "$R/scripts/hooks/pre-commit.d/05-verify-hook-patterns.sh" 2>/dev/null
# The verifier stub records where it ran from and fails on a marker file, so (c) can see which copy ran.
cat > "$R/scripts/verify-hook-patterns.sh" <<'EOF'
#!/bin/bash
printf '%s\n' "$(readlink -f "${BASH_SOURCE[0]}")" >> "$PWD/.git/verify-ran"
printf '%s\n' "${DHX_GATE_SNAPSHOT:-}" >> "$PWD/.git/snapshot-seen"
exit 0
EOF
# A check that reads the index (d) and one that is the subject of (a)/(b).
cat > "$R/scripts/hooks/pre-commit.d/20-staged.sh" <<'EOF'
#!/bin/bash
git diff --cached --name-only > "$PWD/.git/staged-seen"
exit 0
EOF
printf '#!/bin/bash\nexit 0\n' > "$R/scripts/hooks/pre-commit.d/30-subject.sh"
chmod +x "$R"/scripts/hooks/pre-commit "$R"/scripts/hooks/pre-commit.d/* "$R/scripts/verify-hook-patterns.sh" 2>/dev/null
g add -A && g commit -q --no-verify -m base || { echo "FAIL fixture setup: base commit"; exit 1; }
ln -s "$R/scripts/hooks/pre-commit" "$R/.git/hooks/pre-commit"     # the old dispatcher link

# (f)+(g) install over the link
OUT=$(cd "$R" && bash scripts/install-gate-loader.sh install 2>&1); RC=$?
assert "(f) install replaces the dispatcher link (rc 0)" "$(tt "$RC" -eq 0)"
assert "(f) the installed pre-commit is a regular file, not a link" "$(tt -f "$R/.git/hooks/pre-commit" -a ! -L "$R/.git/hooks/pre-commit")"
assert "(g) pre-merge-commit is installed too" "$(tc -s "$R/.git/hooks/pre-merge-commit" "$R/scripts/hooks/gate-loader.sh")"
OUT=$(cd "$R" && bash scripts/install-gate-loader.sh check 2>&1); RC=$?
assert "(f) check reads LOADER for both hooks and exits 0" "$(tt "$RC" -eq 0 -a "$(grep -c ': LOADER$' <<<"$OUT")" = 2)"

# (a) a dirty check in the working tree does not run
printf '#!/bin/bash\necho DIRTY-RAN >&2\nexit 1\n' > "$R/scripts/hooks/pre-commit.d/30-subject.sh"
echo one > "$R/a.txt"; g add a.txt
OUT=$(g commit -q -m one 2>&1); RC=$?
assert "(a) a check edited but not committed does not run: the commit lands" "$(tt "$RC" -eq 0)"
assert "(a) the dirty check's output never appears" "$(tt -z "$(grep DIRTY-RAN <<<"$OUT")")"
# (c) the verifier ran from the snapshot, and the snapshot is gone afterwards
VR=$(tail -1 "$R/.git/verify-ran" 2>/dev/null); SN=$(tail -1 "$R/.git/snapshot-seen" 2>/dev/null)
assert "(c) leaf 05 ran the verifier beside itself inside the snapshot" \
  "$(tt -n "$SN" -a "$VR" = "$(readlink -m "$SN/scripts/verify-hook-patterns.sh")")"
assert "(c) the verifier that ran is not the working tree's" "$(tt -n "$VR" -a "$VR" != "$R/scripts/verify-hook-patterns.sh")"
assert "(c) the snapshot is removed after the commit" "$(tt -n "$SN" -a ! -e "$SN")"
# (d) staged-content checks read the commit's index
assert "(d) a check sees the commit's staged set" "$(tg -qx a.txt "$R/.git/staged-seen")"

# (b) a check committed red at the base runs
g add scripts/hooks/pre-commit.d/30-subject.sh && g commit -q --no-verify -m 'red check at base'
echo two > "$R/b.txt"; g add b.txt
OUT=$(g commit -q -m two 2>&1); RC=$?
assert "(b) a check committed red at the base refuses the commit" "$(tt "$RC" -ne 0 -a -n "$(grep DIRTY-RAN <<<"$OUT")")"
printf '#!/bin/bash\nexit 0\n' > "$R/scripts/hooks/pre-commit.d/30-subject.sh"
g add -A && g commit -q --no-verify -m 'green again'

# (e) fail-closed: a base with no dispatcher
g rm -q --cached scripts/hooks/pre-commit && g commit -q --no-verify -m 'drop dispatcher'
echo three > "$R/c.txt"; g add c.txt
OUT=$(g commit -q -m three 2>&1); RC=$?
assert "(e) a base with no dispatcher refuses the commit with a gate-loader: setup error" \
  "$(tt "$RC" -ne 0 -a -n "$(grep '^gate-loader: base .* has no scripts/hooks/pre-commit' <<<"$OUT")")"
g reset -q
g add scripts/hooks/pre-commit && g commit -q --no-verify -m 'dispatcher back'

# (f) STALE upgrade and FOREIGN refusal
sed -i '$a # an older loader' "$R/.git/hooks/pre-commit"
OUT=$(cd "$R" && bash scripts/install-gate-loader.sh check 2>&1)
assert "(f) a changed loader copy reads STALE" "$(tg -qx 'pre-commit: STALE' <<<"$OUT")"
OUT=$(cd "$R" && bash scripts/install-gate-loader.sh install 2>&1); RC=$?
assert "(f) install upgrades a STALE loader" "$([ "$RC" -eq 0 ] && cmp -s "$R/.git/hooks/pre-commit" "$R/scripts/hooks/gate-loader.sh" && echo true || echo false)"
printf '#!/bin/bash\necho foreign\n' > "$R/.git/hooks/pre-merge-commit"
OUT=$(cd "$R" && bash scripts/install-gate-loader.sh install 2>&1); RC=$?
assert "(f) a foreign hook is refused (rc 1) and left alone" "$(tt "$RC" -eq 1 -a "$(sed -n 2p "$R/.git/hooks/pre-merge-commit")" = 'echo foreign')"

echo "$PASS passed, $FAIL failed"
[[ "$FAIL" -eq 0 ]]
