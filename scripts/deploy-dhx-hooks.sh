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
# VALIDATED ACTIVATION (2026-10-31, commit-tier step 4; rulings in reports/2026-10-31-validated-activation/).
# `main` means RECORDED and `current` means VALIDATED: the trigger only records main; a systemd --user
# worker runs the hermetic probe tier on exactly that commit (scripts/sealed-run.sh + scripts/tier-run.sh,
# judged by the validated copy's runner) and activates it only on a complete green run, through the
# smoke probe below and a swap under a short lock. Nothing unvalidated goes live.
#
# USAGE
#   record              what the trigger runs: write main's tip as the desired revision, start the worker.
#   worker              the drain loop the service runs: validate the newest recorded revision (an
#                       operator nomination first), activate green ones, back off and retry a red made
#                       only of timeouts / confirmed earlyoom kills, stop on anything else.
#   deploy [<rev>]      operator verb: clear a rollback pin; a revision already validated green goes live
#                       at once, anything else is queued for the worker. `deploy --auto` = record.
#   nominate <rev>      validate this main revision before the newest one (an urgent fix behind a red).
#   retry [<rev>]       another complete attempt for a blocked revision (default main); never carried.
#                       --no-start: queue it without starting the worker (probes).
#   check [--quiet]     validated vs recorded, verdict, worker progress, links, trigger, unit. Exit 0
#                       healthy, 1 any fault. --quiet prints faults only.
#   rollback <sha>      point current at a revision that has been live before (or validated) and PIN it;
#                       never waits on a tier. The worker keeps validating but activates nothing until
#                       an explicit `deploy`.
#   cutover             repoint every ~/.claude/hooks link that resolves into this repo's dhx/ or
#                       dhx-plugin/plugins/dhx/hooks/ at current, one atomic rename at a time, after
#                       recording each prior target in cutover.tsv. Refuses unless check is clean.
#   uncutover           the one-command undo: every link reading .../current/<rel> goes back to its
#                       recorded pre-cutover target (else <repo>/<rel>), atomically, one at a time.
#   install-trigger     link <git-common-dir>/hooks/reference-transaction to the deployed trigger.
#   uninstall-trigger   remove that link (only if it is ours).
#   install-worker      write and enable the systemd --user units dhx-guards-validate.{service,timer}.
#   uninstall-worker    disable and remove them.
#   link <file>         link ~/.claude/hooks/<basename> for a NEW hook: through current once cut
#                       over (the hook must be committed and VALIDATED), else into the repo.
#   unlink <file>       the inverse, for a RETIRED hook: remove ~/.claude/hooks/<basename> and its
#                       cutover.tsv row. Refuses while <file> is still in current (else the repo),
#                       and a link that is not <that root>/<file>. Safe to re-run.
#   probe <dir>         run the pre-swap probe against any extracted tree; prints the verdict.
#   A host that has never had a `current` (fresh install, rebuild) cannot start from these verbs alone:
#   run scripts/first-activation.sh (docs/scripts-reference.md § First activation on a fresh host).
#   Options: --repo <dir> (default: the stamp's repo for a deployed copy, else this checkout's
#   primary). Env: DHX_GUARDS_HOME (state root), DHX_WORKER_STATE (attempt logs, default
#   ~/.local/state/dhx-guards-worker), DHX_WORKER_JOBS (probes at a time, default 8),
#   DHX_WORKER_ENV_RETRIES (default 3), DHX_WORKER_BACKOFF_S (default 300), DHX_WORKER_TIER_CMD and
#   DHX_WORKER_NO_SYSTEMD=1 (test seams), DHX_DEPLOY_PROBE_JOBS (smoke-probe parallel runs, default 6),
#   DHX_DEPLOY_KEEP (trees kept besides current and the pin, default 8), DHX_DEPLOY_PROBE_KEEP=1 (keep
#   the probe fixture and every run's output for diagnosis). The worker's tier waits for the box-wide suite
#   queue (~/.claude/dhx-shared/lib/suite-queue.sh), which reads its own SUITE_QUEUE=off|0 (no queue) and
#   SUITE_QUEUE_LOCK (another lock file; probes).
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
# Where every fresh-host dead end points (no `current` yet): the two-phase first activation.
first_activation() { echo "no validated copy exists yet — on a fresh host, first activation: bash $REPO/scripts/first-activation.sh stage, then deliver (docs/scripts-reference.md § First activation on a fresh host)"; }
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
# --- validated activation (2026-10-31, commit-tier step 4) ----------------------------------------
# `main` means RECORDED, `current` means VALIDATED. The reference-transaction trigger runs `record`
# (milliseconds: write the desired revision, start the worker). The worker — a systemd --user oneshot,
# outside every session's cgroup — runs the hermetic probe tier on exactly that commit inside
# scripts/sealed-run.sh, judged by the VALIDATED copy's runner, and activates only a complete green run
# (smoke probe, then a swap under the short swap lock). Operator rulings F1-F7:
# reports/2026-10-31-validated-activation/README.md. State files: scripts/lib/dhx-delivery.sh header.
WSTATE="${DHX_WORKER_STATE:-${XDG_STATE_HOME:-$HOME/.local/state}/dhx-guards-worker}"
WORKER_JOBS="${DHX_WORKER_JOBS:-8}"
WORKER_ENV_RETRIES="${DHX_WORKER_ENV_RETRIES:-3}"       # complete re-runs after an env-only red
WORKER_BACKOFF_S="${DHX_WORKER_BACKOFF_S:-300}"
# Test seam: the command one attempt runs, in place of the sealed tier. It is run as
#   bash -c "$DHX_WORKER_TIER_CMD" _ <repo> <sha> <attempt-dir> <progress-file>
# and must leave <attempt-dir>/verdict (green|env|blocked) and <attempt-dir>/results.tsv.
WORKER_TIER_CMD="${DHX_WORKER_TIER_CMD:-}"
case "$WORKER_JOBS" in ''|*[!0-9]*|0) WORKER_JOBS=8 ;; esac
case "$WORKER_ENV_RETRIES" in ''|*[!0-9]*) WORKER_ENV_RETRIES=3 ;; esac
case "$WORKER_BACKOFF_S" in ''|*[!0-9]*) WORKER_BACKOFF_S=300 ;; esac
# The box-wide suite queue (2026-12-11; .planning/backlog/2026-11-26-hooks-probe-tier-fan-out-joins-the-box-wide-
# suite-queue.md): the skills lib every heavy suite on the box takes turns through (skills tests/run.sh, barca).
SQ_LIB="$HOME/.claude/dhx-shared/lib/suite-queue.sh"

