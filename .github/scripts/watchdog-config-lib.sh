#!/usr/bin/env bash
# R3996: single source for CI watchdog defaults and normalization.
#
# Pure constants + functions only (no shell options, no I/O). Source this from
# egress-watch.sh, idle-session-check.sh, no-progress-check.sh,
# no-output-check.sh and run-opencode.sh so that:
#   - the workflows pass repository variables through with no numeric fallback;
#   - every unset/invalid value lands on the same default everywhere;
#   - stop thresholds accept 0 (disable) while polls must be >= 1.

DEFAULT_CI_IDLE_STOP_SECONDS=300
DEFAULT_CI_IDLE_POLL_SECONDS=60
DEFAULT_NO_PROGRESS_STOP_SECONDS=900
DEFAULT_NO_PROGRESS_POLL_SECONDS=60
DEFAULT_NO_OUTPUT_STOP_SECONDS=900
DEFAULT_NO_OUTPUT_POLL_SECONDS=60

# watchdog_uint_allow_zero <raw> <default>
# Unsigned integer, including 0; empty/non-numeric falls back to <default>.
watchdog_uint_allow_zero() {
  local raw="${1:-}" default="$2"
  case "$raw" in
    ''|*[!0-9]*) raw="$default" ;;
  esac
  printf '%s' "$raw"
}

# watchdog_uint_positive <raw> <default>
# Unsigned integer >= 1; empty/non-numeric/0 falls back to <default>.
watchdog_uint_positive() {
  local raw="${1:-}" default="$2"
  case "$raw" in
    ''|*[!0-9]*) raw="$default" ;;
  esac
  [ "$raw" -gt 0 ] 2>/dev/null || raw="$default"
  printf '%s' "$raw"
}

watchdog_idle_stop_seconds() {
  watchdog_uint_allow_zero "${1:-}" "$DEFAULT_CI_IDLE_STOP_SECONDS"
}
watchdog_idle_poll_seconds() {
  watchdog_uint_positive "${1:-}" "$DEFAULT_CI_IDLE_POLL_SECONDS"
}
watchdog_no_progress_stop_seconds() {
  watchdog_uint_allow_zero "${1:-}" "$DEFAULT_NO_PROGRESS_STOP_SECONDS"
}
watchdog_no_progress_poll_seconds() {
  watchdog_uint_positive "${1:-}" "$DEFAULT_NO_PROGRESS_POLL_SECONDS"
}
watchdog_no_output_stop_seconds() {
  watchdog_uint_allow_zero "${1:-}" "$DEFAULT_NO_OUTPUT_STOP_SECONDS"
}
watchdog_no_output_poll_seconds() {
  watchdog_uint_positive "${1:-}" "$DEFAULT_NO_OUTPUT_POLL_SECONDS"
}
