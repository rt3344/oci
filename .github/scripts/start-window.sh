#!/usr/bin/env bash
# R3978: pure automatic-start window for CI (CST / UTC+8, no DST).
#
# Operator policy (2026-12-21): automatic CI starts must avoid CST
# 23:00-08:00 and 12:00-14:00. Allowed intervals are CST 08:00-12:00 and
# 14:00-23:00. Boundaries: 08:00 and 14:00 are allowed; 12:00 and 23:00 are
# blocked. Only automatic starts are gated here; manual UI dispatches and
# Telegram /start wake are explicit user overrides handled by callers.
#
# Usage:
#   start-window.sh [--now EPOCH]
#
# Output is key=value on stdout; exit 0 is a completed decision (allowed or
# blocked). Invalid arguments/settings exit non-zero so callers fail closed.
# Keys:
#   allowed=true|false
#   status=allowed|blocked
#   now=<epoch>
#   now_cst=<YYYY-MM-DD HH:MM CST>
#   next_at=<epoch of next allowed opening when blocked; 0 when allowed>
#   next_at_cst=<YYYY-MM-DD HH:MM CST when blocked; empty when allowed>
#   window=CST 08:00-12:00,14:00-23:00
#   reason=<single-line human-readable reason>
set -uo pipefail

NOW=""
NOW_SET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --now)
      if [ $# -lt 2 ]; then
        echo "start-window: --now requires an EPOCH value" >&2
        echo "error=missing_now"
        exit 64
      fi
      NOW="$2"
      NOW_SET=1
      shift 2
      ;;
    -h|--help)
      printf 'usage: start-window.sh [--now EPOCH]\n'
      exit 0
      ;;
    *)
      echo "start-window: unknown argument: $1" >&2
      echo "error=invalid_argument"
      exit 64
      ;;
  esac
done

if [ "$NOW_SET" = "0" ]; then
  NOW="$(date +%s)"
fi
case "$NOW" in
  ''|*[!0-9]*)
    echo "error=invalid_now"
    exit 64
    ;;
esac
# Strip leading zeros so arithmetic below is base-10 (e.g. 08 -> 8, not octal).
NOW=$((10#$NOW))

CST_OFFSET=28800
DAY_SECONDS=86400
MORNING_OPEN=28800   # 08:00 CST
MORNING_CLOSE=43200  # 12:00 CST
AFTERNOON_OPEN=50400 # 14:00 CST
EVENING_CLOSE=82800  # 23:00 CST

SEC=$(( (NOW + CST_OFFSET) % DAY_SECONDS ))
if [ "$SEC" -lt 0 ]; then SEC=$((SEC + DAY_SECONDS)); fi

fmt_cst() {
  local epoch="$1"
  date -u -d "@$((epoch + CST_OFFSET))" '+%Y-%m-%d %H:%M' 2>/dev/null || true
}

NOW_CST="$(fmt_cst "$NOW")"
NOW_CST="${NOW_CST:+$NOW_CST CST}"
WINDOW="CST 08:00-12:00,14:00-23:00"

if { [ "$SEC" -ge "$MORNING_OPEN" ] && [ "$SEC" -lt "$MORNING_CLOSE" ]; } \
   || { [ "$SEC" -ge "$AFTERNOON_OPEN" ] && [ "$SEC" -lt "$EVENING_CLOSE" ]; }; then
  ALLOWED=true
  STATUS=allowed
  NEXT_AT=0
  NEXT_CST=""
  REASON="在自动启动允许时段（CST 08:00-12:00 / 14:00-23:00）"
else
  ALLOWED=false
  STATUS=blocked
  if [ "$SEC" -lt "$MORNING_OPEN" ]; then
    NEXT_AT=$((NOW + (MORNING_OPEN - SEC)))
  elif [ "$SEC" -lt "$AFTERNOON_OPEN" ]; then
    NEXT_AT=$((NOW + (AFTERNOON_OPEN - SEC)))
  else
    NEXT_AT=$((NOW + (DAY_SECONDS - SEC + MORNING_OPEN)))
  fi
  NEXT_CST="$(fmt_cst "$NEXT_AT")"
  NEXT_CST="${NEXT_CST:+$NEXT_CST CST}"
  REASON="自动启动禁止时段（CST 23:00-08:00 / 12:00-14:00），下一次允许启动：${NEXT_CST:-$NEXT_AT}"
fi

printf 'allowed=%s\n' "$ALLOWED"
printf 'status=%s\n' "$STATUS"
printf 'now=%s\n' "$NOW"
printf 'now_cst=%s\n' "$NOW_CST"
printf 'next_at=%s\n' "$NEXT_AT"
printf 'next_at_cst=%s\n' "$NEXT_CST"
printf 'window=%s\n' "$WINDOW"
printf 'reason=%s\n' "$REASON"
exit 0
