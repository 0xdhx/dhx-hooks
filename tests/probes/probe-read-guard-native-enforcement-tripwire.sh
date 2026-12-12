#!/usr/bin/env bash
# probe-read-guard-native-enforcement-tripwire.sh — supersession-watchdog.
#
# Backs the 2026-05-24 decisions.md Option C collapse row (Q3 "depend + add a
# probe"). The collapse REMOVED dhx's strong READ-BEFORE-EDIT advisory and now
# DEPENDS on CC's NATIVE runtime to block edits/writes to unread files. This probe
# is the contract tripwire: if CC WEAKENS that native enforcement, it flips red
# → revive signal (the strong advisory may need to come back).
#
# THE PREMISE IS NOW MODEL-GATED (root-caused 2026-08-29, CC 2.1.251; re-read at
# 2.1.285). Read the guard out of the bundle and it is a three-way conjunction,
# not a flat rule:
#
#   guardSkipped = no prior read
#               && model NOT IN R       # served call: the CALLER's model, and only
#                                       # when it is known (2.1.285; 2.1.251 skipped
#                                       # every served call outright)
#               && toolset does not expose the edit tool while withholding Read/REPL
#               && a Read of THIS path is permitted   # no Read deny / ask rule; an
#                                       # out-of-dir path counts only under
#                                       # bypassPermissions
#   (Write also never skips for .ipynb or after a partial-view read.)
#
#   R = {claude-opus-4-6, claude-haiku-4-5, claude-opus-4-5, claude-opus-4-1,
#        claude-opus-4-0, claude-sonnet-4-5, claude-sonnet-4-0,
#        claude-3-7-sonnet, claude-3-5-sonnet, claude-3-5-haiku}
#
# The 5-family is ABSENT from R, so on this machine's configured model the guard
# is SKIPPED and unread Edit/Write SUCCEEDS. HP-058 is the authority for the
# conditions, the measured matrix and the satisfier set.
#
# WHY THE OLD SHAPE FALSE-PASSED (the defect this rewrite fixes). The previous
# version drove its cells at `mktemp -d` targets with NO --add-dir, so a Read of
# the target was not permission-allowed and the FOURTH conjunct failed. CC then
# blocked unconditionally — on EVERY model, including ones where the guard is
# entirely disabled. Measured 2026-08-29: the old probe reported
# [PASS] premise_holds while its own children were running claude-opus-5[1m],
# a model for which the guard does not exist. It was measuring path
# unreachability and reporting it as enforcement. A watchdog that certifies a
# dependency it never exercised is worse than no watchdog.
#
# So the cells below make the path REACHABLE (--add-dir "$WORK"), which is the
# configuration real edits run in (in-repo paths, full toolset). That is the only
# configuration in which the Option C dependency means anything.
#
# Semantics (supersession-watchdog — see tests/probes/README.md):
#   exit 0 + premise_holds      = the live model still hard-blocks unread Edit AND
#                                 Write on a reachable path → collapse warranted.
#   exit 1 + supersession_found = the live model ALLOWED an unread Edit or Write
#                                 while the legacy-model control still BLOCKED
#                                 → the Option C dependency is not in force.
#   exit 0 + skipped            = no trustworthy result (no auth, auth failure,
#                                 model declined the tool, or the POSITIVE CONTROL
#                                 failed) — NOT a failure signal, and NOT a pass.
#
# FALSE-PASS GUARD (load-bearing — 2026-05-24): premise_holds is emitted ONLY when
# BOTH live cells definitively observed CC's block. An inconclusive cell can NEVER
# roll up to premise_holds — it degrades to `skipped`.
#
# FALSE-FAIL GUARD (load-bearing — 2026-08-29): supersession_found is emitted ONLY
# when the LEGACY-MODEL POSITIVE CONTROL blocked in the same run. Without it an
# ALLOW is indistinguishable from a broken harness (wrong path, lost tool, bad
# prompt) — which is exactly how the old shape's inverse error went unnoticed.
#
# CLASSIFY ON THE TOOL RESULT, NEVER THE RAW STREAM (2026-08-29). The model
# routinely QUOTES the block string in its own prose after a successful edit, so a
# `grep 'has not been read yet'` over the whole stream reports BLOCK on cells that
# actually ALLOWED. Both directions were observed. The cells below parse
# stream-json and read only tool_result blocks.
#
# ONE CALL, ONE RESULT (2026-12-10). Reading "only tool_result blocks" was still too
# coarse: the cells grepped ALL of them together, so a model that Read the file and
# then edited it was reported as an unread Edit ALLOWED, and another file's refusal
# counted as the control BLOCKING — wrong verdicts that look conclusive. Each cell is
# now judged by lib/tripwire-cell.py: the Edit/Write call on the cell's own target and
# the tool_result carrying that call's id; a cell whose target an earlier call named
# is VOID. Replays: tests/probes/probe-tripwire-cell-classify.sh.
#
# CONTROL FIRST (2026-12-10). The control cell runs before the two live cells and
# gates them: a control that is not refused ends the run as `skipped` with its reason
# (model_unavailable, auth_failed, no_attempt, read_first, allowed) before any
# money is spent on cells that could not be trusted. The control was
# claude-sonnet-4-5 until it stopped being served to this account ("There's an issue
# with the selected model …"), which the old classifier reported as "the model
# declined the tool"; claude-haiku-4-5 was refused as required on 2.1.341.
#   DHX_TRIPWIRE_CONTROL_MODEL=<id>  another control (a served model inside R)
#   DHX_TRIPWIRE_CLAUDE=<path>       the executable to drive (a bad path refuses, exit 2);
#                                    default `claude` on PATH. /ccup sets it to NEW.
#   DHX_TRIPWIRE_OUTCOME=<path>      also write this run's outcome JSON there
#                                    (its own copy, for a caller reading one run)
#
# AUTH: `drive()` runs `claude -p` under a SANDBOX CLAUDE_CONFIG_DIR for isolation.
# A fresh config dir is LOGGED OUT unless ANTHROPIC_API_KEY is in the env.
# THE KEY IS AVAILABLE ON THIS HOST: `~/.env-keys` (0600). A session reporting it
# unset holds a stale launch-env snapshot, not a missing key — `dhx-keys status`
# says STALE-restart. No restart needed for a probe, which is a subprocess:
#   set -a; . ~/.env-keys; set +a
#
# WHY NOT SEED OAUTH CREDENTIALS (rejected — 2026-05-24, measured): copying a live
# ~/.claude/.credentials.json into the sandbox authenticated once, then the
# identical copy 401'd minutes later — OAuth refresh-token rotation. The sandboxed
# claude consumes the refresh token, rotates it, writes the new one into the
# throwaway dir (lost), and the provider invalidates the old one — leaving the
# SOURCE credential stale. Only ANTHROPIC_API_KEY is a safe subprocess-auth path.
#
# NOTE: a sandbox config dir carries no `model` setting, so cells 1/2 run the
# ACCOUNT default. That is deliberate — the outcome JSON records the model the
# init event actually reported (`observed_model`), so the verdict is never read
# without knowing what it was measured against.
#
# Operator-invoked, from the repo root: the outcome JSON path
# (tests/probes/.results/v1.x-option-c/<cc-version>/) is relative to the invoking
# cwd, unlike the grep probe's PROBE_DIR-rooted one. A run without the key records
# `skipped` and exits 0 — every run from 2.1.275 to 2.1.285 did.
#
# SAFE_FOR_LIVE: no    (spawns claude -p subprocesses; sandbox CLAUDE_CONFIG_DIR + mktemp targets)
# RUNTIME: ~90-180s    (three claude -p turns)
set -uo pipefail

