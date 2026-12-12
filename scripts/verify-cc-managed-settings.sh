#!/usr/bin/env bash
# scripts/verify-cc-managed-settings.sh — drift monitor for how Claude Code reads MANAGED settings.
#
# WHY THIS EXISTS. scripts/lib/mod-policy.js re-implements CC's managed-settings read so the
# status line can say whether the mod policy (allowManagedModsOnly, seated 2026-10-01) is in
# force: the /etc/claude-code root, the managed-settings.d drop-in filter and sort, the deep
# merge, the remote > MDM > file tier order, WSL's Windows root, and the option predicate
# (HP-070). A CC release that changes any of those leaves every probe green while the token
# lies — probe-health-mods.js encodes the 2.1.287 read order, it does not re-derive it. This
# script re-derives it from each installed build and diffs it against a committed baseline.
#
# WHAT IT CHECKS. scripts/lib/cc-managed-settings-fingerprint.js emits a rename-proof
# fingerprint per build (sections root, override, loader, filter, merge, customizer, predicate,
# wsl, filetier, tiers; the organization-session chain transform, transformdiff, optcollect,
# optplugins, optfilter, optaccept, optnames, orgask, orgflag, orgsource, entrylist, heldselect;
# the name-free `link` edges between them; literal — the lib header says what each is, how
# identifiers are numbered per function, and why an ambiguous name is EMPTY).
#
# WHERE IT RUNS. /ccup's per-bump checks § 1 (skills repo personal/ccup/references/
# per-bump-checks.md), at the moment a new build is installed, beside the circuit-breaker
# monitor. Not SessionStart and not CI: CI has no installed builds and would pass vacuously.
#
# SHAPE. Deliberately the same as scripts/verify-cc-circuit-breakers.sh — exit codes, baseline
# header, older-build skip, per-build cache — so one reading habit covers both.
#
# CACHE. A clean verdict is cached per executable identity (name + size + mtime, the sha256
# recorded inside) AND per extractor revision: a hash of this script, the baseline, and EVERY
# file the extractor loads (the lib reports them with --deps: itself and
# scripts/lib/ident-numbering.js today). A change to any of them re-judges every build; before
# 2026-10-17 a lib-only fix left an older clean verdict standing. EMPTY and DRIFT are never cached.
#
# USAGE
#   bash scripts/verify-cc-managed-settings.sh                 # check every installed build
#   bash scripts/verify-cc-managed-settings.sh --print <exe>   # emit the snapshot for a build
#   bash scripts/verify-cc-managed-settings.sh --no-cache      # force re-extraction
# Baseline: config/cc-managed-settings.txt (regenerate with --print after a REVIEWED drift,
# and re-check scripts/lib/mod-policy.js + HP-070 against what moved before accepting).
#
# Override seams (probes): CC_VERSIONS_DIR, CC_MS_BASELINE, CC_MS_CACHE_DIR.
#
# EXIT CODES
#   0  every installed build at or above the baseline build matches (or was cached clean)
#   1  at least one build DRIFTED — read the diff on stderr
#   2  an extraction came back EMPTY on at least one build (an anchor stopped matching, or a
#      name did not resolve to exactly one definition), or nothing was inspected
#   3  usage / baseline missing
#   4  every build that could be read matches, and at least one build is compiled ahead of time
#      (scripts/lib/cc-build-kind.js says `aot`): its read order is NOT measured. Not a clean pass.
#      No replacement: the policy snapshot brief was declined 2026-12-12 (operator, live). The harm
#      (a user-tier mod admitted while mod-policy.js says `on`) is watched from the outcome by
#      scripts/lib/mods-scan.js --session, which reads Claude Code's own plugin.register verdict.
#      Record: .planning/backlog/rejected/2026-12-10-managed-policy-snapshot-for-compiled-cc-builds.md.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSIONS_DIR="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
BASELINE="${CC_MS_BASELINE:-$REPO/config/cc-managed-settings.txt}"
CACHE_DIR="${CC_MS_CACHE_DIR:-$HOME/.cache/dhx/cc-managed-settings}"
FP="$REPO/scripts/lib/cc-managed-settings-fingerprint.js"
TAG="[cc-managed-settings]"

MODE=check; NO_CACHE=0; PRINT_TARGET=""
while [ $# -gt 0 ]; do
  case "$1" in
    --print) MODE=print; PRINT_TARGET="${2:-}"; shift ;;
    --no-cache) NO_CACHE=1 ;;
    -h|--help) sed -n '2,46p' "$0"; exit 0 ;;
    *) echo "$TAG unknown argument: $1" >&2; exit 3 ;;
  esac
  shift
done

[ -r "$FP" ] || { echo "$TAG fingerprint lib missing: $FP" >&2; exit 3; }
command -v node >/dev/null 2>&1 || { echo "$TAG node not on PATH — nothing was inspected (not a pass)" >&2; exit 2; }

snapshot() { node "$FP" "$1"; }
# build_kind <exe> — aot | js-bundle | unknown; any failure answers unknown, which extracts as before.
build_kind() { local k; k=$(node "$REPO/scripts/lib/cc-build-kind.js" "$1" 2>/dev/null) || { echo unknown; return 0; }; printf '%s\n' "${k%%$'\t'*}"; }

# The extractor revision for the cache key. An unlistable dependency set disables the cache
# rather than reusing a verdict an unknown extractor gave.
EXTRACTOR_REV=""
if deps=$(node "$FP" --deps 2>/dev/null) && [ -n "$deps" ]; then
  EXTRACTOR_REV=$( { cat "${BASH_SOURCE[0]}" "$BASELINE" "$REPO/scripts/lib/cc-build-kind.js"; while IFS= read -r f; do cat "$f"; done <<<"$deps"; } 2>/dev/null | sha256sum | cut -c1-12)
