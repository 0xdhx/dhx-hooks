#!/usr/bin/env bash
# Probe: scripts/verify-hooks.sh resolves canonical source paths via
# `git rev-parse --git-common-dir` so worktree invocation matches main-repo
# invocation.
#
# Backs: docs/decisions.md 2026-05-08 verify-hooks-worktree-resolver row.
#
# Invariant exercised:
#   1. From main repo root: bash scripts/verify-hooks.sh exits 0 when the
#      live ~/.claude/hooks/<name> symlink targets repo/dhx/<name>.sh.
#   2. From a worktree of the same repo: same script exits 0 (was exit 1
#      pre-fix because reverse-index keyed `worktree/dhx/<name>.sh` while
#      symlink targets resolved to `mainrepo/dhx/<name>.sh`).
#
# Fixture isolation: mktemp + fake HOME + fake git repo. Never touches
# live `~/.claude/hooks/`, live `~/.ccs/shared/settings.json`, or the
# real hooks-repo `.git/worktrees/`.
#
# How to run:
#   bash tests/probes/probe-verify-hooks-worktree.sh

# SAFE_FOR_LIVE: yes   (mktemp tmproot + fake HOME; sandboxed git repo + worktree contained in $TMPROOT; no live `~/.claude/hooks/` or `.git/worktrees/` writes)
set -uo pipefail

PASS=0
FAIL=0
check() {
  local label="$1" expect="$2" actual="$3"
  if [[ "$expect" == "$actual" ]]; then
    echo "OK   $label"
    PASS=$((PASS+1))
  else
    echo "FAIL $label  expected=$expect actual=$actual"
    FAIL=$((FAIL+1))
  fi
}

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$REPO/scripts/verify-hooks.sh"
[[ -f "$SCRIPT" ]] || { echo "FATAL: $SCRIPT not found"; exit 2; }

