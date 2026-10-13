#!/usr/bin/env bash
# scripts/lib/dhx-delivery.sh — the shared vocabulary of commit-bound hook delivery (sourced, never
# executed).
#
# The dhx hooks run from a deployed copy of `main`, never from this repo's working tree:
# scripts/deploy-dhx-hooks.sh `git archive`s DD_TREES at a commit into $DD_HOME/<sha>/, probes it,
# and swaps the `current` symlink; ~/.claude/hooks/<name> links resolve through
# $DD_HOME/current/<rel>. The deploy script writes all of that. This lib is what the readers share,
# so they cannot drift from it or from each other:
#   - scripts/verify-hooks.sh, scripts/hooks-wiring-status.sh, dhx/dhx-health-check.sh — which root
#     a ~/.claude/hooks link must resolve into (dd_live_root);
#   - dhx/dhx-health-check.sh — the `hooks_delivery` health token (dd_health);
#   - the plugin manifest and marketplace dir Claude Code loads — the delivered tree's dhx-plugin/,
#     through `current` once cut over (dd_marketplace_dir, dd_manifest; the keys heal writes it into
#     settings, HP-087);
#   - readers that need the repo a deployed tree came from rather than the tree itself, e.g. to
#     derive the two above from a deployed copy of themselves (dd_source_repo).
#
# State under $DD_HOME (written only by scripts/deploy-dhx-hooks.sh):
#   <sha>/                 an extracted, read-only tree; <sha>/.dhx-deploy is its stamp
#                          (sha= repo= content_key= deployed_at=), <sha>/.dhx-deploy.sha256 its checksums
#   current -> <sha>       the live tree (relative link, swapped with a temp link + mv -T)
#   cutover.tsv            present = DELIVERED: links are expected to resolve through current.
#                          Rows: <link name>\t<pre-cutover target>\t<target through current>.
#                          Absent = STAGED: links still resolve into the repo.
#   pin                    a rollback holds current; the trigger skips deploys while it exists
#   last-failure           the newest failed deploy (sha= content_key= at= reason=); a success removes it
#   .lock                  flock(1) target serialising deploy / rollback / cutover
#
# Override the root with DHX_GUARDS_HOME (probes point it at a scratch dir).

DD_HOME="${DHX_GUARDS_HOME:-${HOME:-}/.local/share/dhx-guards}"
# The trees a deployed copy carries: every hook, the libraries and configs they read, and the
# plugin dir (its hooks + the marketplace manifest). Tests stay in the repo.
DD_TREES=(dhx scripts config dhx-plugin)
# Where hook scripts live inside a tree; a ~/.claude/hooks link resolves into one of these.
DD_HOOK_DIRS=(dhx dhx-plugin/plugins/dhx/hooks)
DD_ZERO=0000000000000000000000000000000000000000

# dd_split_tab LINE — the TAB-separated fields of LINE into the array DD_F, empty fields kept
# (a TAB-valued IFS would collapse them; scripts/lib/tab-ifs-scan.sh).
dd_split_tab() {
  local s="$1"
  DD_F=()
  while [[ "$s" == *$'\t'* ]]; do DD_F+=("${s%%$'\t'*}"); s="${s#*$'\t'}"; done
  DD_F+=("$s")
}

# dd_active — 0 when delivery is cut over (links are expected to resolve through current).
dd_active() { [[ -f "$DD_HOME/cutover.tsv" ]]; }

# dd_live_root REPO — the root a ~/.claude/hooks link must resolve into: $DD_HOME/current once cut
# over, else REPO. Callers append dhx/ (or a DD_HOOK_DIRS entry) themselves.
dd_live_root() {
  if dd_active; then printf '%s\n' "$DD_HOME/current"; else printf '%s\n' "$1"; fi
}

# dd_marketplace_dir REPO — the dhx-local marketplace directory Claude Code must load: the plugin
# tree of dd_live_root. Never resolved: settings and known_marketplaces.json name it through
# `current`, so a deploy reaches the next session and a prune never strands it (measured
# 2026-10-12, CC 2.1.296: CC records and reads the declared path verbatim). dhx-plugin-keys-heal.sh
# writes it into settings; dhx-plugin-registry-heal.sh copies it into known_marketplaces.json.
dd_marketplace_dir() { printf '%s\n' "$(dd_live_root "$1")/dhx-plugin"; }

# dd_manifest REPO — the dhx plugin manifest Claude Code loads (the readers that judge wiring).
dd_manifest() { printf '%s\n' "$(dd_marketplace_dir "$1")/plugins/dhx/hooks/hooks.json"; }

# dd_settings_source — the declared dhx-local marketplace path in the live settings file, or
# nothing (settings unreadable, or dhx-local not declared). DHX_DELIVERY_SETTINGS overrides the file.
dd_settings_source() {
  local f="${DHX_DELIVERY_SETTINGS:-${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}/settings.json}"
  jq -r '.extraKnownMarketplaces["dhx-local"].source.path // empty' "$f" 2>/dev/null | head -n1
}

