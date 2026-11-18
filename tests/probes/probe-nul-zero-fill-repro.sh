#!/usr/bin/env bash
# probe-nul-zero-fill-repro.sh
# SAFE_FOR_LIVE: yes
#
# Regression probe for scripts/nul-zero-fill-repro.sh — the harness that turns the "append-only
# logs lose their tail on a WSL2 distro stop" inference (HP-042) into a measurement.
# Backs docs/decisions.md § "Registry NUL zero-fill" (2026-10-02) and § "Registry producers: a
# detached fdatasync after each append" (2026-10-05, the detach arm).
#
# The harness is only worth its operator-scheduled VM stop if its VERIFIER reads the result
# correctly, so the verifier is what this pins — hermetically, against fabricated run dirs under a
# mktemp DHX_NULREPRO_ROOT. It never arms a writer, starts a unit, or reads the live registry; the
# one live read is `journalctl -b <fake id>`, which finds nothing for a boot id that never existed
# (invariant 13 puts a `journalctl` stub on PATH instead, printing a fabricated journal).
# The syslog fallback that a missing journal triggers reads only fabricated files
# (DHX_NULREPRO_SYSLOGS), never /var/log.
# Invariant 8 runs one writer loop in-process for 1-2 s, against a PATH `sync` stub (no real sync).
#
# Invariants:
#   1. selftest passes: 64-byte rows, rows_lost = NUL bytes / 64, a seq gap counted, a clean file
#      rc 0, and the row stamp is UTC.
#   2. verify on a finished run (boot id != current) with a NUL run in plain.log exits 3 and reports
#      rows_lost=2 for plain and nul_bytes=0 for fsync — the two arms are read independently.
#   3. verify on a finished run with both arms clean exits 0.
#   4. verify on a run whose boot id IS the current boot exits 2 (no stop has happened: nothing to
#      verify) — a run read too early must not report "no zero-fill".
#   5. verify with no runs at all exits 2.
#   6. verify reads the arms the manifest's `arms` line names: a plain+detach run reports detach.log
#      and never calls fsync.log missing.
#   7. arm refuses an unknown arm name (exit 1) before it touches systemd or creates a run dir.
#   8. the detach arm's writer appends each row, then launches `sync -d <its log>` once per row,
#      detached (the stub's session id is its own pid).
#   9. a row's seconds and milliseconds come from one clock read: a pinned .9995 and .002 across a
#      second boundary stamp :57.999Z and :58.002Z (two separate reads once stamped :57.002Z).
#  10. with no journal for the armed boot, verify reads how it ended from syslog: the first
#      `kernel: Linux version` after the run's last row starts the next boot, an earlier one is
#      ignored, the tail before the next boot's lines is classified (orderly stop / completed
#      poweroff / no stop sequence) and rsyslog's own NUL run there is counted — plain and .gz.
#  11. a syslog file last written before the run's last row is not read.
#  12. the fallback names a missing syslog rather than failing: verify still reports the arms.
#  13. with a journal for the armed boot, verify classifies its tail by the syslog rule: a PID 1
#      `Stopping ` with no `Shutting down.` is an orderly stop the VM did not outlive (once labelled
#      "abrupt?": run 20261021T060731Z), and so is logind's `The system will power off now!` alone
#      (once labelled "abrupt?": run 20261111T073303Z), `Shutting down.` a completed poweroff,
#      neither abrupt; only the last 30 s count; a journal with no timestamped line falls back to
#      syslog.
#  14. verify prints a `stop signal:` line from burst rows, independent of the journal and syslog:
#      a burst row surviving in any arm reads "SIGTERM reached the writers"; none in any arm reads
#      the three causes (crash path, every burst lost, self-stopped) without picking one.
set -uo pipefail
# AC-2 (load brief): wall-clock upper bounds below scale by the runner's load factor (f=1 by hand).
# shellcheck source=tests/probes/lib/load-factor.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib/load-factor.sh" || { echo "FAIL fixture setup: cannot source lib/load-factor.sh"; exit 1; }

