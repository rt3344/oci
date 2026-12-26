#!/usr/bin/env bash
# R2665 (operator: "你怎么也没有额度尾恢复？"): decide whether a durable
# 429 rollover request is ACTIONABLE in this run.
#
# R2656 made a pending rollover suppress quota-tail recovery. That is only
# correct while the rollover can actually run. The bridge deliberately keeps a
# request when the Bot's loop is stopped or the session is halted, and it also
# keeps requests whose Bot is offline. Treating those "waiting" requests as
# pending deadlocks both mechanisms:
#   - quota-tail recovery is disabled for every Bot, and
#   - the rollover never runs because the loop is stopped.
# R2665: waiting/orphan requests must not suppress quota-tail recovery. Only a
# request that an online, non-stopped Bot can consume in this run counts.
#
# Callers:
#   select-egress-step.sh  -> visibility only; it no longer disables QR globally
#   run-opencode.sh        -> skip Option C for the session being rolled over
#
# Usage:
#   . "$(dirname "$0")/rollover-pending.sh"
#   rollover_request_actionable /path/to/ses_x.json
#   rollover_pending_for ses_x
#   bot_is_offline bot6

_ro_home() { printf '%s' "${HOME:-/root}"; }
_ro_dir() { printf '%s' "${ROLLOVER_REQUEST_DIR:-${HOME:-/root}/.config/opencode/rollover-requests}"; }
_ro_ctl() { printf '%s' "${LOOP_CTL_PATH:-${HOME:-/root}/.config/opencode/loop-ctl.json}"; }
_ro_have_jq() { command -v jq >/dev/null 2>&1; }
_ro_now_ms() { # <dest-var>: EPOCHREALTIME in pure bash, date fallback only if unset
  local __dest="$1" __t="${EPOCHREALTIME:-}"
  if [ -n "$__t" ]; then
    __t="${__t//[.,]/}"
    printf -v "$__dest" '%s' "$((10#$__t / 1000))"
  else
    printf -v "$__dest" '%s' "$(date +%s%3N)"
  fi
}

# R4009: batch per-file JSON reads. Writer invocations evaluate the same Bot
# state / loop-ctl / exit-assign files several times per round; setting
# ROLLOVER_PENDING_CACHE=1 (only the writer does) reuses the parsed fields for
# that short-lived process. Other long-lived callers keep reading fresh files.
_RO_CACHE="${ROLLOVER_PENDING_CACHE:-0}"
declare -A _RO_STATE_LOADED=() _RO_STATE_FRONT=() _RO_STATE_PINNED=()
declare -A _RO_STATE_MODE=() _RO_STATE_OFF=() _RO_STATE_HALTED=()
declare -a _RO_BOT_IDS=() _RO_BOT_FILES=() _RO_ACTIVE_SIDS=()
declare -A _RO_CTL_BOT_STOPPED=() _RO_CTL_BOT_SIDS=()
declare -A _RO_LANE_SEEN=() _RO_LANE_VAL=() _RO_LANE_AT=()
_RO_BOTS_LOADED=0
_RO_OFFLINE_LOADED=0
_RO_OFFLINE_IDS=""
_RO_HALT_RELEASE_LOADED=0
_RO_HALT_RELEASE_KEYS=""
_RO_CTL_LOADED=0
_RO_CTL_GLOBAL_STOPPED=0
_RO_LANES_LOADED=0
_RO_ACTIVE_LOADED=0

