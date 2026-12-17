#!/usr/bin/env bash
# dhx-key-coverage-audit.sh — posture check: warn when an SSH private key on this
# machine is not covered by BOTH key-protection layers — and, since 2026-10-08, when a
# secret directory or Compose secret file under ~/repos is not (the secret-coverage block).
# Run hourly by scripts/dhx-posture-watch.sh (a user systemd timer), which sends a finding to
# the hub as one alert; a SessionStart child until 2026-11-21 (docs/decisions.md row).
# Patterns: HP-012 (the live settings file, resolved through CLAUDE_CONFIG_DIR, is the truth)
#
# VERDICT CONTRACT (shared with the other posture checks, scripts/dhx-posture-watch.sh):
#   exit 0, stdout empty      every key and secret location is covered
#   exit 0, stdout non-empty  a gap; stdout is the alert (line 1 = its title)
#   exit 3, stdout empty      could not decide (no jq, settings or guard config unreadable)
#
# WHY: the 2026-09-15 key arc replaced the `Read(~/.ssh/id_*)` deny glob with exact
# names, because the glob also swallowed `id_ed25519.pub` and CC's matcher offers no
# carve-out (extglob unsupported, negated class unsupported, an explicit allow loses
# to the deny — all measured; docs/decisions.md 2026-09-15 row). Exact names cost a
# residual: a key minted LATER is covered by no rule until someone adds one. That is
# a residual guarded by human memory, which is not a guard. This hook is the detector
# that replaces the memory: it enumerates the private keys that actually exist and
# names any whose protection is incomplete, with the line to paste.
#
# THE TWO LAYERS, and why both are checked:
#   1. CC deny rule  — `Read(<path>)` in the live settings. Survives a hook crash.
#   2. dhx-key-read-guard.js — text-matches command operands. Covers names no rule
#      lists, but FAILS OPEN on a hook-internal error (its own stated residual).
# Neither subsumes the other, so a key missing either layer is reported.
#
# NEVER READS KEY MATERIAL. Private keys are located by inference only — a `*.pub`
# whose sibling exists, or an `IdentityFile` target — never by opening a file to look
# for a PEM header. The file contents of a private key are never read by this script.
#
# SECRET COVERAGE (2026-10-08 — hooks docs/decisions.md row of that date). The key guard
# protects configured secret files by INVENTORY (config secret_dirs / secret_files), so a
# repo that adopts file-mounted secrets later is covered by nothing until someone lists it.
# This block names such locations: every non-empty directory named `secrets` under
# $DHX_SECRET_AUDIT_ROOT (default ~/repos; node_modules / .git / venvs / worktrees pruned,
# depth 6), and every file a Compose file's top-level `secrets:` block names via `file:`
# that exists (resolved against the Compose file's dir or one subdir below it — Compose
# resolves against the PROJECT dir, which may be a subdir). Same two layers as keys: a
# `Read(<dir>/**)` / `Read(<file>)` deny rule, and a secret_dirs / secret_files entry. It
# lists names and parses Compose YAML; it never opens a secret file.
# A location the heuristic finds that holds no credentials is listed, with a reason, in config
# `secret_audit_exempt` (2026-12-17) and skipped; the guard never reads that key.
#
# Silent on the happy path. Every error path is "could not decide" (exit 3), never a silent
# exit 0: the driver closes an open alert on exit 0 with no output, so a check that cannot run
# must not read as a covered machine.
#
# Config: reads config/key-read-guard.json (the guard's own config — single source of
# truth for ssh_configs + extra_key_basenames) from the tree this script was delivered in, the
# same copy the deployed guard reads (scripts/deploy-dhx-hooks.sh). Overrides, used by the probe:
#   DHX_KEY_GUARD_CONFIG=<path>       guard config
#   DHX_KEY_COVERAGE_SETTINGS=<path>  settings.json to audit
#   DHX_SECRET_AUDIT_ROOT=<dir>       tree searched for secret dirs / Compose files
# Probe: tests/probes/probe-dhx-key-coverage-audit.sh

set -uo pipefail

UNDECIDED=3
command -v jq >/dev/null 2>&1 || exit "$UNDECIDED"

GUARD_CONFIG="${DHX_KEY_GUARD_CONFIG:-$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../config/key-read-guard.json}"
SETTINGS="${DHX_KEY_COVERAGE_SETTINGS:-}"
if [[ -z "$SETTINGS" ]]; then
  SETTINGS=$(readlink -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null) || exit "$UNDECIDED"
fi
[[ -r "$GUARD_CONFIG" && -r "$SETTINGS" ]] || exit "$UNDECIDED"

