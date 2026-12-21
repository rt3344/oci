#!/usr/bin/env bash
# R2940：CI job 的 6h 硬上限不得触发；显式时长限制仍允许热切换。
# 旧实现把 BUDGET 当每次 attempt 的 timeout，热切换 exec 后重新计时，长轮次会
# 一路顶到 workflow 的 timeout-minutes: 360。这里锁死整轮唯一绝对截止时间、
# 剩余时间 timeout、热切换时间闸，以及预算不再硬关热切换。纯离线，不联网。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run-opencode.sh"
WF="$HERE/../workflows/iterate.yml"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

grep -qF 'timeout-minutes: 360' "$WF"
ck "workflow 仍有 6h job 硬上限（不允许被触发）" $?
grep -qF 'CI_JOB_HARD_CAP_SECONDS=21600' "$SCRIPT"
ck "脚本用与 workflow 对齐的内部硬上限" $?
grep -qF 'RUN_OPENCODE_EXIT_MARGIN="${RUN_OPENCODE_EXIT_MARGIN:-600}"' "$SCRIPT"
ck "内部截止时间给收尾阶段留 10 分钟" $?
grep -qF 'RUN_OPENCODE_DEADLINE=$(( _deadline_now + _deadline_window ))' "$SCRIPT"
ck "首次进入只计算一次绝对截止时间" $?
grep -qF 'case "${PRE_OPENCODE_T0:-}" in' "$SCRIPT"
grep -qF '_job_deadline=$(( PRE_OPENCODE_T0 + CI_JOB_HARD_CAP_SECONDS - RUN_OPENCODE_EXIT_MARGIN ))' "$SCRIPT"
grep -qF 'if [ "$_job_deadline" -lt "$RUN_OPENCODE_DEADLINE" ]; then' "$SCRIPT"
ck "R2945: 6h 硬上限按 job 起点 PRE_OPENCODE_T0 锚定并取更早值" $?
grep -qF '_deadline_now=$(date +%s)' "$SCRIPT"
ck "R2945: 前置阶段耗时不吞掉脚本起点口径（先取 now 再比较）" $?

# R2950（D9）：三段计时边界必须有静态门禁，避免重构把 PRE/START/POST
# 边界漂移后仍只靠 R2945 的 deadline 断言兜底。
grep -qF 'echo "PRE_OPENCODE_T0=$(date +%s)" >> "$GITHUB_ENV"' "$WF"
ck "R2950: setup 写 job 起点 PRE_OPENCODE_T0" $?
grep -qF 'echo "OPENCODE_START_T0=$(date +%s)" >> "$GITHUB_ENV"' "$SCRIPT"
ck "R2950: run-opencode 写引擎起点 OPENCODE_START_T0" $?
grep -qF 'echo "POST_OPENCODE_T0=$post_t0" >> "$GITHUB_ENV"' "$WF"
ck "R2950: 收尾段开头写 POST_OPENCODE_T0" $?
grep -qF 'echo "OPENCODE_END_T0=$(date +%s)" >> "$GITHUB_ENV"' "$WF"
ck "R3952: Run OpenCode 后立即写独立结束边界 OPENCODE_END_T0" $?
grep -qF 'opencode_end_t0="${OPENCODE_END_T0:-}"' "$WF"
grep -qF '_e="$opencode_end_t0"' "$WF"
ck "R3952: 被杀 attempt 用 OPENCODE_END_T0 收尾，不把上传播报时间计入预算" $?
if grep -qF '_e="$post_t0"' "$WF"; then
  ck "R3952: 不再用 POST_OPENCODE_T0 收尾残留 OpenCode 区间" 1
else
  ck "R3952: 不再用 POST_OPENCODE_T0 收尾残留 OpenCode 区间" 0
fi
python3 - "$WF" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
def idx(token):
    for i, line in enumerate(lines):
        if token in line:
            return i
    raise SystemExit(f"missing: {token}")
run_op = idx('- name: Run OpenCode')
end_mark = idx('- name: Mark OpenCode end')
upload = idx('- name: Upload step-gap captures')
if not run_op < end_mark < upload:
    raise SystemExit(f"bad boundary order: run_op={run_op} end={end_mark} upload={upload}")
PY
ck "R3952: OPENCODE_END_T0 步紧随 Run OpenCode 且早于上传/发布" $?
python3 - "$WF" <<'PY'
import sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
def idx(token):
    for i, line in enumerate(lines):
        if token in line:
            return i
    raise SystemExit(f"missing: {token}")
