#!/usr/bin/env bash
# R3978/R3989: pure automatic-start window for CI (CST / UTC+8, no DST).
#
# Automatic CI starts must stay inside the configured CST intervals.
# CI_AUTO_START_WINDOW_CST is a comma-separated list of HH:MM-HH:MM intervals
# within one day; the fallback default below is the single source of truth.
# Boundaries are half-open [start, end): 08:00 and 14:00 are allowed, 12:00
# and 23:00 are blocked. Only automatic starts are gated here; manual UI
# dispatches and Telegram /start wake are explicit user overrides handled by
# callers. Invalid configuration fails closed (non-zero exit).
#
# Usage:
#   start-window.sh [--now EPOCH]
#   start-window.sh wait-reason [--resume-at EPOCH]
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
#
# wait-reason prints the stop-card window hold reason for the normalized
# configuration (with an optional formatted resume hint) and exits 0.
set -uo pipefail

DEFAULT_WINDOW_CST="08:00-12:00,14:00-23:00"
CST_OFFSET=28800
DAY_SECONDS=86400

CMD="window"
if [ "${1:-}" = "wait-reason" ]; then
  CMD="wait-reason"
  shift
fi

NOW=""
NOW_SET=0
RESUME_AT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --now)
      if [ "$CMD" != "window" ]; then
        echo "start-window: --now is only valid for window checks" >&2
        echo "error=invalid_argument"
        exit 64
      fi
      if [ $# -lt 2 ]; then
        echo "start-window: --now requires an EPOCH value" >&2
        echo "error=missing_now"
        exit 64
      fi
      NOW="$2"
      NOW_SET=1
      shift 2
      ;;
    --resume-at)
      if [ "$CMD" != "wait-reason" ]; then
        echo "start-window: --resume-at is only valid for wait-reason" >&2
        echo "error=invalid_argument"
        exit 64
      fi
      if [ $# -lt 2 ]; then
        echo "start-window: --resume-at requires an EPOCH value" >&2
        echo "error=missing_resume_at"
        exit 64
      fi
      RESUME_AT="$2"
      shift 2
      ;;
    -h|--help)
      printf 'usage: start-window.sh [--now EPOCH] | start-window.sh wait-reason [--resume-at EPOCH]\n'
      exit 0
      ;;
    *)
      echo "start-window: unknown argument: $1" >&2
      echo "error=invalid_argument"
      exit 64
      ;;
  esac
done

err_window() {
  echo "start-window: invalid CI_AUTO_START_WINDOW_CST: $WINDOW_RAW" >&2
  echo "error=invalid_window"
  exit 64
}