HERE="$(cd "$(dirname "$0")/../.." && pwd)"
H="$HERE/scripts/nul-zero-fill-repro.sh"
ROOT=$(mktemp -d) || exit 1
[[ -n "$ROOT" && -d "$ROOT" ]] || { echo "FAIL fixture setup: mktemp"; exit 1; }
trap 'rm -rf "$ROOT"' EXIT
pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }

row64() {  # <arm> <kind> <seq> -> one 64-byte row in the harness's own format
  local line; printf -v line '2026-10-02T00:00:00.000Z\t%s\t%s\t%08d\t' "$1" "$2" "$3"
  while [ ${#line} -lt 63 ]; do line+='.'; done; printf '%s\n' "$line"
}
mkrun() {  # <out-var> <name> <boot_id> -> sets <out-var> to a run dir with clean plain + fsync logs
  # The local is NOT named d: printf -v into a caller's `d` would land in a local `d` instead.
  local run_dir="$ROOT/$2" arm i
  mkdir -p "$run_dir"; printf 'boot_id\t%s\n' "$3" > "$run_dir/manifest.tsv"
  for arm in plain fsync; do
    { for i in 1 2 3; do row64 "$arm" tick "$i"; done
      for i in 1 2 3 4 5 6 7 8; do row64 "$arm" burst "$i"; done; } > "$run_dir/$arm.log"
  done
  printf -v "$1" '%s' "$run_dir"
}
verify() { DHX_NULREPRO_ROOT="$ROOT" DHX_NULREPRO_SYSLOGS="${SYSLOGS-}" bash "$H" verify "$@" > "$ROOT/v.out" 2>&1; echo $?; }

FAKE_BOOT="00000000-0000-4000-8000-000000000001"
CUR_BOOT="$(cat /proc/sys/kernel/random/boot_id)"

# 1. selftest
if bash "$H" selftest > "$ROOT/st.out" 2>&1; then ok; else bad "selftest: $(cat "$ROOT/st.out")"; fi

# 2. damaged plain arm, clean fsync arm
d=""; mkrun d damaged "$FAKE_BOOT"
[[ -n "$d" && -d "$d" ]] || { echo "FAIL fixture setup: damaged run dir"; exit 1; }
head -c 128 /dev/zero >> "$d/plain.log"; row64 plain tick 6 >> "$d/plain.log"
[ "$(LC_ALL=C tr -cd '\000' < "$d/plain.log" | wc -c)" -eq 128 ] || bad "fixture: damaged plain.log does not carry 128 NUL bytes"
rc="$(verify "$d")"
[ "$rc" -eq 3 ] && ok || bad "damaged run: verify rc=$rc, want 3"
grep -q 'plain.log .*nul_bytes=128 rows_lost=2 ' "$ROOT/v.out" && ok || bad "damaged run: plain arm not reported as 2 rows lost: $(cat "$ROOT/v.out")"
grep -q 'fsync.log .*nul_bytes=0 rows_lost=0 ' "$ROOT/v.out" && ok || bad "damaged run: fsync arm not reported clean: $(cat "$ROOT/v.out")"
grep -q 'burst_rows=8/8' "$ROOT/v.out" && ok || bad "damaged run: burst rows not counted"

# 3. both arms clean
d=""; mkrun d clean "$FAKE_BOOT"
[[ -n "$d" && -d "$d" ]] || { echo "FAIL fixture setup: clean run dir"; exit 1; }
rc="$(verify "$d")"
[ "$rc" -eq 0 ] && ok || bad "clean run: verify rc=$rc, want 0"

# 4. a run still in its armed boot is not verifiable
d=""; mkrun d current "$CUR_BOOT"
[[ -n "$d" && -d "$d" ]] || { echo "FAIL fixture setup: same-boot run dir"; exit 1; }
head -c 128 /dev/zero >> "$d/plain.log"
rc="$(verify "$d")"
[ "$rc" -eq 2 ] && ok || bad "same-boot run: verify rc=$rc, want 2 (no stop yet)"
grep -q 'still the armed boot' "$ROOT/v.out" && ok || bad "same-boot run: missing 'still the armed boot' notice"

# 5. no runs
rc="$(DHX_NULREPRO_ROOT="$ROOT/none" bash "$H" verify > /dev/null 2>&1; echo $?)"
[ "$rc" -eq 2 ] && ok || bad "no runs: verify rc=$rc, want 2"

# 6. the manifest's arms line drives verify
d="$ROOT/detachrun"; mkdir -p "$d"; printf 'boot_id\t%s\narms\tplain detach\n' "$FAKE_BOOT" > "$d/manifest.tsv"
for arm in plain detach; do
  { for i in 1 2 3; do row64 "$arm" tick "$i"; done; for i in 1 2 3 4 5 6 7 8; do row64 "$arm" burst "$i"; done; } > "$d/$arm.log"
done
rc="$(verify "$d")"
[ "$rc" -eq 0 ] && ok || bad "plain+detach run: verify rc=$rc, want 0: $(cat "$ROOT/v.out")"
grep -q 'detach.log .*nul_bytes=0 ' "$ROOT/v.out" && ok || bad "plain+detach run: detach.log not reported: $(cat "$ROOT/v.out")"
grep -q 'fsync.log' "$ROOT/v.out" && bad "plain+detach run: fsync.log mentioned: $(cat "$ROOT/v.out")" || ok

# 7. an unknown arm is refused before systemd is touched. systemd-run/systemctl are PATH stubs that
# record and fail, so a harness that skipped the check still cannot start a real writer unit (an
# unstubbed run against the pre-2026-10-05 harness, which ignored arm names, armed two).
NB="$ROOT/nosystemd"; mkdir -p "$NB"
for b in systemd-run systemctl; do
  printf '#!/usr/bin/env bash\necho "%s $*" >> "%s/systemd.calls"; exit 1\n' "$b" "$ROOT" > "$NB/$b"; chmod +x "$NB/$b"
done
rc="$(PATH="$NB:$PATH" DHX_NULREPRO_ROOT="$ROOT/armroot" bash "$H" arm plain bogus > "$ROOT/a.out" 2>&1; echo $?)"
[ "$rc" -eq 1 ] && ok || bad "unknown arm: rc=$rc, want 1"
grep -q "unknown arm 'bogus'" "$ROOT/a.out" && ok || bad "unknown arm: message: $(cat "$ROOT/a.out")"
[ ! -e "$ROOT/armroot" ] && ok || bad "unknown arm: a run dir was created"
[ ! -e "$ROOT/systemd.calls" ] && ok || bad "unknown arm: systemd was called: $(cat "$ROOT/systemd.calls")"

# 8. the detach writer: one detached `sync -d <log>` per appended row
SB="$ROOT/syncbin"; mkdir -p "$SB"; SLOG="$ROOT/sync.calls"
printf '#!/usr/bin/env bash\nread -r _ _ _ _ _ sid _ < /proc/$$/stat\nprintf "%%s\\t%%s\\t%%s\\n" "$$" "$sid" "$*" >> "%s"\n' "$SLOG" > "$SB/sync"
chmod +x "$SB/sync"
W="$ROOT/w"; mkdir -p "$W"
# MAX_S=2, not 1: the loop bound is bash SECONDS (whole seconds), so a 1 s bound that starts late in a
# second can stop after one row (seen 1 run in 15).
# The window scales with load (f=1: 2 s), so a loaded host still fits >= 2 rows in it.
_W2=$(probe_scaled 2)
PATH="$SB:$PATH" DHX_NULREPRO_MAX_S="$_W2" DHX_NULREPRO_INTERVAL=0.2 timeout 20 bash "$H" __writer "$W/detach.log" detach
# Poll cap for the detached syncs: 80 x 50 ms (4 s) at f=1, scaled so a loaded host still sees them land.
_N80=$(probe_scaled 80)
for i in $(seq 1 "$_N80"); do [ -s "$SLOG" ] && [ "$(wc -l < "$SLOG")" -ge "$(wc -l < "$W/detach.log")" ] && break; sleep 0.05; done
n_rows=$(wc -l < "$W/detach.log"); n_sync=$( [ -s "$SLOG" ] && wc -l < "$SLOG" || echo 0 )
[ "$n_rows" -ge 2 ] && ok || bad "detach writer: only $n_rows rows in a ${_W2} s window"
[ "$n_sync" -eq "$n_rows" ] && ok || bad "detach writer: $n_sync syncs for $n_rows rows (polled $_N80 x 50 ms)"
[ "$(cut -f3 "$SLOG" | sort -u)" = "-d $W/detach.log" ] && ok || bad "detach writer: sync argv: $(cut -f3 "$SLOG" | sort -u)"
[ "$(awk -F'\t' '$1!=$2' "$SLOG" | wc -l)" -eq 0 ] && ok || bad "detach writer: a sync was not in its own session: $(cat "$SLOG")"
grep -q $'\tdetach\ttick\t' "$W/detach.log" && ok || bad "detach writer: rows not tagged detach"

# 9. one clock read per row stamp
want_s="$(date -u -d @1759736637 +%Y-%m-%dT%H:%M:%S)"; want_n="$(date -u -d @1759736638 +%Y-%m-%dT%H:%M:%S)"
[ "$(bash "$H" __row plain tick 1 1759736637.9995 | cut -f1)" = "$want_s.999Z" ] && ok || bad "row stamp .9995: $(bash "$H" __row plain tick 1 1759736637.9995 | cut -f1), want $want_s.999Z"
[ "$(bash "$H" __row plain tick 1 1759736638.002 | cut -f1)" = "$want_n.002Z" ] && ok || bad "row stamp .002: $(bash "$H" __row plain tick 1 1759736638.002 | cut -f1), want $want_n.002Z"
[ "$(bash "$H" __row plain tick 1 1759736638.002 | wc -c)" -eq 64 ] && ok || bad "pinned row is not 64 bytes"

# 10. syslog fallback. The run's rows are stamped 2026-10-02T00:00:00.000Z; the syslog is in -05:00.
mksys() {  # <file> <orderly|complete|abrupt> <nul-bytes>: an older boot line, the armed boot's tail, the next boot
  { printf '2026-10-01T18:00:00.000000-05:00 h kernel: Linux version 6.6.0 (an EARLIER boot: before the run)\n'
    printf '2026-10-01T18:59:59.500000-05:00 h app[9]: ordinary line\n'
    case $2 in
      orderly)  printf '2026-10-01T19:00:01.000000-05:00 h systemd[1]: Stopping foo.service - Foo...\n' ;;
      complete) printf '2026-10-01T19:00:00.500000-05:00 h systemd[1]: Reached target poweroff.target\n'
                printf '2026-10-01T19:00:01.000000-05:00 h systemd[1]: Shutting down.\n' ;;
      abrupt)   printf '2026-10-01T19:00:01.000000-05:00 h app[9]: still running\n' ;;
    esac
    head -c "$3" /dev/zero
    printf '2026-10-01T19:05:00.000100-05:00 h systemd[1]: Starting early.service\n'
    printf '2026-10-01T19:05:00.000200-05:00 h kernel: Linux version 6.6.0\n'
    printf '2026-10-01T19:05:01.000000-05:00 h app[3]: next boot\n'; } > "$1"
}
d=""; mkrun d sysrun "$FAKE_BOOT"
[[ -n "$d" && -d "$d" ]] || { echo "FAIL fixture setup: syslog run dir"; exit 1; }
mksys "$ROOT/sl.orderly" orderly 200
rc="$(SYSLOGS="$ROOT/sl.orderly" verify "$d")"
grep -q 'syslog sl.orderly: orderly systemd stop, VM gone before poweroff completed, last entry 2026-10-02T00:00:01.000Z, then 200 NUL bytes (its own tail zero-filled); next boot 2026-10-02T00:05:00.000Z' "$ROOT/v.out" \
  && ok || bad "syslog orderly: $(grep 'armed boot ended' "$ROOT/v.out")"
