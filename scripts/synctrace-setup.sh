#!/usr/bin/env bash
#
# synctrace-setup.sh — install + verify a persistent bpftrace trap that names the
# launcher of every `/usr/bin/sync` exec.
#
# WHY THIS EXISTS
#   2026-05-25 WSL/tmux near-lockup. ~22 `sync(1)` calls were wedged in
#   uninterruptible D-state for 9+ days, pinning load average ~20 (load counts
#   D-state) and leaving almost no fsync latency margin — the substrate that let
#   a heavy JSONL search + the statusline ccburn spawns tip into a resource storm.
#   The launcher of each `sync` orphans to init (ppid=1) before the wedged process
#   can be inspected, so only an exec-time tracer can name it.
#
# WHY NOT auditd
#   This WSL2 kernel has CONFIG_AUDIT(SYSCALL)=y, but the daemon fails with EPERM
#   on the audit-control interface even as root ("Error setting audit daemon pid
#   (Operation not permitted)"). The distro, systemd included, runs in a
#   non-initial PID namespace, and audit_netlink_ok() (kernel/audit.c) returns
#   -EPERM for audit control outside init_pid_ns before any capability check —
#   unfixable from inside the distro. bpftrace uses the execve tracepoint
#   instead (BTF present) — no audit subsystem, no permission wall.
#
# PERSISTENCE
#   Installed as a systemd unit. systemd is PID 1 here, so `systemctl enable`
#   survives `wsl --shutdown` and the trap re-arms from boot. The sync calls recur
#   sporadically across days, so a boot-persistent trap catches the next one.
#
# DURABLE SINK
#   The journal is not a record: it rotated the first named launcher (2026-09-29
#   snapd) out within days. bpftrace's output is piped through
#   scripts/synctrace-sink.sh (installed as /usr/local/bin/synctrace-sink), which
#   echoes every line on to the journal AND appends SYNC-EXEC lines to
#   ~<user>/.local/state/wsl-stack/synctrace.log, size-rotated (32 MiB × 4: one
#   test loop logged ~80k lines in a day), plus a never-rotated first-sighting
#   index per launcher in synctrace.launchers. The sink runs as the invoking user
#   (`runuser`), so the files stay user-owned. Override with SYNCTRACE_USER /
#   SYNCTRACE_LOG. Read: `cat ~/.local/state/wsl-stack/synctrace.launchers`, then
#   `grep … ~/.local/state/wsl-stack/synctrace.log*`.
#
# PIDS ARE NOT THE DISTRO'S
#   bpftrace's pid / ppid are root-PID-namespace numbers; the distro (systemd
#   included) lives in a nested one (see WHY NOT auditd). They do not match `ps`,
#   `$!` or /proc inside WSL — identify a launcher by time, comm and cadence.
#
# See reports/done/2026-05-25-ccburn-storm-statusline-spawn-hardening.md.
#
# USAGE
#   sudo bash scripts/synctrace-setup.sh             # install (idempotent) + verify
#   sudo bash scripts/synctrace-setup.sh --verify    # verify only, no changes
#   sudo bash scripts/synctrace-setup.sh --trigger   # install + verify + fire a test sync
#
# Idempotent: safe to re-run. Requires sudo (writes /usr/local/bin + /etc/systemd).

set -uo pipefail

BPFTRACE="$(command -v bpftrace 2>/dev/null || echo /usr/bin/bpftrace)"
PROBE=/usr/local/bin/synctrace.bt
UNIT=/etc/systemd/system/synctrace.service
SERVICE=synctrace.service
SINK=/usr/local/bin/synctrace-sink
SINK_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/synctrace-sink.sh"
RUNUSER="$(command -v runuser 2>/dev/null || echo /usr/sbin/runuser)"

# Whose state dir holds the durable log: SYNCTRACE_USER, else the sudo caller,
# else (unprivileged --verify) the current user. Root itself is refused for install.
TUSER="${SYNCTRACE_USER:-}"
if [ -z "$TUSER" ]; then
  if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != root ]; then TUSER="$SUDO_USER"
  elif [ "$(id -u)" -ne 0 ]; then TUSER="$(id -un)"
  fi
fi
THOME=""; [ -n "$TUSER" ] && THOME="$(getent passwd "$TUSER" | cut -d: -f6)"
LOG="${SYNCTRACE_LOG:-${THOME:+$THOME/.local/state/wsl-stack/synctrace.log}}"
LAUNCHERS="${LOG%.log}.launchers"

