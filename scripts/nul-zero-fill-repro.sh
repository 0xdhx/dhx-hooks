#!/usr/bin/env bash
# nul-zero-fill-repro.sh — reproduce (or rule out) NUL zero-fill of an O_APPEND log across a WSL2
# distro stop, with a plain arm, an inline-fdatasync arm and a detached-fdatasync arm side by side.
#
# WHY. Append-only dhx logs (the session registry first) carry runs of NUL bytes that PREFIX an
# otherwise intact row: rows appended in the last seconds before a WSL2 distro stop kept their
# file size but lost their data. On 2026-10-02 every such run in the registry sat at a boot boundary
# whose journal tail is an ordinary `systemd-poweroff.service` → "Shutting down", 6 s after the last
# intact row — and the root ext4 (/) is never logged as unmounted at any of those stops. The lost
# bytes were whole SessionEnd rows, the burst every live session writes as systemd stops it.
# This harness turns that inference into a measurement.
# Brief: .planning/backlog/2026-10-02-registry-append-nul-zero-fill-on-unclean-vm-stop.md
# Pattern: docs/hook-patterns.md HP-042, "Append-only logs lose their tail on an unclean VM stop".
#
# WHAT IT DOES. `arm` starts one writer unit per arm under `systemd --user` (so a distro poweroff sends
# them SIGTERM, as it does every user-scope process, CC sessions included). Each appends a fixed
# 64-byte row every $DHX_NULREPRO_INTERVAL s (default 1) through the same `printf … >> file`
# shape the registry hooks use, and on TERM/HUP/INT appends a burst of 8 rows, the SessionEnd
# analogue, then exits:
#   plain.log  — `printf … >> f` only
#   fsync.log  — `printf … >> f` then `sync -d f` (fdatasync) after every row, burst rows included
#   detach.log — `printf … >> f` then a DETACHED `setsid -f sync -d f` with every fd on /dev/null,
#                the registry producers' shape since 2026-10-05 (docs/decisions.md "Registry
#                producers: a detached fdatasync after each append"). Each sync stays in the
#                writer unit's cgroup, as the hooks' syncs stay in CC's.
# Default arms: plain fsync. Measure the detached shape at a graceful poweroff WITHOUT the fsync arm
# (`arm plain detach`): an inline arm can stretch the shutdown and lend the detached arm time.
# Fixed-width rows make loss exact: rows lost = NUL bytes / 64.
# `verify` (run after the next boot) reports, per arm: NUL runs (offset, length, rows), the last
# intact tick/burst sequence numbers, and whether the armed boot ended in a systemd poweroff.
#
# USAGE (the stop itself is the operator's: it kills every session on the machine, this one too)
#   bash scripts/nul-zero-fill-repro.sh arm [ARM…]   # starts writers (ARM: plain|fsync|detach), prints the run dir
#   # wait >= 60 s, then from Windows:  wsl.exe --shutdown   (or let the usual stop happen)
#   bash scripts/nul-zero-fill-repro.sh verify       # after reboot; every run dir, newest first
#   bash scripts/nul-zero-fill-repro.sh status|disarm
#   bash scripts/nul-zero-fill-repro.sh selftest     # verifier against a fabricated damaged file
#
# Exit codes: verify 0 = no zero-fill in any finished run, 3 = zero-fill found, 2 = nothing to
# verify (no run, or the run's boot is still the current one); selftest 0/1; others 0 or 1.
# Writers stop themselves after $DHX_NULREPRO_MAX_S s (default 259200 = 72 h; at the default 1 s interval ~5.5 MB/day per arm,
# and each fsync or detach row is one `synctrace` journal line), so a forgotten arm is bounded.
set -euo pipefail

ROOT="${DHX_NULREPRO_ROOT:-$HOME/.cache/dhx/nul-repro}"
ROW=64
BURST=8

die() { printf 'nul-zero-fill-repro: %s\n' "$*" >&2; exit 1; }
boot_id() { cat /proc/sys/kernel/random/boot_id; }

