#!/usr/bin/env bash
# probe-cc-tweaks-qualify-live.sh — scripts/cc-tweaks-qualify.py end to end on a real Claude Code build.
# OPT-IN: prints SKIP unless DHX_TWEAKS_QUALIFY_LIVE=1 (each run launches the build four times, ~15 s).
#
# 1. Invariant: on a real build, with the mod admitted from a managed marketplace, the qualifier reads
#    [1] whole-text edits of a composed section and of a tool description as PASS, exit 0;
#    [2] a required edit whose anchor is missing as HOLD, exit 5, naming the edit and the launcher line;
#    [3] the same edit marked "required": false as OMIT, exit 0;
#    [4] the repeated PASS as `(cached)`;
#    [5] the build with the policy that does NOT enable the mod as ERROR "not admitted", exit 4.
#    The mod is enabled only in a scratch copy of /etc/claude-code that the qualifier binds over
#    /etc/claude-code inside its own bwrap sandbox (DHX_TWEAKS_QUALIFY_ETC): the `dhx-mods` marketplace
#    there points at a scratch copy of this checkout's mods/, and config/managed-settings.d/58-dhx-tweaks.json
#    is added. The real /etc and /opt are only read. Cell [5] binds the same copy WITHOUT the 58 drop-in.
#    Section ids `act_dont_rederive` (and the tool `Read`) were measured on 2.1.349 to 2.1.352; a build
#    that stops composing it reads HOLD in [1] — re-pick the section, never loosen the verdict.
# 2. Backs: docs/decisions.md 2026-12-17 dhx-tweaks row (the qualifier ccup runs on each staged build).
# 3. Run: DHX_TWEAKS_QUALIFY_LIVE=1 bash tests/probes/probe-cc-tweaks-qualify-live.sh
#         CC_BINARY=<path> names the build (default: the newest under ~/.local/share/claude/versions).
#
# SAFE_FOR_LIVE: yes   (every launch runs inside the qualifier's bwrap sandbox: no network but loopback,
#                       scratch HOME and CLAUDE_CONFIG_DIR, the fake API answers 400; config, cache and
#                       policy copies all live under this probe's mktemp dir)
# LIVE_RUNTIME: yes    (an installed build is the subject)
# LIVE_SUBJECT: scripts/cc-tweaks-qualify.py mods/dhx-tweaks/hooks/register.ts config/managed-settings.d/58-dhx-tweaks.json
set -uo pipefail
if [[ "${DHX_TWEAKS_QUALIFY_LIVE:-}" != 1 ]]; then echo "SKIP opt-in: set DHX_TWEAKS_QUALIFY_LIVE=1"; exit 0; fi
command -v bwrap >/dev/null 2>&1 || { echo "SKIP bwrap not installed"; exit 0; }
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
Q="$REPO/scripts/cc-tweaks-qualify.py"
VERS="${CC_VERSIONS_DIR:-$HOME/.local/share/claude/versions}"
BIN="${CC_BINARY:-$VERS/$(ls "$VERS" 2>/dev/null | sort -V | tail -1)}"
[[ -x "$BIN" && -f "$BIN" ]] || { echo "FAIL no executable Claude Code build at $BIN"; exit 1; }
VER=$(basename "$BIN")
T=$(mktemp -d)
[[ -n "$T" && -d "$T" ]] || { echo "FAIL fixture setup: mktemp -d"; exit 1; }
trap 'rm -rf "$T"' EXIT
P=0; F=0
ok() { echo "OK   $1"; P=$((P + 1)); }
no() { echo "FAIL $1"; F=$((F + 1)); }

