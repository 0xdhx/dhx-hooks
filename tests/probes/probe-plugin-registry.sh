#!/bin/bash
# Exercises the plugin-registry drift detector added to
# dhx/statusline-wrapper.js (checkPluginRegistry / readHealthCache wiring).
#
# Backs docs/decisions.md 2026-04-24 plugin-registry-drift row + HP-025.
# Run: bash tests/probes/probe-plugin-registry.sh
#
# For each of the 6 drift states we stand up an isolated tmpdir-as-config
# (never touching live $CLAUDE_CONFIG_DIR), populate
#   plugins/known_marketplaces.json, plugins/installed_plugins.json,
#   settings.json -> settings-real.json
# with the mutation, invoke node dhx/statusline-wrapper.js with synthesized
# stdin, and assert the expected `registry:<STATE>:<key>` substring appears
# in stdout. Final case asserts a clean shape — everything consistent — emits
# no `registry:` segment.
#
# Safety note: tmpdir is created per-run and cleaned on EXIT. Live registry
# files are never mutated. The directory-source marketplace path used in the
# fixtures is `/home/dhx/repos/hooks/dhx-plugin`, which exists; a tmpdir
# alternative path is also used to synthesize the PATH mismatch case.

# SAFE_FOR_LIVE: yes   (mktemp tmpdir-as-config; HOME=$cfg/cache-dhx-home; never mutates live registry)
set -u

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WRAPPER="$REPO_ROOT/dhx/statusline-wrapper.js"
LIVE_MK_PATH="/home/dhx/repos/hooks/dhx-plugin"

TMPDIR=$(mktemp -d)
[[ -n "$TMPDIR" && -d "$TMPDIR" ]] || { echo "FAIL fixture setup: mktemp -d failed for TMPDIR"; exit 1; }
trap 'rm -rf "$TMPDIR"' EXIT

PASS=0
FAIL=0

make_case_dir() {
  local name=$1
  local cfg="$TMPDIR/$name"
  mkdir -p "$cfg/plugins" "$cfg/cache-dhx" "$cfg/cache-dhx-home/.claude/hooks"
  # The wrapper require()s dhx-statusline.js from $HOME/.claude/hooks/ at
  # module-init time (added 2026-04-28 to share signals helpers). Probes
  # override HOME, so the renderer must be reachable at the overridden path
  # or the wrapper crashes uncatchably. Symlink the live source.
  ln -sf "$REPO_ROOT/dhx/dhx-statusline.js" \
         "$cfg/cache-dhx-home/.claude/hooks/dhx-statusline.js"
  echo "$cfg"
}

# Build a consistent baseline pair for a given CFG — marketplace declared +
# registered at LIVE_MK_PATH, plugin enabled + installed. Individual cases
# overwrite one field to synthesize each drift state.
write_baseline() {
  local cfg=$1
  # settings.json via real-file + symlink so the wrapper's realpathSync
  # resolves cleanly.
  cat > "$cfg/settings-real.json" <<JSON
{
  "enabledPlugins": {"dhx@dhx-local": true},
  "extraKnownMarketplaces": {
    "dhx-local": {
      "source": {"source": "directory", "path": "$LIVE_MK_PATH"}
    }
  }
}
JSON
  ln -sf "$cfg/settings-real.json" "$cfg/settings.json"

  cat > "$cfg/plugins/known_marketplaces.json" <<JSON
{
  "dhx-local": {
    "source": {"source": "directory", "path": "$LIVE_MK_PATH"},
    "installLocation": "$LIVE_MK_PATH",
    "lastUpdated": "2026-04-24T00:00:00.000Z"
  }
}
JSON

  cat > "$cfg/plugins/installed_plugins.json" <<JSON
{
  "version": 2,
  "plugins": {
    "dhx@dhx-local": [
      {
        "scope": "user",
        "installPath": "/dev/null",
        "version": "0.1.0",
        "installedAt": "2026-04-24T00:00:00.000Z",
        "lastUpdated": "2026-04-24T00:00:00.000Z"
      }
    ]
  }
}
JSON
}

run_wrapper() {
  local cfg=$1
  # Unique session id + throwaway transcript → wrapper skips cache-age segment
  # and writes a fresh drift snapshot per case (nothing carries across cases).
  local sid="probe-plugin-registry-$RANDOM"
  local stdin="{\"session_id\":\"$sid\",\"workspace\":{\"current_dir\":\"$REPO_ROOT\"},\"transcript_path\":\"/tmp/none\"}"
  # DHX_REGISTRY_SUPPRESS_MS=0 disables the startup suppression window so each
  # case fires its registry signal immediately — this probe tests the detector
  # itself, not the suppression window. Suppression is exercised separately
  # in scenarios 10-11 below.
  CLAUDE_CONFIG_DIR="$cfg" \
    HOME="$cfg/cache-dhx-home" \
    DHX_REGISTRY_SUPPRESS_MS=0 \
    node "$WRAPPER" <<< "$stdin" 2>/dev/null || true
  # HOME override isolates ~/.cache/dhx/ — the wrapper silently no-ops missing
  # health.json so the probe output stays free of live health signals.
}

