#!/usr/bin/env bash
# R3558（运营者：「做并发 3 个；如果不止一个可用，剩余的就放到下一轮优先列表，
# 下一轮优先检查这个」）：热切换按批并发预检，批内第一个可用者胜出，其余可用
# 候选进入下一轮优先表。这里用 mock 预检做端到端验证（不联网、不花额度）：
#   · 3 个候选并行探测（wall time 明显小于串行）；
#   · 胜出者 = 优先级顺序里的第一个 200；
#   · 同批其余 200 写入下一轮优先表，胜出者不在表里；
#   · 下一轮优先表在前的候选先被检查并胜出。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=testlib.sh
. "$HERE/testlib.sh"
# shellcheck source=egress-fixtures.sh
. "$HERE/egress-fixtures.sh"

TD=$(testlib_tmpdir)
trap testlib_cleanup EXIT
mkdir -p "$TD/scripts" "$TD/home"

# 真实 lib + rotate；mock 预检与探测服务。
cp "$HERE/egress-config-lib.sh" "$TD/scripts/egress-config-lib.sh"
cp "$HERE/egress-lib.sh" "$TD/scripts/egress-lib.sh"
cp "$HERE/egress-rotate.sh" "$TD/scripts/egress-rotate.sh"
# trace 不走网络：固定返回一个稳定出口。
cat >> "$TD/scripts/egress-lib.sh" <<'EOS'

# R3558 test stubs
egress_trace_stable() {
  [ -n "${MOCK_TRACE_LOG:-}" ] && printf '%s\n' "${EGRESS_TRACE_TIMEOUT:-}" >> "$MOCK_TRACE_LOG"
  printf '%s\n' "${MOCK_STABLE_IP:-203.0.113.9}"
  return 0
}
egress_trace_direct() { printf '%s\n' "198.51.100.7"; }
EOS

ef_write_fake_probe_server "$TD/scripts/egress-probe-server.sh"
ef_write_fake_zengate "$TD/scripts/egress-preflight-zengate.sh"

STATE="$TD/state.json"
CAT="$TD/egress/candidates.tsv"
mkdir -p "$TD/egress"
printf 'relay\t10.0.0.9:443\tprev\n' > "$CAT.tmp"
# 上一代出口（不在候选里），3 个新候选。
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$STATE"
printf 'relay\t10.0.0.1:443\tproxy-list\nrelay\t10.0.0.2:443\tproxy-list\nrelay\t10.0.0.3:443\tproxy-list\n' > "$CAT"

printf '10.0.0.1:443\t200\tok\t203.0.113.11\n10.0.0.2:443\t200\tok\t203.0.113.12\n10.0.0.3:443\t200\tok\t203.0.113.13\n' > "$TD/results1"

run_rotate() {
  HOME="$TD/home" \
  EGRESS_STATE_DIR="$TD/egress" \
  EGRESS_STATE_FILE="$STATE" \
  EGRESS_CANDIDATES_FILE="$CAT" \
  EGRESS_BLACKLIST="$TD/home/egress-blacklist.json" \
  EGRESS_PROBE_MODEL=mock \
  EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
  EGRESS_ROTATE_PARALLEL="${1:-3}" \
  MOCK_RESULTS="${2:-$TD/results1}" \
  MOCK_SLEEP="${3:-1.0}" \
  MOCK_LOG="$TD/probe.log" \
  bash "$TD/scripts/egress-rotate.sh" --reason manual
}

t0=$(date +%s%N)
run_rotate 3 "$TD/results1" 1.0 > "$TD/out1.log" 2>&1
rc1=$?
t1=$(date +%s%N)
ms=$(( (t1 - t0) / 1000000 ))

ck "R3558: 轮换成功（rc=0）" "$([ "$rc1" -eq 0 ] && echo 0 || echo 1)"
# 串行 3×1.0s≈3000ms；并发应显著更短（留足 CI 抖动）。
[ "$ms" -lt 2500 ]
ck "R3558: 3 个候选并发探测（${ms}ms < 2500ms）" $?
[ "$(jq -r '.upstream' "$STATE")" = "relay:10.0.0.1:443" ]
ck "R3558: 胜出者为候选顺序里的第一个 200" $?
PRIO="$TD/egress/rotate-priority.txt"
grep -Fxq 'relay:10.0.0.2:443' "$PRIO" && grep -Fxq 'relay:10.0.0.3:443' "$PRIO"
ck "R3558: 同批其余可用候选写入下一轮优先表" $?
if grep -Fxq 'relay:10.0.0.1:443' "$PRIO"; then
  ck "R3558: 胜出者不在优先表" 1