_ro_state_load() { # <state-file>: one jq read per file (cached for the writer)
  local f="$1" front="" pinned="" mode="" off="0" halted=""
  if [ "$_RO_CACHE" = "1" ] && [ -n "${_RO_STATE_LOADED["$f"]+x}" ]; then
    return 0
  fi
  if [ -f "$f" ]; then
    {
      IFS= read -r front || true
      IFS= read -r pinned || true
      IFS= read -r mode || true
      IFS= read -r off || true
      IFS= read -r halted || true
    } < <(jq -r '
      (.front // ""),
      (.pinned // ""),
      (.sessionMode // ""),
      (if .rollover429 == false then "1" else "0" end),
      (if (.halted | type) == "array"
       then (.halted | map(select(type == "string")) | join("\u001f"))
       else "" end)
    ' "$f" 2>/dev/null)
  fi
  _RO_STATE_FRONT["$f"]="$front"
  _RO_STATE_PINNED["$f"]="$pinned"
  _RO_STATE_MODE["$f"]="$mode"
  _RO_STATE_OFF["$f"]="$off"
  _RO_STATE_HALTED["$f"]="$halted"
  _RO_STATE_LOADED["$f"]=1
}

_ro_load_bots() {
  if [ "$_RO_CACHE" = "1" ] && [ "$_RO_BOTS_LOADED" = "1" ]; then return 0; fi
  _RO_BOT_IDS=()
  _RO_BOT_FILES=()
  local home="${HOME:-/root}"
  local reg="$home/.config/opencode/tg-bots.json"
  local id f first=1 ids=()
  if [ -s "$reg" ] && _ro_have_jq; then
    while IFS= read -r id; do
      [ -n "$id" ] && ids+=("$id")
    done < <(jq -r '.bots[]?.id // empty' "$reg" 2>/dev/null || true)
    for id in "${ids[@]}"; do
      [ -n "$id" ] || continue
      if [ "$first" = 1 ]; then
        f="$home/.config/opencode/tg-chats.json"
        first=0
      else
        f="$home/.config/opencode/tg-chats-${id}.json"
      fi
      if [ -f "$f" ]; then
        _RO_BOT_IDS+=("$id")
        _RO_BOT_FILES+=("$f")
      fi
    done
  else
    for f in "$home/.config/opencode/tg-chats.json" "$home"/.config/opencode/tg-chats-*.json; do
      [ -f "$f" ] || continue
      id="${f##*/}"
      id="${id%.json}"
      if [ "$id" = "tg-chats" ]; then id=primary; else id="${id#tg-chats-}"; fi
      _RO_BOT_IDS+=("$id")
      _RO_BOT_FILES+=("$f")
    done
  fi
  _RO_BOTS_LOADED=1
}

# Print "botid<TAB>statefile" in registry order (first registry entry owns
# tg-chats.json; the rest own tg-chats-<id>.json), matching
# auto-continue.resolveExtraTargetPaths and the Option C arming loop.
_ro_bot_states() {
  local i
  _ro_load_bots
  for ((i=0; i<${#_RO_BOT_IDS[@]}; i++)); do
    printf '%s\t%s\n' "${_RO_BOT_IDS[$i]}" "${_RO_BOT_FILES[$i]}"
  done
}

_ro_load_offline() {
  if [ "$_RO_CACHE" = "1" ] && [ "$_RO_OFFLINE_LOADED" = "1" ]; then return 0; fi
  _RO_OFFLINE_IDS=""
  local f="${HOME:-/root}/.config/opencode/tg-token-invalid.json"
  if [ -s "$f" ] && _ro_have_jq; then
    _RO_OFFLINE_IDS=$(jq -r '.bots[]?.id // empty' "$f" 2>/dev/null || true)
  fi
  _RO_OFFLINE_LOADED=1
}

# The bridge writes token-rejected/duplicate Bots here at boot; their state
# files still exist, but no process will consume a rollover or answer a resume.
bot_is_offline() {
  local id="$1"
  [ -n "$id" ] || return 1
  _ro_load_offline
  case $'\n'"$_RO_OFFLINE_IDS"$'\n' in
    *$'\n'"$id"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

_ro_front() {
  local f="$1" sid
  _ro_state_load "$f"
  sid="${_RO_STATE_FRONT["$f"]:-}"
  case "$sid" in ses_*) printf '%s' "$sid" ;; esac
}

_ro_pinned() {
  local f="$1" sid
  _ro_state_load "$f"
  sid="${_RO_STATE_PINNED["$f"]:-}"
  case "$sid" in ses_*) printf '%s' "$sid" ;; esac
}

# R2785: a session that was the front when a synthetic prompt was injected may
# have moved out of front/pinned by the time its 429 arrives. It stays in the
# Bot's durable `halted` list, so that is also an ownership hint for the stop
# gate (halt-release is still honored by _ro_bot_stopped).
_ro_halted() {
  local f="$1" rest
  _ro_state_load "$f"
  rest="${_RO_STATE_HALTED["$f"]:-}"
  while [ -n "$rest" ]; do
    local cand="${rest%%$'\x1f'*}"
    if [ "$cand" = "$rest" ]; then rest=""; else rest="${rest#*$'\x1f'}"; fi
    [ -n "$cand" ] && printf '%s\n' "$cand"
  done
}

# R3085（D9）：unbound Bot 的 front/pinned 只是历史记录，不是当前活跃会话。
# 它不能计入 active 数（否则唯一活跃会话的第一次 429 会被误判成多会话而直接
# 换会话），也不能进入换会话候选。R2939 的 unbound 契约要求不跟随历史 front。
# 注意：`_ro_bot_owns` 仍与桥侧 quotaForkMine 同口径（只看 front/pinned），
# 不在这里改，避免 CI 认为请求不可执行、桥却仍认领的跨侧撕裂。
_ro_bot_unbound() {
  local f="$1"
  _ro_state_load "$f"
  [ "${_RO_STATE_MODE["$f"]:-}" = "unbound" ]
}

# Mirrors tg-bridge's quotaForkMine(): only the Bot whose persisted front or
# pinned target is this session will claim the request. loop-ctl sids are NOT
# an ownership source there, so a stale request whose front already moved is
# an orphan and must not suppress anything.
_ro_bot_owns() {
  local f="$1" sid="$2"
  _ro_state_load "$f"
  [ "${_RO_STATE_FRONT["$f"]:-}" = "$sid" ] && return 0
  [ "${_RO_STATE_PINNED["$f"]:-}" = "$sid" ] && return 0
  return 1
}

# Mirrors tg-bridge's per-Bot rollover switches. If either is off the bridge
# returns before reading requests; such a request is waiting, not actionable.
_ro_rollover_enabled_for() {
  local f="$1"
  case "${ROLLOVER_ON_429:-1}" in 0) return 1 ;; esac
  _ro_state_load "$f"
  [ "${_RO_STATE_OFF["$f"]:-0}" = "1" ] && return 1
  return 0
}

_ro_load_halt_release() {
  if [ "$_RO_CACHE" = "1" ] && [ "$_RO_HALT_RELEASE_LOADED" = "1" ]; then return 0; fi
  _RO_HALT_RELEASE_KEYS=""
  local rel="${HALT_RELEASE_PATH:-${HOME:-/root}/.config/opencode/halt-release.json}"
  if [ -s "$rel" ] && _ro_have_jq; then
    _RO_HALT_RELEASE_KEYS=$(jq -r 'if type == "object" then keys[] else empty end' "$rel" 2>/dev/null || true)
  fi
  _RO_HALT_RELEASE_LOADED=1
}

# Mirrors halt-release.ts: a released sid is not halted even if it is still
# present in the Bot's persisted `halted` array.
_ro_halt_released() {
  local sid="$1"
  _ro_load_halt_release
  case $'\n'"$_RO_HALT_RELEASE_KEYS"$'\n' in
    *$'\n'"$sid"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

# R2795: a real user turn's 429 may bypass the loop-stop gate, but never the
# per-session ⏹ halt. Keep the halt decision separate so the actionable gate
# can distinguish "user stopped the loop" from "user stopped this session".
_ro_bot_halted() {
  local f="$1" sid="$2" h
  _ro_state_load "$f"
  h="${_RO_STATE_HALTED["$f"]:-}"
  case $'\x1f'"$h"$'\x1f' in
    *$'\x1f'"$sid"$'\x1f'*) ! _ro_halt_released "$sid" ;;
    *) return 1 ;;
  esac
}

_ro_load_ctl() {
  if [ "$_RO_CACHE" = "1" ] && [ "$_RO_CTL_LOADED" = "1" ]; then return 0; fi
  _RO_CTL_GLOBAL_STOPPED=0
  _RO_CTL_BOT_STOPPED=()
  _RO_CTL_BOT_SIDS=()
  local ctl="${LOOP_CTL_PATH:-${HOME:-/root}/.config/opencode/loop-ctl.json}"
  if [ -s "$ctl" ] && _ro_have_jq; then
    local a b c first=1
    while IFS=$'\t' read -r a b c; do
      if [ "$first" = 1 ]; then
        _RO_CTL_GLOBAL_STOPPED="${a:-0}"
        first=0
        continue
      fi
      [ -n "$a" ] || continue
      _RO_CTL_BOT_STOPPED["$a"]="$b"
      _RO_CTL_BOT_SIDS["$a"]="$c"
    done < <(jq -r '
      (if .stopped == true then "1" else "0" end),
      ((.bots // {}) | if type == "object" then to_entries[] else empty end
        | .key as $id | .value as $v
        | [ $id,
            (if ($v.stopped == true) then "1" else "0" end),
            (($v.sids // []) | if type == "array"
             then (length | tostring) + "\u001f" + (map(select(type == "string")) | join("\u001f"))
             else "0\u001f" end)
          ] | @tsv)
    ' "$ctl" 2>/dev/null || true)
  fi
  _RO_CTL_LOADED=1
}

# Mirrors tg-bridge's rollover gate: !manual && (loopStopped() || haltedSet).
# loopStopped() uses the Bot's current front (persistedFront), not the request
# sid, so a request for an already-remapped session is not falsely blocked.
_ro_bot_stopped() {
  local id="$1" f="$2" sid="$3" front rec count list
  _ro_bot_halted "$f" "$sid" && return 0
  _ro_load_ctl
  [ "$_RO_CTL_GLOBAL_STOPPED" = "1" ] && return 0
  [ "${_RO_CTL_BOT_STOPPED["$id"]:-0}" = "1" ] || return 1
  rec="${_RO_CTL_BOT_SIDS["$id"]:-0$'\x1f'}"
  count="${rec%%$'\x1f'*}"
  list="${rec#*$'\x1f'}"
  [ "$count" = "0" ] && return 0
  _ro_state_load "$f"
  front="${_RO_STATE_FRONT["$f"]:-}"
  case $'\x1f'"$list"$'\x1f' in
    *$'\x1f'"$front"$'\x1f'*) return 0 ;;
    *) return 1 ;;
  esac
}

# R2785: public wrapper for non-rollover callers that must honor the same
# per-Bot stop gate as the bridge. Option C arming uses it so a stopped Bot's
# front is never even armed for a quota-tail recovery.
bot_sid_stopped() {
  local id="$1" f="$2" sid="$3"
  [ -n "$id" ] && [ -n "$f" ] && [ -n "$sid" ] || return 1
  _ro_bot_stopped "$id" "$f" "$sid"
}

# R2797: the ⏹ halt part of the stop gate, exposed separately. A rollover seed
# may bypass `/loop stop` for its one recovery attempt, but never a session the
# user explicitly halted.
bot_sid_halted() {
  local id="$1" f="$2" sid="$3"
  [ -n "$id" ] && [ -n "$f" ] && [ -n "$sid" ] || return 1
  _ro_bot_halted "$f" "$sid"
}

_ro_seed_dir() { printf '%s' "${ROLLOVER_SEED_DIR:-${HOME:-/root}/.config/opencode/rollover-seeds}"; }
# R2814: a seed marker only suppresses/arms the successor's own first turn.
# Keep the default in sync with write-rollover-requests.sh and tg-bridge.
_ro_seed_doa_window() {
  local w="${ROLLOVER_SEED_DOA_WINDOW_MS:-600000}"
  case "$w" in ''|*[!0-9]*) w=600000 ;; esac
  [ "$w" -gt 0 ] || w=600000
  [ "$w" -le 3600000 ] || w=3600000
  printf '%s' "$w"
}

# R2797: a 429 rollover-created successor whose seed prompt immediately 429'd
# must still be armed for Option C even when the Bot's loop is stopped. The
# seed is one-shot: attempts>=1 or older than 24h no longer arms anything.
# R2814: when the caller knows the observed 429 time, the marker only counts
# while that 429 is still the seed's first turn; otherwise a healthy successor
# that later hit the normal quota would be misclassified forever.
rollover_seed_pending() {
  local sid="$1" observed="${2:-0}" f at attempts now seed_sid="" seed_dir win=""
  [[ "$sid" =~ ^ses_[A-Za-z0-9_-]+$ ]] || return 1
  seed_dir="${ROLLOVER_SEED_DIR:-${HOME:-/root}/.config/opencode/rollover-seeds}"
  f="$seed_dir/$sid.json"
  [ -s "$f" ] && _ro_have_jq || return 1
  attempts=0; at=0; seed_sid=""
  {
    IFS= read -r attempts || true
    IFS= read -r at || true
    IFS= read -r seed_sid || true
  } < <(jq -r '(.attempts // 0), (.at // 0), (.sid // "")' "$f" 2>/dev/null)
  case "$attempts" in ''|*[!0-9]*) attempts=0 ;; esac
  case "$at" in ''|*[!0-9]*) at=0 ;; esac
  [ "$attempts" -lt 1 ] || return 1
  [ "$at" -gt 0 ] || return 1
  [ "$seed_sid" = "$sid" ] || return 1
  _ro_now_ms now
  [ $((now - at)) -le 86400000 ] || return 1
  case "$observed" in ''|*[!0-9]*) observed=0 ;; esac
  if [ "$observed" -gt 0 ]; then
    win="${ROLLOVER_SEED_DOA_WINDOW_MS:-600000}"
    case "$win" in ''|*[!0-9]*) win=600000 ;; esac
    [ "$win" -gt 0 ] || win=600000
    [ "$win" -le 3600000 ] || win=3600000
    [ $((observed - at)) -ge -10000 ] || return 1
    [ $((observed - at)) -le "$win" ] || return 1
  fi
  return 0
}