assert_contains() {
  local name=$1
  local needle=$2
  local haystack=$3
  if [[ "$haystack" == *"$needle"* ]]; then
    printf '  \u2713 %s (saw %q)\n' "$name" "$needle"
    PASS=$((PASS + 1))
  else
    printf '  \u2717 %s: expected substring %q\n      output: %q\n' "$name" "$needle" "$haystack"
    FAIL=$((FAIL + 1))
  fi
}

assert_not_contains() {
  local name=$1
  local needle=$2
  local haystack=$3
  if [[ "$haystack" != *"$needle"* ]]; then
    printf '  \u2713 %s (no %q)\n' "$name" "$needle"
    PASS=$((PASS + 1))
  else
    printf '  \u2717 %s: unexpected substring %q\n      output: %q\n' "$name" "$needle" "$haystack"
    FAIL=$((FAIL + 1))
  fi
}

echo "=== plugin-registry drift detector (tmpdir-isolated) ==="

# ---- 1. UNREADABLE on known_marketplaces.json ----
cfg=$(make_case_dir "unreadable-km")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
rm -f "$cfg/plugins/known_marketplaces.json"
out=$(run_wrapper "$cfg")
assert_contains "UNREADABLE:known_marketplaces.json" "registry:UNREADABLE:known_marketplaces.json" "$out"

# ---- 2. UNREADABLE on installed_plugins.json ----
cfg=$(make_case_dir "unreadable-ip")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
rm -f "$cfg/plugins/installed_plugins.json"
out=$(run_wrapper "$cfg")
assert_contains "UNREADABLE:installed_plugins.json" "registry:UNREADABLE:installed_plugins.json" "$out"

# ---- 3. BADJSON on known_marketplaces.json ----
cfg=$(make_case_dir "badjson-km")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
printf '{ this is not json ' > "$cfg/plugins/known_marketplaces.json"
out=$(run_wrapper "$cfg")
assert_contains "BADJSON:known_marketplaces.json" "registry:BADJSON:known_marketplaces.json" "$out"

# ---- 4. BADJSON on installed_plugins.json ----
cfg=$(make_case_dir "badjson-ip")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
printf '}}}' > "$cfg/plugins/installed_plugins.json"
out=$(run_wrapper "$cfg")
assert_contains "BADJSON:installed_plugins.json" "registry:BADJSON:installed_plugins.json" "$out"

# ---- 5. MISSING: km lacks the dhx-local key ----
cfg=$(make_case_dir "missing")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
cat > "$cfg/plugins/known_marketplaces.json" <<'JSON'
{
  "other-marketplace": {
    "source": {"source": "github", "repo": "foo/bar"},
    "installLocation": "/dev/null"
  }
}
JSON
out=$(run_wrapper "$cfg")
assert_contains "MISSING:dhx-local" "registry:MISSING:dhx-local" "$out"

# ---- 6. PATH: km points at a different directory than settings ----
cfg=$(make_case_dir "path")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
BOGUS_DIR="$cfg/bogus-location"
mkdir -p "$BOGUS_DIR"
cat > "$cfg/plugins/known_marketplaces.json" <<JSON
{
  "dhx-local": {
    "source": {"source": "directory", "path": "$BOGUS_DIR"},
    "installLocation": "$BOGUS_DIR",
    "lastUpdated": "2026-04-24T00:00:00.000Z"
  }
}
JSON
out=$(run_wrapper "$cfg")
assert_contains "PATH:dhx-local" "registry:PATH:dhx-local" "$out"

# ---- 7. UNINSTALLED: plugin absent from installed_plugins ----
cfg=$(make_case_dir "uninstalled")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
cat > "$cfg/plugins/installed_plugins.json" <<'JSON'
{
  "version": 2,
  "plugins": {
    "other-plugin@other-marketplace": []
  }
}
JSON
out=$(run_wrapper "$cfg")
assert_contains "UNINSTALLED:dhx@dhx-local" "registry:UNINSTALLED:dhx@dhx-local" "$out"

# ---- 8. DISABLED: installed but enabledPlugins[...] !== true ----
cfg=$(make_case_dir "disabled")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
cat > "$cfg/settings-real.json" <<JSON
{
  "enabledPlugins": {"dhx@dhx-local": false},
  "extraKnownMarketplaces": {
    "dhx-local": {
      "source": {"source": "directory", "path": "$LIVE_MK_PATH"}
    }
  }
}
JSON
out=$(run_wrapper "$cfg")
assert_contains "DISABLED:dhx@dhx-local" "registry:DISABLED:dhx@dhx-local" "$out"

# ---- 9. Clean (positive case): baseline everything, no mutation ----
cfg=$(make_case_dir "clean")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
out=$(run_wrapper "$cfg")
assert_not_contains "clean-state-no-registry-segment" "registry:" "$out"