else
  ck "R3558: 胜出者不在优先表" 0
fi
[ "$(grep -c '^START' "$TD/probe.log")" -ge 3 ]
ck "R3558: 三个候选都真的探测过" $?

# 第二轮：候选顺序把 a 打头，但优先表 b,c 在前；a 又是当前出口被跳过，
# 所以应先在 b 上命中，而不是按 candidates.tsv 的物理顺序。
printf 'relay\t10.0.0.1:443\tproxy-list\nrelay\t10.0.0.2:443\tproxy-list\nrelay\t10.0.0.3:443\tproxy-list\n' > "$CAT"
printf '10.0.0.1:443\t200\tok\t203.0.113.11\n10.0.0.2:443\t200\tok\t203.0.113.12\n10.0.0.3:443\t200\tok\t203.0.113.13\n' > "$TD/results2"
run_rotate 3 "$TD/results2" 0.1 > "$TD/out2.log" 2>&1
rc2=$?
[ "$rc2" -eq 0 ] && [ "$(jq -r '.upstream' "$STATE")" = "relay:10.0.0.2:443" ]
ck "R3558: 下一轮优先表在前的候选先被检查并胜出" $?

# R3785: 候选过滤必须一次性载入键集合，不能对每条候选 fork 一个 jq。
# 400 条候选里前三条分别被黑名单 / quota / unstable 拦截，第四个应胜出；
# 旧实现会对每条候选调用 egress_bl_has（≥400 次 jq），新实现只应在轮换
# 初始化/收尾时调用少数几次。用 PATH 包装 jq 统计调用次数。
KS="$TD/keyset"
mkdir -p "$KS/egress" "$KS/home/.config/opencode" "$KS/bin"
STATE2="$KS/state.json"
CAT2="$KS/egress/candidates.tsv"
JQLOG="$KS/jq.log"
JQ_REAL=$(command -v jq)
cat > "$KS/bin/jq" <<EOS
#!/usr/bin/env bash
printf 'call\n' >> "\${JQ_CALL_LOG:?}"
exec "$JQ_REAL" "\$@"
EOS
chmod +x "$KS/bin/jq"

{
  for i in $(seq 1 250); do printf 'relay\t10.9.0.%d:443\tproxy-list\n' "$i"; done
  for i in $(seq 1 150); do printf 'relay\t10.9.1.%d:443\tproxy-list\n' "$i"; done
} > "$CAT2"

NOW=$(date +%s)
jq -n --argjson until "$((NOW + 3600))" \
  '{version:1,entries:{"relay:10.9.0.1:443":{until:$until,reason:"test"}}}' \
  > "$KS/home/egress-blacklist.json"
printf 'relay:10.9.0.2:443\n' > "$KS/egress/quota-blocked.txt"
printf 'relay:10.9.0.3:443\n' > "$KS/egress/unstable-blocked.txt"
printf '{"kind":"relay","upstream":"relay:10.8.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$STATE2"
printf '10.9.0.4:443\t200\tok\t203.0.113.41\n10.9.0.5:443\t200\tok\t203.0.113.42\n10.9.0.6:443\t200\tok\t203.0.113.43\n' > "$KS/results"

: > "$JQLOG"
PATH="$KS/bin:$PATH" \
JQ_CALL_LOG="$JQLOG" \
HOME="$KS/home" \
EGRESS_STATE_DIR="$KS/egress" \
EGRESS_STATE_FILE="$STATE2" \
EGRESS_CANDIDATES_FILE="$CAT2" \
EGRESS_BLACKLIST="$KS/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=3 \
MOCK_RESULTS="$KS/results" \
MOCK_SLEEP=0.1 \
MOCK_LOG="$KS/probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason quota > "$KS/out.log" 2>&1
rc3=$?
[ "$rc3" -eq 0 ] && [ "$(jq -r '.upstream' "$STATE2")" = "relay:10.9.0.4:443" ]
ck "R3785: 跳过黑名单/quota/unstable 后选中第四个候选" $?
if grep -Eq '10\.9\.0\.(1|2|3):443' "$KS/probe.log" 2>/dev/null; then
  ck "R3785: 被拦截的候选不进入预检" 1