# One fixed-width row: <iso_ts_ms>\t<arm>\t<kind>\t<seq> padded with '.' to 63 bytes + \n.
row() {
  local arm=$1 kind=$2 seq=$3 ts ms line
  TZ=UTC0 printf -v ts '%(%Y-%m-%dT%H:%M:%S)T' -1
  ms=${EPOCHREALTIME#*.}; ms=${ms:0:3}
  printf -v line '%s.%sZ\t%s\t%s\t%08d\t' "$ts" "$ms" "$arm" "$kind" "$seq"
  while [ ${#line} -lt $((ROW - 1)) ]; do line+='.'; done
  printf '%s\n' "${line:0:$((ROW - 1))}"
}

ARMS_ALL="plain fsync detach"

# Writer loop, run inside a systemd --user unit: `writer <file> <plain|fsync|detach>`.
writer() {
  local f=$1 arm=$2 seq=0 interval="${DHX_NULREPRO_INTERVAL:-1}" max="${DHX_NULREPRO_MAX_S:-259200}"
  local start=$SECONDS
  emit() {
    row "$arm" "$1" "$2" >> "$f"
    case "$arm" in
      fsync) sync -d "$f" || true ;;
      detach) setsid -f sync -d "$f" </dev/null >/dev/null 2>&1 || true ;;
    esac
    return 0
  }
  on_stop() {
    local i
    for ((i = 1; i <= BURST; i++)); do emit burst "$i"; done
    exit 0
  }
  trap on_stop TERM HUP INT
  while [ $((SECONDS - start)) -lt "$max" ]; do
    seq=$((seq + 1)); emit tick "$seq"
    sleep "$interval" & wait $! || true
  done
}

cmd_arm() {
  local arms=("$@") a
  [ ${#arms[@]} -gt 0 ] || arms=(plain fsync)
  for a in "${arms[@]}"; do
    case " $ARMS_ALL " in *" $a "*) ;; *) die "unknown arm '$a' (arms: $ARMS_ALL)" ;; esac
  done
  command -v systemd-run >/dev/null || die "systemd-run not found"
  systemctl --user is-system-running >/dev/null 2>&1 || [ "$(systemctl --user is-system-running 2>/dev/null)" = degraded ] \
    || die "systemd --user is not running; the writers must be user units to get SIGTERM at poweroff"
  local id dir arm
  id="$(date -u +%Y%m%dT%H%M%SZ)"
  dir="$ROOT/$id"; mkdir -p "$dir"
  printf 'armed_at\t%s\nboot_id\t%s\ninterval\t%s\nrow_bytes\t%s\nburst\t%s\nkernel\t%s\nroot_mount\t%s\narms\t%s\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(boot_id)" "${DHX_NULREPRO_INTERVAL:-1}" "$ROW" "$BURST" \
    "$(uname -r)" "$(findmnt -no SOURCE,FSTYPE,OPTIONS / 2>/dev/null | tr ' ' ',')" "${arms[*]}" > "$dir/manifest.tsv"
  for arm in "${arms[@]}"; do
    systemd-run --user --quiet --collect --unit="dhx-nulrepro-$id-$arm" \
      --setenv=DHX_NULREPRO_INTERVAL="${DHX_NULREPRO_INTERVAL:-1}" \
      --setenv=DHX_NULREPRO_MAX_S="${DHX_NULREPRO_MAX_S:-259200}" \
      /usr/bin/env bash "$(readlink -f "$0")" __writer "$dir/$arm.log" "$arm"
  done
  sleep 1
  for arm in "${arms[@]}"; do
    systemctl --user is-active --quiet "dhx-nulrepro-$id-$arm" || die "writer unit $arm did not start"
  done
  printf 'armed: %s\nunits: dhx-nulrepro-%s-{%s}\nnext: wait >= 60 s, stop the distro from Windows (wsl.exe --shutdown), then after boot: bash %s verify\n' \
    "$dir" "$id" "$(IFS=,; echo "${arms[*]}")" "$0"
}

cmd_status() {
  systemctl --user list-units --all --no-legend 'dhx-nulrepro-*' 2>/dev/null || true
  [ -d "$ROOT" ] && ls -1 "$ROOT" 2>/dev/null || true
}

cmd_disarm() {
  local u
  for u in $(systemctl --user list-units --no-legend --plain 'dhx-nulrepro-*' 2>/dev/null | awk '{print $1}'); do
    systemctl --user stop "$u" && printf 'stopped %s\n' "$u"
  done
}

# Report one log file. Prints a summary line; returns 3 if any NUL run, else 0.
verify_file() {
  python3 - "$1" "$ROW" <<'PY'
import re, sys
f, row = sys.argv[1], int(sys.argv[2])
b = open(f, 'rb').read()
runs = [(m.start(), m.end() - m.start()) for m in re.finditer(rb'\x00+', b)]
rows = [r.split(b'\t') for r in b.replace(b'\x00', b'').split(b'\n') if r]
ticks = [int(r[3]) for r in rows if len(r) > 3 and r[2] == b'tick']
bursts = [int(r[3]) for r in rows if len(r) > 3 and r[2] == b'burst']
gaps = sum(1 for a, c in zip(ticks, ticks[1:]) if c != a + 1)
nul = sum(n for _, n in runs)
print(f"  {f.rsplit('/',1)[-1]:<10} bytes={len(b)} intact_rows={len(rows)} last_tick={max(ticks, default=0)} "
      f"burst_rows={len(bursts)}/8 nul_bytes={nul} rows_lost={nul/row:g} tick_seq_gaps={gaps}")
for off, n in runs:
    print(f"    NUL run @{off} len={n} ({n/row:g} rows){' at EOF' if off + n == len(b) else ''}")
sys.exit(3 if runs else 0)
PY
}

# How the given boot ended, from the journal: "poweroff" if its tail names systemd-poweroff.
boot_end() {
  local bid=${1//-/} tail
  tail="$(journalctl -b "$bid" --no-pager -o short-iso 2>/dev/null | tail -8 || true)"
  [ -n "$tail" ] || { echo "unknown (no journal for boot)"; return; }
  if grep -q 'systemd-poweroff' <<<"$tail"; then
    echo "systemd poweroff, last entry $(tail -1 <<<"$tail" | cut -d' ' -f1)"
  else
    echo "no poweroff in journal tail (abrupt?), last entry $(tail -1 <<<"$tail" | cut -d' ' -f1)"
  fi
}

cmd_verify() {
  local dirs=() d found=0 verified=0 rc bid arms arm f
  if [ $# -gt 0 ]; then dirs=("$@"); else
    [ -d "$ROOT" ] || { echo "no runs under $ROOT"; exit 2; }
    mapfile -t dirs < <(find "$ROOT" -mindepth 1 -maxdepth 1 -type d | sort -r)
  fi
  for d in "${dirs[@]}"; do
    [ -f "$d/manifest.tsv" ] || continue
    bid="$(awk -F'\t' '$1=="boot_id"{print $2}' "$d/manifest.tsv")"
    printf '== %s  armed boot %s\n' "$d" "$bid"
    if [ "$bid" = "$(boot_id)" ] && [ -z "${DHX_NULREPRO_SAME_BOOT_OK:-}" ]; then
      echo "  still the armed boot: no stop has happened yet (writers: $(systemctl --user list-units --no-legend --plain "dhx-nulrepro-$(basename "$d")-*" 2>/dev/null | wc -l) active)"
      continue
    fi
    echo "  armed boot ended: $(boot_end "$bid")"
    verified=1
    # Runs armed before the `arms` manifest line (2026-10-05) had plain + fsync.
    arms="$(awk -F'\t' '$1=="arms"{print $2}' "$d/manifest.tsv")"
    for arm in ${arms:-plain fsync}; do
      f="$d/$arm.log"
      [ -f "$f" ] || { echo "  $(basename "$f") missing"; continue; }
      set +e; verify_file "$f"; rc=$?; set -e
      [ "$rc" -eq 3 ] && found=1
      [ "$rc" -ne 0 ] && [ "$rc" -ne 3 ] && die "verifier failed on $f (rc=$rc)"
    done
  done
  [ "$verified" -eq 1 ] || exit 2
  [ "$found" -eq 1 ] && exit 3
  exit 0
}

cmd_selftest() {
  # Global, not local: the EXIT trap runs after this function has returned.
  SELFTEST_DIR="$(mktemp -d)"; trap 'rm -rf "$SELFTEST_DIR"' EXIT
  local t=$SELFTEST_DIR i
  for i in 1 2 3; do row plain tick "$i"; done > "$t/plain.log"
  head -c $((2 * ROW)) /dev/zero >> "$t/plain.log"          # two lost rows: size kept, data gone
  row plain tick 6 >> "$t/plain.log"
  for i in 1 2 3; do row fsync tick "$i"; done > "$t/fsync.log"
  local out rc
  set +e; out="$(DHX_NULREPRO_ROOT="$t" verify_file "$t/plain.log")"; rc=$?; set -e
  [ "$rc" -eq 3 ] || { echo "FAIL damaged file rc=$rc"; exit 1; }
  grep -q 'nul_bytes=128 rows_lost=2 tick_seq_gaps=1' <<<"$out" || { echo "FAIL damaged summary: $out"; exit 1; }
  grep -q 'last_tick=6' <<<"$out" || { echo "FAIL row after run not counted: $out"; exit 1; }
  set +e; out="$(verify_file "$t/fsync.log")"; rc=$?; set -e
  [ "$rc" -eq 0 ] || { echo "FAIL clean file rc=$rc: $out"; exit 1; }
  [ "$(wc -c < "$t/fsync.log")" -eq $((3 * ROW)) ] || { echo "FAIL row width"; exit 1; }
  # The stamp says Z, so it must BE UTC: within 5 s of the clock read as UTC.
  local stamp skew
  stamp="$(row fsync tick 1 | cut -f1)"
  skew=$(( $(date -u +%s) - $(date -u -d "${stamp%.*}Z" +%s) ))
  [ "${skew#-}" -le 5 ] || { echo "FAIL row stamp $stamp is ${skew}s off UTC (local time labelled Z?)"; exit 1; }
  echo "selftest: PASS (damaged file: 2 rows lost, 1 seq gap, rc 3; clean file rc 0; rows are ${ROW} bytes)"
}

case "${1:-}" in
  arm) shift; cmd_arm "$@" ;;
  verify) shift; cmd_verify "$@" ;;
  status) cmd_status ;;
  disarm) cmd_disarm ;;
  selftest) cmd_selftest ;;
  __writer) shift; writer "$@" ;;
  *) sed -n '2,/^set -euo/p' "$0" | sed '$d'; exit 1 ;;
esac