# ---- 9b. Delivered marketplace (2026-10-12): every path through a `current` symlink ----
# The keys heal declares ~/.local/share/dhx-guards/current/dhx-plugin and CC records it verbatim
# (HP-087). Through the link is clean; a record naming the RESOLVED <sha> tree is the registry
# heal's STALE to repair, not a PATH alarm here (realpaths agree, the manifest loads).
cfg=$(make_case_dir "delivered")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
mkdir -p "$cfg/guards/sha1/dhx-plugin"
ln -s sha1 "$cfg/guards/current"
DELIV="$cfg/guards/current/dhx-plugin"
LIVE_MK_PATH_SAVE=$LIVE_MK_PATH; LIVE_MK_PATH=$DELIV
write_baseline "$cfg"
LIVE_MK_PATH=$LIVE_MK_PATH_SAVE
out=$(run_wrapper "$cfg")
assert_not_contains "delivered-through-current-no-registry-segment" "registry:" "$out"
jq --arg p "$cfg/guards/sha1/dhx-plugin" '."dhx-local".installLocation = $p | ."dhx-local".source.path = $p' \
  "$cfg/plugins/known_marketplaces.json" > "$cfg/km.tmp" && mv "$cfg/km.tmp" "$cfg/plugins/known_marketplaces.json"
out=$(run_wrapper "$cfg")
assert_not_contains "delivered-resolved-sha-record-no-PATH-alarm" "registry:PATH" "$out"

# ---- 10. Startup suppression: fresh snapshot + MISSING → no registry segment ----
# REGISTRY_STARTUP_SUPPRESS_MS defaults to 30s. With no DHX_REGISTRY_SUPPRESS_MS
# override and no pre-aged snapshot, every refresh should fall in the
# fail-safe path (snapshot absent → suppress) OR the fresh-mtime path
# (snapshot just written by checkDrift this same call → mtime ≈ now). Either
# way the MISSING token must NOT appear.
cfg=$(make_case_dir "suppress-fresh")
[[ -n "$cfg" && -d "$cfg" ]] || { echo "FAIL fixture setup: make_case_dir did not create a directory for cfg"; exit 1; }
write_baseline "$cfg"
cat > "$cfg/plugins/known_marketplaces.json" <<'JSON'
{"other-marketplace": {"source": {"source": "github", "repo": "foo/bar"}, "installLocation": "/dev/null"}}
JSON
sid="probe-plugin-registry-suppress-fresh-$RANDOM"
stdin="{\"session_id\":\"$sid\",\"workspace\":{\"current_dir\":\"$REPO_ROOT\"},\"transcript_path\":\"/tmp/none\"}"
# NOTE: no DHX_REGISTRY_SUPPRESS_MS override — default 30s suppression active
out=$(CLAUDE_CONFIG_DIR="$cfg" HOME="$cfg/cache-dhx-home" \
  node "$WRAPPER" <<< "$stdin" 2>/dev/null || true)
assert_not_contains "startup-suppression-hides-MISSING" "registry:MISSING" "$out"

# NOTE on the post-window path: a "snapshot present + age > threshold → MISSING
# fires" scenario was prototyped here but couldn't be reliably wired from bash —
# the snapshot path is keyed by `findCCTicks(process.ppid)` which returns a
# host-specific suffix. Pre-seeding the file at the right path requires
# replicating /proc walk logic from the test harness. The existing scenarios
# 1-8 (DHX_REGISTRY_SUPPRESS_MS=0) prove the detector fires correctly when the
# suppression check is bypassed; the wrapper's age-check branch is plain
# `if (ageMs < threshold) return '';` — bypass-equivalent for ageMs >= threshold.
# Coverage gap is bounded; persistent-failure validation lives in the
# bash-probe's live-config informational pass below.

# Advisory: report what live CLAUDE_CONFIG_DIR looks like but do NOT gate
# pass/fail on it. The whole point of this detector is to surface real-world
# drift — if the machine is incidentally drifted when the probe runs, that's
# a signal not a test failure. The 6 isolated-tmpdir tests above are the
# contract.
LIVE_CFG="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if [[ -d "$LIVE_CFG/plugins" ]]; then
  sid="probe-plugin-registry-live-$RANDOM"
  stdin="{\"session_id\":\"$sid\",\"workspace\":{\"current_dir\":\"$REPO_ROOT\"},\"transcript_path\":\"/tmp/none\"}"
  out=$(node "$WRAPPER" <<< "$stdin" 2>/dev/null || true)
  live_segment=$(printf '%s' "$out" | grep -oE 'registry:[A-Z]+:[A-Za-z0-9@_.-]+' | head -1 || true)
  if [[ -z "$live_segment" ]]; then
    printf '  \u2139 live CLAUDE_CONFIG_DIR clean (no registry: segment)\n'
  else
    printf '  \u2139 live CLAUDE_CONFIG_DIR DRIFTED — detector firing: %s\n' "$live_segment"
    printf '    (informational — probe contract is the 6 isolated states above)\n'
  fi
fi

echo "---"
echo "PASS: $PASS  FAIL: $FAIL"
exit $FAIL
