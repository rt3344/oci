#!/usr/bin/env bash
# R3975: single source of truth for the "how did this CI round end" wording.
#
# The round-end notice (`原因：...`) and the run-budget stop card
# (`本轮结束原因：...`) both consume this helper so the two cards cannot drift.
# The decision is pure: `round_end_reason_for` only reads RER_* environment
# variables and prints one single-line reason; it never reads/writes state or
# calls the network. Helpers used while a workflow step is already running:
#   round_end_is_quota_round <watcher_reason> <egress_retry> <round_end_extra>
#   round_end_reset_fields <watcher_reason> <errors_file> <now_epoch> <tz>
#
# Inputs for `round_end_reason_for` (all optional; flags are true only when
# exactly "true"):
#   RER_OUTCOME          steps.run_opencode.outcome
#   RER_WATCHER          steps.run_opencode.outputs.watcher_stop
#   RER_WATCHER_REASON   steps.run_opencode.outputs.watcher_reason
#   RER_SILENT_EXIT      steps.failure_guard.outputs.silent_exit
#   RER_HEALTHY_FAILURE  steps.failure_guard.outputs.healthy_failure
#   RER_EGRESS_RETRY     steps.failure_guard.outputs.egress_retry
#   RER_EGRESS_N         steps.failure_guard.outputs.egress_retry_count
#   RER_RESET_HINT       formatted provider reset time (optional)
#   RER_RESTORE_FAILED   steps.failure_guard.outputs.restore_failed
#   RER_SELECT_FAILED    steps.failure_guard.outputs.select_failed
#   RER_SELECT_REASON    steps.select_egress.outputs.reason
#   RER_QUOTA_ROUND      canonical quota round (round_end_extra excluded)
#   RER_RECOVERY_RUN     github.event.inputs.recovery
#   RER_PRESTART_HOLD    failure_guard held before OpenCode ever ran
#   RER_BUDGET_ERROR     run-budget ledger/state unavailable
#   RER_WINDOW_PRESTART_HOLD  failure_guard held before OpenCode because of the start window
#   RER_WINDOW_ERROR     start-window state unavailable/closed at relay time

round_end_is_quota_round() {
  local watcher_reason="${1:-}"
  local egress_retry="${2:-}"
  local round_end_extra="${3:-}"
  # R3964: an extra-exit (opencode-xN) round-end marker is not canonical
  # quota; never label its card "quota 429" even if the error name says
  # FreeUsageLimitError.
  [ "$round_end_extra" = "true" ] && return 1
  [ "$egress_retry" = "true" ] && return 0
  grep -qaiE 'quota 429|FreeUsageLimit|free usage limit' <<< "$watcher_reason"
}

round_end_reset_fields() {
  local reason="${1:-}"
  local errors_file="${2:-}"
  local now="${3:-}"
  local tz="${4:-Asia/Shanghai}"
  local retry_after_s="" reset_epoch="" reset_at_raw="" reset_hint=""

  # R2622: the watcher / gateway preflight stop reason carries retry_after=N
  # (and usually an absolute reset_at=); auto-continue errors carry
  # retry_after_s=N. Prefer the absolute reset_at: recomputing
  # now+retry_after drifts by the minutes between the 429 and this step.
  if printf '%s' "$reason" | grep -qE 'retry_after(_s)?=[0-9]+'; then
    retry_after_s=$(printf '%s' "$reason" | sed -nE 's/.*retry_after(_s)?=([0-9]+).*/\2/p' | head -1)
  elif [ -n "$errors_file" ] && [ -s "$errors_file" ]; then
    # R2630: prefer the provider/quota line, and take the LAST hint. The old
    # head -1 could pick a tg-bridge or stale-session value.
    retry_after_s=$(grep -aiE 'FreeUsageLimit|free usage limit|provider\.free-limit|quota' "$errors_file" 2>/dev/null \
      | grep -aoE 'retry_after(_s)?=[0-9]+' | tail -1 | grep -oE '[0-9]+' || true)
  fi
  reset_at_raw=$(printf '%s' "$reason" \
    | sed -nE 's/.*reset_at=([0-9]{4}-[0-9]{2}-[0-9]{2})[ T]([0-9]{2}:[0-9]{2}:[0-9]{2}).*/\1 \2/p' \
    | head -1)
  if [ -n "$reset_at_raw" ]; then
    reset_epoch=$(TZ="$tz" date -d "$reset_at_raw" +%s 2>/dev/null || true)
  fi
  case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac
  if [ -z "$reset_epoch" ] && [ -n "$retry_after_s" ] && [ "$retry_after_s" -gt 0 ] 2>/dev/null; then
    reset_epoch=$(( now + retry_after_s ))
  fi
  if [ -n "$reset_epoch" ]; then
    # R2685: the TG cards use the same Asia/Shanghai region as the bridge
    # cards; a bare UTC hint was the remaining mixed-timezone display.
    reset_hint=$(TZ="$tz" date -d "@$reset_epoch" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || true)
  fi
  printf 'reset_epoch=%s\nreset_hint=%s\n' "$reset_epoch" "$reset_hint"
}