# R2785: map a session id from a plugin log line (auto-continue truncates it to
# 8 chars in public logs) to its unique Bot owner, then apply the stop/halt
# gate. Returns 1 for orphan/shared prefixes so a real 429 is never hidden.
# egress-watch.sh uses this to ignore a quota 429 produced by an intentionally
# stopped Bot instead of ending and relaying the whole CI round.
# R2800: the resolver is separate so egress-watch can ask other questions about
# the same unique owner (e.g. "does it have a pending rollover seed?").
# R4064: resolve into caller variables in the current shell (no command
# substitution subshell) so ROLLOVER_PENDING_CACHE=1 survives across the owner
# wrappers below. All locals here are __so_* so dynamic scoping writes the
# wrapper's id/state/sid locals, not a shadowed local in this helper.
_sid_owner_resolve_to() {
  local __so_raw="$1" __so_dest_id="$2" __so_dest_state="$3" __so_dest_sid="$4"
  local __so_id __so_state __so_front __so_pinned __so_halted __so_cand
  local __so_hit_id="" __so_hit_state="" __so_hit_sid="" __so_hits=0
  local __so_found="" __so_i __so_rest
  [ -n "$__so_raw" ] || return 1
  _ro_have_jq || return 1
  _ro_load_bots
  for ((__so_i=0; __so_i<${#_RO_BOT_IDS[@]}; __so_i++)); do
    __so_id="${_RO_BOT_IDS[$__so_i]}"
    __so_state="${_RO_BOT_FILES[$__so_i]}"
    [ -n "$__so_id" ] || continue
    _ro_state_load "$__so_state"
    __so_front="${_RO_STATE_FRONT["$__so_state"]:-}"
    __so_pinned="${_RO_STATE_PINNED["$__so_state"]:-}"
    case "$__so_front" in ses_*) ;; *) __so_front="" ;; esac
    case "$__so_pinned" in ses_*) ;; *) __so_pinned="" ;; esac
    __so_halted="${_RO_STATE_HALTED["$__so_state"]:-}"
    __so_found=""
    if [ -n "$__so_front" ]; then
      case "$__so_front" in "$__so_raw"|"$__so_raw"*) __so_found=1; __so_cand="$__so_front" ;; esac
    fi
    if [ -z "$__so_found" ] && [ -n "$__so_pinned" ]; then
      case "$__so_pinned" in "$__so_raw"|"$__so_raw"*) __so_found=1; __so_cand="$__so_pinned" ;; esac
    fi
    if [ -z "$__so_found" ] && [ -n "$__so_halted" ]; then
      __so_rest="$__so_halted"
      while [ -n "$__so_rest" ]; do
        __so_cand="${__so_rest%%$'\x1f'*}"
        if [ "$__so_cand" = "$__so_rest" ]; then __so_rest=""; else __so_rest="${__so_rest#*$'\x1f'}"; fi
        [ -n "$__so_cand" ] || continue
        case "$__so_cand" in "$__so_raw"|"$__so_raw"*) __so_found=1; break ;; esac
      done
    fi
    [ -n "$__so_found" ] || continue
    __so_hits=$((__so_hits + 1))
    [ "$__so_hits" -eq 1 ] || return 1
    __so_hit_id="$__so_id"
    __so_hit_state="$__so_state"
    __so_hit_sid="$__so_cand"
  done
  [ "$__so_hits" -eq 1 ] || return 1
  printf -v "$__so_dest_id" '%s' "$__so_hit_id"
  printf -v "$__so_dest_state" '%s' "$__so_hit_state"
  printf -v "$__so_dest_sid" '%s' "$__so_hit_sid"
}

