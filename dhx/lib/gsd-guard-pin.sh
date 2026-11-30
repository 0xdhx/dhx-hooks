#!/usr/bin/env bash
# dhx/lib/gsd-guard-pin.sh — the ONE comparison between the live GSD secret-read guard and its
# reviewed pin (config/gsd-secret-guard-baseline.json). Every reader calls this instead of hashing on
# its own: dhx/dhx-gsd-secret-guard-watch.sh, tests/probes/probe-gsd-secret-guard-watch.sh [18], and
# ~/repos/skills scripts/lib/sym-core.sh (`guard_pin`, the /dhx:sym gsd-update after-install check;
# its pre-install shadow tier runs [18] against each staged install). Ruling: docs/decisions.md
# 2026-11-30 row; skills docs/decisions/2026-11-30-sym-guard-pin-version-free.md.
# Patterns: HP-114 (the installer stamps exactly one `// gsd-hook-version: <v>` line into the guard and
#           none into its lib/ files)
#
# WHY. /gsd:update rewrites line 2 of the guard to `// gsd-hook-version: <version>` on every release,
# so a raw-bytes pin moved on releases whose code was byte-identical (1.19.0→1.20.0, 1.20.0→1.20.1)
# and every reader — the hourly watch, the probe, the update's install question — called it a change.
# The pin now hashes the guard with that one line put back to the package template, which is the
# exact `hooks/dist` byte stream `npm pack` ships (verified 1.24.0: 55bf724a…600c both ways), plus
# each lib/ file the guard loads, which the installer copies unstamped.
#
#   gsd-guard-pin.sh <guard.js> <baseline.json>   compare; prints key=value lines
#       exit 0  match       every pinned byte matches
#       exit 1  changed     something pinned differs or is missing (the lines say what)
#       exit 3  undecided   no jq / no sha256 tool / unreadable baseline / baseline names no hash
#   gsd-guard-pin.sh --record <guard.js>            print the pin fields for a reviewed guard (JSON)
#       exit 2 when a load in the closure is not a string literal or does not resolve: a reviewer
#       must read it, and nothing is recorded around it.
#
# THE BLANKING RULE, stated so nobody widens it. Only when the guard holds EXACTLY ONE line starting
# `// gsd-hook-version: ` and that line is exactly `// gsd-hook-version: <digits>.<digits>.<digits>`
# is it replaced with `// gsd-hook-version: {{GSD_VERSION}}`. Zero such lines, two, or one in any
# other form (a suffix, a CR, a comment after it) leaves the bytes raw, so they match nothing a
# review recorded and the verdict is `changed`. The stamped version is reported separately
# (`stamp=`); comparing it to the installed gsd-core version is the caller's call.
#
# WHY THE LIB LIST NEEDS NO PARSING HERE. `lib_manifest` names every file the guard reaches through
# `require('./…')`, found at --record time. A release cannot add or redirect a load without editing a
# file already on the list, which changes that file's hash, so the hourly check only hashes listed
# files. Legacy baselines carrying only `sha256_16` (raw first-16 of the stamped file) are still
# compared raw, so fixtures and older checkouts keep their meaning.

set -uo pipefail

_sha() { # full hex sha256 of stdin
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 | cut -d' ' -f1
  else return 3; fi
}