parse_hhmm() {
  local t="$1" hh mm
  hh="${t%%:*}"
  mm="${t##*:}"
  hh=$((10#$hh))
  mm=$((10#$mm))
  printf '%d' $((hh * 3600 + mm * 60))
}

fmt_hhmm() {
  local s="$1"
  printf '%02d:%02d' $((s / 3600)) $(((s % 3600) / 60))
}

WINDOW_RAW="${CI_AUTO_START_WINDOW_CST:-$DEFAULT_WINDOW_CST}"
WIN_RE='^([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9](,([01][0-9]|2[0-3]):[0-5][0-9]-([01][0-9]|2[0-3]):[0-5][0-9])*$'
if ! [[ "$WINDOW_RAW" =~ $WIN_RE ]]; then
  err_window
fi

IFS=',' read -r -a WINDOW_PARTS <<< "$WINDOW_RAW"
ROWS=""
for part in "${WINDOW_PARTS[@]}"; do
  a="${part%%-*}"
  b="${part#*-}"
  a_sec="$(parse_hhmm "$a")"
  b_sec="$(parse_hhmm "$b")"
  if [ "$a_sec" -ge "$b_sec" ]; then
    err_window
  fi
  ROWS+="$a_sec $b_sec $a $b"$'\n'
done

SORTED_ROWS="$(printf '%s' "$ROWS" | sort -n -k1,1)"
WIN_START=()
WIN_END=()
WIN_TEXT=()
while read -r a_sec b_sec a b; do
  [ -n "${a_sec:-}" ] || continue
  if [ "${#WIN_END[@]}" -gt 0 ] && [ "$a_sec" -lt "${WIN_END[${#WIN_END[@]}-1]}" ]; then
    err_window
  fi
  WIN_START+=("$a_sec")
  WIN_END+=("$b_sec")
  WIN_TEXT+=("$a-$b")
done <<< "$SORTED_ROWS"
[ "${#WIN_START[@]}" -gt 0 ] || err_window

WIN_COMMA=""
WIN_SLASH=""
for t in "${WIN_TEXT[@]}"; do
  WIN_COMMA="${WIN_COMMA:+$WIN_COMMA,}$t"
  WIN_SLASH="${WIN_SLASH:+$WIN_SLASH / }$t"
done
WINDOW="CST $WIN_COMMA"

fmt_cst() {
  local epoch="$1"
  date -u -d "@$((epoch + CST_OFFSET))" '+%Y-%m-%d %H:%M' 2>/dev/null || true
}

if [ "$CMD" = "wait-reason" ]; then
  HINT=""
  case "$RESUME_AT" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$RESUME_AT" -gt 0 ]; then
        HINT=$(TZ="${TG_TZ:-Asia/Shanghai}" date -d "@$RESUME_AT" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || true)
      fi
      ;;
  esac
  printf '不在允许自动启动时段（CST %s）' "$WIN_SLASH"
  [ -z "$HINT" ] || printf '，下次允许：%s' "$HINT"
  printf '\n'
  exit 0
fi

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

SEC=$(( (NOW + CST_OFFSET) % DAY_SECONDS ))
if [ "$SEC" -lt 0 ]; then SEC=$((SEC + DAY_SECONDS)); fi

# Forbidden intervals are the complement of the allowed windows: the
# overnight wrap first, then the gaps between consecutive allowed windows.
BLOCK_TEXT=()
LAST_IDX=$(( ${#WIN_END[@]} - 1 ))
BLOCK_TEXT+=("$(fmt_hhmm "${WIN_END[$LAST_IDX]}")-$(fmt_hhmm "${WIN_START[0]}")")
for ((i=0; i<LAST_IDX; i++)); do
  if [ "${WIN_END[$i]}" -lt "${WIN_START[$((i+1))]}" ]; then
    BLOCK_TEXT+=("$(fmt_hhmm "${WIN_END[$i]}")-$(fmt_hhmm "${WIN_START[$((i+1))]}")")
  fi
done
BLOCK_SLASH=""
for t in "${BLOCK_TEXT[@]}"; do
  BLOCK_SLASH="${BLOCK_SLASH:+$BLOCK_SLASH / }$t"
done

NOW_CST="$(fmt_cst "$NOW")"
NOW_CST="${NOW_CST:+$NOW_CST CST}"

ALLOWED=false
for ((i=0; i<${#WIN_START[@]}; i++)); do
  if [ "$SEC" -ge "${WIN_START[$i]}" ] && [ "$SEC" -lt "${WIN_END[$i]}" ]; then
    ALLOWED=true
    break
  fi
done

if [ "$ALLOWED" = "true" ]; then
  STATUS=allowed
  NEXT_AT=0
  NEXT_CST=""
  REASON="在自动启动允许时段（CST ${WIN_SLASH}）"
else
  STATUS=blocked
  NEXT_AT=0
  for ((i=0; i<${#WIN_START[@]}; i++)); do
    if [ "${WIN_START[$i]}" -gt "$SEC" ]; then
      NEXT_AT=$((NOW + (WIN_START[$i] - SEC)))
      break
    fi
  done
  if [ "$NEXT_AT" -eq 0 ]; then
    NEXT_AT=$((NOW + (DAY_SECONDS - SEC + WIN_START[0])))
  fi
  NEXT_CST="$(fmt_cst "$NEXT_AT")"
  NEXT_CST="${NEXT_CST:+$NEXT_CST CST}"
  REASON="自动启动禁止时段（CST ${BLOCK_SLASH}），下一次允许启动：${NEXT_CST:-$NEXT_AT}"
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