mksys "$ROOT/sl.complete" complete 0; gzip -f "$ROOT/sl.complete"
rc="$(SYSLOGS="$ROOT/sl.complete.gz" verify "$d")"
grep -q 'syslog sl.complete.gz: systemd poweroff completed, last entry 2026-10-02T00:00:01.000Z; next boot' "$ROOT/v.out" \
  && ok || bad "syslog completed (gz): $(grep 'armed boot ended' "$ROOT/v.out")"
mksys "$ROOT/sl.abrupt" abrupt 64
rc="$(SYSLOGS="$ROOT/sl.abrupt" verify "$d")"
grep -q 'syslog sl.abrupt: no stop sequence in the tail (abrupt?), last entry 2026-10-02T00:00:01.000Z, then 64 NUL bytes' "$ROOT/v.out" \
  && ok || bad "syslog abrupt: $(grep 'armed boot ended' "$ROOT/v.out")"
[ "$rc" -eq 0 ] && ok || bad "syslog fallback changed verify's rc: $rc, want 0 (both arms clean)"

# 11. a syslog last written before the run's last row is skipped
mksys "$ROOT/sl.old" orderly 200; touch -d '2026-10-01T12:00:00Z' "$ROOT/sl.old"
rc="$(SYSLOGS="$ROOT/sl.old" verify "$d")"
grep -q 'syslog: no later boot found in any file written after the run' "$ROOT/v.out" \
  && ok || bad "stale syslog read: $(grep 'armed boot ended' "$ROOT/v.out")"