epoch() { date +%s; }
# kv_write FILE k=v... — atomic replace (temp + rename), so a reader never sees half a file.
kv_write() { local f="$1" t; shift; t="$f.tmp.$$"; printf '%s\n' "$@" > "$t" && mv -f "$t" "$f"; }
verdict_get() { dd_kv "$DD_HOME/verdicts/$1" "$2" 2>/dev/null || true; }
drop() { [[ -e "${1:?}" ]] && unlink "$1" 2>/dev/null; return 0; }   # remove one known state file

# wstate <phase> [candidate] [attempt] [progress] — the worker's progress record (ruling F7).
WS_STARTED=""
wstate() {
  [[ -n "$WS_STARTED" ]] || WS_STARTED=$(epoch)
  kv_write "$DD_HOME/worker.state" "phase=$1" "candidate=${2:-}" "attempt=${3:-}" "progress=${4:-0}" \
    "updated_at=$(epoch)" "started_at=$WS_STARTED" "pid=$$"
}

is_ancestor() { git -C "$REPO" merge-base --is-ancestor "$1" "$2" 2>/dev/null; }

# --- carry (2026-11-08; reports/2026-11-08-validation-carry-for-jail-absent-commits/README.md) ----------
# A commit that changes only folders the jail never checks out carries the verdict of its nearest tier-green
# ancestor instead of running the tier. Fail-safe: anything unreadable means a full run.
CARRY_DEPTH="${DHX_WORKER_CARRY_DEPTH:-200}"
case "$CARRY_DEPTH" in ''|*[!0-9]*) CARRY_DEPTH=200 ;; esac

# jail_absent — the folders scripts/sealed-run.sh leaves out of the jail, one per line, parsed from the
# VALIDATED copy's own JAIL_ABSENT line (the single source). Prints nothing when that line is not found.
jail_absent() {
  local line
  line=$(sed -n 's/^JAIL_ABSENT=(\(.*\))$/\1/p' "$SELF_ROOT/scripts/sealed-run.sh" 2>/dev/null | head -n1)
  # Words only: a folder path of [A-Za-z0-9._/-] characters, no globs, no quotes.
  [[ -n "$line" && "$line" =~ ^[A-Za-z0-9._/\ -]+$ ]] || return 0
  printf '%s\n' $line
}

# env_fingerprint — what a tier verdict depends on outside the commit and changes between commits: the resolved
# Claude Code binary (probes pin its wording; 2.1.318 and 2.1.319 each turned a docs commit red) and the resolved
# node. Seam: DHX_WORKER_ENV_FP.
env_fingerprint() {
  if [[ -n "${DHX_WORKER_ENV_FP:-}" ]]; then printf '%s\n' "$DHX_WORKER_ENV_FP"; return 0; fi
  printf 'cc=%s\nnode=%s\n' "$(readlink -f "$HOME/.local/bin/claude" 2>/dev/null)" \
    "$(readlink -f "$(command -v node 2>/dev/null)" 2>/dev/null)" | sha1sum | cut -c1-16
}