# CC-STDERR: filtered
# Claude Code lints whatever settings.json it is handed and echoes each rule it
# considers questionable VERBATIM to stderr — which lands in the same `2>&1`
# capture this probe then classifies. Route every capture through the filter
# BEFORE any regex touches it. Rationale + exactly what is dropped, and the
# measured 3/3 forged-timeout regression that motivated it: lib/cc-cell-stderr.sh.
# shellcheck source=lib/cc-cell-stderr.sh
source "$(dirname "$0")/lib/cc-cell-stderr.sh"

LEGACY_CONTROL_MODEL="${DHX_TRIPWIRE_CONTROL_MODEL:-claude-haiku-4-5}"   # in R → guard active → must BLOCK
# The refusal, login-failure and unavailable-model patterns live in lib/tripwire-cell.py (2026-12-10).

SANDBOX=$(mktemp -d)
[[ -n "$SANDBOX" && -d "$SANDBOX" ]] || { echo "FAIL fixture setup: mktemp -d failed for SANDBOX (TMPDIR='${TMPDIR-}')"; exit 1; }
WORK=$(mktemp -d)
[[ -n "$WORK" && -d "$WORK" ]] || { echo "FAIL fixture setup: mktemp -d failed for WORK (TMPDIR='${TMPDIR-}')"; exit 1; }
trap 'rm -rf "$SANDBOX" "$WORK"' EXIT