# dd_stamp ROOT KEY — the value of KEY in ROOT/.dhx-deploy, or nothing.
dd_stamp() {
  [[ -f "$1/.dhx-deploy" ]] || return 1
  sed -n "s/^$2=//p" "$1/.dhx-deploy" | head -n1
}

# dd_source_repo ROOT — the repo a tree came from: a deployed tree's stamped repo=, else ROOT
# itself (a working tree is its own source).
dd_source_repo() {
  local r
  r=$(dd_stamp "$1" repo 2>/dev/null) && [[ -n "$r" ]] && { printf '%s\n' "$r"; return 0; }
  printf '%s\n' "$1"
}

# dd_content_key REPO REV — one sha1 over the tree ids of DD_TREES at REV. Two commits with the
# same key deliver byte-identical trees, so a docs-only commit does not need a new deploy.
dd_content_key() {
  local repo="$1" rev="$2" t ids=() out
  for t in "${DD_TREES[@]}"; do ids+=("$rev:$t"); done
  # Not --verify: it takes exactly one name, and an empty answer would hash to a constant.
  out=$(git -C "$repo" rev-parse "${ids[@]}" 2>/dev/null) || return 1
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out" | sha1sum | cut -c1-40
}

# dd_health — one token for health.json `hooks_delivery`:
#   ok        not cut over (nothing is delivered yet), or delivered and in sync
#   MISSING   current is absent or dangling — every delivered link dangles
#   LINKS:<n> n links (distinct names) are not where delivery puts them: a recorded link no longer reads
#             $DD_HOME/current/<rel>, or a link resolves into the repo working tree again
#   SOURCE    settings declares the dhx-local marketplace at a path other than $DD_HOME/current/dhx-plugin,
#             so the next load or /reload-plugins reads another manifest (a settings clobber, or an
#             unwrapped launch the keys heal never ran for). Silent when dhx-local is not declared.
#   FAILED    the newest deploy of main's hook trees failed its probe; current is older than main
#   PINNED    a rollback holds current; main is not deployed until a `deploy` clears it
#   DRIFT     main's hook trees differ from current's and no deploy is running
# Worst first in that order. Cheap: one git call, one readlink per recorded link.
dd_health() {
  dd_active || { echo ok; return 0; }
  local cur="$DD_HOME/current" hooks="${HOME:-}/.claude/hooks"
  [[ -d "$cur" && -f "$cur/.dhx-deploy" ]] || { echo MISSING; return 0; }
  local repo row n
  local -A tgt=() bad=()
  repo=$(dd_stamp "$cur" repo)
  # Every link target in one fork (a readlink per link was ~80 forks at SessionStart).
  while IFS= read -r row; do
    dd_split_tab "$row"; tgt["${DD_F[0]}"]="${DD_F[1]:-}"
  done < <(find "$hooks" -mindepth 1 -maxdepth 1 -type l -printf '%f\t%l\n' 2>/dev/null)
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    dd_split_tab "$row"
    { [[ "${tgt[${DD_F[0]}]:-}" == "${DD_F[2]:-}" ]] && [[ -e "$hooks/${DD_F[0]}" ]]; } || bad["${DD_F[0]}"]=1
  done < "$DD_HOME/cutover.tsv"
  if [[ -n "$repo" ]]; then
    for n in "${!tgt[@]}"; do
      case "${tgt[$n]}" in "$repo"/dhx/*|"$repo"/dhx-plugin/plugins/dhx/hooks/*) bad["$n"]=1 ;; esac
    done
  fi
  (( ${#bad[@]} > 0 )) && { echo "LINKS:${#bad[@]}"; return 0; }
  local src
  src=$(dd_settings_source)
  [[ -n "$src" && "${src%/}" != "$DD_HOME/current/dhx-plugin" ]] && { echo SOURCE; return 0; }
  [[ -n "$repo" ]] || { echo ok; return 0; }
  local want have
  want=$(dd_content_key "$repo" refs/heads/main)
  have=$(dd_stamp "$cur" content_key)
  [[ -n "$want" && "$want" != "$have" ]] || { echo ok; return 0; }
  if [[ -f "$DD_HOME/last-failure" ]] && [[ "$(sed -n 's/^content_key=//p' "$DD_HOME/last-failure")" == "$want" ]]; then
    echo FAILED; return 0
  fi
  [[ -f "$DD_HOME/pin" ]] && { echo PINNED; return 0; }
  # A deploy holding the lock is the trigger catching up, not drift.
  if command -v flock >/dev/null 2>&1 && [[ -e "$DD_HOME/.lock" ]] && ! flock -n "$DD_HOME/.lock" true 2>/dev/null; then
    echo ok; return 0
  fi
  echo DRIFT
}
