#!/usr/bin/env bash
# scripts/deploy-dhx-hooks.sh — deliver the dhx hooks from a commit-bound copy of `main`.
#
# The live hooks never run from this repo's working tree. A deploy `git archive`s the delivered
# trees (scripts/lib/dhx-delivery.sh DD_TREES) at a commit into ~/.local/share/dhx-guards/<sha>/,
# makes it read-only, runs the exact registered hook command strings against it in a sandbox (the
# pre-swap probe), and only then swaps the `current` symlink. ~/.claude/hooks/<name> links resolve
# through ~/.local/share/dhx-guards/current/<rel>, so a saved-but-uncommitted edit — or a
# half-saved one — reaches no session. Operator ruling B, 2026-10-09 (docs/decisions.md row).
#
# USAGE
#   deploy [<rev>]      deploy <rev> (default main). Silent on success. A rev whose hook trees match
#                       current is a no-op. Clears a rollback pin. Exit 1 = the candidate failed its
#                       probe or could not be built; current is untouched and the reason is on stderr.
#   deploy --auto       what the reference-transaction trigger runs: deploy main's tip as it is when
#                       the lock is acquired (back-to-back commits coalesce), skipped while pinned.
#   check [--quiet]     report deployed sha vs main, link targets, tree integrity, pin, last failure,
#                       trigger. Exit 0 healthy, 1 any fault. --quiet prints faults only.
#   rollback <sha>      point current at <sha> (extracted + probed first if absent) and PIN it: the
#                       trigger stops deploying until an explicit `deploy`.
#   cutover             repoint every ~/.claude/hooks link that resolves into this repo's dhx/ or
#                       dhx-plugin/plugins/dhx/hooks/ at current, one atomic rename at a time, after
#                       recording each prior target in cutover.tsv. Refuses unless check is clean.
#   uncutover           the one-command undo: every link reading .../current/<rel> goes back to its
#                       recorded pre-cutover target (else <repo>/<rel>), atomically, one at a time.
#   install-trigger     link <git-common-dir>/hooks/reference-transaction to the deployed trigger.
#   uninstall-trigger   remove that link (only if it is ours).
#   link <file>         link ~/.claude/hooks/<basename> for a NEW hook: through current once cut
#                       over (the hook must be committed and deployed), else into the repo.
#   unlink <file>       the inverse, for a RETIRED hook: remove ~/.claude/hooks/<basename> and its
#                       cutover.tsv row. Refuses while <file> is still in current (else the repo),
#                       and a link that is not <that root>/<file>. Safe to re-run.
#   probe <dir>         run the pre-swap probe against any extracted tree; prints the verdict.
#   Options: --repo <dir> (default: the stamp's repo for a deployed copy, else this checkout's
#   primary). Env: DHX_GUARDS_HOME (state root), DHX_DEPLOY_PROBE_JOBS (parallel runs, default 6),
#   DHX_DEPLOY_KEEP (trees kept besides current and the pin, default 8), DHX_DEPLOY_PROBE_KEEP=1 (keep
#   the probe fixture and every run's output for diagnosis).
#
# EXIT CODES  0 ok · 1 deploy/probe/check failure · 2 usage or refusal · 3 environment (lib, bwrap,
#             node or jq missing)
#
# Never run as root; nothing here writes outside $DHX_GUARDS_HOME, ~/.claude/hooks and the repo's
# .git/hooks. Full reference: docs/scripts-reference.md § deploy-dhx-hooks.sh.

set -uo pipefail

TAG=deploy-dhx-hooks
SELF=$(readlink -f "${BASH_SOURCE[0]}")
SELF_ROOT=$(cd "$(dirname "$SELF")/.." && pwd -P)
# shellcheck source=scripts/lib/dhx-delivery.sh
. "$SELF_ROOT/scripts/lib/dhx-delivery.sh" 2>/dev/null || { echo "$TAG: scripts/lib/dhx-delivery.sh missing beside $SELF" >&2; exit 3; }

[[ "$(id -u)" != 0 ]] || { echo "$TAG: refusing to run as root (the deployed copy is user-owned)" >&2; exit 2; }

HOOKS_DIR="${HOME:?}/.claude/hooks"
TRIGGER_REL=scripts/hooks/dhx-deploy-trigger.sh
JOBS="${DHX_DEPLOY_PROBE_JOBS:-6}"
KEEP="${DHX_DEPLOY_KEEP:-8}"
case "$JOBS" in ''|*[!0-9]*|0) JOBS=6 ;; esac
case "$KEEP" in ''|*[!0-9]*) KEEP=8 ;; esac

die()  { echo "$TAG: $*" >&2; exit 2; }
now()  { date -u +%Y-%m-%dT%H:%M:%SZ; }
log()  { mkdir -p "$DD_HOME" 2>/dev/null && printf '%s %s\n' "$(now)" "$*" >> "$DD_HOME/deploy.log"; }

# We may be running inside a git hook (the trigger): a private-index landing exports GIT_INDEX_FILE,
# a linked worktree exports GIT_DIR. Every git call below names its repo with -C instead.
scrub_git_env() { local v; for v in $(compgen -e); do [[ "$v" == GIT_* ]] && unset "$v"; done; }
scrub_git_env