post = idx('echo "POST_OPENCODE_T0=$post_t0" >> "$GITHUB_ENV"')
rec = idx('recover-rollover-claims.sh')
snap = idx('start_snapshot()')
if not post < rec < snap:
    raise SystemExit(f"bad order: post={post} rec={rec} snap={snap}")
PY
ck "R2950: POST 写入早于 rollover 恢复与快照决策" $?
grep -qF 'export RUN_OPENCODE_DEADLINE' "$SCRIPT"
ck "绝对截止时间跨热切换 exec 延续" $?
grep -qF 'remaining_seconds()' "$SCRIPT"
ck "剩余时间只有一处口径" $?
grep -qF 'RUN_REMAIN=$(remaining_seconds)' "$SCRIPT"
ck "每次 opencode 前重算剩余时间" $?
grep -qF 'timeout --signal=TERM --kill-after=30s "$RUN_REMAIN"' "$SCRIPT"
ck "opencode timeout 用剩余时间而不是整段预算" $?
if grep -qF -- '--kill-after=30s "$BUDGET"' "$SCRIPT"; then
  ck "不再按 attempt 重置预算 timeout" 1
else
  ck "不再按 attempt 重置预算 timeout" 0
fi
grep -qF 'HOT_SWITCH_GATE_MARGIN="${RUN_OPENCODE_HOT_SWITCH_MARGIN:-240}"' "$SCRIPT"
ck "热切换时间闸独立于预算且可配置" $?
grep -qF 'HOT_SWITCH_REMAIN=$(remaining_seconds)' "$SCRIPT"
ck "热切换决策现读剩余时间" $?
grep -qF '[ "$HOT_SWITCH_TIME_OK" = "1" ]' "$SCRIPT"
ck "剩余时间不足时热切换回落 relay" $?
if grep -qF 'BUDGET:-0}" -gt 0' "$SCRIPT"; then
  ck "显式预算不再硬关热切换" 1
else
  ck "显式预算不再硬关热切换" 0
fi
grep -qF 'if [ "${CI_RECOVERY:-0}" = "1" ]; then HOT_SWITCH_HARD_OFF=1; fi' "$SCRIPT"
ck "干净恢复仍硬关热切换" $?
grep -qF 'echo "budget_timeout=true" >> "$GITHUB_OUTPUT"' "$SCRIPT"
ck "绝对预算到期仍按正常轮次收尾（budget_timeout）" $?
grep -qF 'exec bash "${BASH_SOURCE[0]}" "$@"' "$SCRIPT"
ck "热切换仍是同 run 内进程重启" $?
grep -qF 'CI_RUN_BUDGET_DEADLINE_OFFSET: ${{ steps.run_budget.outputs.deadline_offset }}' "$WF"
ck "R3946: workflow 把相对 OpenCode 启动的预算截止偏移传给 Run OpenCode" $?
if grep -qF 'RUN_BUDGET_DEADLINE="${CI_RUN_BUDGET_DEADLINE:-}"' "$SCRIPT"; then
  ck "R3946: 不再读取基于 job setup 的绝对预算截止时间" 1
else
  ck "R3946: 不再读取基于 job setup 的绝对预算截止时间" 0
fi
grep -qF 'run budget deadline anchored at opencode start: epoch=$RUN_OPENCODE_DEADLINE offset=${CI_RUN_BUDGET_DEADLINE_OFFSET}s' "$SCRIPT"
ck "R3946: 启动日志显式记录从实际 OpenCode 启动锚定的预算截止时间" $?

# 行为级：从现役脚本抽取同一份实现，验证截止时间计算与 HOT_SWITCH_GATE_MARGIN。
extract_deadline() { sed -n '/^CI_JOB_HARD_CAP_SECONDS=21600/,/^say "run deadline/p' "$SCRIPT" | sed '$d'; }
extract_remaining() { sed -n '/^remaining_seconds()/,/^}/p' "$SCRIPT"; }
extract_gate() { sed -n '/^HOT_SWITCH_TIMEOUT=/,/^export HOT_SWITCH_GATE_MARGIN/p' "$SCRIPT"; }

BUDGET_DEADLINE=$(
  unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0
  BUDGET=1800
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
)
NOW=$(date +%s)
[ "$BUDGET_DEADLINE" -ge "$((NOW + 1798))" ] && [ "$BUDGET_DEADLINE" -le "$((NOW + 1801))" ]
ck "显式预算 1800s → 绝对截止时间 now+1800（不是 per-attempt）" $?