else
  ck "R3785: 被拦截的候选不进入预检" 0
fi
calls=$(wc -l < "$JQLOG")
[ "$calls" -lt 80 ]
ck "R3785: jq 调用不随候选数增长（${calls} < 80；旧实现 ≥400）" $?

# R3876：canonical 轮换不能落到池 lane 已占用的 upstream；lane 自己的轮换
# （state dir 是 slots/<lane>，没有嵌套 slots/）不受这条过滤影响。
LG="$TD/lane-guard"
mkdir -p "$LG/egress/slots/16" "$LG/home/.config/opencode"
printf 'relay:10.0.0.3:443\n' > "$LG/egress/slots/16/upstream"
CATL="$LG/egress/candidates.tsv"
STATEL="$LG/state.json"
printf 'relay\t10.0.0.1:443\tproxy-list\nrelay\t10.0.0.2:443\tproxy-list\nrelay\t10.0.0.3:443\tproxy-list\n' > "$CATL"
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$STATEL"
printf '10.0.0.1:443\t200\tok\t203.0.113.11\n10.0.0.2:443\t200\tok\t203.0.113.12\n10.0.0.3:443\t200\tok\t203.0.113.13\n' > "$LG/results"
HOME="$LG/home" \
EGRESS_STATE_DIR="$LG/egress" \
EGRESS_STATE_FILE="$STATEL" \
EGRESS_CANDIDATES_FILE="$CATL" \
EGRESS_BLACKLIST="$LG/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=1 \
MOCK_RESULTS="$LG/results" \
MOCK_SLEEP=0.1 \
MOCK_LOG="$LG/probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason manual > "$LG/out.log" 2>&1
rcg=$?
[ "$rcg" -eq 0 ] && [ "$(jq -r '.upstream' "$STATEL")" = "relay:10.0.0.1:443" ]
ck "R3876: canonical 跳过 lane 已占用 upstream 后选下一个候选" $?
grep -Fq 'skip lane-in-use relay:10.0.0.3:443' "$LG/out.log"
ck "R3876: 被 lane 占用的候选有显式跳过日志" $?
if grep -Fq '10.0.0.3:443' "$LG/probe.log" 2>/dev/null; then
  ck "R3876: 被 lane 占用的候选不进入预检" 1
else
  ck "R3876: 被 lane 占用的候选不进入预检" 0
fi

# 对照：lane 自己的轮换没有嵌套 slots/，同一候选仍可被选中。
mkdir -p "$LG/egress/slots/15"
CATL2="$LG/egress/slots/15/candidates.tsv"
STATEL2="$LG/lane-state.json"
printf 'relay\t10.0.0.3:443\tproxy-list\n' > "$CATL2"
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$STATEL2"
HOME="$LG/home" \
EGRESS_STATE_DIR="$LG/egress/slots/15" \
EGRESS_STATE_FILE="$STATEL2" \
EGRESS_CANDIDATES_FILE="$CATL2" \
EGRESS_BLACKLIST="$LG/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=1 \
MOCK_RESULTS="$LG/results" \
MOCK_SLEEP=0.1 \
MOCK_LOG="$LG/lane-probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason manual > "$LG/lane-out.log" 2>&1
rcl=$?
[ "$rcl" -eq 0 ] && [ "$(jq -r '.upstream' "$STATEL2")" = "relay:10.0.0.3:443" ]
ck "R3876: lane 自身轮换不受 canonical 过滤影响" $?