# 12. a missing syslog is named, and the arms are still reported
rc="$(SYSLOGS="$ROOT/no-such-syslog" verify "$d")"
grep -q 'armed boot ended: unknown in journal (no journal for boot); syslog: no later boot found' "$ROOT/v.out" \
  && ok || bad "missing syslog: $(grep 'armed boot ended' "$ROOT/v.out")"
grep -q 'plain.log .*nul_bytes=0 ' "$ROOT/v.out" && ok || bad "missing syslog: arms not reported: $(cat "$ROOT/v.out")"

# 13. journal branch. The stub prints $ROOT/journal.txt for any call; mkjournal writes it.
JB="$ROOT/journalbin"; mkdir -p "$JB"
printf '#!/usr/bin/env bash\ncat "%s/journal.txt"\n' "$ROOT" > "$JB/journalctl"; chmod +x "$JB/journalctl"
mkjournal() {  # <orderly|complete|abrupt|stale|unstamped>
  { case $1 in
      unstamped) printf -- '-- No entries --\n' ;;
      *) printf '2026-10-01T18:59:00.000000-05:00 h app[9]: ordinary line\n' ;;
    esac
    case $1 in
      orderly)  printf '2026-10-01T19:00:00.500000-05:00 h systemd[1]: Stopping foo.service - Foo...\n'
                printf '2026-10-01T19:00:01.000000-05:00 h systemd[1]: Stopped foo.service - Foo.\n' ;;
      complete) printf '2026-10-01T19:00:00.500000-05:00 h systemd[1]: Reached target poweroff.target\n'
                printf '2026-10-01T19:00:01.000000-05:00 h systemd[1]: Shutting down.\n' ;;
      abrupt)   printf '2026-10-01T19:00:01.000000-05:00 h app[9]: still running\n' ;;
      logind)   printf '2026-10-01T19:00:00.900000-05:00 h systemd-logind[322]: The system will power off now!\n'
                printf '2026-10-01T19:00:01.000000-05:00 h kernel: EXT4-fs (sdf): unmounting filesystem x.\n' ;;
      stale)    printf '2026-10-01T18:59:30.000000-05:00 h systemd[1]: Stopping foo.service - Foo...\n'
                printf '2026-10-01T19:00:01.000000-05:00 h app[9]: still running, 31 s later\n' ;;
    esac; } > "$ROOT/journal.txt"
}
jverify() { PATH="$JB:$PATH" DHX_NULREPRO_ROOT="$ROOT" DHX_NULREPRO_SYSLOGS="" bash "$H" verify "$@" > "$ROOT/v.out" 2>&1; echo $?; }
mkjournal orderly; rc="$(jverify "$d")"
grep -q 'armed boot ended: journal: orderly systemd stop, VM gone before poweroff completed, last entry 2026-10-02T00:00:01.000Z$' "$ROOT/v.out" \
  && ok || bad "journal orderly: $(grep 'armed boot ended' "$ROOT/v.out")"