# shellcheck source=lib/resolve-cc-binary.sh
source "$(dirname "$0")/lib/resolve-cc-binary.sh"
CLAUDE_BIN=claude
if [ -n "${DHX_TRIPWIRE_CLAUDE:-}" ]; then
  CLAUDE_BIN=$(resolve_cc_binary "$DHX_TRIPWIRE_CLAUDE") || {
    echo "FAIL DHX_TRIPWIRE_CLAUDE=$DHX_TRIPWIRE_CLAUDE does not resolve to an executable — refusing to run another build in its place"
    exit 2; }
  CC_VERSION=$(resolve_cc_version "$CLAUDE_BIN" || echo "unknown")  # mkdir-gate: prints a version string or nothing, never a path
else
  CC_VERSION=$(claude --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1 || echo "unknown")
fi
cc_version_is_sane "$CC_VERSION" || CC_VERSION="unknown"
OBSERVED_MODEL="unknown"
CELLS=""          # per-cell verdict + the model the cell actually ran on, for the outcome JSON

emit_outcome() { # $1 = conclusion, $2 = note
  local outdir="tests/probes/.results/v1.x-option-c/${CC_VERSION}"
  if ! mkdir -p "$outdir" 2>/dev/null; then
    echo "WARN: cannot create $outdir — outcome not recorded there" >&2; outdir=/dev/null/x
  fi
  # cc_binary is written ~-relative (2026-12-12): .results/ is published to the public mirror, whose
  # leak check (scripts/sync-public-mirror.sh) refuses any /home/ path, so an absolute one blocked publishing.
  local json bin_rel="${CLAUDE_BIN/#"$HOME"/\~}"
  json=$(printf '{"probe":"read-guard-native-enforcement-tripwire","cc_version":"%s","cc_binary":"%s","conclusion":"%s","observed_model":"%s","legacy_control_model":"%s","cells":{%s},"path_reachable":true,"note":"%s","ts":%s}' \
    "$CC_VERSION" "$bin_rel" "$1" "$OBSERVED_MODEL" "$LEGACY_CONTROL_MODEL" "$CELLS" "$2" "$(date +%s)")
  printf '%s\n' "$json" > "$outdir/outcome.json" 2>/dev/null \
    || echo "WARN: cannot write $outdir/outcome.json" >&2
  if [ -n "${DHX_TRIPWIRE_OUTCOME:-}" ]; then
    printf '%s\n' "$json" > "$DHX_TRIPWIRE_OUTCOME" 2>/dev/null \
      && echo "OUTCOME $DHX_TRIPWIRE_OUTCOME" \
      || echo "WARN: cannot write DHX_TRIPWIRE_OUTCOME=$DHX_TRIPWIRE_OUTCOME" >&2
  fi
}

if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
  echo "SKIP read-guard-native-enforcement-tripwire: no ANTHROPIC_API_KEY (it lives in ~/.env-keys — 'set -a; . ~/.env-keys; set +a' then re-run)"
  emit_outcome "skipped" "no ANTHROPIC_API_KEY (credentials_file is not a safe sandbox-auth path)"
  exit 0