# ── R3968: bounded batch wait, slow head does not block fast tail ──────────
RS="$TD/r3968"
mkdir -p "$RS/egress" "$RS/home/.config/opencode"
printf 'relay\t10.0.0.9:443\tprev\n' > "$RS/egress/candidates.tsv"
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$RS/state.json"
printf 'relay\t10.0.1.1:443\tproxy-list\nrelay\t10.0.1.2:443\tproxy-list\n' > "$RS/egress/candidates.tsv"
printf '10.0.1.1:443\t200\tok\t203.0.113.11\n10.0.1.2:443\t200\tok\t203.0.113.12\n' > "$RS/results.tsv"
printf '10.0.1.1:443\t5\n10.0.1.2:443\t0.1\n' > "$RS/sleeps.tsv"
t0=$(date +%s%N)
HOME="$RS/home" \
EGRESS_STATE_DIR="$RS/egress" \
EGRESS_STATE_FILE="$RS/state.json" \
EGRESS_CANDIDATES_FILE="$RS/egress/candidates.tsv" \
EGRESS_BLACKLIST="$RS/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=2 \
EGRESS_ROTATE_BUDGET_S=4 \
EGRESS_ROTATE_GRACE_MS=300 \
MOCK_RESULTS="$RS/results.tsv" \
MOCK_SLEEP=5 \
MOCK_SLEEPS="$RS/sleeps.tsv" \
MOCK_LOG="$RS/probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason manual > "$RS/out.log" 2>&1
rcf=$?
t1=$(date +%s%N)
msf=$(( (t1 - t0) / 1000000 ))
[ "$rcf" -eq 0 ] && [ "$(jq -r '.upstream' "$RS/state.json")" = "relay:10.0.1.2:443" ]
ck "R3968: slow head candidate does not block a fast usable tail candidate" $?
[ "$msf" -lt 2000 ]
ck "R3968: fast tail wins after the grace window (${msf}ms < 2000ms)" $?
grep -Fq 'stopped slow probe after winner target=10.0.1.1:443' "$RS/out.log"
ck "R3968: slow probe is stopped after the winner grace window" $?
if ls "$RS/egress"/rotate-preflight.* >/dev/null 2>&1; then
  ck "R3968: stopped probes leave no rotate-preflight temp files" 1
else
  ck "R3968: stopped probes leave no rotate-preflight temp files" 0
fi
sleep 0.1
if pgrep -f "$TD/scripts/egress-preflight-zengate.sh 10.0.1.1:443" >/dev/null 2>&1; then
  ck "R3968: stopped slow probe descendants are reaped" 1
else
  ck "R3968: stopped slow probe descendants are reaped" 0
fi

# ── R3968: hard total budget kills hung candidates and preserves state ──────
RH="$TD/r3968-hung"
mkdir -p "$RH/egress" "$RH/home/.config/opencode"
printf 'relay\t10.0.2.1:443\tproxy-list\nrelay\t10.0.2.2:443\tproxy-list\n' > "$RH/egress/candidates.tsv"
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$RH/state.json"
cp "$RH/state.json" "$RH/state.before"
printf '10.0.2.1:443\t200\tok\t203.0.113.21\n10.0.2.2:443\t200\tok\t203.0.113.22\n' > "$RH/results.tsv"
t0=$(date +%s%N)
HOME="$RH/home" \
EGRESS_STATE_DIR="$RH/egress" \
EGRESS_STATE_FILE="$RH/state.json" \
EGRESS_CANDIDATES_FILE="$RH/egress/candidates.tsv" \
EGRESS_BLACKLIST="$RH/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=2 \
EGRESS_ROTATE_BUDGET_S=1 \
EGRESS_ROTATE_GRACE_MS=200 \
MOCK_RESULTS="$RH/results.tsv" \
MOCK_SLEEP=5 \
MOCK_LOG="$RH/probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason quota > "$RH/out.log" 2>&1
rch=$?
t1=$(date +%s%N)
msh=$(( (t1 - t0) / 1000000 ))
[ "$rch" -ne 0 ] && cmp -s "$RH/state.json" "$RH/state.before" \
  && [ "$(head -n 1 "$RH/egress/upstream" 2>/dev/null || true)" != "relay:10.0.2.1:443" ]
ck "R3968: hung batch fails closed without switching or corrupting state" $?
[ "$msh" -lt 2500 ]
ck "R3968: hung batch respects the rotation budget (${msh}ms < 2500ms)" $?
grep -Fq 'rotation budget 1s exhausted' "$RH/out.log"
ck "R3968: budget exhaustion is logged" $?
if ls "$RH/egress"/rotate-preflight.* >/dev/null 2>&1; then
  ck "R3968: budget stop removes rotate-preflight temp files" 1
else
  ck "R3968: budget stop removes rotate-preflight temp files" 0
fi