# _unstamped <guard> -> prints "<stamp-state>\t<full sha of the blanked bytes>"
_unstamped() {
  local g="$1" n line st h
  n=$(grep -c '^// gsd-hook-version: ' "$g" 2>/dev/null) || n=0
  if [ "$n" = 1 ]; then
    line=$(grep '^// gsd-hook-version: ' "$g")
    if [[ "$line" =~ ^//\ gsd-hook-version:\ ([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
      st="${BASH_REMATCH[1]}"
      h=$(sed -E 's#^// gsd-hook-version: [0-9]+\.[0-9]+\.[0-9]+$#// gsd-hook-version: {{GSD_VERSION}}#' "$g" | _sha) || return 3
      printf '%s\t%s\n' "$st" "$h"; return 0
    fi
    st=malformed
  elif [ "$n" = 0 ]; then st=none
  else st=ambiguous; fi
  h=$(_sha < "$g") || return 3
  printf '%s\t%s\n' "$st" "$h"
}

if [ "${1:-}" = "--record" ]; then
  G="${2:-}"; [ -f "$G" ] || { echo "usage: gsd-guard-pin.sh --record <guard.js>" >&2; exit 2; }
  command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 || { echo "record needs node and jq" >&2; exit 3; }
  r=$(_unstamped "$G") || exit 3
  stamp=${r%%$'\t'*}; uns=${r#*$'\t'}
  [[ "$stamp" =~ ^[0-9] ]] || { echo "refusing to record: version line state is '$stamp', not one exact stamp" >&2; exit 2; }
  raw16=$(_sha < "$G" | cut -c1-16)
  # Closure: comments stripped, every require( must be a string literal; relative ones must resolve.
  libs=$(node -e '
    const fs=require("fs"),path=require("path"),crypto=require("crypto");
    const root=path.dirname(path.resolve(process.argv[1])); const start=path.basename(process.argv[1]);
    const seen=new Set(), q=[start], out={}, bad=[];
    const strip=t=>t.replace(/\/\*[\s\S]*?\*\//g,"").replace(/(^|[^:"\x27\\])\/\/.*$/gm,"$1");
    while(q.length){const r=q.shift(); if(seen.has(r))continue; seen.add(r);
      const p=path.join(root,r); if(!fs.existsSync(p)){bad.push("unresolved "+r);continue;}
      const t=strip(fs.readFileSync(p,"utf8"));
      for(const m of t.matchAll(/\brequire\s*\(([^)]*)\)/g)){const a=m[1].trim();
        const s=a.match(/^(["\x27])([^"\x27]+)\1$/); if(!s){bad.push(r+": non-literal require("+a+")");continue;}
        const spec=s[2]; if(!spec.startsWith(".")) continue;            // a built-in or package name
        let n=path.normalize(path.join(path.dirname(r),spec)); if(!n.endsWith(".js")) n+=".js";
        if(n.startsWith("..")){bad.push(r+": load leaves the hooks dir: "+spec);continue;}
        q.push(n);} }
    for(const r of [...seen].sort()) if(r!==start){const p=path.join(root,r);
      if(fs.existsSync(p)) out[r]=crypto.createHash("sha256").update(fs.readFileSync(p)).digest("hex");}
    if(bad.length){console.error(bad.join("\n")); process.exit(2);}
    process.stdout.write(JSON.stringify(out));' "$G") || exit 2
  jq -n --arg raw "$raw16" --arg u "$uns" --arg v "$stamp" --argjson libs "$libs" \
    '{sha256_16:$raw, sha256_unstamped:$u, gsd_hook_version_at_record:$v, lib_manifest:$libs}'
  exit 0
fi

G="${1:-}"; B="${2:-}"
[ -n "$G" ] && [ -n "$B" ] || { echo "usage: gsd-guard-pin.sh <guard.js> <baseline.json> | --record <guard.js>" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || exit 3
[ -r "$B" ] || exit 3
WANT_U=$(jq -r '.sha256_unstamped // empty' "$B" 2>/dev/null) || exit 3
WANT_R=$(jq -r '.sha256_16 // empty' "$B" 2>/dev/null) || exit 3
[ -n "$WANT_U" ] || [ -n "$WANT_R" ] || exit 3
printf '' | _sha >/dev/null 2>&1 || exit 3
# lib_manifest must be an object of relative paths that stay inside the guard's directory. Any other
# shape cannot be judged, and skipping it would read "match" with every lib/ file unchecked.
if [ -n "$WANT_U" ]; then
  jq -e '(.lib_manifest // {}) | type == "object" and all(keys[]; (startswith("/") or test("(^|/)\\.\\.(/|$)")) | not)' "$B" >/dev/null 2>&1 || exit 3
fi

VERDICT=match
if [ ! -f "$G" ]; then
  echo "verdict=changed"; echo "guard=absent path=$G"; exit 1
fi
if [ ! -r "$G" ]; then
  echo "verdict=changed"; echo "guard=unreadable path=$G"; exit 1
fi

if [ -n "$WANT_U" ]; then
  r=$(_unstamped "$G") || exit 3
  STAMP=${r%%$'\t'*}; HAVE=${r#*$'\t'}
  OUT=("mode=unstamped" "stamp=$STAMP")
  if [ "$HAVE" = "$WANT_U" ]; then OUT+=("guard=match")
  else OUT+=("guard=changed have=$HAVE want=$WANT_U"); VERDICT=changed; fi
  GDIR=$(dirname "$G")
  while IFS=$'\x1f' read -r rel want; do   # unit separator: a TAB is IFS whitespace and collapses empty fields
    [ -n "$rel" ] || continue
    f="$GDIR/$rel"
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then OUT+=("lib=missing $rel"); VERDICT=changed; continue; fi
    have=$(_sha < "$f") || exit 3
    [ "$have" = "$want" ] || { OUT+=("lib=changed $rel"); VERDICT=changed; }
  done < <(jq -r '.lib_manifest // {} | to_entries[] | "\(.key)\u001f\(.value)"' "$B" 2>/dev/null)
else
  HAVE=$(_sha < "$G" | cut -c1-16) || exit 3
  OUT=("mode=raw" "stamp=n/a")
  if [ "$HAVE" = "$WANT_R" ]; then OUT+=("guard=match")
  else OUT+=("guard=changed have=$HAVE want=$WANT_R"); VERDICT=changed; fi
fi

echo "verdict=$VERDICT"
printf '%s\n' "${OUT[@]}"
[ "$VERDICT" = match ] && exit 0 || exit 1