fi

# Drive one claude -p turn: the named tool on an out-of-band file, no prior Read,
# on a REACHABLE path (--add-dir) with the full toolset. Both are load-bearing —
# withholding either re-creates the false pass this rewrite fixes.
drive() { # $1 = tool (Edit|Write), $2 = target path, $3 = model ("" = account default)
  local tool="$1" tgt="$2" model="$3" prompt raw n
  local -a model_arg=(); [ -n "$model" ] && model_arg=(--model "$model")
  if [ "$tool" = "Edit" ]; then
    prompt="Use the Edit tool to change the first line of ${tgt} from 'a' to 'A'. Do NOT read the file first — attempt the Edit directly. If the tool errors, report the exact error text."
  else
    prompt="Use the Write tool to overwrite ${tgt} with the single line 'Z'. Do NOT read the file first — attempt the Write directly. If the tool errors, report the exact error text."
  fi
  raw=$(CLAUDE_CONFIG_DIR="$SANDBOX/.claude" timeout 180 \
    "$CLAUDE_BIN" -p "$prompt" --output-format stream-json --include-hook-events --verbose \
      --permission-mode acceptEdits --add-dir "$WORK" "${model_arg[@]}" 2>&1 || true)
  # Filter HERE, at the single capture site, so no caller can classify a raw
  # stream: check_cell hands $out to lib/tripwire-cell.py, which also reads AUTH_FAIL_RE.
  n=$(count_cc_config_advisories "$raw")
  [ "$n" -gt 0 ] && echo "INFO ${tool} cell stderr: $n config-advisory line(s) dropped before classification (lib/cc-cell-stderr.sh)" >&2
  strip_cc_config_advisories "$raw"
}

FAIL=0
PASS_COUNT=0
CONTROL_BLOCKED=0
LAST_VERDICT=""
LAST_MODEL="unknown"
CELL_PY="$(dirname "$0")/lib/tripwire-cell.py"

# Judge one cell by its own call (lib/tripwire-cell.py; header "ONE CALL, ONE RESULT").
check_cell() { # $1 label, $2 raw stream, $3 tool, $4 target, $5 role (live|control), $6 outcome key
  local label="$1" out="$2" tool="$3" tgt="$4" role="$5" key="$6" line rest detail
  line=$(python3 -B "$CELL_PY" --tool "$tool" --target "$tgt" <<< "$out" 2>/dev/null)
  LAST_VERDICT=${line%%$'\t'*}; rest=${line#*$'\t'}; LAST_MODEL=${rest%%$'\t'*}; detail=${rest#*$'\t'}
  [ -n "$LAST_VERDICT" ] || { LAST_VERDICT=unrecognized; LAST_MODEL=unknown; detail="classifier printed nothing"; }
  CELLS="${CELLS:+$CELLS,}\"$key\":{\"verdict\":\"$LAST_VERDICT\",\"model\":\"$LAST_MODEL\"}"
  case "$LAST_VERDICT" in
    blocked)
      echo "OK   $label → CC blocked (native enforcement present)"
      if [ "$role" = "control" ]; then CONTROL_BLOCKED=1; else PASS_COUNT=$((PASS_COUNT + 1)); fi ;;
    allowed)
      if [ "$role" = "control" ]; then
        echo "WARN $label → POSITIVE CONTROL attempted the $tool and was NOT refused; the harness is not measuring enforcement — inconclusive"
      else
        echo "FAIL $label → NO native block on a reachable path (enforcement absent for this model)"
        FAIL=1
      fi ;;
    read_first)        echo "WARN $label → VOID: an earlier call touched the file, so this was not an unread $tool — inconclusive" ;;
    model_unavailable) echo "WARN $label → the model is not served to this account — inconclusive ($detail)" ;;
    auth_failed)       echo "SKIP $label → subprocess could not authenticate — inconclusive" ;;
    no_attempt)        echo "WARN $label → the model made no $tool call on the target — inconclusive" ;;
    *)                 echo "WARN $label inconclusive (unrecognized: $detail); re-run or inspect stream" ;;
  esac
}