TMPROOT="$(mktemp -d -t verify-hooks-worktree.XXXXXX)"
[[ -n "$TMPROOT" && -d "$TMPROOT" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPROOT (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$TMPROOT"' EXIT

# --- Sandbox setup -----------------------------------------------------------
FAKE_REPO="$TMPROOT/repo"
FAKE_HOME="$TMPROOT/home"
FAKE_HOOKS_DIR="$FAKE_HOME/.claude/hooks"
mkdir -p "$FAKE_REPO/dhx" "$FAKE_REPO/scripts" "$FAKE_HOOKS_DIR"

# Two source files exercise the OK path; a third exercises the
# `linked as <other-name>` branch (basename-mismatch but same target).
cat > "$FAKE_REPO/dhx/sample-a.sh" <<'EOF'
#!/usr/bin/env bash
echo "sample-a"
EOF
cat > "$FAKE_REPO/dhx/sample-b.sh" <<'EOF'
#!/usr/bin/env bash
echo "sample-b"
EOF
chmod +x "$FAKE_REPO/dhx/sample-a.sh" "$FAKE_REPO/dhx/sample-b.sh"

# Copy the patched script verbatim — probe asserts on the live impl.
cp "$SCRIPT" "$FAKE_REPO/scripts/verify-hooks.sh"
chmod +x "$FAKE_REPO/scripts/verify-hooks.sh"

# Fake symlink wiring (pointing into $FAKE_REPO/dhx/).
ln -s "$FAKE_REPO/dhx/sample-a.sh" "$FAKE_HOOKS_DIR/dhx-sample-a.sh"
ln -s "$FAKE_REPO/dhx/sample-b.sh" "$FAKE_HOOKS_DIR/dhx-sample-b.sh"

# Initialize git in the fake repo + a single commit so worktree add works.
git -C "$FAKE_REPO" init -q
git -C "$FAKE_REPO" -c user.email=probe@local -c user.name=probe \
    add dhx scripts >/dev/null 2>&1
git -C "$FAKE_REPO" -c user.email=probe@local -c user.name=probe \
    commit -q -m "seed" >/dev/null 2>&1

# Disable settings.json branch (line 84-94 expects $CLAUDE_CONFIG_DIR/settings.json
# or $HOME/.claude/settings.json). Either may be absent — the script handles that
# branch defensively. We use HOME=$FAKE_HOME and unset CLAUDE_CONFIG_DIR for
# isolation — the "settings.json: not readable" branch is fine and does not
# affect exit code.

# --- Test 1: main-repo invocation --------------------------------------------
HOME="$FAKE_HOME" \
  bash "$FAKE_REPO/scripts/verify-hooks.sh" >"$TMPROOT/main.out" 2>&1
check "[1a] main-repo invocation exits 0" "0" "$?"
check "[1b] main-repo reports 2 wired sources" \
      "1" "$(grep -c '^All 2 dhx hook sources wired\.$' "$TMPROOT/main.out")"
check "[1c] main-repo lists sample-a OK" \
      "1" "$(grep -c '^  OK    sample-a\.sh' "$TMPROOT/main.out")"
check "[1d] main-repo lists sample-b OK" \
      "1" "$(grep -c '^  OK    sample-b\.sh' "$TMPROOT/main.out")"
check "[1e] no MISS lines" \
      "0" "$(grep -c '^  MISS' "$TMPROOT/main.out")"

# --- Test 2: worktree invocation ---------------------------------------------
WT="$TMPROOT/wt"
git -C "$FAKE_REPO" worktree add -q "$WT" >/dev/null 2>&1
HOME="$FAKE_HOME" \
  bash "$WT/scripts/verify-hooks.sh" >"$TMPROOT/wt.out" 2>&1
WT_RC=$?
check "[2a] worktree invocation exits 0" "0" "$WT_RC"
check "[2b] worktree reports 2 wired sources" \
      "1" "$(grep -c '^All 2 dhx hook sources wired\.$' "$TMPROOT/wt.out")"
check "[2c] worktree lists sample-a OK" \
      "1" "$(grep -c '^  OK    sample-a\.sh' "$TMPROOT/wt.out")"
check "[2d] no MISS lines from worktree" \
      "0" "$(grep -c '^  MISS' "$TMPROOT/wt.out")"

# --- Test 3: regression — pre-fix would have reported 31 MISS ---------------
# Sanity check that the resolver actually went through git common-dir, not the
# script-relative fallback. Inside the worktree, $REPO must resolve to
# $FAKE_REPO (the main-repo path), NOT $WT.
HOME="$FAKE_HOME" \
  bash -c '
    set -u
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    GCD=$(git -C "$SCRIPT_DIR" rev-parse --git-common-dir 2>/dev/null)
    REPO_RESOLVED="$(cd "$SCRIPT_DIR" && cd "$GCD/.." && pwd)"
    echo "$REPO_RESOLVED"
  ' "$WT/scripts/verify-hooks.sh" >"$TMPROOT/resolver.out" 2>&1
check "[3a] git-common-dir resolver lands on main-repo path from worktree" \
      "$FAKE_REPO" "$(cat "$TMPROOT/resolver.out")"

# --- Cleanup worktree before tmp removal -------------------------------------
git -C "$FAKE_REPO" worktree remove -f "$WT" >/dev/null 2>&1 || true

# --- Test 4: a new source not on main yet is PEND, never a failure (2026-10-13) -------
# Since the 2026-10-12 cutover nothing deploys a hook before its first commit, so a MISS
# here red-lined the probe tier for every new hook on its way in.
cat > "$FAKE_REPO/dhx/sample-c.sh" <<'EOF'
#!/usr/bin/env bash
echo "sample-c"
EOF
HOME="$FAKE_HOME" bash "$FAKE_REPO/scripts/verify-hooks.sh" >"$TMPROOT/pend.out" 2>&1
check "[4a] uncommitted new source: exits 0" "0" "$?"
check "[4b] uncommitted new source: one PEND line naming it" \
      "1" "$(grep -c '^  PEND  sample-c\.sh' "$TMPROOT/pend.out")"
check "[4c] uncommitted new source: no MISS line" \
      "0" "$(grep -c '^  MISS' "$TMPROOT/pend.out")"
# Pre-fix script: the last commit before PEND existed (pinned; a sha, never a moving ref).
git -C "$REPO" show 53424ffa:scripts/verify-hooks.sh > "$TMPROOT/seed-vh.sh" 2>/dev/null
if [[ ! -s "$TMPROOT/seed-vh.sh" ]] || grep -q 'PENDING' "$TMPROOT/seed-vh.sh"; then
  check "[4d] negative control needs the pre-fix script at 53424ffa" "pre-fix" "unavailable"
else
  cp "$TMPROOT/seed-vh.sh" "$FAKE_REPO/scripts/.seed-vh.sh"
  HOME="$FAKE_HOME" bash "$FAKE_REPO/scripts/.seed-vh.sh" >/dev/null 2>&1
  check "[4d] negative control: the pre-fix script reds the same tree" "1" "$?"
  rm -f "$FAKE_REPO/scripts/.seed-vh.sh"
fi

# --- Test 5: once on main, an unlinked source is MISS again -------------------
git -C "$FAKE_REPO" -c user.email=probe@local -c user.name=probe add dhx/sample-c.sh >/dev/null 2>&1
git -C "$FAKE_REPO" -c user.email=probe@local -c user.name=probe commit -q -m "add c" >/dev/null 2>&1
HOME="$FAKE_HOME" bash "$FAKE_REPO/scripts/verify-hooks.sh" >"$TMPROOT/miss.out" 2>&1
check "[5a] committed but unlinked: exits 1" "1" "$?"
check "[5b] committed but unlinked: MISS names it" \
      "1" "$(grep -c '^  MISS  sample-c\.sh' "$TMPROOT/miss.out")"

# --- Test 6: run from a deployed copy (a git archive, no .git) — 2026-12-11 ------------
# deploy-dhx-hooks.sh's post-swap report runs verify-hooks from ~/.local/share/dhx-guards/current,
# which has no .git: the HEAD lookup failed, every source read PEND, and the run exited 0 having
# checked orphans only (208 of 209 logged post-swap runs "green"). Fixture: HEAD = seed + sample-c;
# the archive's links cover a and b, so sample-c is the unlinked one. GIT_CEILING_DIRECTORIES keeps
# git discovery from the archive inside $TMPROOT (a stray /tmp/.git must not answer for it).
SEED_SHA=$(git -C "$FAKE_REPO" rev-parse HEAD~1)
ADDC_SHA=$(git -C "$FAKE_REPO" rev-parse HEAD)
ARCH="$TMPROOT/deployed"
ARCH_HOME="$TMPROOT/home-deployed"
mkdir -p "$ARCH" "$ARCH_HOME/.claude/hooks"
git -C "$FAKE_REPO" archive --format=tar HEAD | tar -x -C "$ARCH"
cp "$SCRIPT" "$ARCH/scripts/verify-hooks.sh"
ln -s "$ARCH/dhx/sample-a.sh" "$ARCH_HOME/.claude/hooks/dhx-sample-a.sh"
ln -s "$ARCH/dhx/sample-b.sh" "$ARCH_HOME/.claude/hooks/dhx-sample-b.sh"
run_arch() {  # run_arch <out> <script> [VAR=value ...]
  local out="$1" s="$2"; shift 2
  env HOME="$ARCH_HOME" GIT_CEILING_DIRECTORIES="$TMPROOT" "$@" bash "$s" >"$out" 2>&1
}
if [[ -e "$ARCH/.git" || ! -f "$ARCH/dhx/sample-c.sh" ]]; then
  check "[6] fixture: a .git-less archive carrying sample-c" "archive" "broken"
else
  run_arch "$TMPROOT/arch.out" "$ARCH/scripts/verify-hooks.sh"
  check "[6a] deployed copy, no base: unlinked source exits 1" "1" "$?"
  check "[6b] deployed copy, no base: MISS names it, no PEND" \
        "1 0" "$(grep -c '^  MISS  sample-c\.sh' "$TMPROOT/arch.out") $(grep -c '^  PEND' "$TMPROOT/arch.out")"
  run_arch "$TMPROOT/arch-new.out" "$ARCH/scripts/verify-hooks.sh" DHX_VERIFY_BASE="$SEED_SHA" DHX_VERIFY_GIT="$FAKE_REPO"
  check "[6c] base = the revision before sample-c: exits 0" "0" "$?"
  check "[6d] base = the revision before sample-c: PEND names it as added, no MISS" \
        "1 0" "$(grep -c "^  PEND  sample-c\.sh (added since ${SEED_SHA:0:12}" "$TMPROOT/arch-new.out") $(grep -c '^  MISS' "$TMPROOT/arch-new.out")"
  run_arch "$TMPROOT/arch-old.out" "$ARCH/scripts/verify-hooks.sh" DHX_VERIFY_BASE="$ADDC_SHA" DHX_VERIFY_GIT="$FAKE_REPO"
  check "[6e] base already carries sample-c: exits 1, MISS names it" \
        "1 1" "$? $(grep -c '^  MISS  sample-c\.sh' "$TMPROOT/arch-old.out")"
  run_arch "$TMPROOT/arch-bad.out" "$ARCH/scripts/verify-hooks.sh" DHX_VERIFY_BASE=0123456789abcdef0123456789abcdef01234567 DHX_VERIFY_GIT="$FAKE_REPO"
  check "[6f] unreadable base: exits 1, NOTE says so, MISS not PEND" \
        "1 1 1" "$? $(grep -c '^  NOTE  cannot read revision 0123456789ab' "$TMPROOT/arch-bad.out") $(grep -c '^  MISS  sample-c\.sh' "$TMPROOT/arch-bad.out")"
  # Negative control: the script before this fix (pinned sha, never a moving ref) passes the same copy.
  git -C "$REPO" show 90c03bd1c:scripts/verify-hooks.sh > "$TMPROOT/prefix-vh.sh" 2>/dev/null
  if [[ ! -s "$TMPROOT/prefix-vh.sh" ]] || grep -q 'ALL_ON_MAIN' "$TMPROOT/prefix-vh.sh"; then
    check "[6g] negative control needs the pre-fix script at 90c03bd1c" "pre-fix" "unavailable"
  else
    cp "$TMPROOT/prefix-vh.sh" "$ARCH/scripts/.prefix-vh.sh"
    run_arch "$TMPROOT/arch-prefix.out" "$ARCH/scripts/.prefix-vh.sh"
    check "[6g] negative control: the pre-fix script exits 0 with sample-c PEND" \
          "0 1" "$? $(grep -c '^  PEND  sample-c\.sh' "$TMPROOT/arch-prefix.out")"
  fi
fi

# --- Test 7: a stray ancestor .git does not become REPO — 2026-12-11 -------------------------
# Discovery from a .git-less copy walks up; a bare .git above it (codex's sandbox leaves /tmp/.git)
# used to become REPO, so the run checked an empty dhx/ and printed "All 0 dhx hook sources wired".
STRAY="$TMPROOT/stray"
mkdir -p "$STRAY/copy/scripts" "$STRAY/copy/dhx" "$STRAY/home/.claude/hooks"
git init -q --bare "$STRAY/.git" >/dev/null 2>&1
cp "$SCRIPT" "$STRAY/copy/scripts/verify-hooks.sh"
printf '#!/usr/bin/env bash\n' > "$STRAY/copy/dhx/sample-s.sh"
if [[ ! -d "$STRAY/.git/objects" || -e "$STRAY/copy/.git" ]]; then
  check "[7] fixture: a bare .git above a .git-less copy" "planted" "missing"
else
  HOME="$STRAY/home" GIT_CEILING_DIRECTORIES="$TMPROOT" bash "$STRAY/copy/scripts/verify-hooks.sh" >"$TMPROOT/stray.out" 2>&1
  check "[7a] stray ancestor .git: the copy's unlinked source is MISS, exit 1" \
        "1 1" "$? $(grep -c '^  MISS  sample-s\.sh' "$TMPROOT/stray.out")"
  if [[ -s "$TMPROOT/prefix-vh.sh" ]] && ! grep -q 'ALL_ON_MAIN' "$TMPROOT/prefix-vh.sh"; then
    cp "$TMPROOT/prefix-vh.sh" "$STRAY/copy/scripts/.prefix-vh.sh"
    HOME="$STRAY/home" GIT_CEILING_DIRECTORIES="$TMPROOT" bash "$STRAY/copy/scripts/.prefix-vh.sh" >"$TMPROOT/stray-prefix.out" 2>&1
    check "[7b] negative control: the pre-fix script exits 0 having checked 0 sources" \
          "0 1" "$? $(grep -c '^All 0 dhx hook sources wired' "$TMPROOT/stray-prefix.out")"
  else
    check "[7b] negative control needs the pre-fix script at 90c03bd1c" "pre-fix" "unavailable"
  fi
fi

echo ""
echo "$PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]] || exit 1
exit 0