# try_carry <sha> — 0 and a green verdict (via=carried) when the carry rule holds; 1 (nothing written) otherwise.
try_carry() {
  local sha="$1" base="" a fp p n=0 absent=() d ok
  [[ "$(verdict_get "$sha" retry)" == 1 ]] && return 1
  mapfile -t absent < <(jail_absent)
  (( ${#absent[@]} )) || return 1
  fp=$(env_fingerprint)
  [[ -n "$fp" ]] || return 1
  for a in $(git -C "$REPO" rev-list --first-parent -n "$CARRY_DEPTH" "$sha^" 2>/dev/null); do
    [[ "$(verdict_get "$a" status)" == green && "$(verdict_get "$a" via)" == tier ]] && { base=$a; break; }
  done
  [[ -n "$base" ]] || return 1
  [[ "$(verdict_get "$base" env)" == "$fp" ]] || { log "carry refused sha=$sha base=$base: environment changed"; return 1; }
  local paths
  paths=$(git -C "$REPO" diff --no-renames --name-only "$base" "$sha" 2>/dev/null) || return 1
  while IFS= read -r p; do
    [[ -n "$p" ]] || continue
    ok=0; for d in "${absent[@]}"; do [[ "$p" == "$d"/* ]] && { ok=1; break; }; done
    (( ok )) || return 1
    n=$((n + 1))
  done <<< "$paths"
  kv_write "$DD_HOME/verdicts/$sha" "status=green" "attempts=0" "last_attempt=" "at=$(now)" "result=green" \
    "kinds=none" "reds=" "next_try_at=" "via=carried" "base=$base" "env=$fp"
  printf '%s\t%s\t%s\t%s\t%s\n' "carried-$(date -u +%Y%m%dT%H%M%SZ)-${sha:0:12}" "$sha" green none "" >> "$WSTATE/history.tsv"
  log "carry sha=$sha base=$base paths=$n"
  return 0
}

start_worker() {  # start the service without waiting; a missing unit is logged, never fatal
  # Test seam: DHX_WORKER_NO_SYSTEMD=1 starts the worker detached itself, as the service would.
  if [[ "${DHX_WORKER_NO_SYSTEMD:-0}" == 1 ]]; then
    setsid -f bash "$SELF" worker --repo "$REPO" </dev/null >>"$DD_HOME/deploy.log" 2>&1
    return 0
  fi
  if systemctl --user start --no-block "$DD_WORKER_UNIT.service" >/dev/null 2>&1; then return 0; fi
  log "worker not started ($DD_WORKER_UNIT.service missing? run: bash $SELF install-worker)"
  return 1
}

# record — what the trigger runs on every move of main. Fast and never fails the ref update.
NO_START=""
cmd_record() {
  local sha now prev cur pend
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; --no-start) NO_START=1 ;; *) die "record: unknown argument $1" ;; esac
    shift
  done
  resolve_repo
  mkdir -p "$DD_HOME/verdicts" || exit 3
  sha=$(git -C "$REPO" rev-parse --verify -q 'refs/heads/main^{commit}') || die "record: no main in $REPO"
  now=$(epoch)
  prev=$(dd_kv "$DD_HOME/desired" sha 2>/dev/null || true)
  if [[ "$prev" == "$sha" ]]; then [[ -n "$NO_START" ]] || start_worker || true; return 0; fi
  cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
  pend=$(dd_kv "$DD_HOME/desired" pending_since 2>/dev/null || true)
  # The oldest unactivated change sets the clock; a newer record never resets it (ruling F7).
  if [[ -z "$prev" || "$prev" == "$cur" || ! "$pend" =~ ^[0-9]+$ ]]; then pend=$now; fi
  kv_write "$DD_HOME/desired" "sha=$sha" "recorded_at=$now" "pending_since=$pend"
  printf '%s\t%s\n' "$now" "$sha" >> "$DD_HOME/records.log"
  log "record sha=$sha pending_since=$pend"
  [[ -n "$NO_START" ]] || start_worker || true
  return 0
}

# Pick what to validate next: an un-judged nomination first (ruling F3), else the newest recorded.
pick_candidate() {
  local n st cur
  n=$(dd_kv "$DD_HOME/nominated" sha 2>/dev/null || true)
  if [[ -n "$n" ]]; then
    st=$(verdict_get "$n" status)
    cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
    if [[ "$(verdict_get "$n" retry)" != 1 ]] && { [[ "$st" == blocked ]] || { [[ "$st" == green ]] && [[ "$cur" == "$n" ]]; }; }; then
      drop "$DD_HOME/nominated"; n=""
    fi
    [[ -n "$n" ]] && { echo "$n"; return 0; }
  fi
  dd_kv "$DD_HOME/desired" sha 2>/dev/null
}

# queue_take <sha> <id> <dir> — wait for the box-wide suite queue before the tier fans out (2026-12-11). Taken
# HERE, in the worker's own shell and outside the bwrap jail, never in $( ): the lock is held for the life of the
# calling shell ($$), the lib reports through SQ_* variables, and outside the jail it reads the host's /proc/locks
# and $XDG_RUNTIME_DIR lock as every session does (evidence: docs/decisions.md 2026-12-11). So the queue covers
# this attempt and everything after it in the same worker run (a later attempt reads bypass:nested), until the
# worker exits. worker.state reads `queued` while it waits, refreshed every 15 s so the wait is never STALLED.
# Writes <dir>/queue (status=, wait_secs=, refusal_code=, refusal=). A missing lib: one stderr line, no queue.
queue_take() {
  local sha="$1" id="$2" dir="$3" np qhb
  SQ_STATUS="" SQ_WAIT_SECS="0.0" SQ_REFUSAL="" SQ_REFUSAL_CODE=""
  if ! declare -F sq_acquire >/dev/null; then
    # shellcheck source=/dev/null
    { [[ -f "$SQ_LIB" ]] && . "$SQ_LIB" 2>/dev/null && declare -F sq_acquire >/dev/null; } || {
      echo "$TAG: suite queue: $SQ_LIB not found; the probe tier runs without the box-wide queue" >&2
      SQ_STATUS=no-lib; }
  fi
  if [[ -z "$SQ_STATUS" ]]; then
    np=$(git -C "$REPO" ls-tree --name-only "$sha" tests/probes/ 2>/dev/null | grep -cE '^tests/probes/probe-[^/]*\.(js|sh)$')
    wstate queued "$sha" "$id" 0
    ( exec 8>&-; while kill -0 $$ 2>/dev/null; do sleep 15; wstate queued "$sha" "$id" 0; done ) &
    qhb=$!
    sq_acquire "hooks: probe tier" - - "${np:-0}" "$WORKER_JOBS" 2>>"$dir/queue.log" 8>&- 9>&-
    kill "$qhb" 2>/dev/null; wait "$qhb" 2>/dev/null
  fi
  kv_write "$dir/queue" "status=$SQ_STATUS" "wait_secs=$SQ_WAIT_SECS" "refusal_code=$SQ_REFUSAL_CODE" "refusal=$SQ_REFUSAL"
  log "queue sha=$sha id=$id status=$SQ_STATUS waited=${SQ_WAIT_SECS}s${SQ_REFUSAL_CODE:+ $SQ_REFUSAL_CODE}"
}

# attempt <sha> — one complete tier run; writes the verdict. Never activates. Returns 2, with the verdict
# untouched, when a wait for the suite queue ended with a different candidate to validate (see below).
attempt() {
  local sha="$1" id dir prog n rc v kinds reds attempts=0 st next="" fp now_pick
  # A commit the jail cannot see carries its tier-green base's verdict (2026-11-08); else a full run.
  try_carry "$sha" && return 0
  fp=$(env_fingerprint)
  id="$(date -u +%Y%m%dT%H%M%SZ)-${sha:0:12}"
  dir="$WSTATE/attempts/$id"; prog="$dir/progress"
  mkdir -p "$dir" || { log "attempt: cannot create $dir"; return 1; }
  : > "$prog"
  queue_take "$sha" "$id" "$dir"
  # Re-pick after a real wait (2026-12-11 follow-up): a commit recorded while the worker sat in the queue
  # would otherwise get a full tier on the superseded candidate first. A wait of zero (held at once,
  # bypass:*, no-lib, unavailable: all 0.0) skips this; a refusal stays this candidate's env verdict. The
  # verdict is written only past this point, so an abandoned candidate is never left reading `running`;
  # the caller picks again, and that attempt runs inside the queue this one took (bypass:nested).
  if [[ "$SQ_STATUS" != refused && "$SQ_WAIT_SECS" != 0.0 ]]; then
    now_pick=$(pick_candidate) || now_pick=""
    if [[ -n "$now_pick" && "$now_pick" != "$sha" ]]; then
      kv_write "$dir/superseded" "by=$now_pick" "at=$(now)"
      log "attempt superseded sha=$sha id=$id by=$now_pick after ${SQ_WAIT_SECS}s in the suite queue"
      return 2
    fi
  fi
  attempts=$(verdict_get "$sha" attempts); [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
  attempts=$((attempts + 1))
  kv_write "$DD_HOME/verdicts/$sha" "status=running" "attempts=$attempts" "last_attempt=$id" "at=$(now)"
  wstate running "$sha" "$id" 0
  # Heartbeat: the progress counter (one line per finished probe) reaches worker.state every 15 s.
  # fd 8 (the worker lock) closed: an orphaned sleep must never hold the lock past the worker. The tier
  # below runs with fds 8 and 9 closed too: a probe's detached child inherited the worker lock and
  # probe-session-registry.sh's "stuck sync holds only /dev/null" cells went red under the worker
  # alone (2026-11-01).
  ( exec 8>&-; while kill -0 $$ 2>/dev/null; do sleep 15; n=$(wc -l < "$prog" 2>/dev/null || echo 0); wstate running "$sha" "$id" "$n"; done ) &
  local hb=$!
  log "attempt start sha=$sha id=$id n=$attempts"
  if [[ "$SQ_STATUS" == refused ]]; then
    # The queue refused (the lib's 3600 s backstop): no probe starts. Mapped to env (decisions.md 2026-12-11): the
    # same backoff and the same WORKER_ENV_RETRIES budget as a timeout-only red, then blocked; its kind names it.
    printf '%s\n' "$SQ_REFUSAL" > "$dir/run.log"; echo "$TAG: $SQ_REFUSAL" >&2
    printf '(suite-queue)\tqueue-refused\t-\n' > "$dir/results.tsv"; echo env > "$dir/verdict"; rc=3
  elif [[ -n "$WORKER_TIER_CMD" ]]; then
    bash -c "$WORKER_TIER_CMD" _ "$REPO" "$sha" "$dir" "$prog" > "$dir/run.log" 2>&1 8>&- 9>&-; rc=$?
  else
    # The VALIDATED copy judges (run-probes.sh RUN_PROBES_REPO; F1's base-snapshot rule for the worker):
    # copied out first, because inside the jail the delivery folder shows the candidate. run-probes.sh
    # sources lib/probe-budget.sh beside itself (2026-12-12), so the lib goes with it, from the same tree.
    if ! { mkdir -p "$dir/runner/lib" && cp "$SELF_ROOT/scripts/run-probes.sh" "$SELF_ROOT/scripts/tier-run.sh" "$dir/runner/" \
           && cp "$SELF_ROOT/scripts/lib/probe-budget.sh" "$dir/runner/lib/"; }; then
      kill "$hb" 2>/dev/null; log "attempt: cannot copy the validated runner"; return 1
    fi
    bash "$SELF_ROOT/scripts/sealed-run.sh" --primary "$REPO" --commit "$sha" -- \
      bash "$dir/runner/tier-run.sh" --repo "$REPO" --runner "$dir/runner/run-probes.sh" --out "$dir" \
        --jobs "$WORKER_JOBS" --progress "$prog" > "$dir/run.log" 2>&1 8>&- 9>&-
    rc=$?
  fi
  kill "$hb" 2>/dev/null; wait "$hb" 2>/dev/null
  v=$(cat "$dir/verdict" 2>/dev/null || true)
  case "$v" in green|env|blocked) ;; *) v=blocked; printf '(tier: no verdict)\trunner-error\t%s\n' "$rc" >> "$dir/results.tsv" ;; esac
  kinds=$(awk -F'\t' '$2 != "pass" && $2 != "skip" { print $2 }' "$dir/results.tsv" 2>/dev/null | sort | uniq -c | awk '{ printf "%s%s:%s", (NR>1?",":""), $2, $1 }')
  reds=$(awk -F'\t' '$2 != "pass" && $2 != "skip" { printf "%s%s", (n++?" ":""), $1 }' "$dir/results.tsv" 2>/dev/null)
  st=$v
  if [[ "$v" == env ]]; then
    if (( attempts > WORKER_ENV_RETRIES )); then st=blocked
    else next=$(( $(epoch) + WORKER_BACKOFF_S )); fi
  fi
  kv_write "$DD_HOME/verdicts/$sha" "status=$st" "attempts=$attempts" "last_attempt=$id" "at=$(now)" \
    "result=$v" "kinds=${kinds:-none}" "reds=${reds:-}" "next_try_at=$next" "via=tier" "env=$fp"
  printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$sha" "$v" "${kinds:-none}" "${reds:-}" >> "$WSTATE/history.tsv"
  log "attempt done sha=$sha id=$id result=$v status=$st kinds=${kinds:-none}"
  return 0
}

# activate <sha> <generation-at-start> — smoke probe, then swap under the short swap lock.
activate() {
  local sha="$1" gen0="$2" key built=0 plog prev gen cur
  key=$(dd_content_key "$REPO" "$sha")
  [[ -n "$key" ]] || { log "activate: cannot read the hook trees of $sha"; return 1; }
  if ! tree_ok "$DD_HOME/$sha"; then
    replace_tree "$sha" "$key" || { record_failure "$sha" "$key" "extract failed"; log "FAIL extract sha=$sha"; return 1; }
    built=1
  fi
  mkdir -p "$DD_HOME/probe-logs"; plog="$DD_HOME/probe-logs/$sha.log"
  if ! probe_tree "$DD_HOME/$sha" "$plog"; then
    record_failure "$sha" "$key" "pre-swap smoke probe failed (log $plog)"
    (( built )) && make_writable_and_remove "$DD_HOME/$sha"
    log "FAIL smoke sha=$sha current=$(readlink "$DD_HOME/current" 2>/dev/null || echo none)"
    return 1
  fi
  take_lock 60
  cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
  gen=$(cat "$DD_HOME/generation" 2>/dev/null || echo 0)
  # Fences (pre-steer correction): a rollback pin holds, and a swap that happened since this attempt
  # began wins unless this revision descends from what it installed.
  if [[ -f "$DD_HOME/pin" ]]; then flock -u 9; log "validated sha=$sha held: rollback pin"; return 0; fi
  if [[ "$gen" != "$gen0" ]] && [[ -n "$cur" ]] && ! is_ancestor "$cur" "$sha"; then
    flock -u 9; log "validated sha=$sha not activated: current moved to $cur since the attempt began"; return 0
  fi
  prev=${cur:-none}
  swap_current "$sha" || { flock -u 9; record_failure "$sha" "$key" "swap failed"; log "FAIL swap sha=$sha"; return 1; }
  echo $(( gen + 1 )) > "$DD_HOME/generation"
  printf '%s\t%s\tvalidated\n' "$(epoch)" "$sha" >> "$DD_HOME/activated.log"
  drop "$DD_HOME/last-failure"
  flock -u 9
  log "activated sha=$sha key=$key prev=$prev"
  settle_pending "$sha"
  post_swap_report "$prev"
  prune
  return 0
}

# settle_pending <activated sha> — move pending_since to the oldest record the live copy does not carry.
settle_pending() {
  local x="$1" want ep s oldest="" n
  want=$(dd_kv "$DD_HOME/desired" sha 2>/dev/null || true)
  [[ -n "$want" ]] || return 0
  if [[ "$want" != "$x" ]]; then
    while IFS= read -r ep; do
      dd_split_tab "$ep"; ep=${DD_F[0]} s=${DD_F[1]:-}
      [[ -n "$s" ]] || continue
      is_ancestor "$s" "$x" && continue
      oldest=$ep; break
    done < <(tail -n 500 "$DD_HOME/records.log" 2>/dev/null)
  fi
  kv_write "$DD_HOME/desired" "sha=$want" "recorded_at=$(dd_kv "$DD_HOME/desired" recorded_at)" "pending_since=$oldest"
  n=$(wc -l < "$DD_HOME/records.log" 2>/dev/null || echo 0)
  if (( n > 2000 )); then tail -n 1000 "$DD_HOME/records.log" > "$DD_HOME/.records.$$" && mv -f "$DD_HOME/.records.$$" "$DD_HOME/records.log"; fi
  return 0
}

# post_swap_report <prev> — the hook-presence check moved after the swap (round finding #4): an
# installation report on the swapped `current`, never a gate. <prev> is the revision the swap replaced:
# a hook absent from it was added by this revision and reads PEND until `link`; any other unlinked hook
# reads MISS (rc 1). Without it the deployed copy, having no .git, could tell neither apart: before
# 2026-12-11 every hook read PEND and the report checked orphans only. Keeps every non-OK line, not the
# last 20 of the whole output, which cut the PEND/MISS detail once the list outgrew it.
post_swap_report() {
  local out rc base="${1:-none}"
  [[ -f "$DD_HOME/current/scripts/verify-hooks.sh" ]] || return 0
  out=$(DHX_GUARDS_HOME="$DD_HOME" DHX_VERIFY_BASE="$base" DHX_VERIFY_GIT="$REPO" \
        timeout 60 bash "$DD_HOME/current/scripts/verify-hooks.sh" 2>&1); rc=$?
  { printf 'sha=%s\nbase=%s\nat=%s\nrc=%s\n' "$(readlink "$DD_HOME/current")" "$base" "$(now)" "$rc"
    printf '%s\n' "$out" | { grep -v '^  OK ' || true; } | tail -n 60 | sed 's/^/| /'; } \
    > "$DD_HOME/.post-swap.$$" && mv -f "$DD_HOME/.post-swap.$$" "$DD_HOME/post-swap"
  log "post-swap verify-hooks rc=$rc base=$base"
}

# worker — drain until nothing is left to do. One at a time (.worker.lock); systemd starts it.
# worker_env — rebuild a session's environment before judging. The worker runs outside every session
# (systemd's bare environment), and on 2026-11-01 four correct probes went red there and nowhere else:
# no native node on PATH, and no settings env (DISABLE_AUTOUPDATER: the status line warned). A session
# has the launching shell's environment with settings.json's `env` block applied over it, so the worker
# imports the same two, in that order: worker-environ (KEY=VALUE lines; install-worker writes the
# installing session's PATH and LANG) and then the settings env, read at each start as a new session
# reads it. Seam: DHX_WORKER_ENVIRON.
worker_env() {
  local f="${DHX_WORKER_ENVIRON:-${XDG_CONFIG_HOME:-$HOME/.config}/dhx-guards/worker-environ}" line k st
  if [[ -f "$f" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      k="${line%%=*}"; [[ "$line" == *=* && "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && export "$k=${line#*=}"
    done < "$f"
  fi
  st=$(readlink -f "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json" 2>/dev/null || true)
  [[ -n "$st" && -f "$st" ]] || return 0
  while IFS= read -r line; do
    k="${line%%=*}"; [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] && export "$k=${line#*=}"
  done < <(jq -r '.env // {} | to_entries[] | select((.value | tostring | test("\n")) | not)
                  | "\(.key)=\(.value | tostring)"' "$st" 2>/dev/null)
  return 0
}
cmd_worker() {
  local loops=0 cand st gen0 cur nt arc
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; *) die "worker: unknown argument $1" ;; esac
    shift
  done
  resolve_repo
  worker_env
  mkdir -p "$DD_HOME/verdicts" "$WSTATE/attempts" || exit 3
  exec 8>>"$DD_HOME/.worker.lock"
  # A second worker WAITS for the first instead of exiting: a record that lands while one is draining
  # is then never lost (it runs after and finds the newest revision, or nothing). Under systemd the
  # unit is single-instance; the remaining window — a start merged into an instance already exiting —
  # is narrowed by the re-check below and bounded by the timer backstop (2 min).
  if ! flock -n 8; then
    echo "$TAG: another worker is running; waiting for it"
    flock -w 10800 8 || { echo "$TAG: gave up waiting for the running worker"; return 0; }
  fi
  local seen=""
  while :; do
  while (( loops++ < 50 )); do
    cand=$(pick_candidate) || cand=""
    seen=$(dd_kv "$DD_HOME/desired" sha 2>/dev/null || true)
    [[ -n "$cand" ]] || { wstate idle; break; }
    git -C "$REPO" cat-file -e "$cand^{commit}" 2>/dev/null || { log "worker: $cand is not a commit in $REPO"; wstate idle; break; }
    cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
    st=$(verdict_get "$cand" status)
    [[ "$(verdict_get "$cand" retry)" == 1 ]] && st=retry
    case "$st" in
      green)
        if [[ "$cand" == "$cur" ]]; then drop "$DD_HOME/nominated"; wstate idle "$cand"; break; fi
        if [[ -f "$DD_HOME/pin" ]]; then wstate pinned "$cand"; break; fi
        if [[ -n "$cur" ]] && ! is_ancestor "$cur" "$cand"; then
          log "worker: $cand is green but does not descend from current $cur; not activated"; wstate idle "$cand"; break
        fi
        wstate activating "$cand"
        activate "$cand" "$(cat "$DD_HOME/generation" 2>/dev/null || echo 0)" || { wstate failed "$cand"; break; }
        [[ "$(readlink "$DD_HOME/current" 2>/dev/null)" == "$cand" ]] || { wstate idle "$cand"; break; }
        continue ;;
      blocked) wstate blocked "$cand"; break ;;
      env)
        nt=$(verdict_get "$cand" next_try_at)
        if [[ "$nt" =~ ^[0-9]+$ ]] && (( $(epoch) < nt )); then wstate backoff "$cand"; break; fi ;;
    esac
    gen0=$(cat "$DD_HOME/generation" 2>/dev/null || echo 0)
    attempt "$cand"; arc=$?
    (( arc == 2 )) && continue   # superseded during the suite-queue wait: pick the newer candidate
    (( arc == 0 )) || { wstate failed "$cand"; break; }
    # Finish useful work (pre-steer correction): a green attempt activates even if main moved meanwhile,
    # provided it descends from current; the next loop then picks the newest record.
    if [[ "$(verdict_get "$cand" status)" == green ]]; then
      cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
      if [[ ! -f "$DD_HOME/pin" ]] && [[ "$cand" != "$cur" ]] && { [[ -z "$cur" ]] || is_ancestor "$cur" "$cand"; }; then
        wstate activating "$cand"
        activate "$cand" "$gen0" || { wstate failed "$cand"; break; }
      fi
      [[ "$(dd_kv "$DD_HOME/nominated" sha 2>/dev/null)" == "$cand" ]] && drop "$DD_HOME/nominated"
    fi
  done
  flock -u 8
  # Lost-wake-up narrowing: a record that landed after the last pick is drained now, not at the timer.
  [[ "$(dd_kv "$DD_HOME/desired" sha 2>/dev/null || true)" != "$seen" ]] && (( loops < 50 )) && flock -n 8 || break
  done
  return 0
}

# nominate <rev> — operator priority request (ruling F3): validate this recorded main revision first.
cmd_nominate() {
  local want="" sha cur
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; -*) die "nominate: unknown option $1" ;; *) want="$1" ;; esac
    shift
  done
  [[ -n "$want" ]] || die "nominate: name the revision (a commit on main)"
  resolve_repo
  sha=$(git -C "$REPO" rev-parse --verify -q "$want^{commit}") || die "nominate: no commit '$want'"
  is_ancestor "$sha" refs/heads/main || die "nominate: $sha is not on main (only recorded revisions are validated)"
  cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
  if [[ -n "$cur" ]] && ! is_ancestor "$cur" "$sha"; then die "nominate: $sha does not descend from current ${cur:0:12}; to go back, use rollback"; fi
  mkdir -p "$DD_HOME/verdicts"
  kv_write "$DD_HOME/nominated" "sha=$sha" "at=$(now)"
  log "nominate sha=$sha"
  echo "$TAG: ${sha:0:12} nominated — the worker validates it next (same full tier and smoke probe; nothing goes live unvalidated)"
  start_worker || true
}

# retry [<rev>] — an operator asks for another complete attempt of a blocked revision (ruling F2).
cmd_retry() {
  local want="" sha
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; --no-start) NO_START=1 ;; -*) die "retry: unknown option $1" ;; *) want="$1" ;; esac
    shift
  done
  [[ -n "$want" ]] || want=refs/heads/main
  resolve_repo
  sha=$(git -C "$REPO" rev-parse --verify -q "$want^{commit}") || die "retry: no commit '$want'"
  [[ -f "$DD_HOME/verdicts/$sha" ]] || die "retry: ${sha:0:12} has no verdict to retry"
  kv_write "$DD_HOME/verdicts/$sha" "status=retry" "attempts=0" "at=$(now)" "retry=1" \
    "kinds=$(verdict_get "$sha" kinds)" "reds=$(verdict_get "$sha" reds)"
  log "retry sha=$sha (operator)"
  echo "$TAG: ${sha:0:12} queued for another complete attempt"
  [[ -n "$NO_START" ]] || start_worker || true
}

# install-worker / uninstall-worker — the systemd --user units (no root). The service runs the
# deployed copy's deployer, so the worker's own code is the validated revision.
cmd_install_worker() {
  while (( $# )); do
    case "$1" in --repo) REPO_OPT="${2:?}"; shift ;; *) die "install-worker: unknown argument $1" ;; esac
    shift
  done
  resolve_repo
  local d="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user" exe="$DD_HOME/current/scripts/deploy-dhx-hooks.sh"
  [[ -f "$exe" ]] || die "install-worker: $exe is not there: $(first_activation)"
  mkdir -p "$d" || die "install-worker: cannot create $d"
  # The installing session's PATH and LANG, for worker_env (the settings env is read live instead).
  local ed="${XDG_CONFIG_HOME:-$HOME/.config}/dhx-guards"
  mkdir -p "$ed" && printf 'PATH=%s\nLANG=%s\n' "$PATH" "${LANG:-C.UTF-8}" > "$ed/worker-environ.tmp" \
    && mv -f "$ed/worker-environ.tmp" "$ed/worker-environ" || die "install-worker: cannot write $ed/worker-environ"
  cat > "$d/$DD_WORKER_UNIT.service.tmp" <<UNIT
[Unit]
Description=dhx hooks validation worker (validated activation: probe tier on recorded main, activate only green)
Documentation=file://$REPO/reports/2026-10-31-validated-activation/README.md

[Service]
Type=oneshot
Environment=DHX_GUARDS_HOME=$DD_HOME
ExecStart=/usr/bin/env bash $exe worker --repo $REPO
Nice=5
TimeoutStartSec=3h
UNIT
  cat > "$d/$DD_WORKER_UNIT.timer.tmp" <<UNIT
[Unit]
Description=dhx hooks validation worker backstop (a record that lands as a run exits is picked up here)

[Timer]
OnBootSec=2min
OnUnitInactiveSec=2min
Unit=$DD_WORKER_UNIT.service

[Install]
WantedBy=timers.target
UNIT
  mv -f "$d/$DD_WORKER_UNIT.service.tmp" "$d/$DD_WORKER_UNIT.service" && mv -f "$d/$DD_WORKER_UNIT.timer.tmp" "$d/$DD_WORKER_UNIT.timer" \
    || die "install-worker: cannot write the units"
  systemctl --user daemon-reload && systemctl --user enable --now "$DD_WORKER_UNIT.timer" >/dev/null 2>&1 \
    || die "install-worker: systemctl --user could not enable $DD_WORKER_UNIT.timer"
  log "install-worker $d"
  echo "$TAG: worker installed: $d/$DD_WORKER_UNIT.{service,timer} (timer enabled)"
}

cmd_uninstall_worker() {
  local d="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
  systemctl --user disable --now "$DD_WORKER_UNIT.timer" >/dev/null 2>&1 || true
  drop "$d/$DD_WORKER_UNIT.service"; drop "$d/$DD_WORKER_UNIT.timer"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  log "uninstall-worker"
  echo "$TAG: worker removed"
}

# deploy [<rev>] — the operator verb. Clears a rollback pin; a revision already validated green is
# activated at once; anything else is recorded (and nominated, if not main's tip) for the worker.
# Nothing unvalidated goes live (ruling F3). `deploy --auto` is the pre-2026-10-31 trigger's spelling
# and means `record`.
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
  if (( auto )); then cmd_record; return $?; fi
  resolve_repo
  [[ -n "$rev" ]] || rev=refs/heads/main
  local sha cur
  sha=$(git -C "$REPO" rev-parse --verify -q "$rev^{commit}") || die "deploy: no commit '$rev' in $REPO"
  mkdir -p "$DD_HOME/verdicts"
  cur=$(readlink "$DD_HOME/current" 2>/dev/null || true)
  if [[ "$sha" == "$cur" ]] && tree_ok "$DD_HOME/current"; then echo "$TAG: ${sha:0:12} is already current"; return 0; fi
  # Going back is rollback's job (it pins, so the worker does not undo it on its next run).
  if [[ -n "$cur" ]] && ! is_ancestor "$cur" "$sha"; then
    die "deploy: ${sha:0:12} does not descend from current ${cur:0:12}; to go back use: bash $SELF rollback ${sha:0:12}"
  fi
  if [[ -f "$DD_HOME/pin" ]]; then drop "$DD_HOME/pin"; log "unpin (deploy)"; echo "$TAG: rollback pin cleared"; fi
  if [[ "$(verdict_get "$sha" status)" == green ]]; then
    activate "$sha" "$(cat "$DD_HOME/generation" 2>/dev/null || echo 0)" \
      || { echo "$TAG: ${sha:0:12} validated but its activation failed — see check" >&2; return 1; }
    if [[ "$(readlink "$DD_HOME/current")" == "$sha" ]]; then echo "$TAG: current -> ${sha:0:12} (validated)"
    else echo "$TAG: ${sha:0:12} validated but not activated — see deploy.log"; fi
    return 0
  fi
  NO_START=1 cmd_record
  NO_START=""
  [[ "$sha" != "$(dd_kv "$DD_HOME/desired" sha)" ]] && kv_write "$DD_HOME/nominated" "sha=$sha" "at=$(now)"
  if ! start_worker; then
    if [[ -z "$cur" ]]; then echo "$TAG: ${sha:0:12} recorded, but no worker is installed and $(first_activation)" >&2
    else echo "$TAG: the worker is not installed: bash $SELF install-worker" >&2; fi
    return 1
  fi
  echo "$TAG: ${sha:0:12} queued for validation (the tier takes ~4-9 min; check shows progress)"
}

# rollback <sha> — swap at once to a revision that has been live before (validated, or delivered before
# validated activation existed), and PIN it. Never waits on a tier, never admits an arbitrary commit.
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
  [[ -n "$want" ]] || die "rollback: name the <sha> to restore (check lists the live revision; activated.log lists earlier ones)"
  resolve_repo
  local sha key prev gen
  if [[ "$want" =~ ^[0-9a-f]{40}$ && -d "$DD_HOME/$want" ]]; then sha="$want"
  else sha=$(git -C "$REPO" rev-parse --verify -q "$want^{commit}") || die "rollback: no commit '$want'"
  fi
  local live_before
  live_before=$(cut -f2 "$DD_HOME/activated.log" 2>/dev/null || true)
  if ! grep -qxF "$sha" <<<"$live_before" \
     && ! grep -qE "(deployed|rollback) sha=$sha( |$)" "$DD_HOME/deploy.log" 2>/dev/null \
     && [[ "$(verdict_get "$sha" status)" != green ]]; then
    die "rollback: ${sha:0:12} has never been live and is not validated; only those are rollback targets"
  fi
  if ! tree_ok "$DD_HOME/$sha"; then
    key=$(dd_content_key "$REPO" "$sha")
    replace_tree "$sha" "$key" || return 1
    mkdir -p "$DD_HOME/probe-logs"
    probe_tree "$DD_HOME/$sha" "$DD_HOME/probe-logs/$sha.log" \
      || { make_writable_and_remove "$DD_HOME/$sha"; echo "$TAG: rollback target $sha failed its smoke probe; current unchanged" >&2; return 1; }
  fi
  take_lock 60
  prev=$(readlink "$DD_HOME/current" 2>/dev/null || echo none)
  swap_current "$sha" || { flock -u 9; return 1; }
  gen=$(cat "$DD_HOME/generation" 2>/dev/null || echo 0); echo $(( gen + 1 )) > "$DD_HOME/generation"
  printf 'sha=%s\nat=%s\nfrom=%s\n' "$sha" "$(now)" "$prev" > "$DD_HOME/.pin.$$" && mv -f "$DD_HOME/.pin.$$" "$DD_HOME/pin"
  printf '%s\t%s\trollback\n' "$(epoch)" "$sha" >> "$DD_HOME/activated.log"
  flock -u 9
  log "rollback sha=$sha prev=$prev (pinned)"
  echo "$TAG: current -> $sha (was $prev). PINNED: the worker validates but activates nothing until you run: bash $SELF deploy"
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
  local faults=0 out=() cur="$DD_HOME/current" cur_sha="" main_sha have mode
  say()   { out+=("$1"); }
  fault() { out+=("FAULT $1"); faults=$((faults + 1)); }
  if dd_active; then mode="delivered (cut over $(date -u -r "$DD_HOME/cutover.tsv" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null))"
  else mode="staged (links still resolve into $REPO; run cutover to deliver)"; fi
  say "mode      $mode"
  main_sha=$(git -C "$REPO" rev-parse refs/heads/main)
  if [[ ! -e "$cur" ]]; then
    fault "current   missing ($cur) — $(first_activation)"
  else
    cur_sha=$(readlink "$cur")
    say "validated ${cur_sha:0:12}  live since $(dd_stamp "$cur" deployed_at)  (verdict: $(verdict_get "$cur_sha" status | sed 's/^$/none — activated before validated activation/')$( [[ "$(verdict_get "$cur_sha" via)" == carried ]] && echo ", carried from tier run of $(verdict_get "$cur_sha" base | cut -c1-12): only jail-absent paths changed"))"
    tree_ok "$cur" && say "tree      intact ($(wc -l < "$cur/.dhx-deploy.sha256") files)" \
                   || fault "tree      $cur fails its checksums (edited in place?) — rollback to it re-extracts: bash $SELF rollback $cur_sha"
  fi
  # Recorded vs validated (validated activation, ruling F7): what main is, what the worker is doing.
  local want rec_at pend age st ws_phase ws_upd ws_cand ws_prog pstate
  want=$(dd_kv "$DD_HOME/desired" sha 2>/dev/null || true)
  if [[ -z "$want" ]]; then
    say "recorded  none yet (the trigger records main on its next move; or: bash $SELF deploy)"
  else
    rec_at=$(dd_kv "$DD_HOME/desired" recorded_at); pend=$(dd_kv "$DD_HOME/desired" pending_since)
    st=$(verdict_get "$want" status)
    if [[ "$want" == "${cur_sha:-}" ]]; then say "recorded  ${want:0:12}  = validated"
    else
      age=""; [[ "$pend" =~ ^[0-9]+$ ]] && age=" — oldest unactivated change waiting $(( ($(date +%s) - pend) / 60 )) min"
      say "recorded  ${want:0:12}  verdict ${st:-pending}$( [[ -n "$(verdict_get "$want" kinds)" && "$st" != green ]] && echo " ($(verdict_get "$want" kinds))")${age}"
      [[ "$st" == blocked ]] && say "            reds: $(verdict_get "$want" reds)  — logs: $WSTATE/attempts/$(verdict_get "$want" last_attempt)/  — after a fix commit the worker re-validates; or retry: bash $SELF retry ${want:0:12}"
    fi
    [[ "$want" == "$main_sha" ]] || say "main      ${main_sha:0:12}  not yet recorded (the trigger records it; or: bash $SELF deploy)"
  fi
  [[ -f "$DD_HOME/nominated" ]] && say "nominated $(dd_kv "$DD_HOME/nominated" sha | cut -c1-12) at $(dd_kv "$DD_HOME/nominated" at)"
  ws_phase=$(dd_kv "$DD_HOME/worker.state" phase 2>/dev/null || true)
  if [[ -n "$ws_phase" ]]; then
    ws_upd=$(dd_kv "$DD_HOME/worker.state" updated_at); ws_cand=$(dd_kv "$DD_HOME/worker.state" candidate); ws_prog=$(dd_kv "$DD_HOME/worker.state" progress)
    say "worker    $ws_phase${ws_cand:+ ${ws_cand:0:12}}$( [[ "$ws_phase" == running ]] && echo " ($ws_prog probes done)"; [[ "$ws_phase" == queued ]] && echo " (waiting for the box-wide suite queue)") — updated $(( $(date +%s) - ${ws_upd:-0} )) s ago"
  fi
  if [[ "${DHX_WORKER_NO_SYSTEMD:-0}" == 1 ]]; then say "unit      not checked (DHX_WORKER_NO_SYSTEMD=1: the worker is started directly)"
  elif systemctl --user is-enabled "$DD_WORKER_UNIT.timer" >/dev/null 2>&1; then
    say "unit      $DD_WORKER_UNIT.timer enabled"
    # Without it the worker judges in systemd's bare environment and blocks correct commits (2026-11-01).
    [[ -f "${DHX_WORKER_ENVIRON:-${XDG_CONFIG_HOME:-$HOME/.config}/dhx-guards/worker-environ}" ]] \
      || fault "environ   the worker has no session PATH (worker-environ missing); run: bash $SELF install-worker"
  elif dd_active; then fault "unit      $DD_WORKER_UNIT.timer not enabled — recorded revisions are never validated; run: bash $SELF install-worker"; fi
  pstate=$(dd_pending_state)
  case "$pstate" in
    ok) ;;
    PINNED) fault "pin       a rollback PINNED current at $(dd_kv "$DD_HOME/pin" at); resume: bash $SELF deploy" ;;
    RED) fault "verdict   the newest recorded revision is blocked (above); current stays on the last validated revision" ;;
    STALLED) fault "worker    STALLED: a revision is pending and nothing moved for $(( DD_STALL_S / 60 ))+ min; see: journalctl --user -u $DD_WORKER_UNIT -n 50" ;;
    BEHIND) fault "behind    the oldest unactivated change is over $(( DD_BEHIND_S / 60 )) min old" ;;
    FAILED) : ;;
  esac
  [[ -f "$DD_HOME/pin" && "$pstate" != PINNED ]] && say "pin       current pinned by a rollback at $(dd_kv "$DD_HOME/pin" at) (nothing newer is waiting)"
  if [[ -f "$DD_HOME/post-swap" ]]; then
    # Counts from the report's own lines (post_swap_report keeps every non-OK one). A snapshot: a link
    # made or removed since reads here only after the next swap, or rerun verify-hooks by hand.
    local ps_rc ps_pend ps_miss ps_orph
    ps_rc=$(dd_kv "$DD_HOME/post-swap" rc)
    ps_pend=$(grep -c '^|   PEND ' "$DD_HOME/post-swap"); ps_miss=$(grep -c '^|   MISS ' "$DD_HOME/post-swap")
    ps_orph=$(grep -c '^|   ORPHAN ' "$DD_HOME/post-swap")
    if [[ "$ps_rc" == 0 ]]; then
      if (( ps_pend > 0 )); then say "install   verify-hooks green after the last swap; $ps_pend hook(s) it added await: bash $SELF link <path>"
      else say "install   verify-hooks green after the last swap"; fi
    else say "install   verify-hooks rc $ps_rc after the last swap ($(dd_kv "$DD_HOME/post-swap" at)): $ps_miss missing, $ps_orph orphan link(s) — lines in $DD_HOME/post-swap; MISS: bash $SELF link <path>, ORPHAN: bash $SELF unlink <path>; recheck now: bash $DD_HOME/current/scripts/verify-hooks.sh"; fi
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
  take_lock 60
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
  (( ${#rows[@]} )) || die "cutover: no link resolves into $REPO — nothing to cut over (a fresh host links every hook first: bash $REPO/scripts/first-activation.sh stage)"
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
  take_lock 60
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
    [[ -f "$target" ]] || die "link: $rel is not in the live tree — commit it to main and wait for the worker to validate and activate it (check shows progress), then re-run"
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
  take_lock 60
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
  [[ -x "$want" ]] || die "install-trigger: $want is not there: $(first_activation)"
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
  record)            cmd_record "$@" ;;
  worker)            cmd_worker "$@" ;;
  nominate)          cmd_nominate "$@" ;;
  retry)             cmd_retry "$@" ;;
  install-worker)    cmd_install_worker "$@" ;;
  uninstall-worker)  cmd_uninstall_worker "$@" ;;
  _probe-one)        probe_one "$@" ;;
  ''|-h|--help|help) sed -n '2,/^# EXIT CODES/p' "$SELF" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  *)                 die "unknown subcommand '$sub' (record, worker, deploy, nominate, retry, check, rollback, cutover, uncutover, install-trigger, uninstall-trigger, install-worker, uninstall-worker, link, unlink, probe)" ;;
esac
