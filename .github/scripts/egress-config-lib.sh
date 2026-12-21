#!/usr/bin/env bash
# R3997: single source for egress selection/preflight/hot-switch defaults and
# normalization.
#
# Pure constants + functions only (no shell options, no I/O). Source this from
# egress-lib.sh and the standalone preflight/run scripts so that:
#   - the workflows pass repository variables through with no fallback literals;
#   - every unset/invalid value lands on the same default everywhere;
#   - invalid preflight modes keep each caller's existing fail-open/fail-closed
#     semantics (selector warns and uses path, hot switch refuses to switch,
#     extra lanes fall back to path).

DEFAULT_EGRESS_BLACKLIST_IPV6_PREFIX=24
DEFAULT_EGRESS_CANDIDATE_SHUFFLE=1
DEFAULT_EGRESS_RELAY_SAMPLE_MODE=full-random
DEFAULT_EGRESS_RELAY_SAMPLE_SIZE=220
DEFAULT_EGRESS_SELECT_PREFLIGHT_TIMEOUT=20
DEFAULT_EGRESS_HOT_SWITCH_PREFLIGHT_TIMEOUT=8
DEFAULT_EGRESS_PREFLIGHT_MODE=path
DEFAULT_EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate
DEFAULT_EGRESS_EXTRA_PREFLIGHT_MODE=path
DEFAULT_EGRESS_EXTRA_ROTATE_PREFLIGHT_MODE=zengate
DEFAULT_EGRESS_HOT_SWITCH_MAX=3
DEFAULT_EGRESS_HOT_SWITCH_TIMEOUT=180
DEFAULT_EGRESS_SHORT_RETRY_MAX=300
DEFAULT_EGRESS_ROTATE_PARALLEL=3
DEFAULT_EGRESS_ROTATE_PRIORITY_MAX=20
DEFAULT_EGRESS_STOP_DRAIN_MAX=60
DEFAULT_EGRESS_STOP_DRAIN_MIN=10
DEFAULT_EGRESS_STOP_DRAIN_POLL=2
DEFAULT_EGRESS_WATCH_RECHECK=300
DEFAULT_EGRESS_WALL_WINDOW=600
DEFAULT_EGRESS_WALL_SWITCH=1
DEFAULT_EGRESS_QUOTA_PROBE=1
DEFAULT_EGRESS_QUOTA_PROBE_TIMEOUT=15
DEFAULT_EGRESS_QUOTA_PROBE_START_TIMEOUT=30

# egress_uint_allow_zero <raw> <default>
# Unsigned integer, including 0; empty/non-numeric falls back to <default>.
egress_uint_allow_zero() {
  local raw="${1:-}" default="$2"
  case "$raw" in
    ''|*[!0-9]*) raw="$default" ;;
  esac
  printf '%s' "$raw"
}

# egress_uint_positive <raw> <default>
# Unsigned integer >= 1; empty/non-numeric/0 falls back to <default>.
egress_uint_positive() {
  local raw="${1:-}" default="$2"
  case "$raw" in
    ''|*[!0-9]*) raw="$default" ;;
  esac
  [ "$raw" -gt 0 ] 2>/dev/null || raw="$default"
  printf '%s' "$raw"
}

egress_ipv6_prefix() {
  local raw="${1:-}" prefix="$DEFAULT_EGRESS_BLACKLIST_IPV6_PREFIX"
  case "$raw" in ''|*[!0-9]*) raw="$prefix" ;; esac
  [ "$raw" -ge 1 ] 2>/dev/null && [ "$raw" -le 128 ] 2>/dev/null || raw="$prefix"
  printf '%s' "$raw"
}

# EGRESS_CANDIDATE_SHUFFLE=0 disables; every other value (including invalid)
# keeps the historical default-on behavior.
egress_candidate_shuffle_enabled() {
  if [ "${1:-}" = "0" ]; then printf '0'; else printf '1'; fi
}

egress_relay_sample_mode() {
  case "${1:-}" in
    head|full-random) printf '%s' "$1" ;;
    *) printf '%s' "$DEFAULT_EGRESS_RELAY_SAMPLE_MODE" ;;
  esac
}

egress_relay_sample_size() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_RELAY_SAMPLE_SIZE"
}

egress_preflight_mode_valid() {
  case "${1:-}" in
    path|zengate|curl) return 0 ;;
    *) return 1 ;;
  esac
}