DEFAULT_DEADLINE=$(
  unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0
  BUDGET=0
  eval "$(extract_deadline)"
  printf '%s' "$RUN_OPENCODE_DEADLINE"
)
[ "$DEFAULT_DEADLINE" -ge "$((NOW + 20998))" ] && [ "$DEFAULT_DEADLINE" -le "$((NOW + 21001))" ]
ck "无显式预算 → now+21000s，早于 6h 硬上限 600s" $?

# R2945：用固定时钟跑现役脚本的抽取块，验证 job 起点锚定而非脚本启动锚定。
# date 函数只替换 +%s 调用，eval 的抽取块本身仍是唯一实现。
deadline_at() {
  (
    local fake_now="$1" fake_t0="$2" fake_budget="$3"
    date() { printf '%s\n' "$fake_now"; }
    unset RUN_OPENCODE_DEADLINE RUN_OPENCODE_EXIT_MARGIN RUN_OPENCODE_HOT_ATTEMPT GITHUB_ENV PRE_OPENCODE_T0
    BUDGET="$fake_budget"
    [ "$fake_t0" = "-" ] || PRE_OPENCODE_T0="$fake_t0"
    eval "$(extract_deadline)"
    printf '%s' "$RUN_OPENCODE_DEADLINE"
  )
}
FAKE_NOW=1800000000
ANCHORED=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 600))" 0)
[ "$ANCHORED" -eq "$((FAKE_NOW - 600 + 21600 - 600))" ]
ck "R2945: PRE_OPENCODE_T0=now-600 → deadline 锚到 job 起点+21000（提前 600s）" $?
BUDGET_SMALL=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 600))" 1800)
[ "$BUDGET_SMALL" -eq "$((FAKE_NOW + 1800))" ]
ck "R2945: 显式预算更短时取更早值，不让 job 锚点延长本轮" $?
STALE_T0=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW - 21600))" 0)
[ "$STALE_T0" -eq "$((FAKE_NOW + 21000))" ]
ck "R2945: 陈旧 T0（已到 6h）被忽略，不把 deadline 拉到过去" $?
FUTURE_T0=$(deadline_at "$FAKE_NOW" "$((FAKE_NOW + 60))" 0)
INVALID_T0=$(deadline_at "$FAKE_NOW" "not-a-epoch" 0)
[ "$FUTURE_T0" -eq "$((FAKE_NOW + 21000))" ] && [ "$INVALID_T0" -eq "$((FAKE_NOW + 21000))" ]
ck "R2945: 未来/非法 T0 被忽略，回落到脚本起点口径" $?

