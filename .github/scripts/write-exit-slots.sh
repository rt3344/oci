#!/usr/bin/env bash
# R3780: publish the **whole** egress pool to the bridge.
#
# R3770 published only canonical + lane 1. The bridge now assigns one lane per
# session (canonical included), so it needs a table with every declared lane:
# ready lanes are `available:true`; lanes the pool manager has not provisioned
# yet stay `available:false` with a machine-readable reason. The bridge uses
# those reasons to decide between "request a new lane", "wait", and "pool
# exhausted" (`v2lib/exit-pool.ts`).
#
# Sources of truth (no network here):
#   $EGRESS_STATE_FILE                     canonical 8089 selection
#   $EGRESS_STATE_DIR/slots/<lane>/upstream, exit-proxy.json
#   $EGRESS_STATE_DIR/quota-blocked.txt    run's quota-limited exits (R3789)
#   $HOME/.config/opencode/exit-lane-requests/lane-<lane>.json  (bridge requests)
#   $EGRESS_STATE_DIR/slots/<lane>/{provisioning,select-failed} (manager markers)
#
# This script is called by run-opencode.sh at startup and by
# exit-pool-manager.sh after every pool change. It is safe to run at any time:
# the write is atomic and readers (the bridge) see either the old or new table.
set -uo pipefail