# --- guard config ---------------------------------------------------------------
mapfile -t SSH_CONFIGS < <(jq -r '.ssh_configs[]? // empty' "$GUARD_CONFIG" 2>/dev/null) || exit "$UNDECIDED"
mapfile -t EXTRA_NAMES < <(jq -r '.extra_key_basenames[]? // empty' "$GUARD_CONFIG" 2>/dev/null) || exit "$UNDECIDED"

# ~ expansion for config-declared paths (the guard accepts a leading ~/).
expand_tilde() { case "$1" in "~/"*) printf '%s/%s' "$HOME" "${1#\~/}" ;; *) printf '%s' "$1" ;; esac; }

# --- deny patterns, normalized to absolute glob patterns -------------------------
# `Read(~/x)` -> $HOME/x. `Read(//abs)` -> /abs (CC's absolute-path prefix: a single
# leading / is relative to the settings file, so // is how an absolute rule is spelled).
# Anything still not absolute cannot match a key path and is dropped.
DENY_PATTERNS=()
while IFS= read -r rule; do
  [[ "$rule" == Read\(*\) ]] || continue
  pat="${rule#Read(}"; pat="${pat%)}"
  case "$pat" in
    "~/"*) pat="$HOME/${pat#\~/}" ;;
    "//"*) pat="${pat#/}" ;;
    "/"*)  : ;;
    *)     continue ;;
  esac
  DENY_PATTERNS+=("$pat")
done < <(jq -r '.permissions.deny[]? // empty' "$SETTINGS" 2>/dev/null)

# --- candidate private keys ------------------------------------------------------
# Located WITHOUT reading any file's contents:
#   (a) every `<name>.pub` whose sibling `<name>` exists — the universal keypair shape
#   (b) every IdentityFile target named by a configured ssh config
# A `~/.ssh/<name>` IdentityFile resolves against THAT config's own directory: in the
# Windows-side config `~` is the Windows home, which from WSL is the config's own dir.
CANDIDATES=()
IDENTITY_TARGETS=()
add_candidate() { local p=$1; local c; for c in "${CANDIDATES[@]+"${CANDIDATES[@]}"}"; do [[ "$c" == "$p" ]] && return 0; done; CANDIDATES+=("$p"); }