# R3946：run-budget deadline 是相对实际 OpenCode 启动的偏移，只在首次进入
# 时锚定一次；热切换 exec 沿用已导出的绝对截止时间，不能重新延长。
extract_anchor() {
  sed -n '/^  # R2940\/R3946：无论是否显式/,/^  RUN_REMAIN=\$(remaining_seconds)/p' "$SCRIPT" | sed '$d'
}
ANCHOR_BLOCK="$(extract_anchor)"
[ -n "$ANCHOR_BLOCK" ] && printf '%s' "$ANCHOR_BLOCK" | grep -qF '_budget_anchor_now=$(date +%s)'
ck "R3946: 预算截止偏移在脚本启动块中按实际启动时刻锚定" $?
anchor_at() {
  (
    local fake_now="$1" fake_env="$2" fake_offset="$3" fake_existing="$4" fake_hot="${5:-0}"
    date() { printf '%s\n' "$fake_now"; }
    unset RUN_OPENCODE_DEADLINE CI_RUN_BUDGET_DEADLINE_OFFSET GITHUB_ENV RUN_OPENCODE_HOT_ATTEMPT
    say() { :; }
    RUN_OPENCODE_HOT_ATTEMPT="$fake_hot"
    [ -z "$fake_existing" ] || RUN_OPENCODE_DEADLINE="$fake_existing"
    [ -z "$fake_offset" ] || CI_RUN_BUDGET_DEADLINE_OFFSET="$fake_offset"
    if [ -n "$fake_env" ]; then GITHUB_ENV="$fake_env"; fi
    eval "$(extract_anchor)"
    printf '%s' "${RUN_OPENCODE_DEADLINE:-}"
  )
}
ANCHOR_ENV="$(mktemp "${TMPDIR:-/tmp}/rtdl-env.XXXXXX")"
ANCHORED=$(anchor_at "$FAKE_NOW" "$ANCHOR_ENV" 5866 "$((FAKE_NOW + 21600))")
[ "$ANCHORED" -eq "$((FAKE_NOW + 5866))" ]
ck "R3946: 满额 90m 预算偏移 5866s 从实际 OpenCode 启动锚定并缩短 6h deadline" $?
[ "$(cat "$ANCHOR_ENV" 2>/dev/null)" = "RUN_OPENCODE_DEADLINE=$((FAKE_NOW + 5866))" ]
ck "R3946: 锚定后的绝对 deadline 写入 GITHUB_ENV 供收尾/后继步骤读取" $?
rm -f "$ANCHOR_ENV"
KEEP_SHORTER=$(anchor_at "$FAKE_NOW" "" 5866 "$((FAKE_NOW + 2000))")
[ "$KEEP_SHORTER" -eq "$((FAKE_NOW + 2000))" ]
ck "R3946: 预算偏移不能延长更早的 6h/显式 deadline" $?
NEVER_EXTEND=$(anchor_at "$FAKE_NOW" "" 40000 "$((FAKE_NOW + 21000))")
[ "$NEVER_EXTEND" -eq "$((FAKE_NOW + 21000))" ]
ck "R3946: 超大偏移不能越过 6h 硬上限" $?
HOT_KEEP=$(anchor_at "$FAKE_NOW" "" 5866 "$((FAKE_NOW + 2000))" 1)
[ "$HOT_KEEP" -eq "$((FAKE_NOW + 2000))" ]
ck "R3946: 热切换 exec 不重新锚定（attempt>0 跳过）" $?
INVALID_OFFSET=$(anchor_at "$FAKE_NOW" "" "bad" "$((FAKE_NOW + 21600))")
[ "$INVALID_OFFSET" -eq "$((FAKE_NOW + 21600))" ]
ck "R3946: 非数字预算偏移被忽略，不改变现有 deadline" $?
EMPTY_OFFSET=$(anchor_at "$FAKE_NOW" "" "" "$((FAKE_NOW + 21600))")
[ "$EMPTY_OFFSET" -eq "$((FAKE_NOW + 21600))" ]
ck "R3946: 未传预算偏移（smoke/无预算）保持原 6h deadline" $?
ZERO_OFFSET=$(anchor_at "$FAKE_NOW" "" 0 "$((FAKE_NOW + 21600))")
[ "$ZERO_OFFSET" -eq "$FAKE_NOW" ]
ck "R3946: 零偏移立即到期，启动前按剩余 0 正常收尾" $?

eval "$(extract_remaining)"
RUN_OPENCODE_DEADLINE=$(( $(date +%s) - 1 ))
[ "$(remaining_seconds)" = "0" ]
ck "截止时间已过 → 剩余 0，不再启动 opencode" $?
RUN_OPENCODE_DEADLINE=$(( $(date +%s) + 300 ))
REM=$(remaining_seconds)
[ "$REM" -le 300 ] && [ "$REM" -gt 290 ]
ck "剩余时间按当前时刻计算（不缓存、不重置）" $?

(
  unset EGRESS_HOT_SWITCH_TIMEOUT RUN_OPENCODE_HOT_SWITCH_MARGIN
  # shellcheck source=egress-config-lib.sh
  . "$HERE/egress-config-lib.sh"
  eval "$(extract_gate)"
  [ "$HOT_SWITCH_GATE_MARGIN" -gt "$HOT_SWITCH_TIMEOUT" ] || exit 1
)
ck "热切换闸值大于轮换超时（换完还有时间跑）" $?

# 固定剩余时间跑现役闸值块：时间不足必须关热切换并回落 relay。
extract_gate_decision() { sed -n '/^HOT_SWITCH_TIME_OK=0/,/^if \[ "$HOT_SWITCH_EFFECTIVE"/p' "$SCRIPT" | sed '$d'; }
gate_ok_at() {
  (
    local remain="$1"
    HOT_SWITCH_GATE_MARGIN=240
    HOT_SWITCH_REMAIN="$remain"
    eval "$(extract_gate_decision)"
    printf '%s' "$HOT_SWITCH_TIME_OK"
  )
}
[ "$(gate_ok_at 239)" = "0" ] && [ "$(gate_ok_at 241)" = "1" ]
ck "R2945: 剩余时间不足闸值 → 热切换关闭（回落 relay）" $?
grep -qF 'if [ "$HOT_SWITCH_TIME_OK" != "1" ]; then' "$SCRIPT"
grep -qF 'HOT_SWITCH_GATE_MARGIN}s, deadline=$RUN_OPENCODE_DEADLINE); falling back' "$SCRIPT"
grep -qF 'rm -f "$EGRESS_DIR/hot-switch.request"' "$SCRIPT"
ck "R2945: 时间不足分支记录回落原因并清理未消费请求" $?