# ── R3968: stability trace timeout is capped by remaining budget ────────────
RT="$TD/r3968-trace"
mkdir -p "$RT/egress" "$RT/home/.config/opencode"
printf 'relay\t10.0.3.1:443\tproxy-list\n' > "$RT/egress/candidates.tsv"
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$RT/state.json"
printf '10.0.3.1:443\t200\tok\t203.0.113.31\n' > "$RT/results.tsv"
printf '10.0.3.1:443\t0.25\n' > "$RT/sleeps.tsv"
t0=$(date +%s%N)
HOME="$RT/home" \
EGRESS_STATE_DIR="$RT/egress" \
EGRESS_STATE_FILE="$RT/state.json" \
EGRESS_CANDIDATES_FILE="$RT/egress/candidates.tsv" \
EGRESS_BLACKLIST="$RT/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=1 \
EGRESS_ROTATE_BUDGET_S=1 \
EGRESS_ROTATE_GRACE_MS=100 \
EGRESS_TRACE_TIMEOUT=6 \
MOCK_TRACE_LOG="$RT/trace.log" \
MOCK_RESULTS="$RT/results.tsv" \
MOCK_SLEEP=5 \
MOCK_SLEEPS="$RT/sleeps.tsv" \
MOCK_LOG="$RT/probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason manual > "$RT/out.log" 2>&1
rct=$?
t1=$(date +%s%N)
mst=$(( (t1 - t0) / 1000000 ))
[ "$rct" -eq 0 ]
ck "R3968: trace succeeds inside the remaining rotation budget" $?
logged_tmo=$(head -n 1 "$RT/trace.log" 2>/dev/null || echo "")
[ -n "$logged_tmo" ] && awk -v t="$logged_tmo" 'BEGIN { exit !(t > 0 && t < 1.0) }'
ck "R3968: stability trace timeout capped by remaining budget (${logged_tmo:-missing}s < 1.0s)" $?
[ "$mst" -lt 2000 ]
ck "R3968: rotation with capped trace stays bounded (${mst}ms < 2000ms)" $?

# ── R3968: manual rotate also skips slot-local quota-blocked candidates ─────
RQ="$TD/r3968-quota"
mkdir -p "$RQ/egress/slots/1" "$RQ/home/.config/opencode"
printf 'relay\t10.0.4.1:443\tproxy-list\nrelay\t10.0.4.2:443\tproxy-list\n' > "$RQ/egress/slots/1/candidates.tsv"
printf 'relay:10.0.4.1:443\n' > "$RQ/egress/slots/1/quota-blocked.txt"
printf '{"kind":"relay","upstream":"relay:10.0.0.9:443","egress_ip":"198.51.100.7","direct_ip":"198.51.100.7"}\n' > "$RQ/state.json"
printf '10.0.4.1:443\t200\tok\t203.0.113.41\n10.0.4.2:443\t200\tok\t203.0.113.42\n' > "$RQ/results.tsv"
HOME="$RQ/home" \
EGRESS_STATE_DIR="$RQ/egress/slots/1" \
EGRESS_STATE_FILE="$RQ/state.json" \
EGRESS_CANDIDATES_FILE="$RQ/egress/slots/1/candidates.tsv" \
EGRESS_BLACKLIST="$RQ/home/egress-blacklist.json" \
EGRESS_PROBE_MODEL=mock \
EGRESS_HOT_SWITCH_PREFLIGHT_MODE=zengate \
EGRESS_ROTATE_PARALLEL=1 \
EGRESS_EXTRA_ROTATE=1 \
MOCK_RESULTS="$RQ/results.tsv" \
MOCK_SLEEP=0.05 \
MOCK_LOG="$RQ/probe.log" \
bash "$TD/scripts/egress-rotate.sh" --reason manual > "$RQ/out.log" 2>&1
rcq=$?
[ "$rcq" -eq 0 ] && [ "$(jq -r '.upstream' "$RQ/state.json")" = "relay:10.0.4.2:443" ]
ck "R3968: manual slot rotate skips slot-local quota-blocked candidates" $?
grep -Fq 'skip quota-limited relay:10.0.4.1:443' "$RQ/out.log"
ck "R3968: slot-local quota skip is logged" $?

echo
testlib_finish "egress-rotate-batch"