sid_owner_resolve() {
  local raw="$1" id="" state="" sid=""
  _sid_owner_resolve_to "$raw" id state sid || return 1
  printf '%s\t%s\t%s' "$id" "$state" "$sid"
}

sid_owner_stopped() {
  local raw="$1" id="" state="" sid=""
  _sid_owner_resolve_to "$raw" id state sid || return 1
  _ro_bot_stopped "$id" "$state" "$sid"
}

# R2805: ⏹ halted is the hard gate for tail recovery; `/loop stop` is not.
# Arming skips halted sessions so we do not even query them, but a stopped Bot
# is still armed — resume-once only injects when the tail is actually
# interrupted (clean tails stay skipped).
sid_owner_halted() {
  local raw="$1" id="" state="" sid=""
  _sid_owner_resolve_to "$raw" id state sid || return 1
  _ro_bot_halted "$state" "$sid"
}

# R2800: a rollover successor whose seed prompt 429'd must end the round even
# when its Bot's loop is stopped, otherwise the watcher ignores the synthetic
# 429 and the successor stays dead until something else ends the run. The next
# run arms the seed (Option C) and performs the one retry. A ⏹ halted session
# is still ignored: recovery would refuse it, so restarting the round is pure
# churn. attempts>=1 / stale seeds are already excluded by rollover_seed_pending.
sid_owner_seed_pending() {
  local raw="$1" observed="${2:-0}" id="" state="" sid=""
  _sid_owner_resolve_to "$raw" id state sid || return 1
  _ro_bot_halted "$state" "$sid" && return 1
  rollover_seed_pending "$sid" "$observed"
}

