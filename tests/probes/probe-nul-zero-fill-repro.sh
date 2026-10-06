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
# one live read is `journalctl -b <fake id>`, which finds nothing for a boot id that never existed.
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
set -uo pipefail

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
verify() { DHX_NULREPRO_ROOT="$ROOT" bash "$H" verify "$@" > "$ROOT/v.out" 2>&1; echo $?; }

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
PATH="$SB:$PATH" DHX_NULREPRO_MAX_S=2 DHX_NULREPRO_INTERVAL=0.2 timeout 20 bash "$H" __writer "$W/detach.log" detach
for i in $(seq 1 80); do [ -s "$SLOG" ] && [ "$(wc -l < "$SLOG")" -ge "$(wc -l < "$W/detach.log")" ] && break; sleep 0.05; done
n_rows=$(wc -l < "$W/detach.log"); n_sync=$( [ -s "$SLOG" ] && wc -l < "$SLOG" || echo 0 )
[ "$n_rows" -ge 2 ] && ok || bad "detach writer: only $n_rows rows in 1-2 s"
[ "$n_sync" -eq "$n_rows" ] && ok || bad "detach writer: $n_sync syncs for $n_rows rows"
[ "$(cut -f3 "$SLOG" | sort -u)" = "-d $W/detach.log" ] && ok || bad "detach writer: sync argv: $(cut -f3 "$SLOG" | sort -u)"
[ "$(awk -F'\t' '$1!=$2' "$SLOG" | wc -l)" -eq 0 ] && ok || bad "detach writer: a sync was not in its own session: $(cat "$SLOG")"
grep -q $'\tdetach\ttick\t' "$W/detach.log" && ok || bad "detach writer: rows not tagged detach"

echo "probe-nul-zero-fill-repro: $pass passed / $fail failed"
[ "$fail" -eq 0 ]