# Scratch policy: the live one, with dhx-mods pointing at this checkout's mods/ and the 58 drop-in added.
cp -a /etc/claude-code "$T/etc-off" && chmod -R u+w "$T/etc-off" && cp -a "$REPO/mods" "$T/mp" \
  && [[ -f "$T/etc-off/managed-settings.d/50-dhx-mods.json" ]] \
  && jq --arg p "$T/mp" '.extraKnownMarketplaces["dhx-mods"].source.path=$p' "$T/etc-off/managed-settings.d/50-dhx-mods.json" > "$T/50.json" \
  && mv "$T/50.json" "$T/etc-off/managed-settings.d/50-dhx-mods.json" && rm -f "$T/etc-off/managed-settings.d/58-dhx-tweaks.json" \
  && cp -a "$T/etc-off" "$T/etc" && cp "$REPO/config/managed-settings.d/58-dhx-tweaks.json" "$T/etc/managed-settings.d/" \
  || { echo "FAIL fixture setup: scratch policy copy (needs /etc/claude-code/managed-settings.d/50-dhx-mods.json)"; exit 1; }
[[ "$(jq -r '.extraKnownMarketplaces["dhx-mods"].source.path' "$T/etc/managed-settings.d/50-dhx-mods.json")" == "$T/mp" \
   && -f "$T/mp/dhx-tweaks/hooks/register.ts" ]] || { echo "FAIL fixture setup: scratch marketplace not wired"; exit 1; }

export DHX_TWEAKS_QUALIFY_CACHE="$T/cache" DHX_TWEAKS_QUALIFY_ETC="$T/etc"
qual() {  # <config> → sets OUT and RC
  DHX_TWEAKS_CONFIG="$1" python3 -I "$Q" pin >/dev/null || { OUT="pin failed"; RC=99; return; }
  OUT=$(DHX_TWEAKS_CONFIG="$1" python3 -I "$Q" compare "$BIN" --version "$VER" 2>&1); RC=$?
  ALL+="$OUT"$'\n'
}
ALL=""
cat > "$T/pass.json" <<'EOF'
{ "sections": { "act_dont_rederive": { "text": "PROBE-TWEAK section text." } },
  "tools": { "Read": { "text": "PROBE-TWEAK reads a file." } } }
EOF
jq '.sections.act_dont_rederive = {"replace": [{"find": "PROBE ANCHOR THAT NO BUILD HAS", "with": "x"}]}' "$T/pass.json" > "$T/hold.json"
jq '.sections.act_dont_rederive.required = false' "$T/hold.json" > "$T/omit.json"

qual "$T/pass.json"
if [[ $RC -eq 0 && "$OUT" == *"tweaks: PASS for Claude Code $VER: 2 customization(s) applied"* ]]; then ok "[1] PASS, exit 0 on $VER"
else no "[1] PASS expected on $VER (rc $RC): $OUT"; fi
qual "$T/pass.json"
if [[ $RC -eq 0 && "$OUT" == *"tweaks: PASS (cached) for Claude Code $VER"* ]]; then ok "[4] repeat reads (cached)"
else no "[4] cached PASS expected (rc $RC): $OUT"; fi
qual "$T/hold.json"
if [[ $RC -eq 5 && "$OUT" == *"section:act_dont_rederive: anchor-missing"* && "$OUT" == *'mark the edit "required": false and re-pin'* ]]; then ok "[2] HOLD, exit 5, edit and launcher line named"
else no "[2] HOLD expected (rc $RC): $OUT"; fi
qual "$T/omit.json"
if [[ $RC -eq 0 && "$OUT" == *"tweaks: OMIT for Claude Code $VER"* && "$OUT" == *"section:act_dont_rederive"* ]]; then ok "[3] OMIT, exit 0, edit named"
else no "[3] OMIT expected (rc $RC): $OUT"; fi
DHX_TWEAKS_QUALIFY_ETC="$T/etc-off" qual "$T/pass.json"
if [[ $RC -eq 4 && "$OUT" == *"was not admitted"* ]]; then ok "[5] mod not enabled: ERROR not admitted, exit 4"
else no "[5] ERROR not admitted expected (rc $RC): $OUT"; fi
stray=$(grep -v -e '^tweaks: ' -e '^$' <<<"$ALL")
if [[ -z "$stray" && -n "$ALL" ]]; then ok "every output line of every run begins 'tweaks: '"; else no "lines without 'tweaks: ': $stray"; fi
echo "$P passed, $F failed"
[[ $F -eq 0 ]]