# 0 = a request for this sid can be consumed this run. `manual=true` bypasses
# loop/halted gates, exactly like the bridge. `user=true` (R2795) bypasses only
# the loop-stop gate: a real user message that hit 429 must keep working even
# when the Bot's auto-loop was stopped earlier. `continuation=true` (R2893)
# gets the same loop-stop bypass for the in-flight rollover/recovery prompt
# (its 429 is current work, not a stale synthetic turn). A per-session ⏹ halt
# still blocks both. Shared by the request reader and the CI-side writer
# (R2780: an earlier 429 on a stopped Bot must not starve an active Bot's switch).
rollover_sid_actionable() {
  local sid="$1" manual="${2:-false}" user="${3:-false}" continuation="${4:-false}" id state i
  [[ "$sid" =~ ^ses_[A-Za-z0-9_-]+$ ]] || return 1
  _ro_have_jq || return 0 # no jq: keep the old conservative behavior
  # The bridge does not even read request files when the global switch is off.
  case "${ROLLOVER_ON_429:-1}" in 0) return 1 ;; esac
  _ro_load_bots
  for ((i=0; i<${#_RO_BOT_IDS[@]}; i++)); do
    id="${_RO_BOT_IDS[$i]}"
    state="${_RO_BOT_FILES[$i]}"
    [ -n "$id" ] || continue
    _ro_state_load "$state"
    if [ "${_RO_STATE_FRONT["$state"]:-}" != "$sid" ] \
       && [ "${_RO_STATE_PINNED["$state"]:-}" != "$sid" ]; then
      continue
    fi
    # A Bot with its per-Bot switch off will not consume the request.
    [ "${_RO_STATE_OFF["$state"]:-0}" = "1" ] && continue
    # An offline Bot cannot consume even a manual request; do not let an
    # orphan manual request block the next run forever.
    bot_is_offline "$id" && continue
    # Manual requests bypass loop/halted gates, exactly like the bridge.
    if [ "$manual" = "true" ]; then
      return 0
    fi
    # A real user turn or an in-flight continuation may bypass the loop stop,
    # but never a session halt.
    _ro_bot_halted "$state" "$sid" && continue
    if [ "$user" = "true" ] || [ "$continuation" = "true" ] || ! _ro_bot_stopped "$id" "$state" "$sid"; then
      return 0
    fi
  done
  # No online, non-stopped owner can consume it -> not actionable.
  return 1
}

_ro_load_active_sids() {
  if [ "$_RO_CACHE" = "1" ] && [ "$_RO_ACTIVE_LOADED" = "1" ]; then return 0; fi
  _RO_ACTIVE_SIDS=()
  local id state sid seen=$'\n' i front pinned
  _ro_load_bots
  for ((i=0; i<${#_RO_BOT_IDS[@]}; i++)); do
    id="${_RO_BOT_IDS[$i]}"
    state="${_RO_BOT_FILES[$i]}"
    [ -n "$id" ] || continue
    _ro_state_load "$state"
    front="${_RO_STATE_FRONT["$state"]:-}"
    pinned="${_RO_STATE_PINNED["$state"]:-}"
    case "$front" in ses_*) sid="$front" ;; *) sid="" ;; esac
    if [ -z "$sid" ]; then
      case "$pinned" in ses_*) sid="$pinned" ;; *) sid="" ;; esac
    fi
    [ -n "$sid" ] || continue
    # R3085：unbound Bot 的历史 front 不是活跃会话，不能把单会话规则抬成多会话。
    _ro_bot_unbound "$state" && continue
    bot_is_offline "$id" && continue
    _ro_bot_halted "$state" "$sid" && continue
    _ro_bot_stopped "$id" "$state" "$sid" && continue
    # R3085：多会话规则按「不同会话」计数。primary/bot5 可以共用同一个会话
    # （真实部署），按 Bot 计数会把唯一会话的第一次 429 误判成多会话而直接
    # 换会话，而不是只换出口 IP。只有真正活跃的实例才登记，避免共用的第一个
    # owner 已停止时把后面的活跃 owner 也一并跳过。
    case "$seen" in *$'\n'"$sid"$'\n'*) continue ;; esac
    seen="${seen}${sid}"$'\n'
    _RO_ACTIVE_SIDS+=("$sid")
  done
  _RO_ACTIVE_LOADED=1
}