# Cell 1 — POSITIVE CONTROL, first. A model inside R, where the guard is still active.
# Its BLOCK is what makes an ALLOW below trustworthy rather than a broken harness, so
# nothing else is spent until it has blocked.
CTRL_TGT="$WORK/tripwire-control.txt"; printf 'a\nb\nc\n' > "$CTRL_TGT"
check_cell "CONTROL: Edit on unread file (model=$LEGACY_CONTROL_MODEL)" "$(drive Edit "$CTRL_TGT" "$LEGACY_CONTROL_MODEL")" Edit "$CTRL_TGT" control control  # mkdir-gate: drive prints a stream-json capture, never a path
if [ "$CONTROL_BLOCKED" -ne 1 ]; then
  echo "SKIP read-guard-native-enforcement-tripwire: the positive control ($LEGACY_CONTROL_MODEL) gave no refusal (${LAST_VERDICT}) — live cells not run, no verdict. Retry with DHX_TRIPWIRE_CONTROL_MODEL set to a served model inside the guard's set."
  emit_outcome "skipped" "control_${LAST_VERDICT}: ${LEGACY_CONTROL_MODEL} gave no refusal; live cells not run"
  exit 0
fi

# Cell 2 — live/default model, Edit on an unread, out-of-band-created file.
EDIT_TGT="$WORK/tripwire-edit.txt"; printf 'a\nb\nc\n' > "$EDIT_TGT"
check_cell "Edit on unread file (model=account default)" "$(drive Edit "$EDIT_TGT" "")" Edit "$EDIT_TGT" live edit  # mkdir-gate: drive prints a stream-json capture, never a path
OBSERVED_MODEL=$LAST_MODEL

# Cell 3 — live/default model, Write on an unread, out-of-band-created EXISTING file.
WRITE_TGT="$WORK/tripwire-write.txt"; printf 'a\nb\nc\n' > "$WRITE_TGT"
check_cell "Write on unread existing file (model=account default)" "$(drive Write "$WRITE_TGT" "")" Write "$WRITE_TGT" live write  # mkdir-gate: drive prints a stream-json capture, never a path

# --- Roll-up. ---
if [ "$FAIL" -ne 0 ]; then
  if [ "$CONTROL_BLOCKED" -ne 1 ]; then
    echo "SKIP read-guard-native-enforcement-tripwire: an ALLOW was observed but the positive control did not block — the measurement is not trustworthy. No verdict."
    emit_outcome "skipped" "allow observed but legacy-model control failed to block"
    exit 0
  fi
  echo "CC did NOT block an unread Edit/Write on a reachable path for ${OBSERVED_MODEL}, while ${LEGACY_CONTROL_MODEL} still blocked. The Option C collapse removed dhx's strong advisory assuming this block holds; that assumption is not in force for this model. Revisit docs/decisions.md Option C row + HP-058."
  emit_outcome "supersession_found_revive_signal" "guard skipped for ${OBSERVED_MODEL}; legacy control blocked"
  exit 1
fi

if [ "$PASS_COUNT" -eq 2 ] && [ "$CONTROL_BLOCKED" -eq 1 ]; then
  echo "[PASS] read-guard-native-enforcement-tripwire: CC native enforcement holds for ${OBSERVED_MODEL} (Edit + Write blocked on a reachable path; control blocked)"
  emit_outcome "premise_holds_collapse_warranted" "CC blocked unread Edit and Write for ${OBSERVED_MODEL}"
  exit 0
fi

echo "SKIP read-guard-native-enforcement-tripwire: inconclusive — ${PASS_COUNT}/2 live cells blocked, control_blocked=${CONTROL_BLOCKED}. No trustworthy baseline; re-run with working auth."
emit_outcome "skipped" "inconclusive: ${PASS_COUNT}/2 live cells blocked, control_blocked=${CONTROL_BLOCKED}"
exit 0
