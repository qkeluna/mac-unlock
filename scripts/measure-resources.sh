#!/usr/bin/env bash
# Launches the built app, lets it settle, then measures its CPU and memory use
# and fails if they exceed a budget. Used in CI; also handy locally:
#
#   ./scripts/measure-resources.sh [seconds] [path/to/ProximityLock.app]
#
# Budgets can be overridden: MAX_CPU_PERCENT=1 MAX_RSS_MB=60
set -euo pipefail

DURATION="${1:-30}"
APP="${2:-build/ProximityLock.app}"
MAX_CPU_PERCENT="${MAX_CPU_PERCENT:-1.0}"
MAX_RSS_MB="${MAX_RSS_MB:-60}"

# "[[hh:]mm:]ss.cc" -> seconds
cpu_seconds() {
  awk -F: '{ s = 0; for (i = 1; i <= NF; i++) s = s * 60 + $i; printf "%.2f", s }' <<<"$1"
}

"$APP/Contents/MacOS/ProximityLock" >/dev/null 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true' EXIT

echo "▸ Launched ProximityLock (pid $PID), settling for 5 s…"
sleep 5
kill -0 $PID 2>/dev/null || { echo "✗ App exited during startup"; exit 1; }

start_cpu=$(cpu_seconds "$(ps -o time= -p $PID | tr -d ' ')")
peak_rss_kb=0
for _ in $(seq 1 "$DURATION"); do
  rss_kb=$(ps -o rss= -p $PID | tr -d ' ')
  (( rss_kb > peak_rss_kb )) && peak_rss_kb=$rss_kb
  sleep 1
done
end_cpu=$(cpu_seconds "$(ps -o time= -p $PID | tr -d ' ')")

avg_cpu=$(awk -v a="$start_cpu" -v b="$end_cpu" -v d="$DURATION" 'BEGIN { printf "%.2f", (b - a) / d * 100 }')
peak_rss_mb=$(awk -v k="$peak_rss_kb" 'BEGIN { printf "%.1f", k / 1024 }')
threads=$(ps -M -p $PID | tail -n +2 | wc -l | tr -d ' ')

footprint_line=""
if command -v footprint >/dev/null; then
  footprint_line=$(footprint -p $PID 2>/dev/null | grep -iE "phys_footprint:|Footprint:" | head -1 | sed 's/^ *//') || true
fi

echo
echo "── ProximityLock resource use over ${DURATION} s ──"
echo "  Average CPU:   ${avg_cpu} %   (budget ${MAX_CPU_PERCENT} %)"
echo "  Peak RSS:      ${peak_rss_mb} MB  (budget ${MAX_RSS_MB} MB)"
[[ -n "$footprint_line" ]] && echo "  ${footprint_line}"
echo "  Threads:       ${threads}"
echo "  Wakeups/power: $(top -l 2 -s 3 -pid $PID -stats idlew,power 2>/dev/null | tail -1 | tr -s ' ')  (idle wakeups, energy impact)"

fail=0
awk -v v="$avg_cpu" -v m="$MAX_CPU_PERCENT" 'BEGIN { exit !(v > m) }' && { echo "✗ CPU over budget"; fail=1; }
awk -v v="$peak_rss_mb" -v m="$MAX_RSS_MB" 'BEGIN { exit !(v > m) }' && { echo "✗ Memory over budget"; fail=1; }
(( fail == 0 )) && echo "✓ Within budget"
exit $fail