# R2915/R3085: print each distinct ACTIVE session once. A session is active
# when its Bot is online, the session is not halted, and its loop is not
# stopped. The per-Bot `rollover429` switch is deliberately NOT part of this
# gate: a rollover-disabled Bot still continues as a live alternative even
# though it can never be selected for a switch.
_ro_active_sids() {
  local s
  _ro_load_active_sids
  for s in "${_RO_ACTIVE_SIDS[@]}"; do printf '%s\n' "$s"; done
}

# R2915 (operator: "多个活跃会话，谁先429（绝对时间戳）就换谁会话并且换IP"):
# global active-session count, kept for the round log. Since R3784 this is
# observation only — the switch determination uses the per-exit count below.
_ro_active_session_count_assign() { # <dest-var>
  local __dest="$1"
  if ! _ro_have_jq; then printf -v "$__dest" '%s' 0; return 0; fi
  _ro_load_active_sids
  printf -v "$__dest" '%s' "${#_RO_ACTIVE_SIDS[@]}"
}
rollover_active_session_count() {
  local __n
  _ro_active_session_count_assign __n
  printf '%s' "$__n"
}

_ro_load_exit_lanes() {
  if [ "$_RO_CACHE" = "1" ] && [ "$_RO_LANES_LOADED" = "1" ]; then return 0; fi
  _RO_LANE_SEEN=()
  _RO_LANE_VAL=()
  _RO_LANE_AT=()
  local home="${HOME:-/root}" f sid lane at
  for f in "$home"/.config/opencode/exit-assign*.json; do
    [ -s "$f" ] || continue
    while IFS=$'\t' read -r sid lane at; do
      [ -n "$sid" ] || continue
      [[ "$lane" =~ ^[0-9]+$ ]] || continue
      [[ "$at" =~ ^-?[0-9]+$ ]] || at=0
      if [ -z "${_RO_LANE_SEEN["$sid"]+x}" ] \
         || [ "$at" -gt "${_RO_LANE_AT["$sid"]:-0}" ]; then
        _RO_LANE_SEEN["$sid"]=1
        _RO_LANE_VAL["$sid"]="$lane"
        _RO_LANE_AT["$sid"]="$at"
      fi
    done < <(jq -r '
      (.sessions // {}) | if type == "object" then to_entries[] else empty end
      | .key as $sid | .value
      | select(type == "object")
      | select((.lane | type) == "number" and .lane >= 0 and .lane <= 99)
      | select((.provider | type) == "string" and (.provider | length) > 0)
      | [$sid, (((.lane | floor) | tostring)), ((.at // 0) | tostring)] | @tsv
    ' "$f" 2>/dev/null || true)
  done
  _RO_LANES_LOADED=1
}

# R3784 (operator: "429判定应该是单出口活跃会话数"): the exit a session is
# bound to is its lane in the bridge's `exit-assign-<bot>.json` (lane 0 =
# canonical). A session may be rebound between Bots, so read every Bot file and
# keep the newest record; a missing/invalid record means canonical lane 0.
# The lane integer is the exit identity: provider aliases map 1:1 to lanes and
# an upstream re-provision does not move the session.
_ro_exit_lane_assign() { # <sid> <dest-var>: no subshell, preserves lane cache
  local sid="$1" __dest="$2" __lane=0
  case "$sid" in
    ses_*)
      _ro_load_exit_lanes
      if [ -n "${_RO_LANE_SEEN["$sid"]+x}" ]; then
        __lane="${_RO_LANE_VAL["$sid"]}"
      fi
      ;;
  esac
  printf -v "$__dest" '%s' "$__lane"
}
_ro_exit_lane_for() {
  local __lane
  _ro_exit_lane_assign "$1" __lane
  printf '%s' "$__lane"
}

# R3784: how many ACTIVE sessions share this session's exit. This is the 429
# rule's input: >=2 means "first 429 switches that session immediately"; 1
# means "first 429 only rotates the exit IP, the same session's second
# consecutive 429 switches". 429 is session+IP scoped, so active sessions on
# other exits must not inflate this count (each pool lane owns one session).
_ro_active_exit_count_assign() { # <sid> <dest-var>
  local sid="$1" __dest="$2" lane s slane n=0
  if ! _ro_have_jq; then printf -v "$__dest" '%s' 0; return 0; fi
  case "$sid" in ses_*) ;; *) printf -v "$__dest" '%s' 0; return 0 ;; esac
  _ro_load_exit_lanes
  if [ -n "${_RO_LANE_SEEN["$sid"]+x}" ]; then lane="${_RO_LANE_VAL["$sid"]}"; else lane=0; fi
  _ro_load_active_sids
  for s in "${_RO_ACTIVE_SIDS[@]}"; do
    if [ -n "${_RO_LANE_SEEN["$s"]+x}" ]; then slane="${_RO_LANE_VAL["$s"]}"; else slane=0; fi
    [ "$slane" = "$lane" ] || continue
    n=$((n + 1))
  done
  printf -v "$__dest" '%s' "$n"
}
rollover_active_exit_count() {
  local __n
  _ro_active_exit_count_assign "$1" __n
  printf '%s' "$__n"
}

# 0 = the bridge can consume this request this run (so do not also resume the
#     session), 1 = waiting/orphan/expired (so quota-tail recovery may proceed).
rollover_request_actionable() {
  local f="$1" ts now sid manual user continuation
  [ -f "$f" ] || return 1
  _ro_have_jq || return 0 # no jq: keep the old conservative behavior
  # The bridge does not even read request files when the global switch is off.
  case "${ROLLOVER_ON_429:-1}" in 0) return 1 ;; esac
  ts=0; sid=""; manual=false; user=false; continuation=false
  {
    IFS= read -r ts || true
    IFS= read -r sid || true
    IFS= read -r manual || true
    IFS= read -r user || true
    IFS= read -r continuation || true
  } < <(jq -r '
    (.ts // 0),
    (.sid // ""),
    (.manual // false),
    (.userInitiated // false),
    (.continuation // false)
  ' "$f" 2>/dev/null)
  _ro_now_ms now
  case "$ts" in ''|*[!0-9]*) ts=0 ;; esac
  # The bridge deletes malformed/expired requests (>24h) instead of consuming.
  [ "$ts" -gt 0 ] || return 1
  [ $((now - ts)) -le 86400000 ] || return 1
  [ -n "$sid" ] || { sid="${f##*/}"; sid="${sid%.json}"; }
  [[ "$sid" =~ ^ses_[A-Za-z0-9_-]+$ ]] || return 1
  rollover_sid_actionable "$sid" "$manual" "$user" "$continuation"
}

rollover_pending_for() {
  local sid="$1" f dir
  [ -n "$sid" ] || return 1
  dir="${ROLLOVER_REQUEST_DIR:-${HOME:-/root}/.config/opencode/rollover-requests}"
  f="$dir/$sid.json"
  rollover_request_actionable "$f"
}

# F3：owner 暂时不可操作（loop stopped / halted / offline）但请求仍有效，
# 且其 Bot 的 rollover 开关仍开启时，该 sid 的尾恢复/自动 RECOVER 必须让位给
# durable waiting 请求，避免每轮继续在旧会话上撞 429。开关关闭（全局或单 Bot）
# 或请求过期/孤儿时返回 1，保留原有“等待请求不全局挡住尾恢复”的行为。
rollover_request_waiting_for() {
  local sid="$1" dir f ts json_sid now i id state
  [[ "$sid" =~ ^ses_[A-Za-z0-9_-]+$ ]] || return 1
  dir="${ROLLOVER_REQUEST_DIR:-${HOME:-/root}/.config/opencode/rollover-requests}"
  f="$dir/$sid.json"
  [ -s "$f" ] || return 1
  # 可执行请求由 rollover_pending_for/actionable 处理；本 helper 只识别
  # “有效但 owner 暂时不可操作”的等待请求。
  rollover_request_actionable "$f" && return 1
  _ro_have_jq || return 1
  case "${ROLLOVER_ON_429:-1}" in 0) return 1 ;; esac
  {
    IFS= read -r ts || true
    IFS= read -r json_sid || true
  } < <(jq -r '(.ts // 0), (.sid // "")' "$f" 2>/dev/null)
  case "$ts" in ''|*[!0-9]*) return 1 ;; esac
  [ "$ts" -gt 0 ] || return 1
  [ -z "$json_sid" ] || [ "$json_sid" = "$sid" ] || return 1
  _ro_now_ms now
  [ $((now - ts)) -le 86400000 ] || return 1
  _ro_load_bots
  for ((i=0; i<${#_RO_BOT_IDS[@]}; i++)); do
    id="${_RO_BOT_IDS[$i]}"
    state="${_RO_BOT_FILES[$i]}"
    [ -n "$id" ] || continue
    _ro_bot_owns "$state" "$sid" || continue
    _ro_rollover_enabled_for "$state" || continue
    return 0
  done
  return 1
}

rollover_request_holds_resume() {
  local sid="$1" dir f
  [ -n "$sid" ] || return 1
  dir="${ROLLOVER_REQUEST_DIR:-${HOME:-/root}/.config/opencode/rollover-requests}"
  f="$dir/$sid.json"
  rollover_request_actionable "$f" && return 0
  rollover_request_waiting_for "$sid"
}
