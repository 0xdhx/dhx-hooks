#!/usr/bin/env bash
#
# synctrace-sink.sh — durable sink for synctrace.service (see synctrace-setup.sh).
#
# Reads bpftrace's output on stdin and:
#   1. echoes every line to stdout, so the journal keeps everything it had before;
#   2. appends each SYNC-EXEC line to LOG, rotating by size (LOG.1 … LOG.KEEP);
#   3. appends the FIRST line seen for each launcher (pcomm + gpcomm) to
#      LOG-with-.launchers-suffix, which is never rotated.
#
# WHY THE LAUNCHER INDEX
#   The journal rotated the first named launcher (2026-09-29 snapd) out within
#   days, and one test loop then produced ~80k lines in a day. Size rotation
#   alone would push a rare lead out of LOG the same way, so the first sighting
#   of every launcher is kept apart from the bulk. `(digits)` in a comm such as
#   `Relay(2090)` is normalised, so a new WSL relay instance is not a new launcher.
#
# Runs as the log's owner (the unit wraps it in `runuser`), so rotated files stay
# user-owned. Byte counting is LC_ALL=C; the size is tracked in-process, with no
# fork per line.
#
# USAGE
#   synctrace-sink.sh LOG [MAX_BYTES] [KEEP]     # defaults: 32 MiB, 4 generations
#   </dev/null synctrace-sink.sh LOG             # just (re)build the launcher index

set -u
export LC_ALL=C
shopt -s extglob

LOG="${1:?usage: synctrace-sink.sh LOG [MAX_BYTES] [KEEP]}"
MAX="${2:-33554432}"
KEEP="${3:-4}"
LAUNCHERS="${LOG%.log}.launchers"
INDEX_CAP=4096   # distinct launchers; a runaway comm cannot grow the index forever

mkdir -p "${LOG%/*}"

launcher_key() {   # sets REPLY: "<…> pcomm=X gpcomm=Y" → "X gpcomm=Y", (digits) normalised
  REPLY="${1#* pcomm=}"
  REPLY="${REPLY//\(+([0-9])\)/(N)}"
}

declare -A seen=()
if [ -f "$LAUNCHERS" ]; then
  while IFS= read -r l; do launcher_key "$l"; seen["$REPLY"]=1; done < "$LAUNCHERS"
else
  # First start: seed the index from whatever history LOG already holds,
  # oldest generation first, so a first sighting keeps its original date.
  for ((g = KEEP; g >= 0; g--)); do
    f="$LOG"; [ "$g" -gt 0 ] && f="$LOG.$g"
    [ -f "$f" ] || continue
    while IFS= read -r l; do
      [[ $l == *' SYNC-EXEC '* ]] || continue
      launcher_key "$l"
      [ -n "${seen[$REPLY]+x}" ] && continue
      seen["$REPLY"]=1
      printf '%s\n' "$l" >> "$LAUNCHERS"
    done < "$f"
  done
fi

size="$(stat -c %s "$LOG" 2>/dev/null || echo 0)"

rotate() {
  local i
  for ((i = KEEP - 1; i >= 1; i--)); do
    [ -e "$LOG.$i" ] && mv -f "$LOG.$i" "$LOG.$((i + 1))"
  done
  mv -f "$LOG" "$LOG.1"
  size=0
}

while IFS= read -r line; do
  printf '%s\n' "$line"
  [[ $line == *' SYNC-EXEC '* ]] || continue
  if (( size > 0 && size + ${#line} + 1 > MAX )); then rotate; fi
  # Open-append-close per line: survives the file being moved or deleted under us.
  printf '%s\n' "$line" >> "$LOG" && size=$(( size + ${#line} + 1 ))
  launcher_key "$line"
  if [ -z "${seen[$REPLY]+x}" ] && (( ${#seen[@]} < INDEX_CAP )); then
    seen["$REPLY"]=1
    printf '%s\n' "$line" >> "$LAUNCHERS"
  fi
done