for cfg in "${SSH_CONFIGS[@]+"${SSH_CONFIGS[@]}"}"; do
  cfg=$(expand_tilde "$cfg")
  dir=$(dirname "$cfg")
  [[ -d "$dir" ]] || continue
  for pub in "$dir"/*.pub; do
    [[ -e "$pub" ]] || continue
    priv="${pub%.pub}"
    [[ -f "$priv" ]] && add_candidate "$priv"
  done
  [[ -r "$cfg" ]] || continue
  while IFS= read -r target; do
    [[ -n "$target" ]] || continue
    case "$target" in
      "~/.ssh/"*) target="$dir/${target#\~/.ssh/}" ;;
      "~/"*)      target="$HOME/${target#\~/}" ;;
    esac
    IDENTITY_TARGETS+=("$target")
    [[ -f "$target" ]] && add_candidate "$target"
  done < <(awk 'tolower($1)=="identityfile" {print $2}' "$cfg" 2>/dev/null)
done

# --- coverage tests --------------------------------------------------------------
# Layer 1: any deny pattern glob-matching the path. Unquoted RHS = glob match, and in
# [[ ]] pattern matching `*` spans `/`, so `~/.ssh/**` matches a key path as CC intends.
covered_by_rule() {
  local path=$1 pat
  for pat in "${DENY_PATTERNS[@]+"${DENY_PATTERNS[@]}"}"; do
    # shellcheck disable=SC2053
    [[ "$path" == $pat ]] && return 0
  done
  return 1
}

# Layer 2: the guard's own predicate — algorithm-anchored basename, an IdentityFile
# target in a configured config, or an extra_key_basenames entry. Mirrors
# KEY_BASENAME_RE in dhx/dhx-key-read-guard.js.
# INVARIANT: this regex tracks KEY_BASENAME_RE in dhx/dhx-key-read-guard.js. If that
# predicate changes, this one must change with it or the audit reports the wrong layer.
covered_by_guard() {
  local path=$1 base name t
  base=$(basename "$path")
  [[ "$base" =~ ^id_(rsa|dsa|ecdsa|ed25519)(_sk)?([._-][a-z0-9._-]*)?$ ]] && return 0
  for name in "${EXTRA_NAMES[@]+"${EXTRA_NAMES[@]}"}"; do
    [[ "$base" == "$name" ]] && return 0
  done
  for t in "${IDENTITY_TARGETS[@]+"${IDENTITY_TARGETS[@]}"}"; do
    [[ "$t" == "$path" ]] && return 0
  done
  return 1
}

# Display spelling: ~ for $HOME. Shorter (the 76-char content width is a hard ceiling
# and a wrapped line loses its indent, inverting the hierarchy) and it matches how the
# deny rule itself is written, so the line reads as the thing you are about to paste.
display_path() {
  case "$1" in "$HOME/"*) printf '~/%s' "${1#"$HOME"/}" ;; *) printf '%s' "$1" ;; esac
}

# The deny-rule spelling for a path: ~/ inside $HOME, else CC's // absolute form.
rule_for() {
  local path=$1
  case "$path" in
    "$HOME/"*) printf 'Read(~/%s)' "${path#"$HOME"/}" ;;
    *)         printf 'Read(/%s)' "$path" ;;
  esac
}

# --- report ----------------------------------------------------------------------
# Parallel arrays, NOT tab-joined rows split by `IFS=$'\t' read`: TAB is IFS whitespace, so
# `read` collapses an empty field and shifts the rest left (docs/decisions.md 2026-09-25 row).
# Three arrays need no delimiter at all.
GAPS=() GAP_RULE=() GAP_GUARD=()
for key in "${CANDIDATES[@]+"${CANDIDATES[@]}"}"; do
  rule_ok=no; guard_ok=no
  covered_by_rule "$key" && rule_ok=yes
  covered_by_guard "$key" && guard_ok=yes
  [[ "$rule_ok" == yes && "$guard_ok" == yes ]] && continue
  GAPS+=("$key"); GAP_RULE+=("$rule_ok"); GAP_GUARD+=("$guard_ok")
done

# --- configured secret locations (2026-10-08) -------------------------------------
SECRET_ROOT="${DHX_SECRET_AUDIT_ROOT:-$HOME/repos}"
mapfile -t CFG_SECRET_DIRS < <(jq -r '.secret_dirs[]? // empty' "$GUARD_CONFIG" 2>/dev/null)
mapfile -t CFG_SECRET_FILES < <(jq -r '.secret_files[]? // empty' "$GUARD_CONFIG" 2>/dev/null)
LISTED_DIRS=() LISTED_FILES=()
for d in "${CFG_SECRET_DIRS[@]+"${CFG_SECRET_DIRS[@]}"}"; do LISTED_DIRS+=("$(readlink -m "$(expand_tilde "$d")")"); done
for f in "${CFG_SECRET_FILES[@]+"${CFG_SECRET_FILES[@]}"}"; do LISTED_FILES+=("$(readlink -m "$(expand_tilde "$f")")"); done

# secret_audit_exempt (2026-12-17): locations the heuristic finds that hold no credentials
# (a wiki's `secrets/` of character notes). Audit-only: the guard never reads this key, so an
# entry relaxes nothing it enforces. Exact path, no prefix; an entry needs a non-blank
# `reason`, and one without exempts nothing, so a malformed entry fails toward alerting.
mapfile -t CFG_EXEMPT < <(jq -r '.secret_audit_exempt[]? | objects
  | select((.reason? // "") | tostring | test("\\S")) | .path? // empty | strings' "$GUARD_CONFIG" 2>/dev/null)
EXEMPT=()
for x in "${CFG_EXEMPT[@]+"${CFG_EXEMPT[@]}"}"; do EXEMPT+=("$(readlink -m "$(expand_tilde "$x")")"); done
is_exempt() { local x; for x in "${EXEMPT[@]+"${EXEMPT[@]}"}"; do [[ "$1" == "$x" ]] && return 0; done; return 1; }

# The guard's own test for a path: inside a listed dir, or a listed file.
covered_by_secret_guard() {
  local p d f
  p=$(readlink -m "$1")
  for d in "${LISTED_DIRS[@]+"${LISTED_DIRS[@]}"}"; do [[ "$p" == "$d" || "$p" == "$d/"* ]] && return 0; done
  for f in "${LISTED_FILES[@]+"${LISTED_FILES[@]}"}"; do [[ "$p" == "$f" ]] && return 0; done
  return 1
}

# Top-level `secrets:` block → each `file:` value (quotes and trailing comments dropped).
compose_secret_files() {
  awk '/^secrets:[[:space:]]*(#.*)?$/ {s=1; next}
       s && /^[^[:space:]#]/ {s=0}
       s && /^[[:space:]]+file:[[:space:]]*/ {
         sub(/^[[:space:]]+file:[[:space:]]*/, ""); sub(/[[:space:]]+#.*$/, ""); gsub(/["\047]/, ""); print }' "$1" 2>/dev/null
}

S_GAPS=() S_KIND=() S_RULE=() S_GUARD=()
add_secret_gap() {
  local p=$1 kind=$2 r=no g=no x
  is_exempt "$p" && return 0
  for x in "${S_GAPS[@]+"${S_GAPS[@]}"}"; do [[ "$x" == "$p" ]] && return 0; done
  if [[ "$kind" == dir ]]; then
    covered_by_rule "$p/x" && r=yes; covered_by_secret_guard "$p/x" && g=yes
  else
    covered_by_rule "$p" && r=yes; covered_by_secret_guard "$p" && g=yes
    # A file inside an already-reported dir is that dir's finding, not a second one.
    for x in "${S_GAPS[@]+"${S_GAPS[@]}"}"; do [[ "$p" == "$x/"* ]] && return 0; done
  fi
  [[ "$r" == yes && "$g" == yes ]] && return 0
  S_GAPS+=("$p"); S_KIND+=("$kind"); S_RULE+=("$r"); S_GUARD+=("$g")
}

if [[ -d "$SECRET_ROOT" ]]; then
  COMPOSE_FILES=()
  while IFS= read -r -d '' hit; do
    if [[ -d "$hit" ]]; then
      [[ -n "$(ls -A "$hit" 2>/dev/null)" ]] && add_secret_gap "$(readlink -m "$hit")" dir
    else
      COMPOSE_FILES+=("$hit")
    fi
  done < <(find -H "$SECRET_ROOT" -maxdepth 6 \( -name node_modules -o -name .git -o -name .venv -o -name venv \
             -o -name __pycache__ -o -name .mypy_cache -o -name worktrees \) -prune \
             -o \( -type d -name secrets -print0 \) \
             -o \( -type f \( -name '*compose*.yml' -o -name '*compose*.yaml' \) -print0 \) 2>/dev/null)
  for cf in "${COMPOSE_FILES[@]+"${COMPOSE_FILES[@]}"}"; do
    cdir=$(dirname "$cf")
    while IFS= read -r rel; do
      [[ -n "$rel" ]] || continue
      rel=$(expand_tilde "$rel")
      if [[ "$rel" == /* ]]; then cands=("$rel"); else cands=("$cdir/$rel" "$cdir"/*/"$rel"); fi
      for c in "${cands[@]}"; do
        [[ -f "$c" ]] && { add_secret_gap "$(readlink -m "$c")" file; break; }
      done
    done < <(compose_secret_files "$cf")
  done
fi

[[ "${#GAPS[@]}" -gt 0 || "${#S_GAPS[@]}" -gt 0 ]] || exit 0

if [[ "${#GAPS[@]}" -gt 0 ]]; then
n=${#GAPS[@]}
noun="key"; [[ "$n" -gt 1 ]] && noun="keys"
printf '⚠ key-coverage: %d SSH private %s not fully protected\n' "$n" "$noun"
for i in "${!GAPS[@]}"; do
  key=${GAPS[$i]} rule_ok=${GAP_RULE[$i]} guard_ok=${GAP_GUARD[$i]}
  printf '    %s\n' "$(display_path "$key")"
  printf '      deny rule: %s · read-guard: %s\n' \
    "$([[ "$rule_ok" == yes ]] && echo covered || echo MISSING)" \
    "$([[ "$guard_ok" == yes ]] && echo covered || echo MISSING)"
  [[ "$rule_ok" == no ]] && printf '      permissions.deny += "%s"\n' "$(rule_for "$key")"
  [[ "$guard_ok" == no ]] && printf '      extra_key_basenames += "%s"\n' "$(basename "$key")"
done
fi

if [[ "${#S_GAPS[@]}" -gt 0 ]]; then
  n=${#S_GAPS[@]}
  noun="location"; [[ "$n" -gt 1 ]] && noun="locations"
  printf '⚠ secret-coverage: %d secret %s not fully protected\n' "$n" "$noun"
  for i in "${!S_GAPS[@]}"; do
    p=${S_GAPS[$i]} kind=${S_KIND[$i]} r=${S_RULE[$i]} g=${S_GUARD[$i]}
    printf '    %s (%s)\n' "$(display_path "$p")" "$kind"
    printf '      deny rule: %s · read-guard: %s\n' \
      "$([[ "$r" == yes ]] && echo covered || echo MISSING)" \
      "$([[ "$g" == yes ]] && echo covered || echo MISSING)"
    if [[ "$r" == no ]]; then
      if [[ "$kind" == dir ]]; then rule=$(rule_for "$p/**"); else rule=$(rule_for "$p"); fi
      printf '      permissions.deny += "%s"\n' "$rule"
    fi
    if [[ "$g" == no ]]; then
      if [[ "$kind" == dir ]]; then printf '      secret_dirs += "%s"\n' "$(display_path "$p")"
      else printf '      secret_files += "%s"\n' "$(display_path "$p")"; fi
    fi
  done
fi
printf '  › deny edits land in BOTH ~/.ccs/shared/settings.json and hooks\n'
printf '    config/settings.json, same commit (drift-monitor sync)\n'

exit 0