grep -q 'abrupt' "$ROOT/v.out" && bad "journal orderly: labelled abrupt: $(grep 'armed boot ended' "$ROOT/v.out")" || ok
[ "$rc" -eq 0 ] && ok || bad "journal branch changed verify's rc: $rc, want 0 (both arms clean)"
mkjournal complete; rc="$(jverify "$d")"
grep -q 'armed boot ended: journal: systemd poweroff completed, last entry 2026-10-02T00:00:01.000Z$' "$ROOT/v.out" \
  && ok || bad "journal completed: $(grep 'armed boot ended' "$ROOT/v.out")"
mkjournal abrupt; rc="$(jverify "$d")"
grep -q 'armed boot ended: journal: no stop sequence in the tail (abrupt?), last entry 2026-10-02T00:00:01.000Z$' "$ROOT/v.out" \
  && ok || bad "journal abrupt: $(grep 'armed boot ended' "$ROOT/v.out")"
mkjournal logind; rc="$(jverify "$d")"
grep -q 'armed boot ended: journal: orderly systemd stop, VM gone before poweroff completed, last entry 2026-10-02T00:00:01.000Z$' "$ROOT/v.out" \
  && ok || bad "journal logind power-off: $(grep 'armed boot ended' "$ROOT/v.out")"
mkjournal stale; rc="$(jverify "$d")"
grep -q 'armed boot ended: journal: no stop sequence in the tail (abrupt?)' "$ROOT/v.out" \
  && ok || bad "journal stale Stopping (31 s before the last entry) counted: $(grep 'armed boot ended' "$ROOT/v.out")"