fi
CACHE_USABLE=1; [ -n "$EXTRACTOR_REV" ] || CACHE_USABLE=0

if [ "$MODE" = print ]; then
  [ -f "$PRINT_TARGET" ] || { echo "$TAG --print needs an executable path" >&2; exit 3; }
  if [ "$(build_kind "$PRINT_TARGET")" = aot ]; then
    echo "$TAG --print refused: $(basename "$PRINT_TARGET") is compiled ahead of time; there is no read order to snapshot" >&2; exit 4
  fi
  out=$(snapshot "$PRINT_TARGET"); rc=$?
  if [ $rc -ne 0 ] || [ -z "$out" ]; then
    echo "$TAG EMPTY EXTRACTION from $PRINT_TARGET — anchors need re-deriving" >&2; exit 2
  fi
  printf '# baseline-build: %s\n%s\n' "$(basename "$PRINT_TARGET")" "$out"
  exit 0
fi

[ -r "$BASELINE" ] || { echo "$TAG baseline missing: $BASELINE" >&2; exit 3; }
[ -d "$VERSIONS_DIR" ] || { echo "$TAG no versions dir at $VERSIONS_DIR — nothing to inspect (not a pass)" >&2; exit 2; }

baseline_core=$(command grep -v '^#' "$BASELINE")
baseline_build=$(sed -n 's/^# baseline-build: *//p' "$BASELINE" | head -1)
[ -n "$baseline_core" ] || { echo "$TAG baseline has no fingerprint lines: $BASELINE" >&2; exit 3; }

DRIFT=0; EMPTY=0; SEEN=0; COMPILED=0
shopt -s nullglob
for exe in "$VERSIONS_DIR"/*; do
  [ -f "$exe" ] || continue
  ver=$(basename "$exe")
  # Builds OLDER than the baseline build are history, not drift (2.1.285 predates the mod
  # policy entirely and has no allowManagedModsOnly to fingerprint).
  if [ -n "$baseline_build" ] && [ "$ver" != "$baseline_build" ] && \
     [ "$(printf '%s\n%s\n' "$ver" "$baseline_build" | sort -V | head -1)" = "$ver" ]; then
    continue
  fi
  SEEN=$((SEEN + 1))
  ident="$ver.$(stat -c '%s.%Y' "$exe" 2>/dev/null || echo 0).$EXTRACTOR_REV"
  cache="$CACHE_DIR/$ident.ok"
  if [ "$NO_CACHE" -eq 0 ] && [ "$CACHE_USABLE" -eq 1 ] && [ -f "$cache" ] && [ "$cache" -nt "$BASELINE" ]; then continue; fi
  # Compiled ahead of time (docs/decisions.md 2026-12-10): no JavaScript to read, so a named
  # UNMEASURED and no extraction; the answer is memoised under the same identity as a clean verdict.
  aotm="$CACHE_DIR/$ident.aot"
  if { [ "$NO_CACHE" -eq 0 ] && [ "$CACHE_USABLE" -eq 1 ] && [ -f "$aotm" ]; } || [ "$(build_kind "$exe")" = aot ]; then
    [ "$NO_CACHE" -eq 1 ] || [ "$CACHE_USABLE" -eq 0 ] || { mkdir -p "$CACHE_DIR" && : > "$aotm"; } 2>/dev/null
    COMPILED=$((COMPILED + 1))
    echo "$TAG UNMEASURED on $ver — compiled ahead of time: the managed-settings read order is not readable from it, so scripts/lib/mod-policy.js is unverified on this build (docs/decisions.md 2026-12-10); no replacement by design: an admitted user-tier mod is reported by scripts/lib/mods-scan.js --session from Claude Code's own log" >&2
    continue
  fi

  snap=$(snapshot "$exe" 2>/dev/null); rc=$?
  if [ $rc -ne 0 ] || [ -z "$snap" ]; then
    echo "$TAG EMPTY EXTRACTION on $ver — an anchor stopped matching or a name did not resolve to one definition; this is NOT a clean result" >&2
    node "$FP" "$exe" 2>&1 >/dev/null | sed 's/^/    /' >&2
    EMPTY=1; continue
  fi
  if [ "$snap" != "$baseline_core" ]; then
    DRIFT=1
    echo "$TAG DRIFT on $ver — managed-settings read differs from $BASELINE:" >&2
    diff <(printf '%s\n' "$baseline_core") <(printf '%s\n' "$snap") | sed 's/^/    /' >&2
    echo "$TAG    review scripts/lib/mod-policy.js and HP-070 against the diff; if accepted:" >&2
    echo "$TAG    bash scripts/verify-cc-managed-settings.sh --print $exe > config/cc-managed-settings.txt" >&2
    continue
  fi
  [ "$CACHE_USABLE" -eq 1 ] && mkdir -p "$CACHE_DIR" 2>/dev/null && printf 'sha256=%s\nchecked=%s\n' \
    "$(sha256sum "$exe" 2>/dev/null | cut -c1-64)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$cache" 2>/dev/null
done

if [ "$SEEN" -eq 0 ]; then
  echo "$TAG no build at or above ${baseline_build:-the baseline} under $VERSIONS_DIR — nothing was inspected (not a pass)" >&2; exit 2
fi
[ "$EMPTY" -eq 1 ] && exit 2
[ "$DRIFT" -eq 1 ] && exit 1
[ "$COMPILED" -gt 0 ] && exit 4
exit 0