REPO_OPT=""
resolve_repo() {
  local r=""
  if [[ -n "$REPO_OPT" ]]; then r="$REPO_OPT"
  elif r=$(dd_stamp "$SELF_ROOT" repo 2>/dev/null) && [[ -n "$r" ]]; then :
  else
    local common
    common=$(git -C "$SELF_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=""
    [[ -n "$common" ]] && r=$(dirname "$common")
  fi
  [[ -n "$r" ]] && r=$(cd "$r" 2>/dev/null && pwd -P)
  [[ -n "$r" ]] && git -C "$r" rev-parse --verify -q refs/heads/main >/dev/null 2>&1 \
    || die "no repo with a main branch (got '${r:-}'); pass --repo <dir>"
  REPO="$r"
}

# --- locking ------------------------------------------------------------------------------------
take_lock() {  # take_lock <wait-seconds>
  mkdir -p "$DD_HOME" || { echo "$TAG: cannot create $DD_HOME" >&2; exit 3; }
  exec 9>>"$DD_HOME/.lock"
  flock -w "$1" 9 || { echo "$TAG: another deploy has held $DD_HOME/.lock for over $1s" >&2; exit 1; }
}

# --- trees --------------------------------------------------------------------------------------
tree_ok() {  # tree_ok <dir> — stamp present, every file matches its checksum, and no file was added
  [[ -f "$1/.dhx-deploy" && -f "$1/.dhx-deploy.sha256" ]] || return 1
  (cd "$1" && sha256sum --quiet --strict -c .dhx-deploy.sha256 >/dev/null 2>&1) || return 1
  [[ "$(find "$1/" -type f ! -name .dhx-deploy.sha256 | wc -l)" == "$(wc -l < "$1/.dhx-deploy.sha256")" ]]
}

make_writable_and_remove() { chmod -R u+w "$1" 2>/dev/null; rm -rf "$1"; }

# extract_tree <sha> <key> — build $DD_HOME/<sha> (read-only, stamped, checksummed). Prints nothing.
extract_tree() {
  local sha="$1" key="$2" stage rc
  stage=$(mktemp -d "$DD_HOME/.staging.XXXXXX") || { echo "$TAG: mktemp under $DD_HOME failed" >&2; return 1; }
  git -C "$REPO" archive --format=tar "$sha" -- "${DD_TREES[@]}" | tar -x -C "$stage"
  rc=("${PIPESTATUS[@]}")
  if [[ "${rc[0]}" != 0 || "${rc[1]}" != 0 ]]; then
    echo "$TAG: git archive | tar failed for $sha (rc ${rc[*]})" >&2
    make_writable_and_remove "$stage"; return 1
  fi
  printf 'sha=%s\nrepo=%s\ncontent_key=%s\ndeployed_at=%s\ntrees=%s\n' \
    "$sha" "$REPO" "$key" "$(now)" "${DD_TREES[*]}" > "$stage/.dhx-deploy"
  (cd "$stage" && find . -type f ! -name .dhx-deploy.sha256 -print0 | sort -z | xargs -0 sha256sum) \
    > "$stage/.dhx-deploy.sha256" || { make_writable_and_remove "$stage"; return 1; }
  chmod -R a-w "$stage" || { make_writable_and_remove "$stage"; return 1; }
  if ! mv -T "$stage" "${DD_REBUILD_TO:-$DD_HOME/$sha}" 2>/dev/null; then
    # A concurrent builder won the rename; keep theirs if it is whole.
    make_writable_and_remove "$stage"
    tree_ok "$DD_HOME/$sha" || { echo "$TAG: $DD_HOME/$sha exists and is not intact" >&2; return 1; }
  fi
  return 0
}

# replace_tree <sha> <key> — (re)build $DD_HOME/<sha>. When current names the damaged tree, current
# moves to a fresh build first, the damaged tree goes, a hard-link copy of the fresh build takes
# its name, and current moves back — every step leaves current naming a whole tree.
replace_tree() {
  local sha="$1" key="$2" fresh
  if [[ -e "$DD_HOME/$sha" || -L "$DD_HOME/$sha" ]]; then
    if [[ "$(readlink "$DD_HOME/current" 2>/dev/null)" == "$sha" ]]; then
      fresh=$(mktemp -d "$DD_HOME/.rebuild.XXXXXX") && rmdir "$fresh" || return 1
      (DD_REBUILD_TO="$fresh" extract_tree "$sha" "$key") || return 1
      swap_current "${fresh##*/}" || return 1
      make_writable_and_remove "$DD_HOME/$sha"
      cp -al "$fresh" "$DD_HOME/$sha" && tree_ok "$DD_HOME/$sha" && swap_current "$sha" || return 1
      make_writable_and_remove "$fresh"
      return 0
    fi
    make_writable_and_remove "$DD_HOME/$sha"
  fi
  extract_tree "$sha" "$key"
}

swap_current() {  # swap_current <sha>
  local tmp="$DD_HOME/.current.$$"
  rm -f "$tmp"
  ln -s "$1" "$tmp" && mv -T "$tmp" "$DD_HOME/current" || { rm -f "$tmp"; echo "$TAG: swapping current failed" >&2; return 1; }
  [[ "$(readlink "$DD_HOME/current")" == "$1" && -f "$DD_HOME/current/.dhx-deploy" ]]
}

record_failure() {  # record_failure <sha> <key> <reason>
  printf 'sha=%s\ncontent_key=%s\nat=%s\nreason=%s\n' "$1" "$2" "$(now)" "$3" > "$DD_HOME/.last-failure.$$" \
    && mv -f "$DD_HOME/.last-failure.$$" "$DD_HOME/last-failure"
}

prune() {
  local cur pin d n=0
  cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
  pin=$(sed -n 's/^sha=//p' "$DD_HOME/pin" 2>/dev/null || true)
  while IFS= read -r d; do
    d=${d##*/}
    [[ "$d" == "$cur" || "$d" == "$pin" ]] && continue
    n=$((n + 1))
    (( n > KEEP )) && make_writable_and_remove "$DD_HOME/$d"
  done < <(find "$DD_HOME" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9a-f]{40}' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2-)
  find "$DD_HOME" -mindepth 1 -maxdepth 1 \( -name '.staging.*' -o -name '.probe.*' -o -name '.rebuild.*' \) -mmin +120 -print0 2>/dev/null \
    | while IFS= read -r -d '' d; do make_writable_and_remove "$d"; done
  if [[ -f "$DD_HOME/deploy.log" ]] && (( $(wc -l < "$DD_HOME/deploy.log") > 2000 )); then
    tail -n 1000 "$DD_HOME/deploy.log" > "$DD_HOME/.deploy.log.$$" && mv -f "$DD_HOME/.deploy.log.$$" "$DD_HOME/deploy.log"
  fi
}

# --- the pre-swap probe -------------------------------------------------------------------------
# Runs every registered command string (the candidate's hooks.json, plus the live settings file's
# commands and statusLine that name a delivered ~/.claude/hooks script) against the candidate, three
# ways: a real payload for its event, empty stdin, and truncated JSON. Each run is a bwrap sandbox:
# / read-only, network and pids unshared, a fixture HOME, and a fixture hooks dir bound over the
# real ~/.claude/hooks so the dispatcher's hardcoded /home/<user>/.claude/hooks/<child> paths hit
# the candidate too. A run FAILS on a timeout, rc 126/127, a signal, or a crash signature in its
# output (a parse error, an uncaught JS/Python error, a missing module). Exit 1 and 2 are a hook's
# own verdicts and pass: "at least starts" is the bar, not "allows". Static checks first: bash -n,
# node --check and a JSON parse over every delivered hook, library and config.
# A hook registered `onFailure: "block"` (HP-088) is held to CC's block rules instead, because
# there any failure denies the tool in every session: one harmless fixture per matcher tool
# (`real:<Tool>`) must exit 0 with no deny decision, empty / garbage input must exit 0 or 2, a
# `hookSpecificOutput` without `hookEventName` fails, and every run must finish inside the hook's
# DECLARED timeout (2026-10-13 lockout gate; docs/decisions.md § dhx-key-read-guard fails closed).
CRASH_RX='syntax error|unexpected end of file|unexpected EOF while|SyntaxError|ReferenceError|TypeError|RangeError|Cannot find module|MODULE_NOT_FOUND|Traceback \(most recent call last\)|: command not found|bad interpreter'

probe_payload() {  # probe_payload <event> <matcher> <kind> <fixture> <run#>
  local ev="$1" m="$2" kind="$3" F="$4" n="$5"
  case "$kind" in
    empty) return 0 ;;
    garbage) printf '{"session_id": "dhx-deploy-probe", "tool_input": {"comm'; return 0 ;;
  esac
  local tool="${m%%|*}"
  [[ "$kind" == real:* ]] && tool=${kind#real:}
  [[ "$tool" =~ ^[A-Za-z_]+$ ]] || tool=""
  jq -nc --arg ev "$ev" --arg m "$m" --arg tool "$tool" --arg w "$F/w$n" \
         --arg tp "$F/h$n/.claude/projects/dhx-deploy-probe/dhx-deploy-probe.jsonl" '
    def ti($t):
      if $t == "Bash" then {command: "true", description: "dhx deploy probe"}
      elif $t == "Read" then {file_path: ($w + "/probe.txt")}
      elif $t == "Write" then {file_path: ($w + "/probe.txt"), content: "probe\n"}
      elif $t == "Edit" then {file_path: ($w + "/probe.txt"), old_string: "probe", new_string: "probe"}
      elif $t == "MultiEdit" then {file_path: ($w + "/probe.txt"), edits: [{old_string: "probe", new_string: "probe"}]}
      elif $t == "Grep" then {pattern: "probe", path: $w}
      elif $t == "Glob" then {pattern: "*.txt", path: $w}
      elif $t == "WebFetch" then {url: "https://example.com/", prompt: "probe"}
      elif $t == "WebSearch" then {query: "probe"}
      elif ($t == "Agent" or $t == "Task") then {description: "probe", prompt: "probe", subagent_type: "general-purpose"}
      elif $t == "Skill" then {skill: "probe"}
      else {} end;
    ($tool | if . == "" then "Bash" else . end) as $t
    | {session_id: "dhx-deploy-probe", transcript_path: $tp, cwd: $w, hook_event_name: $ev, permission_mode: "default"}
    + (if ($ev | test("^(PreToolUse|PostToolUse|PostToolUseFailure|PermissionRequest)$")) then
         {tool_name: $t, tool_input: ti($t), tool_use_id: "toolu_dhxdeployprobe"}
         + (if $ev == "PostToolUse" then {tool_response: {stdout: "", stderr: "", interrupted: false, isImage: false}} else {} end)
         + (if $ev == "PostToolUseFailure" then {error: "probe", is_interrupt: false} else {} end)
       elif $ev == "SessionStart" then {source: (if ($m | test("^(startup|resume|clear|compact)")) then ($m | split("|")[0]) else "startup" end), model: "claude-opus-5-5"}
       elif $ev == "UserPromptSubmit" then {prompt: "probe"}
       elif $ev == "Stop" then {stop_hook_active: false, last_assistant_message: "probe"}
       elif $ev == "SubagentStop" then {stop_hook_active: false, agent_id: "probe-agent", agent_type: "general-purpose", agent_transcript_path: $tp}
       elif $ev == "SubagentStart" then {agent_id: "probe-agent", agent_type: "gsd-executor"}
       elif $ev == "PreCompact" then {trigger: "manual", custom_instructions: ""}
       elif $ev == "PostCompact" then {trigger: "manual", compact_summary: "probe"}
       elif $ev == "SessionEnd" then {reason: "other"}
       elif $ev == "Notification" then {message: "probe", notification_type: "idle_prompt"}
       elif $ev == "StatusLine" then {model: {id: "claude-opus-5-5", display_name: "Opus"}, workspace: {current_dir: $w, project_dir: $w}, version: "0.0.0", cost: {total_cost_usd: 0}}
       else {} end)'
}

# _probe-one <fixture> <job#> — one sandboxed run; writes <fixture>/results/<job#>[.out].
probe_one() {
  local F="$1" n="$2" line ev m t kind cmd of payload rc start ms verdict why=""
  line=$(sed -n "${n}p" "$F/jobs.tsv")
  dd_split_tab "$line"
  ev=${DD_F[0]} m=${DD_F[1]:-} t=${DD_F[2]:-30} kind=${DD_F[3]:-} cmd=${DD_F[4]:-} of=${DD_F[5]:--}
  [[ "$m" == "-" ]] && m=""
  payload=$(probe_payload "$ev" "$m" "$kind" "$F" "$n")
  local real_hooks cand
  real_hooks=$(cat "$F/real-hooks-path")
  cand=$(cat "$F/cand")
  # The candidate is bound too: under a /tmp state root the --tmpfs /tmp would hide it.
  # Each run gets its own HOME (and work dir): concurrent sandboxes reuse small pids, so state files
  # named by $$ would collide across runs sharing one.
  local H="$F/h$n" W="$F/w$n"
  cp -a "$F/home" "$H" && cp -a "$F/work" "$W" || { printf 'FAIL\t0\t0\t%s\t%s\t%s\t%s\t%s\n' "$ev" "${m:--}" "$kind" "$cmd" "fixture copy failed" > "$F/results/r$n.tsv"; return 0; }
  local bw=(bwrap --ro-bind / / --dev /dev --proc /proc --tmpfs /tmp --bind "$F" "$F" --ro-bind "$cand" "$cand"
            --unshare-net --unshare-pid --die-with-parent --new-session --chdir "$W")
  [[ -d "$real_hooks" ]] && bw+=(--bind "$H/.claude/hooks" "$real_hooks")
  start=$(date +%s%N)
  printf '%s' "$payload" | timeout -k 3 "$t" "${bw[@]}" /usr/bin/env -i \
      HOME="$H" PATH="$(cat "$F/path")" USER="${USER:-probe}" LOGNAME="${USER:-probe}" LANG=C.UTF-8 TERM=dumb \
      TMPDIR=/tmp CLAUDE_CONFIG_DIR="$H/.claude" CLAUDE_PROJECT_DIR="$W" \
      CLAUDE_PLUGIN_ROOT="$H/.local/share/dhx-guards/current/dhx-plugin/plugins/dhx" \
      DHX_GUARDS_HOME="$H/.local/share/dhx-guards" \
      bash -c "$cmd" > "$F/results/r$n.out" 2>&1
  rc=$?
  ms=$(( ($(date +%s%N) - start) / 1000000 ))
  verdict=OK
  if (( rc == 124 || rc == 137 )); then verdict=FAIL; why="timed out after ${t}s"
  elif (( rc == 126 || rc == 127 )); then verdict=FAIL; why="did not start (rc $rc)"
  elif (( rc >= 128 )); then verdict=FAIL; why="killed by signal $((rc - 128))"
  elif grep -qE "$CRASH_RX" "$F/results/r$n.out" 2>/dev/null; then
    verdict=FAIL; why="crash signature: $(grep -m1 -oE ".{0,60}($CRASH_RX).{0,60}" "$F/results/r$n.out" | head -c 160)"
  fi
  # Fail-closed hooks (onFailure: "block"): any failure is a denial in every session (HP-088).
  if [[ "$verdict" == OK && "$of" == block:* ]]; then
    local lim=${of#block:}
    case "$lim" in ''|*[!0-9]*) lim=60 ;; esac
    if (( ms > lim * 1000 )); then
      verdict=FAIL; why="fail-closed hook took ${ms} ms, over its declared ${lim} s timeout (a denial under onFailure:block)"
    elif grep -q '"hookSpecificOutput"' "$F/results/r$n.out" && ! grep -q '"hookEventName"' "$F/results/r$n.out"; then
      verdict=FAIL; why="fail-closed hook printed hookSpecificOutput without hookEventName (CC rejects it: a denial under onFailure:block)"
    elif [[ "$kind" == real* ]]; then
      if (( rc != 0 )); then
        verdict=FAIL; why="fail-closed hook denied a harmless ${kind#real:} call (rc $rc)"
      elif grep -qE '"permissionDecision"[[:space:]]*:[[:space:]]*"deny"|"decision"[[:space:]]*:[[:space:]]*"block"' "$F/results/r$n.out"; then
        verdict=FAIL; why="fail-closed hook emitted a deny decision for a harmless ${kind#real:} call"
      fi
    elif (( rc != 0 && rc != 2 )); then
      verdict=FAIL; why="fail-closed hook exited $rc on $kind input (a denial under onFailure:block)"
    fi
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$verdict" "$ms" "$rc" "$ev" "${m:--}" "$kind" "$cmd" "$why" > "$F/results/r$n.tsv"
}

probe_tree() {  # probe_tree <candidate dir> [log file]  → 0 pass, 1 fail (summary on stderr)
  local CAND="$1" LOG="${2:-}" F f d name fails=0 n=0
  CAND=$(cd "$CAND" 2>/dev/null && pwd -P) || { echo "$TAG: probe: no such tree $1" >&2; return 1; }
  local tool
  for tool in bwrap node jq timeout; do
    command -v "$tool" >/dev/null 2>&1 || { echo "$TAG: probe needs $tool on PATH" >&2; return 3; }
  done
  bwrap --ro-bind / / --dev /dev --proc /proc --unshare-net true 2>/dev/null \
    || { echo "$TAG: probe: bwrap cannot build its sandbox here" >&2; return 3; }
  mkdir -p "$DD_HOME" && F=$(mktemp -d "$DD_HOME/.probe.XXXXXX") || { echo "$TAG: probe: mktemp failed" >&2; return 1; }
  [[ -n "$F" && -d "$F" ]] || return 1
  mkdir -p "$F/home/.claude/hooks" "$F/home/.local/share/dhx-guards" "$F/home/.cache" "$F/work" "$F/results" \
           "$F/home/.claude/projects/dhx-deploy-probe" || return 1
  : > "$F/home/.claude/projects/dhx-deploy-probe/dhx-deploy-probe.jsonl"
  printf 'probe\n' > "$F/work/probe.txt"
  echo '{}' > "$F/home/.claude/settings.json"
  ln -s "$CAND" "$F/home/.local/share/dhx-guards/current"
  for d in "${DD_HOOK_DIRS[@]}"; do
    for f in "$CAND/$d"/*; do
      [[ -f "$f" ]] || continue
      name=${f##*/}
      [[ -e "$F/home/.claude/hooks/$name" ]] || ln -s "$F/home/.local/share/dhx-guards/current/$d/$name" "$F/home/.claude/hooks/$name"
    done
  done
  printf '%s' "$PATH" > "$F/path"
  printf '%s' "$CAND" > "$F/cand"
  getent passwd "$(id -u)" | cut -d: -f6 | sed 's#$#/.claude/hooks#' > "$F/real-hooks-path"

  # Static: syntax of every delivered hook, library and config.
  local static_fail=()
  for f in "$CAND"/dhx/*.sh "$CAND"/dhx/lib/*.sh "$CAND"/dhx-plugin/plugins/dhx/hooks/*.sh \
           "$CAND"/scripts/lib/*.sh "$CAND"/scripts/hooks/*.sh "$CAND"/scripts/deploy-dhx-hooks.sh; do
    [[ -f "$f" ]] || continue
    bash -n "$f" 2>/dev/null || static_fail+=("bash -n ${f#"$CAND"/}")
  done
  for f in "$CAND"/dhx/*.js "$CAND"/dhx/*.cjs "$CAND"/dhx/lib/*.js "$CAND"/dhx/lib/*.cjs \
           "$CAND"/scripts/lib/*.js "$CAND"/scripts/lib/*.cjs; do
    [[ -f "$f" ]] || continue
    node --check "$f" 2>/dev/null || static_fail+=("node --check ${f#"$CAND"/}")
  done
  for f in "$CAND"/config/*.json "$CAND"/dhx-plugin/plugins/dhx/hooks/hooks.json "$CAND"/scripts/lib/tiers.json; do
    [[ -f "$f" ]] || continue
    jq empty "$f" 2>/dev/null || static_fail+=("json ${f#"$CAND"/}")
  done

  # Runtime jobs: <event>\t<matcher>\t<timeout>\t<kind>\t<command>
  local manifest="$CAND/dhx-plugin/plugins/dhx/hooks/hooks.json" settings
  settings=$(readlink -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null || true)
  {
    jq -r '.hooks // {} | to_entries[] | .key as $e | .value[] | (.matcher // "-" | if . == "" then "-" else . end) as $m
           | .hooks[]? | select(.type == "command") | [$e, $m, (.timeout // 60 | tostring), .command, (.onFailure // "-")] | @tsv' "$manifest" 2>/dev/null
    if [[ -n "$settings" && -f "$settings" ]]; then
      jq -r '(.hooks // {} | to_entries[] | .key as $e | .value[] | (.matcher // "-" | if . == "" then "-" else . end) as $m
              | .hooks[]? | select(.type == "command") | [$e, $m, (.timeout // 60 | tostring), .command, (.onFailure // "-")] | @tsv),
             (.statusLine // {} | select(.type == "command") | ["StatusLine", "-", "30", .command, "-"] | @tsv)' "$settings" 2>/dev/null \
        | while IFS= read -r row; do
            dd_split_tab "$row"; cmd=${DD_F[3]:-}
            # Only commands that run a delivered script; GSD's own hooks are not ours to probe.
            name=$(grep -oE '\.claude/hooks/[A-Za-z0-9._-]+' <<<"$cmd" | head -n1); name=${name##*/}
            [[ -n "$name" && -L "$F/home/.claude/hooks/$name" ]] && printf '%s\n' "$row"
          done
    fi
    [[ -f "$CAND/dhx/dhx-prelaunch.sh" ]] && printf 'Prelaunch\t-\t30\tbash "$HOME/.claude/hooks/dhx-prelaunch.sh" </dev/null\t-\n'
  } | sort -u | while IFS= read -r row; do
        dd_split_tab "$row"; ev=${DD_F[0]} m=${DD_F[1]:-} t=${DD_F[2]:-} cmd=${DD_F[3]:-} of=${DD_F[4]:--}
        [[ -n "$cmd" ]] || continue
        case "$t" in ''|*[!0-9]*) t=60 ;; esac
        kinds=(real empty garbage)
        if [[ "$of" == block ]]; then
          # Fail-closed: the declared timeout is the bar (judged in probe_one); a harmless call per
          # matcher tool, since a Read|Grep|Bash guard denying only Bash would lock out Bash.
          of="block:$t"; kinds=(empty garbage)
          IFS='|' read -r -a alts <<<"$m"
          for a in "${alts[@]}"; do [[ "$a" =~ ^[A-Za-z_]+$ ]] && kinds+=("real:$a"); done
          (( ${#kinds[@]} == 2 )) && kinds+=(real)
        else
          of=-
        fi
        t=$(( t * 2 )); (( t < 30 )) && t=30; (( t > 120 )) && t=120
        for kind in "${kinds[@]}"; do printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$ev" "$m" "$t" "$kind" "$cmd" "$of"; done
      done > "$F/jobs.tsv"
  n=$(wc -l < "$F/jobs.tsv")
  if (( n == 0 )); then
    static_fail+=("no registered command found in $manifest")
  else
    seq 1 "$n" | xargs -P "$JOBS" -n 1 bash "$SELF" _probe-one "$F"
  fi

  local ok_n fail_n missing fail_lines
  ok_n=$(cat "$F"/results/r*.tsv 2>/dev/null | grep -c '^OK' || true)
  fail_lines=$(cat "$F"/results/r*.tsv 2>/dev/null | grep -v '^OK' || true)
  fail_n=$(grep -c . <<<"$fail_lines" || true)
  missing=$(( n - ok_n - fail_n )); (( missing < 0 )) && missing=0
  fails=$(( ${#static_fail[@]} + fail_n + missing ))
  {
    printf 'candidate %s\nstatic: %d failure(s)\n' "$CAND" "${#static_fail[@]}"
    (( ${#static_fail[@]} )) && printf '  %s\n' "${static_fail[@]}"
    printf 'runtime: %d run(s), %d ok, %d failed, %d without a result\n' "$n" "$ok_n" "$fail_n" "$missing"
    cat "$F"/results/r*.tsv 2>/dev/null | sort -t$'\t' -k4,4 -k7,7 -k6,6
    if (( fail_n )); then
      echo "--- output of failed runs (first 2 KB each)"
      for f in "$F"/results/r*.tsv; do
        grep -q '^OK' "$f" && continue
        printf '## %s\n' "$(cut -f4-8 "$f")"; head -c 2048 "${f%.tsv}.out"; echo
      done
    fi
  } > "${LOG:-/dev/null}"
  if (( fails > 0 )); then
    echo "$TAG: probe FAILED for $CAND — ${#static_fail[@]} static, $fail_n of $n runtime, $missing without a result${LOG:+ (log: $LOG)}" >&2
    (( ${#static_fail[@]} )) && printf '  %s\n' "${static_fail[@]:0:5}" >&2
    (( fail_n )) && cut -f4-8 <<<"$fail_lines" | head -n 5 | sed 's/^/  /' >&2
    probe_cleanup "$F"
    return 1
  fi
  probe_cleanup "$F"
  return 0
}

# DHX_DEPLOY_PROBE_KEEP=1 keeps the fixture (each run's output is results/r<N>.out) for diagnosis.
probe_cleanup() {
  if [[ "${DHX_DEPLOY_PROBE_KEEP:-0}" == 1 ]]; then echo "$TAG: probe fixture kept: $1" >&2; else make_writable_and_remove "$1"; fi
}

# --- subcommands --------------------------------------------------------------------------------
cmd_deploy() {
  local auto=0 rev=""
  while (( $# )); do
    case "$1" in
      --auto) auto=1 ;;
      --repo) REPO_OPT="${2:?--repo needs a dir}"; shift ;;
      -*) die "deploy: unknown option $1" ;;
      *) rev="$1" ;;
    esac
    shift
  done
  (( auto )) && [[ -n "$rev" ]] && die "deploy: --auto deploys main's tip; it takes no <rev>"
  resolve_repo
  take_lock 900
  if (( auto )) && [[ -f "$DD_HOME/pin" ]]; then
    log "skip pinned=$(sed -n 's/^sha=//p' "$DD_HOME/pin") main=$(git -C "$REPO" rev-parse --short refs/heads/main)"
    return 0
  fi
  [[ -n "$rev" ]] || rev=refs/heads/main
  local sha key cur_key
  sha=$(git -C "$REPO" rev-parse --verify -q "$rev^{commit}") || die "deploy: no commit '$rev' in $REPO"
  key=$(dd_content_key "$REPO" "$sha")
  [[ -n "$key" ]] || { echo "$TAG: cannot read the hook trees of $sha" >&2; return 1; }
  cur_key=$(dd_stamp "$DD_HOME/current" content_key 2>/dev/null || true)
  if [[ "$key" == "$cur_key" ]] && tree_ok "$DD_HOME/current"; then
    (( auto )) || rm -f "$DD_HOME/pin"
    rm -f "$DD_HOME/last-failure"
    log "noop sha=$sha key=$key (current $(readlink "$DD_HOME/current") carries the same hook trees)"
    return 0
  fi
  # The trigger does not re-probe hook trees that already failed: every later commit that leaves
  # them alone would pay a failing probe again. An explicit `deploy` retries.
  if (( auto )) && [[ -f "$DD_HOME/last-failure" ]] \
     && [[ "$(sed -n 's/^content_key=//p' "$DD_HOME/last-failure")" == "$key" ]]; then
    log "skip sha=$sha key=$key: these hook trees already failed (see last-failure); retry with: deploy"
    return 0
  fi
  local built=0
  if ! tree_ok "$DD_HOME/$sha"; then
    replace_tree "$sha" "$key" || { record_failure "$sha" "$key" "extract failed"; log "FAIL extract sha=$sha"; return 1; }
    built=1
  fi
  mkdir -p "$DD_HOME/probe-logs"
  local plog="$DD_HOME/probe-logs/$sha.log" prc
  probe_tree "$DD_HOME/$sha" "$plog"; prc=$?
  if (( prc != 0 )); then
    record_failure "$sha" "$key" "pre-swap probe failed (rc $prc, log $plog)"
    (( built )) && make_writable_and_remove "$DD_HOME/$sha"
    log "FAIL probe sha=$sha rc=$prc current=$(readlink "$DD_HOME/current" 2>/dev/null || echo none)"
    echo "$TAG: $sha NOT deployed — current stays $(readlink "$DD_HOME/current" 2>/dev/null || echo '<none>')" >&2
    return 1
  fi
  local prev
  prev=$(readlink "$DD_HOME/current" 2>/dev/null || echo none)
  swap_current "$sha" || { record_failure "$sha" "$key" "swap failed"; log "FAIL swap sha=$sha"; return 1; }
  rm -f "$DD_HOME/last-failure"
  (( auto )) || rm -f "$DD_HOME/pin"
  log "deployed sha=$sha key=$key prev=$prev auto=$auto"
  prune
  return 0
}

cmd_rollback() {
  local want=""
  while (( $# )); do
    case "$1" in
      --repo) REPO_OPT="${2:?--repo needs a dir}"; shift ;;
      -*) die "rollback: unknown option $1" ;;
      *) want="$1" ;;
    esac
    shift
  done
  [[ -n "$want" ]] || die "rollback: name the <sha> to restore (check lists current; deploy.log lists earlier ones)"
  resolve_repo
  take_lock 900
  local sha key prev
  if [[ "$want" =~ ^[0-9a-f]{40}$ && -d "$DD_HOME/$want" ]]; then sha="$want"
  else sha=$(git -C "$REPO" rev-parse --verify -q "$want^{commit}") || die "rollback: no commit '$want'"
  fi
  if ! tree_ok "$DD_HOME/$sha"; then
    key=$(dd_content_key "$REPO" "$sha")
    replace_tree "$sha" "$key" || return 1
    mkdir -p "$DD_HOME/probe-logs"
    probe_tree "$DD_HOME/$sha" "$DD_HOME/probe-logs/$sha.log" \
      || { make_writable_and_remove "$DD_HOME/$sha"; echo "$TAG: rollback target $sha failed its probe; current unchanged" >&2; return 1; }
  fi
  prev=$(readlink "$DD_HOME/current" 2>/dev/null || echo none)
  swap_current "$sha" || return 1
  printf 'sha=%s\nat=%s\nfrom=%s\n' "$sha" "$(now)" "$prev" > "$DD_HOME/.pin.$$" && mv -f "$DD_HOME/.pin.$$" "$DD_HOME/pin"
  log "rollback sha=$sha prev=$prev (pinned)"
  echo "$TAG: current -> $sha (was $prev). PINNED: the trigger will not deploy main until you run: bash $SELF deploy"
}

cmd_probe() {
  [[ -n "${1:-}" ]] || die "probe: name a tree dir"
  local log rc
  log=$(mktemp "${TMPDIR:-/tmp}/dhx-deploy-probe.XXXXXX.log") || exit 1
  probe_tree "$1" "$log"; rc=$?
  sed -n '1,4p' "$log"
  (( rc == 0 )) && echo "probe: PASS ($log)" || echo "probe: FAIL ($log)"
  return "$rc"
}

# --- check ----------------------------------------------------------------------------------------
cmd_check() {
  local quiet=0
  while (( $# )); do
    case "$1" in
      --quiet) quiet=1 ;;
      --repo) REPO_OPT="${2:?--repo needs a dir}"; shift ;;
      *) die "check: unknown argument $1" ;;
    esac
    shift
  done
  resolve_repo
  local faults=0 out=() cur="$DD_HOME/current" cur_sha main_sha want have mode
  say()   { out+=("$1"); }
  fault() { out+=("FAULT $1"); faults=$((faults + 1)); }
  if dd_active; then mode="delivered (cut over $(date -u -r "$DD_HOME/cutover.tsv" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null))"
  else mode="staged (links still resolve into $REPO; run cutover to deliver)"; fi
  say "mode      $mode"
  main_sha=$(git -C "$REPO" rev-parse refs/heads/main)
  want=$(dd_content_key "$REPO" "$main_sha")
  if [[ ! -e "$cur" ]]; then
    fault "current   missing ($cur) — nothing deployed; run: bash $SELF deploy"
  else
    cur_sha=$(readlink "$cur")
    have=$(dd_stamp "$cur" content_key)
    say "current   ${cur_sha:0:12}  deployed $(dd_stamp "$cur" deployed_at)"
    if [[ "$want" == "$have" ]]; then
      if [[ "$cur_sha" == "$main_sha" ]]; then say "main      ${main_sha:0:12}  in sync"
      else say "main      ${main_sha:0:12}  in sync (same hook trees; the commits since touch nothing delivered)"; fi
    elif [[ -f "$DD_HOME/pin" ]]; then
      fault "main      ${main_sha:0:12}  ahead of current, which a rollback PINNED at $(sed -n 's/^at=//p' "$DD_HOME/pin"); resume: bash $SELF deploy"
    elif [[ -e "$DD_HOME/.lock" ]] && ! flock -n "$DD_HOME/.lock" true 2>/dev/null; then
      say "main      ${main_sha:0:12}  differs — a deploy is running now"
    else
      fault "main      ${main_sha:0:12}  DRIFT: main's hook trees differ from current's; run: bash $SELF deploy"
    fi
    tree_ok "$cur" && say "tree      intact ($(wc -l < "$cur/.dhx-deploy.sha256") files)" \
                   || fault "tree      $cur fails its checksums (edited in place?) — redeploy: bash $SELF deploy $cur_sha"
  fi
  if [[ -f "$DD_HOME/last-failure" ]]; then
    fault "failure   $(sed -n 's/^sha=//p' "$DD_HOME/last-failure" | cut -c1-12) at $(sed -n 's/^at=//p' "$DD_HOME/last-failure"): $(sed -n 's/^reason=//p' "$DD_HOME/last-failure")"
  fi
  # Links.
  local l t rel through=0 into_repo=() wrong=() retired=() name new row
  for l in "$HOOKS_DIR"/*; do
    [[ -L "$l" ]] || continue
    t=$(readlink "$l")
    case "$t" in
      "$DD_HOME/current/"*) through=$((through + 1))
        [[ -e "$l" ]] || { wrong+=("${l##*/} -> $t (dangling)"); retired+=("${t#"$DD_HOME/current/"}"); } ;;
      "$REPO"/dhx/*|"$REPO"/dhx-plugin/plugins/dhx/hooks/*) into_repo+=("${l##*/}") ;;
    esac
  done
  if dd_active; then
    while IFS= read -r row; do
      [[ -n "$row" ]] || continue
      dd_split_tab "$row"; name=${DD_F[0]} new=${DD_F[2]:-}
      [[ "$(readlink "$HOOKS_DIR/$name" 2>/dev/null)" == "$new" ]] && continue
      wrong+=("$name -> $(readlink "$HOOKS_DIR/$name" 2>/dev/null || echo '<missing>') (recorded: $new)")
      [[ -e "$HOOKS_DIR/$name" || -L "$HOOKS_DIR/$name" ]] || retired+=("${new#"$DD_HOME/current/"}")
    done < "$DD_HOME/cutover.tsv"
    (( ${#into_repo[@]} )) && wrong+=("${into_repo[@]/%/ -> the repo working tree}")
    if (( ${#wrong[@]} )); then
      fault "links     ${#wrong[@]} not delivered through current:"
      for t in "${wrong[@]}"; do out+=("            $t"); done
      for t in "${retired[@]}"; do out+=("            retired hook? clear it: bash $DD_HOME/current/scripts/deploy-dhx-hooks.sh unlink $t"); done
    else
      say "links     $through through current, none into the repo"
    fi
  else
    say "links     ${#into_repo[@]} into the repo, $through through current"
    (( ${#wrong[@]} )) && { fault "links     dangling:"; for t in "${wrong[@]}"; do out+=("            $t"); done; }
  fi
  # Plugin manifest: the dhx-local marketplace settings declares (the keys heal routes it).
  local src want_mp
  src=$(dd_settings_source); want_mp=$(dd_marketplace_dir "$REPO")
  if [[ -z "$src" ]]; then
    say "plugin    dhx-local not declared in settings (the keys heal restores it at the next wrapped launch)"
  elif [[ "${src%/}" == "$want_mp" ]]; then
    say "plugin    manifest from $want_mp"
  elif dd_active && [[ "${src%/}" != "$DD_HOME/current/dhx-plugin" ]]; then
    fault "plugin    settings loads the manifest from $src, not $want_mp — run: bash ~/.claude/hooks/dhx-plugin-keys-heal.sh (it routes the path), then /reload-plugins"
  else
    say "plugin    manifest from $src"
  fi
  # Trigger.
  local hookdir trig
  hookdir="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/hooks"
  trig=$(readlink "$hookdir/reference-transaction" 2>/dev/null || true)
  if [[ "$trig" == "$DD_HOME/current/$TRIGGER_REL" && -x "$hookdir/reference-transaction" ]]; then
    say "trigger   installed ($hookdir/reference-transaction)"
  else
    fault "trigger   not installed (${trig:-absent}) — main moves will not deploy; run: bash $SELF install-trigger"
  fi
  local s
  for s in "${out[@]}"; do
    if (( quiet )); then [[ "$s" == FAULT* || "$s" == "            "* ]] && echo "${s#FAULT }"
    else echo "${s#FAULT }"; fi
  done
  (( faults == 0 ))
}

# --- links ----------------------------------------------------------------------------------------
repoint() {  # repoint <link path> <new target> — atomic rename, then verify
  local l="$1" new="$2" tmp
  tmp="$(dirname "$l")/.${l##*/}.dhx-repoint.$$"
  rm -f "$tmp"
  ln -s "$new" "$tmp" || return 1
  mv -T "$tmp" "$l" || { rm -f "$tmp"; return 1; }
  [[ "$(readlink "$l")" == "$new" && -f "$l" ]]
}

cmd_cutover() {
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; *) die "cutover: unknown argument $1" ;; esac
    shift
  done
  resolve_repo
  dd_active && die "cutover: already delivered ($DD_HOME/cutover.tsv exists)"
  cmd_check --quiet >/dev/null 2>&1 || { cmd_check --quiet >&2; die "cutover: check is not clean — fix the faults above first"; }
  take_lock 900
  local l t rel rows=() bad=() name
  for l in "$HOOKS_DIR"/*; do
    [[ -L "$l" ]] || continue
    t=$(readlink "$l")
    case "$t" in "$REPO"/dhx/*|"$REPO"/dhx-plugin/plugins/dhx/hooks/*) ;; *) continue ;; esac
    rel=${t#"$REPO"/}
    if [[ -f "$DD_HOME/current/$rel" ]]; then rows+=("${l##*/}"$'\t'"$t"$'\t'"$DD_HOME/current/$rel")
    else bad+=("${l##*/} -> $rel (not in current: uncommitted, or committed after the last deploy)"); fi
  done
  (( ${#bad[@]} )) && { printf '  %s\n' "${bad[@]}" >&2; die "cutover: ${#bad[@]} link(s) have no deployed target; nothing changed"; }
  (( ${#rows[@]} )) || die "cutover: no link resolves into $REPO — nothing to cut over"
  printf '%s\n' "${rows[@]}" > "$DD_HOME/.cutover.tsv.$$" && mv -f "$DD_HOME/.cutover.tsv.$$" "$DD_HOME/cutover.tsv" \
    || die "cutover: cannot write the record; nothing changed"
  local row name new done_n=0
  for row in "${rows[@]}"; do
    dd_split_tab "$row"; name=${DD_F[0]} new=${DD_F[2]}
    if ! repoint "$HOOKS_DIR/$name" "$new"; then
      echo "$TAG: cutover: repointing $name failed — restoring the $done_n already moved" >&2
      uncut_links
      mv -f "$DD_HOME/cutover.tsv" "$DD_HOME/cutover.tsv.aborted.$(date +%s)"
      return 1
    fi
    done_n=$((done_n + 1))
  done
  log "cutover links=$done_n current=$(readlink "$DD_HOME/current")"
  echo "$TAG: delivered — $done_n links now resolve through $DD_HOME/current ($(readlink "$DD_HOME/current" | cut -c1-12)). Undo: bash $SELF uncutover"
}

uncut_links() {  # every link reading $DD_HOME/current/<rel> back to its recorded target, else <repo>/<rel>
  local l t rel old n=0 failed=0
  declare -A rec=()
  local row
  if [[ -f "$DD_HOME/cutover.tsv" ]]; then
    while IFS= read -r row; do [[ -n "$row" ]] && { dd_split_tab "$row"; rec["${DD_F[0]}"]="${DD_F[1]:-}"; }; done < "$DD_HOME/cutover.tsv"
  fi
  for l in "$HOOKS_DIR"/*; do
    [[ -L "$l" ]] || continue
    t=$(readlink "$l")
    case "$t" in "$DD_HOME/current/"*) ;; *) continue ;; esac
    rel=${t#"$DD_HOME/current/"}
    old="${rec[${l##*/}]:-$REPO/$rel}"
    if [[ -f "$old" ]] && repoint "$l" "$old"; then n=$((n + 1))
    else echo "$TAG: uncutover: ${l##*/} left at $t (restore target $old missing or rename failed)" >&2; failed=$((failed + 1)); fi
  done
  if (( failed )); then echo "$TAG: $n link(s) restored, $failed left in place" >&2; else echo "$TAG: $n link(s) restored" >&2; fi
  (( failed == 0 ))
}

cmd_uncutover() {
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; *) die "uncutover: unknown argument $1" ;; esac
    shift
  done
  resolve_repo
  take_lock 900
  uncut_links || return 1
  [[ -f "$DD_HOME/cutover.tsv" ]] && mv -f "$DD_HOME/cutover.tsv" "$DD_HOME/cutover.tsv.reverted.$(date +%s)"
  log "uncutover"
  echo "$TAG: staged again — links resolve into $REPO. Re-deliver: bash $SELF cutover"
}

cmd_link() {
  local f="${1:-}" rel name target src
  [[ -n "$f" ]] || die "link: name the hook file (e.g. dhx/dhx-new-guard.sh)"
  resolve_repo
  rel=${f#"$REPO"/}; rel=${rel#./}
  [[ "$rel" == */* ]] || rel="dhx/$rel"
  case "$rel" in dhx/*|dhx-plugin/plugins/dhx/hooks/*) ;; *) die "link: $rel is not under dhx/ or dhx-plugin/plugins/dhx/hooks/" ;; esac
  name=${rel##*/}
  if dd_active; then
    target="$DD_HOME/current/$rel"
    [[ -f "$target" ]] || die "link: $rel is not in the deployed tree — commit it to main (the trigger deploys), then re-run"
  else
    target="$REPO/$rel"
    [[ -f "$target" ]] || die "link: no such file $target"
  fi
  if [[ -L "$HOOKS_DIR/$name" && "$(readlink "$HOOKS_DIR/$name")" == "$target" ]]; then echo "$TAG: $name already -> $target"; return 0; fi
  [[ -e "$HOOKS_DIR/$name" || -L "$HOOKS_DIR/$name" ]] && die "link: $HOOKS_DIR/$name exists (-> $(readlink "$HOOKS_DIR/$name" 2>/dev/null || echo 'a regular file')); not replacing it"
  repoint "$HOOKS_DIR/$name" "$target" || die "link: creating $HOOKS_DIR/$name failed"
  echo "$TAG: $HOOKS_DIR/$name -> $target"
}

# Without this, a retired hook's link has no sanctioned exit once delivered: cutover.tsv is the
# cutover snapshot (link never appends to it), and check faults on every recorded row whose link is
# gone. The file must already be absent from the live root, so a hook whose file was kept on
# purpose (an unregistered helper, a drain stub) keeps its link. The row is rewritten with the
# record's mtime carried over, because check's "cut over <date>" line reads it.
cmd_unlink() {
  local f="${1:-}" rel name root l t row kept=() hit=0 tmp did=()
  [[ -n "$f" ]] || die "unlink: name the retired hook file (e.g. dhx/dhx-old-guard.sh)"
  resolve_repo
  rel=${f#"$REPO"/}; rel=${rel#./}
  [[ "$rel" == */* ]] || rel="dhx/$rel"
  case "$rel" in dhx/*|dhx-plugin/plugins/dhx/hooks/*) ;; *) die "unlink: $rel is not under dhx/ or dhx-plugin/plugins/dhx/hooks/" ;; esac
  name=${rel##*/} l="$HOOKS_DIR/${rel##*/}"
  take_lock 900
  if dd_active; then root="$DD_HOME/current"; else root="$REPO"; fi
  [[ -e "$root/$rel" ]] && die "unlink: $rel is still in $root — commit its deletion to main first (the trigger deploys it)"
  if [[ -L "$l" ]]; then
    t=$(readlink "$l")
    [[ "$t" == "$root/$rel" ]] || die "unlink: $l -> $t is not the link for $rel; not removing it"
  elif [[ -e "$l" ]]; then
    die "unlink: $l is not a symlink; not removing it"
  fi
  if [[ -L "$l" ]]; then rm -f "$l" || die "unlink: removing $l failed"; did+=("link"); fi
  if dd_active; then
    while IFS= read -r row; do
      [[ -n "$row" ]] || continue
      dd_split_tab "$row"
      if [[ "${DD_F[0]}" == "$name" ]]; then hit=1; else kept+=("$row"); fi
    done < "$DD_HOME/cutover.tsv"
    if (( hit )); then
      tmp="$DD_HOME/.cutover.tsv.$$"
      { (( ${#kept[@]} == 0 )) || printf '%s\n' "${kept[@]}"; } > "$tmp" && touch -r "$DD_HOME/cutover.tsv" "$tmp" \
        && mv -f "$tmp" "$DD_HOME/cutover.tsv" || { rm -f "$tmp"; die "unlink: cannot rewrite $DD_HOME/cutover.tsv (re-run once writable)"; }
      did+=("cutover.tsv row")
    fi
  fi
  if (( ${#did[@]} )); then
    log "unlink $rel (${did[*]})"
    echo "$TAG: unlinked $name — removed: ${did[*]}"
  else
    echo "$TAG: $name: no link and no cutover.tsv row; nothing to do"
  fi
}

cmd_install_trigger() {
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; *) die "install-trigger: unknown argument $1" ;; esac
    shift
  done
  resolve_repo
  local hookdir want cur
  hookdir="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/hooks"
  want="$DD_HOME/current/$TRIGGER_REL"
  [[ -x "$want" ]] || die "install-trigger: $want is not there — deploy first (bash $SELF deploy)"
  mkdir -p "$hookdir"
  if [[ -L "$hookdir/reference-transaction" || -e "$hookdir/reference-transaction" ]]; then
    cur=$(readlink "$hookdir/reference-transaction" 2>/dev/null || echo 'a regular file')
    [[ "$cur" == "$want" ]] && { echo "$TAG: trigger already installed"; return 0; }
    die "install-trigger: $hookdir/reference-transaction exists (-> $cur) and is not ours; not replacing it"
  fi
  repoint "$hookdir/reference-transaction" "$want" || die "install-trigger: link failed"
  log "install-trigger $hookdir"
  echo "$TAG: trigger installed: $hookdir/reference-transaction -> $want"
}

cmd_uninstall_trigger() {
  resolve_repo
  local hookdir
  hookdir="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)/hooks"
  [[ "$(readlink "$hookdir/reference-transaction" 2>/dev/null)" == "$DD_HOME/current/$TRIGGER_REL" ]] \
    || die "uninstall-trigger: $hookdir/reference-transaction is not ours; leaving it"
  rm -f "$hookdir/reference-transaction"
  log "uninstall-trigger $hookdir"
  echo "$TAG: trigger removed"
}

# --- dispatch -------------------------------------------------------------------------------------
sub="${1:-}"; shift || true
case "$sub" in
  deploy)            cmd_deploy "$@" ;;
  check)             cmd_check "$@" ;;
  rollback)          cmd_rollback "$@" ;;
  cutover)           cmd_cutover "$@" ;;
  uncutover)         cmd_uncutover "$@" ;;
  install-trigger)   cmd_install_trigger "$@" ;;
  uninstall-trigger) cmd_uninstall_trigger "$@" ;;
  link)              cmd_link "$@" ;;
  unlink)            cmd_unlink "$@" ;;
  probe)             cmd_probe "$@" ;;
  _probe-one)        probe_one "$@" ;;
  ''|-h|--help|help) sed -n '2,/^# EXIT CODES/p' "$SELF" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  *)                 die "unknown subcommand '$sub' (deploy, check, rollback, cutover, uncutover, install-trigger, uninstall-trigger, link, unlink, probe)" ;;
esac