_src="${BASH_SOURCE[0]}"
case "$_src" in
  */*) _src_dir="${_src%/*}"; _src_dir="${_src_dir:-/}" ;;
  *) _src_dir="." ;;
esac
case "$_src_dir" in
  /*) SCRIPT_DIR="$_src_dir" ;;
  *) SCRIPT_DIR="$PWD/$_src_dir" ;;
esac
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
STATE_DIR="${HOME}/.config/opencode"
SLOTS_FILE="$STATE_DIR/exit-slots.json"
EGRESS_STATE_DIR="${EGRESS_STATE_DIR:-$RUNNER_TEMP/egress}"
EGRESS_STATE_FILE="${EGRESS_STATE_FILE:-$STATE_DIR/exit-proxy.json}"
REQUEST_DIR="$STATE_DIR/exit-lane-requests"

EXTRA_LANES="${EGRESS_EXTRA_LANES:-16}"
case "$EXTRA_LANES" in ''|*[!0-9]*) EXTRA_LANES=16 ;; esac
[ "$EXTRA_LANES" -gt 32 ] && EXTRA_LANES=32
BASE_PORT="${EGRESS_EXTRA_BASE_PORT:-8101}"
case "$BASE_PORT" in ''|*[!0-9]*) BASE_PORT=8101 ;; esac

# R3789: a lane whose upstream/egress was already marked quota-limited by this
# run must not stay `available:true`. The allocator would otherwise keep
# handing new sessions to an exit that can only answer 429 again.
QUOTA_BLOCKED_FILE="$EGRESS_STATE_DIR/quota-blocked.txt"
# shellcheck source=egress-lib.sh
. "$SCRIPT_DIR/egress-lib.sh"
# R4009: load the run's quota list once instead of forking grep for every lane.
declare -A QUOTA_BLOCKED=()
if [ -r "$QUOTA_BLOCKED_FILE" ]; then
  while IFS= read -r _qb_line || [ -n "$_qb_line" ]; do
    [ -n "$_qb_line" ] && QUOTA_BLOCKED["$_qb_line"]=1
  done < "$QUOTA_BLOCKED_FILE"
fi
unset _qb_line
quota_blocked() { [ -n "${QUOTA_BLOCKED[$1]+x}" ]; }
quota_blocked_slot() { # <upstream> <egress>
  local up="${1:-}" eg="${2:-}" key
  [ -n "$up" ] && quota_blocked "$up" && return 0
  [ -n "$eg" ] || return 1
  quota_blocked "$eg" && return 0
  # Plain IPv4 normalizes to itself, already checked above. Only IPv6 (and
  # bracketed/zoned forms) need the prefix key normalization (R3154).
  case "$eg" in
    *:*|*\[*|*%*) ;;
    *) return 1 ;;
  esac
  key=$(egress_bl_egress_key "$eg" 2>/dev/null || true)
  [ -n "$key" ] && quota_blocked "$key"
}

# The one gateway process listens on every lane port. Its lane-1 health probe
# proves the process is alive; per-lane upstream files then decide readiness.
# Tests set EGRESS_GATEWAY_HEALTHCHECK=0 to avoid needing a listener.
gateway_live() {
  [ "${EGRESS_GATEWAY_HEALTHCHECK:-1}" = "0" ] && return 0
  curl -fsS -m 2 "http://127.0.0.1:${BASE_PORT}/__egress_health" 2>/dev/null \
    | jq -e '.ok == true and .lane == 1' >/dev/null 2>&1
}

printf -v NOW '%(%s)T' -1
fresh_marker() { # <path> <max-age-seconds>
  local f="$1" max="$2" mt
  [ -e "$f" ] || return 1
  mt=$(stat -c %Y "$f" 2>/dev/null) || return 1
  [ $((NOW - mt)) -lt "$max" ]
}

# R4009: build the slot table with one jq pass instead of 2-3 jq forks per
# lane; values come from trusted JSON fields and are escaped for JSON output.
json_escape_var() { # <value> <dest-var>
  local __s="$1" __ch __i __out=""
  __s=${__s//\\/\\\\}
  __s=${__s//\"/\\\"}
  __s=${__s//$'\t'/\\t}
  __s=${__s//$'\n'/\\n}
  __s=${__s//$'\r'/\\r}
  __s=${__s//$'\b'/\\b}
  __s=${__s//$'\f'/\\f}
  if [[ "$__s" == *[[:cntrl:]]* ]]; then
    for ((__i = 0; __i < ${#__s}; __i++)); do
      __ch="${__s:__i:1}"
      if [[ "$__ch" == [[:cntrl:]] ]]; then
        printf -v __ch '\\u%04x' "'$__ch"
      fi
      __out+="$__ch"
    done
    __s="$__out"
  fi
  printf -v "$2" '%s' "$__s"
}

GATEWAY_OK=0
gateway_live && GATEWAY_OK=1

mkdir -p "$STATE_DIR" 2>/dev/null || exit 1
tmp="$SLOTS_FILE.tmp.$$"
trap 'rm -f "$tmp"' EXIT

# R4029: load canonical + every slot exit-proxy in one jq pass. A corrupt
# file falls back to the old per-file tolerant reader below.
canon_kind=unknown; canon_up=unknown; canon_egress=unknown; canon_direct=unknown
declare -A _SLOT_KIND=() _SLOT_EGRESS=() _SLOT_DIRECT=()
_state_files=()
[ -s "$EGRESS_STATE_FILE" ] && _state_files+=("$EGRESS_STATE_FILE")
for ((_l=1; _l<=EXTRA_LANES; _l++)); do
  _sf="$EGRESS_STATE_DIR/slots/$_l/exit-proxy.json"
  [ -s "$_sf" ] && _state_files+=("$_sf")
done
if [ "${#_state_files[@]}" -gt 0 ]; then
  if _state_dump=$(jq -r --arg canon "$EGRESS_STATE_FILE" '
      input_filename as $fn
      | if $fn == $canon then
          ["c", (.kind // "unknown"), (.upstream // "unknown"),
           (.egress_ip // "unknown"), (.direct_ip // "unknown")] | @tsv
        else
          [($fn | split("/") | .[-2]), (.kind // ""), (.upstream // ""),
           (.egress_ip // ""), (.direct_ip // "")] | @tsv
        end
    ' "${_state_files[@]}" 2>/dev/null); then
    while IFS=$'\t' read -r _sid _sk _sup _seg _sdi; do
      [ -n "$_sid" ] || continue
      if [ "$_sid" = "c" ]; then
        canon_kind="$_sk"; canon_up="$_sup"; canon_egress="$_seg"; canon_direct="$_sdi"
      else
        _SLOT_KIND["$_sid"]="$_sk"
        _SLOT_EGRESS["$_sid"]="$_seg"
        _SLOT_DIRECT["$_sid"]="$_sdi"
      fi
    done <<< "$_state_dump"
  else
    # One unreadable/corrupt slot file must not hide the others.
    if [ -s "$EGRESS_STATE_FILE" ]; then
      { IFS= read -r canon_kind; IFS= read -r canon_up; IFS= read -r canon_egress; IFS= read -r canon_direct; } \
        < <(jq -r '.kind // "unknown", .upstream // "unknown", .egress_ip // "unknown", .direct_ip // "unknown"' "$EGRESS_STATE_FILE" 2>/dev/null)
      canon_kind="${canon_kind:-unknown}"
      canon_up="${canon_up:-unknown}"
      canon_egress="${canon_egress:-unknown}"
      canon_direct="${canon_direct:-unknown}"
    fi
    for ((_l=1; _l<=EXTRA_LANES; _l++)); do
      _sf="$EGRESS_STATE_DIR/slots/$_l/exit-proxy.json"
      [ -s "$_sf" ] || continue
      _sk=""; _seg=""; _sdi=""
      { IFS= read -r _sk; IFS= read -r _seg; IFS= read -r _sdi; } \
        < <(jq -r '.kind // "", .egress_ip // "", .direct_ip // ""' "$_sf" 2>/dev/null)
      _SLOT_KIND["$_l"]="$_sk"
      _SLOT_EGRESS["$_l"]="$_seg"
      _SLOT_DIRECT["$_l"]="$_sdi"
    done
  fi
fi

{
  TZ=UTC0 printf -v _now_iso '%(%Y-%m-%dT%H:%M:%SZ)T' "$NOW"
  printf '{"updated_at":"%s","slots":[' "$_now_iso"
  _first_slot=1
  json_escape_var "$canon_kind" _esc_kind
  json_escape_var "$canon_up" _esc_up
  json_escape_var "$canon_egress" _esc_egress
  json_escape_var "$canon_direct" _esc_direct
  printf '{"lane":0,"provider":"opencode","port":8089,"available":true,"kind":"%s","upstream":"%s","egress_ip":"%s","direct_ip":"%s"}' \
    "$_esc_kind" "$_esc_up" "$_esc_egress" "$_esc_direct"
  _first_slot=0

  lane=1
  while [ "$lane" -le "$EXTRA_LANES" ]; do
    port=$((BASE_PORT + lane - 1))
    provider="opencode-x${lane}"
    slot_dir="$EGRESS_STATE_DIR/slots/$lane"
    slot_up=""
    if [ -s "$slot_dir/upstream" ]; then
      IFS= read -r slot_up < "$slot_dir/upstream" || true
    fi
    slot_kind="${_SLOT_KIND["$lane"]:-}"
    slot_egress="${_SLOT_EGRESS["$lane"]:-}"
    slot_direct="${_SLOT_DIRECT["$lane"]:-}"
    reason=""
    available=false
    if [ -n "$slot_up" ]; then
      if quota_blocked_slot "$slot_up" "$slot_egress"; then
        # R3789: keep the lane published (the bridge needs to know it exists
        # to rotate it / move sessions off) but stop calling it available.
        reason="quota_blocked"
      elif fresh_marker "$slot_dir/select-failed" 300; then
        # R3968: a failed rotation keeps the last upstream for retry, but the
        # lane must not be advertised available — a replacement session would
        # otherwise be placed right back on the exit that just failed.
        reason="provision_failed"
      elif [ "$GATEWAY_OK" = 1 ]; then
        available=true
      else
        reason="gateway_unhealthy"
      fi
    elif fresh_marker "$slot_dir/provisioning" 300; then
      reason="provisioning"
    elif fresh_marker "$slot_dir/select-failed" 300; then
      # A kept request must not mask the failure: during the cooldown the
      # truthful state is "provision failed", not "in progress".
      reason="provision_failed"
    elif [ -e "$REQUEST_DIR/lane-${lane}.json" ]; then
      # A request is enough: the manager may not have touched the marker yet.
      reason="provisioning"
    else
      reason="not_provisioned"
    fi
    json_escape_var "$slot_kind" _esc_kind
    json_escape_var "$slot_up" _esc_up
    json_escape_var "$slot_egress" _esc_egress
    json_escape_var "$slot_direct" _esc_direct
    [ "$_first_slot" = 1 ] || printf ','
    _first_slot=0
    if [ -n "$reason" ]; then
      printf '{"lane":%s,"provider":"%s","port":%s,"available":%s,"kind":"%s","upstream":"%s","egress_ip":"%s","direct_ip":"%s","reason":"%s"}' \
        "$lane" "$provider" "$port" "$available" "$_esc_kind" "$_esc_up" "$_esc_egress" "$_esc_direct" "$reason"
    else
      printf '{"lane":%s,"provider":"%s","port":%s,"available":%s,"kind":"%s","upstream":"%s","egress_ip":"%s","direct_ip":"%s"}' \
        "$lane" "$provider" "$port" "$available" "$_esc_kind" "$_esc_up" "$_esc_egress" "$_esc_direct"
    fi
    lane=$((lane + 1))
  done
  printf ']}\n'
} > "$tmp" || exit 1

mv -f "$tmp" "$SLOTS_FILE" || exit 1
chmod 600 "$SLOTS_FILE" 2>/dev/null || true
trap - EXIT
exit 0