round_end_reason_for() {
  local outcome="${RER_OUTCOME:-}"
  local watcher="${RER_WATCHER:-}"
  local watcher_reason="${RER_WATCHER_REASON:-}"
  local silent_exit="${RER_SILENT_EXIT:-}"
  local healthy_failure="${RER_HEALTHY_FAILURE:-}"
  local egress_retry="${RER_EGRESS_RETRY:-}"
  local egress_n="${RER_EGRESS_N:-}"
  local reset_hint="${RER_RESET_HINT:-}"
  local restore_failed="${RER_RESTORE_FAILED:-}"
  local select_failed="${RER_SELECT_FAILED:-}"
  local select_reason="${RER_SELECT_REASON:-}"
  local quota_round="${RER_QUOTA_ROUND:-}"
  local recovery_run="${RER_RECOVERY_RUN:-}"
  local prestart_hold="${RER_PRESTART_HOLD:-}"
  local budget_error="${RER_BUDGET_ERROR:-}"
  local window_prestart_hold="${RER_WINDOW_PRESTART_HOLD:-}"
  local window_error="${RER_WINDOW_ERROR:-}"

  if [ "$window_prestart_hold" = "true" ]; then
    # R3978: start-window holds have their own wording and never masquerade as
    # a run-budget failure.
    if [ "$window_error" = "true" ]; then
      printf '%s' "启动时段状态不可用，启动前检查未通过（OpenCode 未运行）"
    else
      printf '%s' "不在允许启动时段，启动前检查未通过（OpenCode 未运行）"
    fi
  elif [ "$prestart_hold" = "true" ]; then
    if [ "$budget_error" = "true" ]; then
      printf '%s' "运行预算状态不可用，启动前预留未通过（OpenCode 未运行）"
    else
      printf '%s' "运行预算不足，启动前预留未通过（OpenCode 未运行）"
    fi
  elif [ "$egress_retry" = "true" ]; then
    # R2620: every quota 429 ends its round. Do not claim the bucket is keyed
    # by exit IP: fresh runner IPs still hit the same wall.
    printf '%s' "配额 429（免费额度耗尽）· 第 ${egress_n} 次${reset_hint:+ · 预计 ${reset_hint} 重置}"
  elif [ "$restore_failed" = "true" ]; then
    printf '%s' "环境还原失败，已跳过 OpenCode"
  elif [ "$select_failed" = "true" ]; then
    printf '%s' "出口选择失败：${select_reason:-无候选出口}"
  elif [ "$watcher" = "true" ] && [ "$quota_round" = "true" ]; then
    # Healthy quota rounds reach here with egress_retry empty (R2655:
    # >=10 healthy turns is not egress-only). Show the same friendly cause
    # instead of raw watcher prose.
    printf '%s' "配额 429（免费额度耗尽）${reset_hint:+ · 预计 ${reset_hint} 重置}"
  elif [ "$watcher" = "true" ]; then
    printf '%s' "watcher：${watcher_reason:-watcher 结束本轮（未提供原因）}"
  elif [ "$outcome" = "success" ] && [ "$silent_exit" = "true" ]; then
    printf '%s' "opencode 退出但本轮无健康回合（按失败计数）"
  elif [ "$recovery_run" = "true" ] && [ "$outcome" = "success" ]; then
    printf '%s' "干净恢复结束（本轮未保存）；下一轮恢复正常循环"
  elif [ "$outcome" = "success" ]; then
    printf '%s' "opencode 正常结束"
  elif [ "$outcome" = "failure" ] && [ "$healthy_failure" = "true" ]; then
    printf '%s' "opencode 异常结束（有健康回合，失败计数已复位）"
  elif [ "$outcome" = "failure" ]; then
    printf '%s' "opencode 失败（按失败计数）"
  else
    printf '%s' "opencode 结束（outcome=${outcome:-unknown}）"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  round_end_reason_for
  printf '\n'
fi