MODE=install
case "${1:-}" in
  --verify)  MODE=verify ;;
  --trigger) MODE=trigger ;;
  "")        MODE=install ;;
  *) echo "unknown arg: ${1} (use --verify or --trigger)" >&2; exit 2 ;;
esac

say()  { printf '\n=== %s ===\n' "$*"; }
need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "This needs root. Re-run: sudo bash $0 ${1:-}" >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
install_trap() {
  need_root "$MODE"

  if [ -z "$TUSER" ] || [ -z "$LOG" ]; then
    echo "No target user for the durable log. Run via sudo from your own shell, or set SYNCTRACE_USER." >&2
    exit 1
  fi
  # The path lands verbatim in ExecStart: no whitespace, quotes, \$ (env expansion)
  # or % (systemd specifiers).
  case "$LOG" in
    *[[:space:]\'\"\$%\\]*) echo "Unsafe log path for a unit file: $LOG" >&2; exit 1 ;;
  esac
  [ -f "$SINK_SRC" ] || { echo "Sink source missing: $SINK_SRC (run from the hooks repo)" >&2; exit 1; }

  say "installing durable sink → $SINK (log: $LOG, owner: $TUSER)"
  install -m 0755 "$SINK_SRC" "$SINK"
  "$RUNUSER" -u "$TUSER" -- mkdir -p "${LOG%/*}"

  say "writing bpftrace probe → $PROBE"
  # Quoted heredoc — nothing expands. Matches the two common absolute paths the
  # shell/libc resolve `sync` to. Captures the launcher (real_parent) and its
  # parent (grandparent) at exec time.
  cat > "$PROBE" <<'BT'
#!/usr/bin/env bpftrace
/*
 * synctrace.bt — name the launcher of every /usr/bin/sync exec.
 * Forensic for the 2026-05-25 D-state sync-wedge incident. execve tracepoint
 * (no audit subsystem). Captures the parent at exec time because the launcher
 * orphans to init before the wedged sync can be inspected.
 */
tracepoint:syscalls:sys_enter_execve,
tracepoint:syscalls:sys_enter_execveat
/ str(args->filename) == "/usr/bin/sync" || str(args->filename) == "/bin/sync" /
{
  printf("%s SYNC-EXEC file=%s pid=%d ppid=%d pcomm=%s gpcomm=%s\n",
         strftime("%Y-%m-%dT%H:%M:%S", nsecs),
         str(args->filename),
         pid,
         curtask->real_parent->pid,
         curtask->real_parent->comm,
         curtask->real_parent->real_parent->comm);
}
BT
  chmod 0644 "$PROBE"

  say "writing systemd unit → $UNIT"
  # Explicit, variable-free ExecStart (the empty-${BPFTRACE} footgun): every path
  # is expanded here, at install time. bpftrace is the executable; the .bt is just
  # an argument, so it needn't be +x. `-B none` flushes each event into the pipe;
  # pipefail makes a bpftrace failure the unit's failure, so Restart= still fires.
  # Whether bpftrace exits on EPIPE if the sink dies is unmeasured — verify's
  # "sink process" check is what catches a dead sink.
  # TemporaryFileSystem masks /lib/modules/<uname -r> (%v) with an empty tmpfs in the
  # unit's own mount namespace. The 6.18 WSL kernel ships a `build` symlink to a
  # uapi-only header tree (no include/linux/kconfig.h); bpftrace 0.20 takes headers
  # over BTF whenever build/ or source/ exists, so every start died "kconfig.h not
  # found" — 35,680 restarts, dark from the 2026-10-12 boot until re-install. With
  # neither present it uses BTF, which this kernel ships. %v keeps it kernel-agnostic.
  cat > "$UNIT" <<UNIT
[Unit]
Description=Trace launcher of /usr/bin/sync (forensic: 2026-05-25 D-state sync wedge)
After=multi-user.target

[Service]
Type=simple
ExecStart=/bin/bash -c 'set -o pipefail; ${BPFTRACE} -B none ${PROBE} | ${RUNUSER} -u ${TUSER} -- ${SINK} ${LOG}'
TemporaryFileSystem=/lib/modules/%v:ro
Restart=on-failure
RestartSec=5
Nice=10

[Install]
WantedBy=multi-user.target
UNIT

  say "backfilling the log from the journal (captures newer than its newest line)"
  # Lines the old unit sent only to the journal — e.g. everything between a seed
  # and this re-install. Fed through the sink so rotation and the launcher index
  # apply. ISO stamps compare as strings; same-second lines are de-duplicated
  # exactly. Re-running is a no-op once the sink is live. Runs before the restart:
  # a sync landing in that ~1 s gap reaches the journal only.
  local newest
  newest="$(tail -n 1 "$LOG" 2>/dev/null | cut -d' ' -f1)"
  journalctl -u "$SERVICE" -o cat --no-pager 2>/dev/null \
    | grep -E '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8} SYNC-EXEC ' \
    | awk -v t="$newest" -v lf="$LOG" '
        BEGIN { if (t != "") while ((getline l < lf) > 0) if (substr(l, 1, length(t)) == t) have[l] = 1 }
        t == "" || $1 > t || ($1 == t && !($0 in have))' \
    | "$RUNUSER" -u "$TUSER" -- "$SINK" "$LOG" | wc -l | sed 's/^/  lines appended: /'

  say "reloading + enabling + (re)starting $SERVICE"
  systemctl daemon-reload
  systemctl enable "$SERVICE"
  systemctl restart "$SERVICE"

  say "disabling broken auditd (EPERM on this WSL2 kernel — stops its boot restart-loop)"
  systemctl disable --now auditd.service 2>/dev/null || echo "(auditd already disabled / not present)"
}

# ---------------------------------------------------------------------------
verify() {
  local ok=1

  say "service state"
  local active enabled
  active="$(systemctl is-active "$SERVICE" 2>&1)"
  enabled="$(systemctl is-enabled "$SERVICE" 2>&1)"
  echo "  is-active:  $active   (want: active)"
  echo "  is-enabled: $enabled   (want: enabled — boot-persistent)"
  [ "$active" = active ]   || { echo "  ✗ service not running"; ok=0; }
  [ "$enabled" = enabled ] || { echo "  ✗ service not boot-enabled"; ok=0; }

  say "bpftrace probe attached?"
  # -x on the comm, never -f on the cmdline: `-f 'bpftrace.*synctrace'` also matched
  # any shell whose command line mentioned both words (2026-10-07: the agent's own).
  if pgrep -ax bpftrace 2>/dev/null | grep -F "$PROBE"; then
    :
  else
    echo "  ✗ no running bpftrace synctrace process"; ok=0
  fi

  say "auditd parked?"
  echo "  is-enabled: $(systemctl is-enabled auditd.service 2>&1)   (want: disabled/masked)"

  say "ExecStart sanity (must name bpftrace, not a bare .bt path)"
  grep -E '^ExecStart=' "$UNIT" 2>/dev/null || echo "  ✗ unit file missing"
  if grep -qE "^ExecStart=.*/bpftrace -B none ${PROBE} \\|" "$UNIT" 2>/dev/null; then
    echo "  ✓ ExecStart invokes bpftrace, piped to the sink"
  else
    echo "  ✗ ExecStart does not invoke '<path>/bpftrace -B none ${PROBE} |' (empty-variable bug, or pre-sink unit — re-install)"; ok=0
  fi
  if grep -qxF 'TemporaryFileSystem=/lib/modules/%v:ro' "$UNIT" 2>/dev/null; then
    echo "  ✓ /lib/modules/\$(uname -r) masked (bpftrace uses BTF, not a stub header tree)"
  else
    echo "  ✗ unit lacks TemporaryFileSystem=/lib/modules/%v:ro — a uapi-only build/ symlink makes bpftrace die 'kconfig.h not found' (re-install)"; ok=0
  fi

  say "durable sink (journal rotates; this file is the record)"
  if [ -z "$LOG" ]; then
    echo "  ✗ no target user — run via sudo from your own shell, or set SYNCTRACE_USER"; ok=0
  else
    echo "  log:       $LOG"
    if [ -x "$SINK" ]; then
      if [ -f "$SINK_SRC" ] && ! cmp -s "$SINK" "$SINK_SRC"; then
        echo "  ✗ $SINK differs from $SINK_SRC — re-install"; ok=0
      else
        echo "  ✓ $SINK installed"
      fi
    else
      echo "  ✗ $SINK not installed"; ok=0
    fi
    if grep -qF -- "-u ${TUSER} -- ${SINK} ${LOG}'" "$UNIT" 2>/dev/null; then
      echo "  ✓ unit target: ExecStart pipes into $SINK $LOG as $TUSER"
    else
      echo "  ✗ unit does not target $LOG via $SINK as $TUSER — re-install"; ok=0
    fi
    if pgrep -u "$TUSER" -f -- "${SINK} ${LOG}\$" >/dev/null 2>&1; then
      echo "  ✓ sink process running as $TUSER → $LOG"
    else
      echo "  ✗ no running sink writing $LOG"; ok=0
    fi
    if [ -s "$LOG" ] && [ "$(stat -c %U "$LOG")" = "$TUSER" ]; then
      echo "  ✓ log exists, owned by $TUSER: $(grep -c ' SYNC-EXEC ' "$LOG") lines, newest: $(tail -n 1 "$LOG" | cut -d' ' -f1)"
    else
      echo "  ✗ log missing, empty, or not owned by $TUSER"; ok=0
    fi
    [ -f "$LAUNCHERS" ] && echo "  launcher index: $(wc -l < "$LAUNCHERS") first sightings ($LAUNCHERS)"
    # End-to-end: the newest capture since the unit (re)started must be in the log.
    local since last
    since="$(systemctl show -p ActiveEnterTimestamp --value "$SERVICE" 2>/dev/null)"
    last="$(journalctl -u "$SERVICE" ${since:+--since "$since"} -o cat --no-pager 2>/dev/null | grep ' SYNC-EXEC ' | tail -n 1)"
    if [ -z "$last" ]; then
      echo "  · no sync exec'd since the unit started — run --trigger to prove the path"
    elif grep -qxF -- "$last" "$LOG" $( [ -f "$LOG.1" ] && echo "$LOG.1" ) 2>/dev/null; then
      echo "  ✓ newest journal capture is in the durable log"
    else
      echo "  ✗ newest journal capture is NOT in the durable log: $last"; ok=0
    fi
  fi

  say "captures in service journal so far"
  local n; n="$(journalctl -u "$SERVICE" --no-pager 2>/dev/null | grep -c SYNC-EXEC || true)"
  echo "  SYNC-EXEC lines: ${n:-0}"

  if [ "$ok" -eq 1 ]; then
    echo; echo "RESULT: ✓ trap is installed, running, and boot-persistent."
  else
    echo; echo "RESULT: ✗ something is off — see the ✗ lines above."
    return 1
  fi
}

# ---------------------------------------------------------------------------
trigger_test() {
  need_root "$MODE"
  say "live end-to-end test — firing one background sync"
  echo "  (adds one D-state sync; cleared by the next 'wsl --shutdown')"
  local since; since="$(date '+%Y-%m-%d %H:%M:%S')"
  sync &            # background so a wedged sync doesn't block the script
  sleep 2
  say "did the SERVICE capture it?"
  if journalctl -u "$SERVICE" --since "$since" --no-pager 2>/dev/null | grep SYNC-EXEC; then
    echo "  ✓ captured (line above) — end-to-end path confirmed"
  else
    echo "  ✗ no capture since $since — widen the path filter in $PROBE if 'sync' resolves elsewhere"
    echo "    (resolved sync path on this box: $(readlink -f "$(command -v sync)"))"
    return 1
  fi
  say "did the DURABLE LOG capture it?"
  # Match the journal's own lines verbatim, never `$!`: bpftrace's pid/ppid are
  # root-PID-namespace numbers and this distro runs in a nested namespace, so the
  # traced pid of this very sync differs from `$!` (measured 2026-10-07: $!=28695,
  # traced pid=88201). A pid match passed once on an unrelated 10-03 line.
  local l missing=0 files=("$LOG")
  [ -f "$LOG.1" ] && files+=("$LOG.1")   # a missing file makes some greps (ugrep) fail -q
  while IFS= read -r l; do
    grep -qxF -- "$l" "${files[@]}" 2>/dev/null || { echo "  ✗ missing: $l"; missing=1; }
  done < <(journalctl -u "$SERVICE" --since "$since" -o cat --no-pager 2>/dev/null | grep ' SYNC-EXEC ')
  if [ "$missing" -eq 0 ]; then
    echo "  ✓ every journal capture since $since is in $LOG — durable path confirmed"
  else
    echo "  ✗ the sink is not writing everything the journal gets (see verify above)"
    return 1
  fi
}

# ---------------------------------------------------------------------------
case "$MODE" in
  install) install_trap; verify ;;
  verify)  verify ;;
  trigger) install_trap; verify && trigger_test ;;
esac