egress_preflight_mode() {
  if egress_preflight_mode_valid "${1:-}"; then
    printf '%s' "$1"
  else
    printf '%s' "$DEFAULT_EGRESS_PREFLIGHT_MODE"
  fi
}

# Hot-switch mode defaults empty to zengate, and is fail-closed on any other
# invalid value: return 1 with no output so egress-rotate.sh can log the raw
# value and exit 64.
egress_hot_switch_preflight_mode() {
  local raw="${1:-}"
  [ -n "$raw" ] || raw="$DEFAULT_EGRESS_HOT_SWITCH_PREFLIGHT_MODE"
  if egress_preflight_mode_valid "$raw"; then
    printf '%s' "$raw"
  else
    return 1
  fi
}

egress_extra_preflight_mode() {
  if egress_preflight_mode_valid "${1:-}"; then
    printf '%s' "$1"
  else
    printf '%s' "$DEFAULT_EGRESS_EXTRA_PREFLIGHT_MODE"
  fi
}

# Extra-lane rotation defaults to zengate; an explicit empty value keeps that
# default, while an invalid value falls through to path (matching the selector
# script's own normalization).
egress_extra_rotate_preflight_mode() {
  local raw="${1:-}"
  [ -n "$raw" ] || raw="$DEFAULT_EGRESS_EXTRA_ROTATE_PREFLIGHT_MODE"
  case "$raw" in
    path|zengate|curl) printf '%s' "$raw" ;;
    *) printf '%s' "$DEFAULT_EGRESS_EXTRA_PREFLIGHT_MODE" ;;
  esac
}

egress_hot_switch_env_on() {
  case "${1:-}" in
    1|true|TRUE|yes|YES|on|ON) printf '1' ;;
    *) printf '0' ;;
  esac
}

egress_hot_switch_max() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_HOT_SWITCH_MAX"
}

egress_hot_switch_timeout() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_HOT_SWITCH_TIMEOUT"
}

egress_short_retry_max() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_SHORT_RETRY_MAX"
}

egress_select_preflight_timeout() {
  egress_uint_positive "${1:-}" "$DEFAULT_EGRESS_SELECT_PREFLIGHT_TIMEOUT"
}

egress_hot_switch_preflight_timeout() {
  egress_uint_positive "${1:-}" "$DEFAULT_EGRESS_HOT_SWITCH_PREFLIGHT_TIMEOUT"
}

egress_rotate_parallel() {
  local raw="${1:-}"
  case "$raw" in ''|*[!0-9]*) raw="$DEFAULT_EGRESS_ROTATE_PARALLEL" ;; esac
  [ "$raw" -ge 1 ] 2>/dev/null || raw=1
  [ "$raw" -le 8 ] 2>/dev/null || raw=8
  printf '%s' "$raw"
}

egress_rotate_priority_max() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_ROTATE_PRIORITY_MAX"
}

egress_stop_drain_max() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_STOP_DRAIN_MAX"
}

egress_stop_drain_min() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_STOP_DRAIN_MIN"
}

egress_stop_drain_poll() {
  egress_uint_positive "${1:-}" "$DEFAULT_EGRESS_STOP_DRAIN_POLL"
}

egress_watch_recheck_seconds() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_WATCH_RECHECK"
}

egress_wall_window_seconds() {
  egress_uint_allow_zero "${1:-}" "$DEFAULT_EGRESS_WALL_WINDOW"
}

egress_wall_switch() {
  case "${1:-}" in
    0|1) printf '%s' "$1" ;;
    *) printf '%s' "$DEFAULT_EGRESS_WALL_SWITCH" ;;
  esac
}

# Only exact "0" disables the quota probe; unset/invalid keep it enabled.
egress_quota_probe_enabled() {
  if [ "${1:-}" = "0" ]; then printf '0'; else printf '%s' "$DEFAULT_EGRESS_QUOTA_PROBE"; fi
}

# Non-numeric/empty falls back to 15; every numeric value below 10 clamps to 10
# because zengate rejects REQUEST_TIMEOUT_MS below 10000.
egress_quota_probe_timeout() {
  local raw="${1:-}"
  case "$raw" in
    ''|*[!0-9]*) raw="$DEFAULT_EGRESS_QUOTA_PROBE_TIMEOUT" ;;
  esac
  [ "$raw" -lt 10 ] 2>/dev/null && raw=10
  printf '%s' "$raw"
}

egress_quota_probe_start_timeout() {
  egress_uint_positive "${1:-}" "$DEFAULT_EGRESS_QUOTA_PROBE_START_TIMEOUT"
}