# R3566/R3567: 124（内部截止）与外部终止必须分开判定，日志不能混为一谈。
# uutils timeout 0.10.0 对「自己的截止」和「子进程被它管理的 TERM 杀掉」都返回
# 124，所以判据需要 elapsed/remaining 一起看：只有真的跑满了剩余时间才算到期。
extract_rc_class() { sed -n '/^exit_rc_class()/,/^}/p' "$SCRIPT"; }
RC_CLASS=$(extract_rc_class)
if [ -z "$RC_CLASS" ]; then
  ck "R3566: run-opencode 提供 exit_rc_class 判据" 1
else
  eval "$RC_CLASS"
  [ "$(exit_rc_class 124 600 600)" = "deadline" ];      ck "R3567: 跑满剩余时间的 124 归为内部截止" $?
  [ "$(exit_rc_class 124 60 20851)" = "external" ];     ck "R3567: 60 秒就结束的 124 不再误报到期" $?
  [ "$(exit_rc_class 143 60 20851)" = "external" ];     ck "R3566: rc=143 归为外部信号" $?
  [ "$(exit_rc_class 137 60 20851)" = "external" ];     ck "R3566: rc=137 归为外部信号" $?
  [ "$(exit_rc_class 124 0 0)" = "deadline" ];          ck "R3567: 启动前已到期仍记到期" $?
  [ "$(exit_rc_class 0 10 600)" = "failure" ];          ck "R3566: rc=0 不归为边界" $?
fi
grep -qF 'opencode ended before its deadline' "$SCRIPT"
ck "R3566: 提前终止单独记日志" $?
grep -qF 'signal_stop=true' "$SCRIPT"
ck "R3566: 提前终止暴露 signal_stop 输出" $?
grep -qF '::warning::opencode ended before its deadline' "$SCRIPT"
ck "R3566: 提前终止在 Actions 摘要里显式告警" $?
grep -qF 'case "$(exit_rc_class "$RC" "${OPENCODE_ELAPSED:-0}" "${RUN_REMAIN:-0}")" in' "$SCRIPT"
ck "R3567: 收尾分支按 exit_rc_class + 实际运行时长分流" $?
grep -qF 'OPENCODE_ENDED_AT=$(date +%s)' "$SCRIPT"
grep -qF 'OPENCODE_ELAPSED=$(( OPENCODE_ENDED_AT - OPENCODE_STARTED_AT ))' "$SCRIPT"
ck "R3567/R3946: 记录 opencode 实际运行秒数（结束时刻 - 启动时刻）" $?
grep -qF 'printf '%s\n' "$OPENCODE_STARTED_AT" > "$OPENCODE_ACTIVE_START_FILE"' "$SCRIPT"
grep -qF 'printf '%s:%s\n' "$OPENCODE_STARTED_AT" "$(( OPENCODE_STARTED_AT + OPENCODE_ELAPSED ))" >> "$OPENCODE_ACTIVE_FILE"' "$SCRIPT"
grep -qF 'rm -f "$OPENCODE_ACTIVE_START_FILE"' "$SCRIPT"
ck "R3946: 实际 OpenCode 启动/结束写成 active-start 与区间文件" $?
grep -qF 'OPENCODE_ACTIVE_FILE="$RUNNER_TEMP/opencode-active-intervals"' "$SCRIPT"
grep -qF 'OPENCODE_ACTIVE_START_FILE="$RUNNER_TEMP/opencode-active-start"' "$SCRIPT"
grep -qF ': > "$OPENCODE_ACTIVE_FILE"' "$SCRIPT"
ck "R3946: 首 attempt 清空区间/启动标记，热切换 attempt 追加" $?
python3 - "$SCRIPT" <<'PY2'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
start = s.index('OPENCODE_STARTED_AT=$(date +%s)')
spawn = s.index('timeout --signal=TERM --kill-after=30s "$RUN_REMAIN"', start)
begin = s.index('OPENCODE_ACTIVE_START_FILE', start)
wait = s.index('wait "$HOST_WRAPPER_PID"', spawn)
record = s.index('>> "$OPENCODE_ACTIVE_FILE"', wait)
rm = s.index('rm -f "$OPENCODE_ACTIVE_START_FILE"', wait)
ok = start < begin < spawn < wait < record < rm
sys.exit(0 if ok else 1)
PY2
ck "R3946: 启动标记早于宿主 spawn，结束区间在宿主 wait 后记录再移除启动标记" $?

if [ "$fail" -eq 0 ]; then
  echo "runtime-deadline: PASS ($total checks)"
else
  echo "runtime-deadline: FAIL"
fi
exit "$fail"