mkjournal unstamped; rc="$(jverify "$d")"
grep -q 'armed boot ended: unknown in journal (no timestamped entry for boot); syslog: no later boot found' "$ROOT/v.out" \
  && ok || bad "journal unstamped: $(grep 'armed boot ended' "$ROOT/v.out")"

# 14. stop signal from burst rows. mkrun's arms both carry 8 burst rows; a second run carries none.
mkjournal abrupt; rc="$(jverify "$d")"
grep -q 'stop signal: burst rows survive in 2 of 2 arms — SIGTERM reached the writers' "$ROOT/v.out" \
  && ok || bad "stop signal with bursts: $(cat "$ROOT/v.out")"
d=""; mkrun d noburst "$FAKE_BOOT"
[[ -n "$d" && -d "$d" ]] || { echo "FAIL fixture setup: noburst run dir"; exit 1; }
for arm in plain fsync; do for i in 1 2 3; do row64 "$arm" tick "$i"; done > "$d/$arm.log"; done
rc="$(jverify "$d")"
grep -q 'stop signal: no burst row survives in any arm — SIGTERM never reached the writers (crash path), every arm lost its burst, or the writers had already self-stopped' "$ROOT/v.out" \
  && ok || bad "stop signal without bursts: $(cat "$ROOT/v.out")"
grep -q 'SIGTERM reached' "$ROOT/v.out" && bad "stop signal without bursts: claims SIGTERM: $(cat "$ROOT/v.out")" || ok

echo "probe-nul-zero-fill-repro: $pass passed / $fail failed"
[ "$fail" -eq 0 ]
