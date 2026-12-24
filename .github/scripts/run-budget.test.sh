#!/usr/bin/env bash
# R3952: offline regression for the gradual-recovery run-time budget.
#
# Operator policy (2026-12-18):
#   * allowance recovers gradually at 1/R of elapsed wall time (default R=10,
#     i.e. every 10 seconds restores 1 second, running or idle);
#   * automatic starts need at least 90 minutes (remaining >= 5400);
#   * user starts need at least 30 minutes (remaining >= 1800); below that the
#     start is held until gradual recovery reaches the threshold, with no
#     ledger reset or bypass;
#   * only actual OpenCode runtime is charged (intervals recorded by
#     run-opencode.sh); setup/teardown and skipped rounds charge zero.
#
# The ledger lives in a repository variable (`CI_RUN_BUDGET_LEDGER`) shared by
# preflight, the round, failure_guard and the watchdog. This test drives the
# real helper against a fake `gh` and a real temp ledger, then locks the
# workflow/watchdog/script wiring.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
B="$HERE/run-budget.sh"
WF="$HERE/../workflows/iterate.yml"
WD="$HERE/../workflows/watchdog.yml"
RO="$HERE/run-opencode.sh"
SG="$HERE/stale-run-guard.sh"
fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" rc="$2"
  if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}
eq() {
  total=$((total + 1))
  local msg="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    echo "PASS  $msg"
  else
    echo "FAIL  $msg (got='$got' want='$want')"
    fail=1
  fi
}
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1; }

[ -f "$B" ] || { echo "FAIL  run-budget.sh exists"; echo "run-budget: FAIL"; exit 1; }
[ -x "$B" ] || { echo "FAIL  run-budget.sh is executable"; echo "run-budget: FAIL"; exit 1; }
[ -f "$WF" ] && [ -f "$WD" ] && [ -f "$RO" ] && [ -f "$SG" ] || {
  echo "FAIL  workflow/script files exist"; echo "run-budget: FAIL"; exit 1;
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/run-budget.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
mkdir -p "$TD/bin"
cat > "$TD/bin/gh" <<'EOG'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:?}"
if [ "${1:-}" = "variable" ] && [ "${2:-}" = "get" ]; then
  if [ "${GH_GET_FAIL:-0}" = "1" ]; then
    echo "HTTP 500: simulated API failure" >&2
    exit 1
  fi
  if [ -f "${GH_STATE_FILE:?}" ]; then
    cat "$GH_STATE_FILE"
    exit 0
  fi
  echo "variable not found" >&2
  exit 1
fi
if [ "${1:-}" = "variable" ] && [ "${2:-}" = "set" ]; then
  if [ "${GH_SET_FAIL:-0}" = "1" ]; then
    echo "HTTP 500: simulated write failure" >&2
    exit 1
  fi
  shift 2
  body=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --body) body="${2:-}"; shift 2 ;;
      --repo) shift 2 ;;
      *) shift ;;
    esac
  done
  printf '%s' "$body" > "${GH_STATE_FILE:?}"
  exit 0
fi
echo "unexpected gh invocation: $*" >&2
exit 1
EOG
chmod +x "$TD/bin/gh"

# Clean ambient budget configuration so each case is explicit.
unset CI_RUN_BUDGET_LIMIT_SECONDS CI_RUN_BUDGET_RECOVERY_DIVISOR \
      CI_RUN_BUDGET_TAIL_MARGIN_SECONDS CI_RUN_BUDGET_AUTO_MIN_START_SECONDS \
      CI_RUN_BUDGET_USER_MIN_START_SECONDS CI_RUN_BUDGET_LEDGER_VAR \
      CI_RUN_BUDGET_NOW CI_RUN_BUDGET_TOKEN CI_RUN_BUDGET_MODE

run_rb() {
  : > "$TD/gh.log"
  env -u GITHUB_REPOSITORY -u CI_RUN_BUDGET_NOW -u CI_RUN_BUDGET_TOKEN \
    -u CI_RUN_BUDGET_MODE \
    PATH="$TD/bin:$PATH" GITHUB_REPOSITORY="${TEST_REPO-owner/repo}" \
    GH_LOG="$TD/gh.log" GH_STATE_FILE="$TD/state" \
    GH_GET_FAIL="${GH_GET_FAIL:-0}" GH_SET_FAIL="${GH_SET_FAIL:-0}" \
    CI_RUN_BUDGET_LIMIT_SECONDS="${LIMIT:-5400}" \
    CI_RUN_BUDGET_RECOVERY_DIVISOR="${DIV:-10}" \
    CI_RUN_BUDGET_TAIL_MARGIN_SECONDS="${MARGIN:-120}" \
    CI_RUN_BUDGET_AUTO_MIN_START_SECONDS="${AUTO_MIN:-5400}" \
    CI_RUN_BUDGET_USER_MIN_START_SECONDS="${USER_MIN:-1800}" \
    CI_RUN_BUDGET_LEDGER_VAR="${VARNAME:-CI_RUN_BUDGET_LEDGER}" \
    bash "$B" "$@"
}
set_state() { printf '%s' "$1" > "$TD/state"; }
state_now() { cat "$TD/state" 2>/dev/null || true; }
reset_case() {
  rm -f "$TD/state"
  LIMIT=5400; DIV=10; MARGIN=120; AUTO_MIN=5400; USER_MIN=1800
  VARNAME=CI_RUN_BUDGET_LEDGER; GH_GET_FAIL=0; GH_SET_FAIL=0
}

# --- R3988: stop-card wait reason comes from helper normalized config ------
reset_case
DIV=8; AUTO_MIN=5400
out=$(TG_TZ=UTC run_rb wait-reason --resume-at 100000 2>&1); rc=$?
eq "R3988: wait-reason exits 0 without touching gh" "$rc" "0"
eq "R3988: wait-reason includes dynamic threshold/divisor/resume hint" \
  "$out" "自动续跑需剩余运行预算至少恢复 90 分钟（每 8 秒恢复 1 秒）（预计 $(TZ=UTC date -d @100000 '+%Y-%m-%d %H:%M %Z')）"
reset_case
DIV=8
out=$(run_rb wait-reason 2>&1)
eq "R3988: wait-reason omits hint when resume_at is absent" \
  "$out" "自动续跑需剩余运行预算至少恢复 90 分钟（每 8 秒恢复 1 秒）"
reset_case
MARGIN=0; AUTO_MIN=90; DIV=bad
out=$(run_rb wait-reason 2>&1)
eq "R3988: wait-reason uses seconds for non-minute threshold and normalizes invalid divisor" \
  "$out" "自动续跑需剩余运行预算至少恢复 90 秒（每 10 秒恢复 1 秒）"
out=$(env -u CI_RUN_BUDGET_LIMIT_SECONDS -u CI_RUN_BUDGET_RECOVERY_DIVISOR \
  -u CI_RUN_BUDGET_TAIL_MARGIN_SECONDS -u CI_RUN_BUDGET_AUTO_MIN_START_SECONDS \
  -u CI_RUN_BUDGET_USER_MIN_START_SECONDS bash "$B" wait-reason 2>&1)
eq "R3988: wait-reason falls back to single-source defaults when env is unset" \
  "$out" "自动续跑需剩余运行预算至少恢复 90 分钟（每 10 秒恢复 1 秒）"

# --- empty / missing ledger -------------------------------------------------
reset_case
out=$(run_rb check --now 100000 2>&1); rc=$?
eq "missing ledger variable is an empty ledger (check succeeds)" "$rc" "0"
eq "empty ledger is available for auto (full 5400s)" "$(field "$out" available)" "true"
eq "empty ledger reports auto mode by default" "$(field "$out" start_mode)" "auto"
eq "empty ledger reports zero used time" "$(field "$out" used)" "0"
eq "empty ledger has full remaining allowance" "$(field "$out" remaining)" "5400"
eq "empty ledger reports default limit 5400" "$(field "$out" limit)" "5400"
eq "empty ledger reports recovery divisor 10" "$(field "$out" recovery_divisor)" "10"
eq "empty ledger reports auto threshold 5400" "$(field "$out" auto_min_start)" "5400"
eq "empty ledger reports user threshold 1800" "$(field "$out" user_min_start)" "1800"
eq "empty ledger reports margin 120" "$(field "$out" margin)" "120"
eq "empty ledger next_at is zero when available" "$(field "$out" next_at)" "0"
eq "empty ledger is serialized as '-'" "$(field "$out" ledger)" "-"
ck "check is read-only (never calls variable set)" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"
out=$(run_rb check --mode user --now 100000 2>&1)
eq "check --mode user reports user mode" "$(field "$out" start_mode)" "user"
eq "check --mode user is available with full allowance" "$(field "$out" available)" "true"
eq "check --mode user next_at is zero" "$(field "$out" next_at)" "0"

# --- reserve: worst-case gross reservation, launch-relative deadline --------
reset_case
out=$(run_rb reserve --now 100000 --token r1 2>&1); rc=$?
eq "auto reserve succeeds on an empty ledger" "$rc" "0"
eq "auto reserve reports available=true" "$(field "$out" available)" "true"
eq "auto reserve reports start_mode=auto" "$(field "$out" start_mode)" "auto"
eq "auto reserve returns the token" "$(field "$out" token)" "r1"
eq "auto reserve starts at the requested epoch" "$(field "$out" start)" "100000"
eq "auto reserve grants the full remaining allowance" "$(field "$out" allowance)" "5400"
# (5400 - 120) * 10/9 = 5866.67 -> floor 5866s from the actual OpenCode launch.
eq "deadline offset includes in-run recovery (10/9 scaling)" "$(field "$out" deadline_offset)" "5866"
# floor(5400 * 10/9) = 6000s gross covers the worst case, not just the deadline.
eq "pending reservation stores max gross duration 6000s" "$(field "$out" ledger)" "r1:100000:106000"
eq "pending reservation blocks the full allowance" "$(field "$out" used)" "5400"
eq "pending reservation leaves zero remaining" "$(field "$out" remaining)" "0"
ck "reserve calls gh variable set" "$(grep -q 'variable set CI_RUN_BUDGET_LEDGER' "$TD/gh.log" && echo 0 || echo 1)"

# A killed runner never finalizes; the full 6000s worst-case reservation stays
# and capacity recovers gradually at 1/10 of elapsed wall time.
out=$(run_rb check --now 100010 2>&1); rc=$?
eq "check while reservation is pending succeeds" "$rc" "0"
eq "pending interval still blocks full allowance" "$(field "$out" used)" "5400"
eq "pending interval blocks availability" "$(field "$out" available)" "false"
# debtR=60000-(t-100000); availability needs debtR<=0 => t=160000.
eq "pending reservation fully recovers at now+60000s" "$(field "$out" next_at)" "160000"
ck "check does not rewrite the ledger" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"
out=$(run_rb check --now 159999 2>&1)
eq "one second before full recovery auto is still unavailable" "$(field "$out" available)" "false"
eq "one second before full recovery remaining is 5399s" "$(field "$out" remaining)" "5399"
eq "one second before full recovery next_at is exact" "$(field "$out" next_at)" "160000"
out=$(run_rb check --now 160000 2>&1)
eq "at full recovery auto is available" "$(field "$out" available)" "true"
eq "at full recovery remaining is 5400s" "$(field "$out" remaining)" "5400"

out=$(run_rb reserve --now 159999 --token rbad 2>&1); rc=$?
eq "denied auto reserve exits 0 with a decision" "$rc" "0"
eq "denied auto reserve reports available=false" "$(field "$out" available)" "false"
eq "denied auto reserve has no token" "$(field "$out" token)" ""
eq "denied auto reserve has no deadline offset" "$(field "$out" deadline_offset)" ""
eq "denied auto reserve publishes next_at" "$(field "$out" next_at)" "160000"
ck "denied auto reserve does not write the ledger" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"
eq "denied auto reserve preserves ledger state" "$(state_now)" "r1:100000:106000"

# --- finalize: actual OpenCode runtime refunds the reservation ---------------
reset_case
run_rb reserve --now 100000 --token a >/dev/null 2>&1
out=$(run_rb finalize --now 100600 --token a --intervals "100000:100600" 2>&1); rc=$?
eq "finalize with intervals succeeds" "$rc" "0"
eq "finalize reports active_seconds=600" "$(field "$out" active_seconds)" "600"
# 600s active costs 600 - 600/10 = 540s net; remaining 4860s.
eq "finalize counts in-run recovery (600s active costs 540s)" "$(field "$out" used)" "540"
eq "finalize remaining reflects gradual recovery" "$(field "$out" remaining)" "4860"
eq "finalize uses auto threshold, so 4860s is not enough to relay" "$(field "$out" available)" "false"
eq "finalize next_at waits for full 90m recovery" "$(field "$out" next_at)" "106000"
eq "finalize shrinks the reservation to the actual interval" "$(field "$out" ledger)" "a:100000:100600"
eq "finalize persists the settled ledger" "$(state_now)" "a:100000:100600"

out=$(run_rb check --mode user --now 100600 2>&1)
eq "check --mode user with 4860s remains available" "$(field "$out" available)" "true"
eq "check --mode user reports next_at zero" "$(field "$out" next_at)" "0"

# Idle wall time also recovers at 1/10: after 10 elapsed seconds, +1s balance.
out=$(run_rb check --now 100610 2>&1)
eq "10 idle seconds restore 1s of budget" "$(field "$out" remaining)" "4861"
out=$(run_rb check --now 100609 2>&1)
eq "9 idle seconds do not yet restore a whole second" "$(field "$out" remaining)" "4860"

# --- zero-runtime round: skipped/failed OpenCode costs zero ------------------
reset_case
run_rb reserve --now 100000 --token zero >/dev/null 2>&1
out=$(run_rb finalize --now 100600 --token zero --intervals "" 2>&1); rc=$?
eq "finalize with empty --intervals succeeds (zero-runtime round)" "$rc" "0"
eq "empty intervals report active_seconds=0" "$(field "$out" active_seconds)" "0"
eq "empty intervals charge zero allowance" "$(field "$out" used)" "0"
eq "empty intervals restore the full remaining allowance" "$(field "$out" remaining)" "5400"
eq "zero-runtime round is immediately available for auto retry/relay" "$(field "$out" available)" "true"
eq "zero-runtime finalize emits empty ledger as '-'" "$(field "$out" ledger)" "-"
eq "zero-runtime finalize persists '-'" "$(state_now)" "-"
ck "empty finalize removes the zero-runtime reservation" "$(! grep -q 'zero:' <(printf '%s' "$(state_now)") && echo 0 || echo 1)"

# Zero-interval finalize of a new token must not erase other rounds' ledger.
reset_case
set_state 'old:100000:100100'
out=$(run_rb finalize --now 100100 --token new --intervals "" 2>&1)
eq "zero-interval finalize keeps prior intervals" "$(field "$out" ledger)" "old:100000:100100"
eq "zero-interval finalize still computes prior net usage" "$(field "$out" used)" "90"
eq "zero-interval finalize reports active_seconds=0" "$(field "$out" active_seconds)" "0"

# --- deadline proof: running to the launch-relative deadline leaves 120s -----
reset_case
out=$(run_rb reserve --now 200000 --token full 2>&1)
eq "full allowance launch-relative deadline offset is 5866s" "$(field "$out" deadline_offset)" "5866"
eq "full allowance reservation ends at +6000s gross" "$(field "$out" ledger)" "full:200000:206000"
out=$(run_rb finalize --now 205866 --token full --intervals "200000:205866" 2>&1)
eq "finalize at deadline reports active_seconds=5866" "$(field "$out" active_seconds)" "5866"
eq "running to the deadline leaves the 120s tail margin" "$(field "$out" remaining)" "120"
eq "running to the deadline consumed allowance-margin net" "$(field "$out" used)" "5280"
eq "deadline run stayed within the 5400s cap" "$(field "$out" available)" "false"
eq "deadline run next_at waits for debt to reach zero" "$(field "$out" next_at)" "258660"

# --- overrun is recorded, not hidden ----------------------------------------
reset_case
run_rb reserve --now 100000 --token over >/dev/null 2>&1
out=$(run_rb finalize --now 110000 --token over --intervals "100000:110000" 2>&1); rc=$?
eq "overrun finalize succeeds" "$rc" "0"
eq "overrun is recorded as actual interval beyond the reservation" "$(field "$out" ledger)" "over:100000:110000"
eq "overrun leaves zero remaining" "$(field "$out" remaining)" "0"
eq "overrun blocks availability" "$(field "$out" available)" "false"
# debtR at 110000 = 100000 - 10000 = 90000; recovers at 1 unit/s => 200000.
eq "overrun next_at recovers gradually" "$(field "$out" next_at)" "200000"

# --- automatic starts require the full 90m allowance -------------------------
reset_case
set_state 'x:100000:100100'
out=$(run_rb check --now 100999 2>&1)
eq "auto holds at 5399s remaining (one second short of 90m)" "$(field "$out" available)" "false"
eq "auto threshold reports exact remaining 5399" "$(field "$out" remaining)" "5399"
eq "auto threshold publishes next_at when 90m returns" "$(field "$out" next_at)" "101000"
out=$(run_rb check --now 101000 2>&1)
eq "auto launches when remaining reaches exactly 5400" "$(field "$out" available)" "true"
eq "auto at full remaining reports 5400" "$(field "$out" remaining)" "5400"
ck "auto at full remaining reports available via check exit 0" "$([ "$(field "$out" available)" = "true" ] && echo 0 || echo 1)"
before=$(state_now)
out=$(run_rb reserve --now 100999 --token xr 2>&1)
eq "auto reserve denied below full 90m" "$(field "$out" available)" "false"
eq "auto reserve denial leaves ledger unchanged" "$(state_now)" "$before"
out=$(run_rb reserve --now 101000 --token xr 2>&1)
eq "auto reserve allowed at full 90m" "$(field "$out" available)" "true"
eq "auto reserve at full 90m prunes decayed history and stores 6000s" "$(field "$out" ledger)" "xr:101000:107000"

# --- user starts require >=30m, otherwise wait for gradual recovery ----------
reset_case
set_state 'u:100000:102000'
out=$(run_rb check --mode user --now 101999 2>&1)
eq "user check with 3599s is available at 30m threshold" "$(field "$out" available)" "true"
eq "user check below auto threshold reports 3599s remaining" "$(field "$out" remaining)" "3599"
eq "user check below auto threshold reports next_at=0" "$(field "$out" next_at)" "0"
out=$(run_rb check --mode user --now 102000 2>&1)
eq "user check at 3600s remaining is available" "$(field "$out" available)" "true"
eq "user check at 3600s reports 3600s remaining" "$(field "$out" remaining)" "3600"

reset_case
set_state 'u:100000:102000'
out=$(run_rb reserve --mode user --now 102000 --token u2 2>&1); rc=$?
eq "user reserve at 3600s remaining succeeds" "$rc" "0"
eq "user reserve keeps the remaining allowance" "$(field "$out" allowance)" "3600"
eq "user reserve uses matching deadline offset (3866s)" "$(field "$out" deadline_offset)" "3866"
eq "user reserve keeps prior interval plus 4000s gross reservation" \
  "$(field "$out" ledger)" "u:100000:102000;u2:102000:106000"
eq "user reserve reports start_mode=user" "$(field "$out" start_mode)" "user"

# Below 30m user starts are held without any reset bypass.
reset_case
set_state 'u:100000:104000'
out=$(run_rb check --mode user --now 100001 2>&1); rc=$?
eq "user check below 30m succeeds with a decision" "$rc" "0"
eq "user check below 30m reports available=false" "$(field "$out" available)" "false"
eq "user check below 30m reports 1400s remaining" "$(field "$out" remaining)" "1400"
eq "user check below 30m publishes recovery next_at" "$(field "$out" next_at)" "104000"
ck "user check below 30m never rewrites the ledger" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"
out=$(run_rb reserve --mode user --now 100001 --token ur 2>&1); rc=$?
eq "user reserve below 30m returns a decision" "$rc" "0"
eq "user reserve below 30m is denied" "$(field "$out" available)" "false"
eq "user reserve below 30m has no token" "$(field "$out" token)" ""
eq "user reserve below 30m preserves ledger state" "$(state_now)" "u:100000:104000"
out=$(run_rb check --mode user --now 103999 2>&1)
eq "user check one second before recovery still held" "$(field "$out" available)" "false"
eq "user check one second before recovery has 1799s" "$(field "$out" remaining)" "1799"
out=$(run_rb reserve --mode user --now 104000 --token ur 2>&1); rc=$?
eq "user reserve allowed at exactly 1800s" "$rc" "0"
eq "user reserve at 30m grants 1800s allowance" "$(field "$out" allowance)" "1800"
eq "user reserve at 30m uses matching deadline offset (1866s)" "$(field "$out" deadline_offset)" "1866"
eq "user reserve at 30m keeps prior interval plus 2000s gross reservation" \
  "$(field "$out" ledger)" "u:100000:104000;ur:104000:106000"

# --- missing reservation / interval clamping --------------------------------
reset_case
out=$(run_rb finalize --now 101000 --token ghost --intervals "100000:100500" 2>&1); rc=$?
eq "finalize without a stored reservation still succeeds" "$rc" "0"
eq "missing reservation is recreated from measured intervals" "$(field "$out" ledger)" "ghost:100000:100500"
eq "missing reservation reports active_seconds=500" "$(field "$out" active_seconds)" "500"
# 500s active charged at start; 1000s elapsed decay -> net 400s used.
eq "recreated interval counts measured time with recovery" "$(field "$out" used)" "400"
eq "recreated interval remaining accounts for idle decay" "$(field "$out" remaining)" "5000"
reset_case
out=$(run_rb finalize --now 101000 --token ghost --intervals "100000:999999" 2>&1)
eq "malicious/corrupt measured end is clamped to limit*div horizon" "$(field "$out" ledger)" "ghost:100000:154000"
eq "clamped interval active_seconds matches the capped duration" "$(field "$out" active_seconds)" "54000"

# --- multiple intervals: charges sum, global gradual recovery ---------------
reset_case
set_state 'a:100000:101800;b:102000:103800'
out=$(run_rb check --now 103800 2>&1)
# 3600 active - 3800/10=380 recovery = 3220s used.
eq "two intervals recover during and between runs" "$(field "$out" used)" "3220"
eq "two intervals leave 2180s remaining" "$(field "$out" remaining)" "2180"
eq "two intervals block auto launch" "$(field "$out" available)" "false"
eq "multi-interval next_at uses gradual recovery" "$(field "$out" next_at)" "136000"
out=$(run_rb check --now 135999 2>&1)
eq "multi-interval one second before next_at held" "$(field "$out" available)" "false"
eq "multi-interval one second before next_at has 5399s" "$(field "$out" remaining)" "5399"
out=$(run_rb check --now 136000 2>&1)
eq "multi-interval capacity returns at next_at" "$(field "$out" available)" "true"
eq "multi-interval remaining at next_at is 5400s" "$(field "$out" remaining)" "5400"

# R4033: idle beyond full recovery becomes accumulated credit; historical
# anchors must be kept so the credit is not lost.
reset_case
set_state 'old:1:100;keep:60000:61000'
out=$(run_rb check --now 62000 2>&1)
eq "long idle keeps historical anchors needed for accumulated credit" \
  "$(field "$out" ledger)" "old:1:100;keep:60000:61000"
eq "used reports net delta (negative means accumulated surplus)" \
  "$(field "$out" used)" "-5100"
eq "idle beyond full recovery accumulates to 10500s" \
  "$(field "$out" remaining)" "10500"
eq "accumulated balance is available for auto start" \
  "$(field "$out" available)" "true"
eq "accumulated balance reports next_at zero" \
  "$(field "$out" next_at)" "0"

# --- R4033: unbounded account accumulation vs per-round cap --------------
reset_case
DIV=10
set_state 'x:100000:101000'
out=$(run_rb check --now 200000 2>&1)
eq "R4033: long idle surplus exceeds the per-round limit" \
  "$(field "$out" remaining)" "14400"
eq "R4033: surplus balance reports negative used (credit)" \
  "$(field "$out" used)" "-9000"
eq "R4033: surplus balance is available for auto start" \
  "$(field "$out" available)" "true"
out=$(run_rb reserve --now 200000 --token cap 2>&1); rc=$?
eq "R4033: reserve with surplus succeeds" "$rc" "0"
eq "R4033: reserve caps single-round allowance at limit" \
  "$(field "$out" allowance)" "5400"
eq "R4033: reserve leaves surplus balance in the account" \
  "$(field "$out" remaining)" "8400"
eq "R4033: reserve keeps exact prior interval plus capped gross reservation" \
  "$(field "$out" ledger)" "x:100000:101000;cap:200000:206000"

# A day of idle adds 8640s at divisor 10, and a second day keeps accumulating
# without any capacity cap.
reset_case
DIV=10
set_state 'x:100000:101000'
out=$(run_rb check --now 187400 2>&1)
eq "R4033: one idle day adds 8640s above the recovered balance" \
  "$(field "$out" remaining)" "13140"
out=$(run_rb check --now 273800 2>&1)
eq "R4033: second idle day keeps accumulating without cap" \
  "$(field "$out" remaining)" "21780"

# More than 12 entries fold completed old intervals into an equivalent _carry
# anchor (earliest start + total duration); balance stays exact.
reset_case
DIV=10
state13=""
for _i in $(seq 1 13); do
  _s=$((_i * 100)); _e=$((_s + 60))
  state13="${state13:+$state13;}t${_i}:${_s}:${_e}"
done
set_state "$state13"
out=$(run_rb check --now 200000 2>&1)
eq "R4033: >12 ledger entries fold into a single _carry anchor" \
  "$(field "$out" ledger)" "_carry:100:880"
eq "R4033: folded carry preserves the exact remaining balance" \
  "$(field "$out" remaining)" "24610"
eq "R4033: folded carry preserves negative used credit" \
  "$(field "$out" used)" "-19210"

# Current finalize token family is excluded from folding so retries are
# idempotent.
reset_case
DIV=10
set_state "$state13"
out=$(run_rb finalize --now 200000 --token fresh --intervals "199000:199087" 2>&1)
eq "R4033: finalize folds old entries but keeps current token" \
  "$(field "$out" ledger)" "_carry:100:880;fresh:199000:199087"
out=$(run_rb finalize --now 200000 --token fresh --intervals "199000:199087" 2>&1)
eq "R4033: repeated finalize of same token is idempotent" \
  "$(field "$out" ledger)" "_carry:100:880;fresh:199000:199087"

# --- multiple measured OpenCode intervals (hot-switch attempts) --------------
reset_case
run_rb reserve --now 400000 --token multi >/dev/null 2>&1
out=$(run_rb finalize --now 400900 --token multi --intervals "400000:400300;400600:400800" 2>&1)
eq "multi-interval finalize sums active durations" "$(field "$out" active_seconds)" "500"
# 500s active, 900s elapsed -> net 410s used, remaining 3190s.
eq "multi-interval finalize charges only active time net of recovery" "$(field "$out" used)" "410"
eq "multi-interval finalize persists both measured intervals as token.1/token.2" \
  "$(field "$out" ledger)" "multi:400000:400300;multi.2:400600:400800"

# --- R4039: self-relay mode for early-ended rounds --------------------------
reset_case
DIV=8
run_rb reserve --now 100000 --token early >/dev/null 2>&1
out=$(run_rb finalize --now 100088 --token early --intervals "100000:100087" 2>&1); rc=$?
eq "R4039: early-stop finalize succeeds" "$rc" "0"
eq "R4039: early-stop finalize records 87s active" "$(field "$out" active_seconds)" "87"
eq "R4039: early-stop only consumes 76s net" "$(field "$out" used)" "76"
eq "R4039: early-stop leaves 5324s remaining" "$(field "$out" remaining)" "5324"
eq "R4039: cold auto availability stays false below 90m" "$(field "$out" available)" "false"
eq "R4039: cold auto next_at waits for full recovery" "$(field "$out" next_at)" "100696"
eq "R4039: self_relay_available is true at 5324s" "$(field "$out" self_relay_available)" "true"
eq "R4039: self_relay_min_start reuses user threshold (1800s)" "$(field "$out" self_relay_min_start)" "1800"
out=$(run_rb reserve --mode relay --now 100088 --token rel 2>&1); rc=$?
eq "R4039: relay reserve succeeds immediately" "$rc" "0"
eq "R4039: relay reserve reports start_mode=relay" "$(field "$out" start_mode)" "relay"
eq "R4039: relay reserve grants min(remaining, limit)" "$(field "$out" allowance)" "5324"
eq "R4039: relay reserve deadline offset scales from allowance" "$(field "$out" deadline_offset)" "5947"
eq "R4039: relay reserve appends worst-case gross reservation" \
  "$(field "$out" ledger)" "early:100000:100087;rel:100088:106172"

# 1800s exactly allows self-relay; 1799s holds until gradual recovery.
reset_case
DIV=10
set_state 'x:100000:104000'
out=$(run_rb check --mode relay --now 104000 2>&1)
eq "R4039: relay mode allows exactly 1800s remaining" "$(field "$out" available)" "true"
eq "R4039: relay mode reports min_start=1800" "$(field "$out" min_start)" "1800"
eq "R4039: auto mode still reports 1800s below cold threshold" \
  "$(run_rb check --mode auto --now 104000 2>&1 | sed -n 's/^available=//p')" "false"
out=$(run_rb check --mode relay --now 103990 2>&1)
eq "R4039: relay mode holds at 1799s remaining" "$(field "$out" available)" "false"
eq "R4039: relay mode reports 1799s remaining" "$(field "$out" remaining)" "1799"
eq "R4039: relay mode next_at recovers to 1800s" "$(field "$out" next_at)" "104000"

# Full 90m round leaves only the 120s tail margin: no self-relay.
reset_case
run_rb reserve --now 100000 --token full >/dev/null 2>&1
out=$(run_rb finalize --now 105866 --token full --intervals "100000:105866" 2>&1)
eq "R4039: full round leaves 120s tail margin" "$(field "$out" remaining)" "120"
eq "R4039: tail margin cannot self-relay" "$(field "$out" self_relay_available)" "false"

# self_relay_min_start = min(user_min, auto_min); no new repository variable.
reset_case
LIMIT=5400 DIV=10 MARGIN=120 AUTO_MIN=3600 USER_MIN=5000
out=$(run_rb check --mode relay --now 100000 2>&1)
eq "R4039: relay threshold takes min(user_min, auto_min)" \
  "$(field "$out" self_relay_min_start)" "3600"
reset_case
LIMIT=5400 DIV=10 MARGIN=120 AUTO_MIN=1000 USER_MIN=1800
out=$(run_rb check --mode relay --now 100000 2>&1)
eq "R4039: relay threshold follows lower auto_min too" \
  "$(field "$out" self_relay_min_start)" "1000"

# --- custom limit/divisor/margin/thresholds ---------------------------------
reset_case
LIMIT=7200 DIV=4 MARGIN=300 AUTO_MIN=3600 USER_MIN=1800
out=$(run_rb reserve --now 200000 --token c 2>&1)
eq "custom limit/divisor/margin allowance" "$(field "$out" allowance)" "7200"
eq "custom divisor is reported" "$(field "$out" recovery_divisor)" "4"
eq "custom recovery divisor sets max gross reservation (4/3)" "$(field "$out" ledger)" "c:200000:209600"
eq "custom tail margin and recovery set deadline offset" "$(field "$out" deadline_offset)" "9200"
eq "custom limit is reported" "$(field "$out" limit)" "7200"
eq "custom margin is reported" "$(field "$out" margin)" "300"
reset_case
LIMIT=10 MARGIN=999
out=$(run_rb reserve --now 300000 --token tiny 2>&1)
eq "margin >= limit is clamped to limit-1" "$(field "$out" margin)" "9"
eq "auto threshold clamps to tiny limit" "$(field "$out" auto_min_start)" "10"
eq "user threshold clamps to tiny limit" "$(field "$out" user_min_start)" "10"
eq "clamped margin still grants a positive deadline offset" "$(field "$out" deadline_offset)" "1"
eq "tiny limit reservation uses floor(max gross) = 11s" "$(field "$out" ledger)" "tiny:300000:300011"

reset_case
LIMIT=1000 DIV=10 MARGIN=100 AUTO_MIN=800 USER_MIN=500
set_state 'x:100000:100333'
# duration 333s -> net 300s used at end -> remaining 700s.
out=$(run_rb check --mode auto --now 100333 2>&1)
eq "custom auto threshold 800 holds at 700s remaining" "$(field "$out" available)" "false"
eq "custom auto threshold next_at recovers to 800s (997s later)" "$(field "$out" next_at)" "101330"
out=$(run_rb check --mode user --now 100333 2>&1)
eq "custom user threshold 500 accepts 700s remaining" "$(field "$out" available)" "true"
eq "custom user threshold 500 reports next_at zero" "$(field "$out" next_at)" "0"
reset_case
LIMIT=1000 DIV=10 MARGIN=100 AUTO_MIN=800 USER_MIN=500
set_state 'x:100000:100557'
# duration 557s -> net 501s used at end -> remaining 498s (<500).
out=$(run_rb check --mode user --now 100557 2>&1)
eq "custom user threshold 500 holds at 498s remaining" "$(field "$out" available)" "false"
eq "custom user threshold 500 has 498s remaining" "$(field "$out" remaining)" "498"
eq "custom user threshold 500 recovers to 500s in 13s" "$(field "$out" next_at)" "100570"

# --- malformed config falls back to defaults --------------------------------
reset_case
LIMIT=abc DIV=xyz MARGIN=oops AUTO_MIN=bad USER_MIN=bad
out=$(run_rb reserve --now 400000 --token d 2>&1)
eq "non-numeric limit falls back to 5400s" "$(field "$out" allowance)" "5400"
eq "non-numeric recovery divisor falls back to 10" "$(field "$out" recovery_divisor)" "10"
eq "non-numeric margin falls back to 120s" "$(field "$out" margin)" "120"
eq "non-numeric auto threshold falls back to 5400s" "$(field "$out" auto_min_start)" "5400"
eq "non-numeric user threshold falls back to 1800s" "$(field "$out" user_min_start)" "1800"
eq "fallback config produces the default 6000s reservation" "$(field "$out" ledger)" "d:400000:406000"
reset_case
DIV=1
out=$(run_rb check --now 400000 2>&1)
eq "divisor < 2 falls back to 10" "$(field "$out" recovery_divisor)" "10"

# --- corruption and API failures fail closed ---------------------------------
reset_case
set_state 'corrupt:1:2;bad'
out=$(run_rb check --now 100000 2>&1); rc=$?
ck "malformed ledger exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
ck "malformed ledger reports invalid_ledger" "$(printf '%s' "$out" | grep -q 'error=invalid_ledger' && echo 0 || echo 1)"
out=$(run_rb reserve --now 100000 --token x 2>&1); rc=$?
ck "malformed ledger blocks reserve" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_ledger' && echo 0 || echo 1)"
ck "malformed ledger is never overwritten" "$(grep -q 'variable set' "$TD/gh.log" && echo 1 || echo 0)"
eq "malformed ledger state is preserved" "$(state_now)" "corrupt:1:2;bad"

reset_case
GH_GET_FAIL=1
out=$(run_rb check --now 100000 2>&1); rc=$?
ck "ledger read API failure exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
ck "ledger read failure reports ledger_read_failed" "$(printf '%s' "$out" | grep -q 'error=ledger_read_failed' && echo 0 || echo 1)"
reset_case
GH_SET_FAIL=1
out=$(run_rb reserve --now 100000 --token w 2>&1); rc=$?
ck "ledger write failure exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
ck "ledger write failure reports ledger_write_failed" "$(printf '%s' "$out" | grep -q 'error=ledger_write_failed' && echo 0 || echo 1)"
ck "failed reserve leaves no ledger file" "$([ ! -e "$TD/state" ] && echo 0 || echo 1)"

reset_case
run_rb reserve --now 100000 --token keep >/dev/null 2>&1
before=$(state_now)
GH_SET_FAIL=1
out=$(run_rb finalize --now 100500 --token keep --intervals "100000:100500" 2>&1); rc=$?
ck "failed finalize exits non-zero" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
eq "failed finalize keeps the full worst-case reservation" "$(state_now)" "$before"
eq "failed finalize only reports the proposed settled ledger" "$(field "$out" ledger)" "keep:100000:100500"

# --- argument validation ----------------------------------------------------
reset_case
out=$(run_rb reserve --now 100000 --token 'bad:token' 2>&1); rc=$?
ck "invalid token containing ':' is rejected" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_token' && echo 0 || echo 1)"
reset_case
out=$(TEST_REPO="" run_rb check --now 100000 2>&1); rc=$?
ck "missing repository context is rejected" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=missing_repo' && echo 0 || echo 1)"
reset_case
out=$(run_rb check --mode bogus --now 100000 2>&1); rc=$?
ck "invalid --mode is rejected" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'invalid mode' && echo 0 || echo 1)"
reset_case
out=$(run_rb finalize --now 100000 --token t --intervals "bad" 2>&1); rc=$?
ck "finalize rejects non-numeric intervals" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_arguments' && echo 0 || echo 1)"
reset_case
out=$(run_rb finalize --now 100000 --token t --intervals "100:90" 2>&1); rc=$?
ck "finalize rejects reversed intervals" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_arguments' && echo 0 || echo 1)"
reset_case
out=$(run_rb finalize --now 100000 --token t --intervals "1:2:3" 2>&1); rc=$?
ck "finalize rejects malformed three-field intervals" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_arguments' && echo 0 || echo 1)"
reset_case
out=$(run_rb finalize --now 100000 --token t --start bad --end 100 2>&1); rc=$?
ck "finalize rejects non-numeric legacy start" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_arguments' && echo 0 || echo 1)"
reset_case
out=$(run_rb reserve --now 100000 --current 103796 --token late 2>&1); rc=$?
ck "--current remains accepted as a compatibility no-op" "$([ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q 'available=true' && echo 0 || echo 1)"
eq "--current does not change the launch-relative reservation" "$(field "$out" ledger)" "late:100000:106000"
reset_case
out=$(run_rb bogus 2>&1); rc=$?
ck "unknown command exits usage error" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# --- R3975: shared round-end reason helper (notify + budget stop cards) -----
RH="$HERE/round-end-reason.sh"
ck "R3975: round-end-reason.sh exists, is executable and passes bash -n" \
  "$([ -f "$RH" ] && [ -x "$RH" ] && bash -n "$RH" 2>/dev/null && echo 0 || echo 1)"
rer() { env -i PATH="$PATH" "$@" bash "$RH"; }
quota_check() {
  env -i PATH="$PATH" bash -c '. "$1"; shift; if round_end_is_quota_round "$1" "$2" "$3"; then printf true; else printf false; fi' \
    _ "$RH" "$1" "$2" "$3"
}
reset_fields() {
  env -i PATH="$PATH" bash -c '. "$1"; shift; round_end_reset_fields "$1" "$2" "$3" "$4"' \
    _ "$RH" "$1" "$2" "$3" "$4"
}

eq "R3975: success reason" "$(rer RER_OUTCOME=success)" "opencode 正常结束"
eq "R3975: failure reason" "$(rer RER_OUTCOME=failure)" "opencode 失败（按失败计数）"
eq "R3975: healthy-turn failure reason" \
  "$(rer RER_OUTCOME=failure RER_HEALTHY_FAILURE=true)" \
  "opencode 异常结束（有健康回合，失败计数已复位）"
eq "R3975: silent exit reason" \
  "$(rer RER_OUTCOME=success RER_SILENT_EXIT=true)" \
  "opencode 退出但本轮无健康回合（按失败计数）"
eq "R3975: clean recovery success reason" \
  "$(rer RER_OUTCOME=success RER_RECOVERY_RUN=true)" \
  "干净恢复结束（本轮未保存）；下一轮恢复正常循环"
eq "R3975: watcher reason" \
  "$(rer RER_WATCHER=true RER_WATCHER_REASON='idle timeout: no active bot session')" \
  "watcher：idle timeout: no active bot session"
eq "R3975: watcher reason missing default" \
  "$(rer RER_WATCHER=true)" "watcher：watcher 结束本轮（未提供原因）"
eq "R3975: healthy quota round reason with reset hint" \
  "$(rer RER_WATCHER=true RER_QUOTA_ROUND=true RER_RESET_HINT='2026-12-21 00:00 CST')" \
  "配额 429（免费额度耗尽） · 预计 2026-12-21 00:00 CST 重置"
eq "R3975: egress retry reason keeps attempt count and reset hint" \
  "$(rer RER_EGRESS_RETRY=true RER_EGRESS_N=2 RER_RESET_HINT='2026-12-21 00:00 CST')" \
  "配额 429（免费额度耗尽）· 第 2 次 · 预计 2026-12-21 00:00 CST 重置"
eq "R3975: egress retry wins over restore failure (priority preserved)" \
  "$(rer RER_EGRESS_RETRY=true RER_EGRESS_N=1 RER_RESTORE_FAILED=true)" \
  "配额 429（免费额度耗尽）· 第 1 次"
eq "R3975: restore failure reason" \
  "$(rer RER_OUTCOME=failure RER_RESTORE_FAILED=true)" \
  "环境还原失败，已跳过 OpenCode"
eq "R3975: select failure reason" \
  "$(rer RER_OUTCOME=failure RER_SELECT_FAILED=true RER_SELECT_REASON='no candidate answered 200')" \
  "出口选择失败：no candidate answered 200"
eq "R3975: select failure default reason" \
  "$(rer RER_OUTCOME=failure RER_SELECT_FAILED=true)" \
  "出口选择失败：无候选出口"
eq "R3975: unknown outcome fallback" \
  "$(rer RER_OUTCOME=cancelled)" "opencode 结束（outcome=cancelled）"
eq "R3975: prestart budget hold reason" \
  "$(rer RER_OUTCOME=skipped RER_PRESTART_HOLD=true RER_BUDGET_ERROR=false)" \
  "运行预算不足，启动前预留未通过（OpenCode 未运行）"
eq "R3975: prestart budget error reason" \
  "$(rer RER_OUTCOME=skipped RER_PRESTART_HOLD=true RER_BUDGET_ERROR=true)" \
  "运行预算状态不可用，启动前预留未通过（OpenCode 未运行）"
eq "R3975: prestart hold wins over other round-end markers" \
  "$(rer RER_OUTCOME=success RER_RESTORE_FAILED=true RER_PRESTART_HOLD=true RER_BUDGET_ERROR=true)" \
  "运行预算状态不可用，启动前预留未通过（OpenCode 未运行）"

eq "R3975: quota classification rejects extra exit even with quota markers" \
  "$(quota_check 'FreeUsageLimitError quota 429' true true)" "false"
eq "R3975: quota classification accepts egress retry without watcher reason" \
  "$(quota_check '' true false)" "true"
eq "R3975: quota classification accepts watcher quota 429" \
  "$(quota_check 'quota 429 rate limited' false false)" "true"
eq "R3975: quota classification accepts free usage limit phrase" \
  "$(quota_check 'provider free usage limit' false false)" "true"
eq "R3975: quota classification rejects ordinary watcher stop" \
  "$(quota_check 'idle timeout: no active bot session' false false)" "false"

exp_epoch=$(TZ=Asia/Shanghai date -d '2026-01-01 00:00:00' +%s)
exp_hint=$(TZ=Asia/Shanghai date -d "@$exp_epoch" '+%Y-%m-%d %H:%M %Z')
rf=$(reset_fields "quota 429 retry_after=999 reset_at=2026-01-01 00:00:00" "" 1000000 Asia/Shanghai)
eq "R3975: reset_at takes priority over retry_after" "$(field "$rf" reset_epoch)" "$exp_epoch"
eq "R3975: reset_hint formatted in requested TZ" "$(field "$rf" reset_hint)" "$exp_hint"
rf=$(reset_fields "quota 429 retry_after_s=3600" "" 1000000 UTC)
eq "R3975: retry_after_s computed from passed now" "$(field "$rf" reset_epoch)" "1003600"
eq "R3975: retry_after_s hint formatted in UTC" \
  "$(field "$rf" reset_hint)" "$(TZ=UTC date -d @1003600 '+%Y-%m-%d %H:%M %Z')"
printf '%s\n' \
  'tg-bridge error retry_after_s=999' \
  'FreeUsageLimitError retry_after_s=100' \
  'quota 429 retry_after_s=200' > "$TD/errors-r3973.txt"
rf=$(reset_fields "generic error" "$TD/errors-r3973.txt" 1000 UTC)
eq "R3975: errors file uses last provider/quota retry hint" "$(field "$rf" reset_epoch)" "1200"
rf=$(reset_fields "quota 429 retry_after_s=0" "" 1000 UTC)
eq "R3975: zero retry_after yields no reset epoch" "$(field "$rf" reset_epoch)" ""
eq "R3975: missing retry_after yields no reset hint" "$(field "$rf" reset_hint)" ""

# --- workflow wiring: env defaults, sources and gates -----------------------
ck "iterate.yml pipes the five budget knobs from repo vars without hardcoded defaults" \
  "$(grep -qF 'CI_RUN_BUDGET_LIMIT_SECONDS: ${{ vars.CI_RUN_BUDGET_LIMIT_SECONDS }}' "$WF" \
    && grep -qF 'CI_RUN_BUDGET_RECOVERY_DIVISOR: ${{ vars.CI_RUN_BUDGET_RECOVERY_DIVISOR }}' "$WF" \
    && grep -qF 'CI_RUN_BUDGET_TAIL_MARGIN_SECONDS: ${{ vars.CI_RUN_BUDGET_TAIL_MARGIN_SECONDS }}' "$WF" \
    && grep -qF 'CI_RUN_BUDGET_AUTO_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_AUTO_MIN_START_SECONDS }}' "$WF" \
    && grep -qF 'CI_RUN_BUDGET_USER_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_USER_MIN_START_SECONDS }}' "$WF" \
    && ! grep -Eq 'CI_RUN_BUDGET_(LIMIT_SECONDS|RECOVERY_DIVISOR|TAIL_MARGIN_SECONDS|AUTO_MIN_START_SECONDS|USER_MIN_START_SECONDS):.*\|\|' "$WF" \
    && echo 0 || echo 1)"
ck "no old MIN_START/WINDOW/EARLY_START knob remains in workflows/helper" \
  "$(! grep -q 'CI_RUN_BUDGET_WINDOW_SECONDS\|CI_RUN_BUDGET_EARLY_START_SECONDS\|CI_RUN_BUDGET_MIN_START_SECONDS' "$WF" "$WD" "$B" "$RO" && echo 0 || echo 1)"
ck "self-test is registered in iterate.yml with a wall-clock cap" \
  "$(grep -qF 'timeout 300 bash .github/scripts/run-budget.test.sh' "$WF" && echo 0 || echo 1)"

python3 - "$WF" "$WD" "$RO" "$SG" "$RH" <<'PY'
import re, sys
wf = open(sys.argv[1], encoding='utf-8').read()
wd = open(sys.argv[2], encoding='utf-8').read()
ro = open(sys.argv[3], encoding='utf-8').read()
sg = open(sys.argv[4], encoding='utf-8').read()
rh = open(sys.argv[5], encoding='utf-8').read()
checks = []

ss = wf[wf.index('start_source:'):wf.index('concurrency:')]
checks.append(('iterate declares start_source choice input (user/auto, default user)',
               'start_source:' in wf
               and 'type: choice' in ss
               and '          - user' in ss
               and '          - auto' in ss
               and 'default: user' in ss))
checks.append(('iterate derives start mode from event + start_source, failing closed to auto',
               "CI_RUN_BUDGET_START_MODE: ${{ github.event_name == 'workflow_dispatch' && github.event.inputs.start_source != 'auto' && 'user' || 'auto' }}" not in wf
               and "CI_RUN_BUDGET_START_MODE: ${{ github.event_name == 'workflow_dispatch' && github.event.inputs.start_source == 'auto' && github.event.inputs.relay == 'true' && 'relay' || (github.event_name == 'workflow_dispatch' && github.event.inputs.start_source != 'auto' && 'user' || 'auto') }}" in wf))
checks.append(('R3958: iterate has no schedule trigger (manual dispatch only)',
               '\n  schedule:' not in wf and 'cron:' not in wf))
checks.append(('R3960: watchdog keeps 10-minute schedule trigger (auto-start bootstrap)',
               '\n  schedule:' in wd and 'cron: "*/10 * * * *"' in wd))

pre = wf[wf.index('- name: Stale commit check'):wf.index('\n  iterate:\n')]
checks.append(('preflight checks budget before stale-run-guard',
               pre.index('run-budget.sh') < pre.index('stale-run-guard.sh')))
checks.append(('preflight gates only non-smoke runs',
               'if [ "${SMOKE:-false}" != "true" ]; then' in pre))
checks.append(('preflight passes computed mode to budget check',
               'run-budget.sh check --mode "${CI_RUN_BUDGET_START_MODE:-auto}"' in pre))
checks.append(('preflight fails closed when helper is missing',
               'run-budget.sh unavailable; skipping this run (fail-closed)' in pre))
checks.append(('preflight fails closed when ledger check fails',
               'run-budget check failed; skipping this run (fail-closed)' in pre))
checks.append(('preflight forces verdict run=false when budget blocked',
               'if [ "$budget_blocked" = "true" ]; then\n            verdict="run=false"' in pre))

checks.append(('Acquire lock precedes Reserve',
               wf.index('- name: Acquire lock') < wf.index('- name: Reserve run budget (gradual recovery)')))
checks.append(('Reserve precedes Prepare target workspace',
               wf.index('- name: Reserve run budget (gradual recovery)') < wf.index('- name: Prepare target workspace')))
res = wf[wf.index('- name: Reserve run budget (gradual recovery)'):wf.index('- name: Mark previous round card as relayed')]
checks.append(('reserve skips smoke and requires lock',
               "github.event.inputs.smoke != 'true'" in res and "steps.lock.outputs.acquired == 'true'" in res))
checks.append(('reserve passes launch-relative now and mode',
               'reserve \\' in res and '--now "$now" --mode "$mode"' in res))
checks.append(('reserve no longer uses job_start or --current runway rejection',
               'job_start=' not in res and '--current' not in res))
checks.append(('reserve emits token/start/allowance/deadline_offset/next_at/error outputs',
               all(('echo "%s=' % k) in res for k in
                   ('available', 'token', 'start', 'allowance', 'deadline_offset',
                    'next_at', 'error'))
               and 'echo "reset=' not in res))
checks.append(('reserve does not emit old absolute deadline output',
               not re.search(r'echo "deadline=', res) and 'outputs.deadline }}' not in wf))
checks.append(('Resume loop on manual dispatch still requires operator/user source',
               "github.event.inputs.start_source != 'auto'" in wf[wf.index('- name: Resume loop on manual dispatch'):wf.index('- name: Prepare target workspace')]))
checks.append(('Reserve loop skipped for start_source=auto cannot clear CI_LOOP_PAUSED',
               wf.index("github.event.inputs.start_source != 'auto'") < wf.index('- name: Prepare target workspace')))

for step in ('Prepare target workspace', 'Setup Node 24',
             'Restore workspace snapshots, environment and toolchain (parallel)',
             'Select egress proxy', 'Run OpenCode'):
    block = wf[wf.index('- name: ' + step):]
    line = next((ln for ln in block.splitlines() if ln.strip().startswith('if:')), '')
    checks.append((step + ' is gated on budget availability',
                   "steps.run_budget.outputs.available != 'false'" in line))
checks.append(('Run OpenCode receives CI_RUN_BUDGET_DEADLINE_OFFSET',
               'CI_RUN_BUDGET_DEADLINE_OFFSET: ${{ steps.run_budget.outputs.deadline_offset }}' in wf))
checks.append(('Run OpenCode no longer receives CI_RUN_BUDGET_DEADLINE',
               'CI_RUN_BUDGET_DEADLINE:' not in wf))

fg = wf[wf.index('- name: Update failure streak and stop policy'):wf.index('- name: Notify round end')]
checks.append(('failure_guard receives budget state without old start',
               all(k in fg for k in ('R2651_BUDGET_AVAILABLE', 'R2651_BUDGET_TOKEN',
                                     'R2651_BUDGET_NEXT_AT', 'R2651_BUDGET_ERROR'))
               and 'R2651_BUDGET_START' not in fg))
fin = fg.index('run-budget.sh" finalize')
checks.append(('finalize runs before rollover/healthy policy',
               fin < fg.index('rollover_policy "rollover-round"')))
checks.append(('finalize runs before restore-failure branch',
               fin < fg.index('if [ "$restore_outcome" != "success" ]')))
checks.append(('finalize runs before watcher_stop branch',
               fin < fg.index('if [ "$watcher_stop" = "true" ]')))
checks.append(('finalize reads actual OpenCode interval files and active-start marker',
               'opencode-active-intervals' in fg and 'opencode-active-start' in fg
               and 'budget_last_start' in fg))
checks.append(('finalize passes measured intervals and auto mode at post_t0',
               '--mode auto --token "$budget_token"' in fg
               and '--intervals "$budget_intervals"' in fg
               and '--now "$post_t0"' in fg))
checks.append(('finalize no longer charges setup or a fixed 60s post-open tail',
               'budget_end=$((post_t0 + 60))' not in fg
               and '--end "$budget_end"' not in fg))
checks.append(('failure_guard reports active/used/remaining/available/next_at',
               all(k in fg for k in ('active_seconds=', 'used=', 'remaining=', 'available=', 'next_at='))))
checks.append(('inside failure_guard no direct allow_relay write bypasses emit',
               fg.count('echo "allow_relay=') == 1 and 'emit_allow_relay() {' in fg))
checks.append(('early unavailable hold is a clean budget_limit hold',
               'budget_limit=true' in fg
               and 'run budget unavailable before start; holding the relay without touching failure streaks' in fg))
hold = fg[fg.index('run budget unavailable before start; holding the relay without touching failure streaks'):fg.index('# R2620')]
checks.append(('early hold does not touch pause or failure streak',
               'CI_LOOP_PAUSED' not in hold and 'CI_FAIL_STREAK' not in hold))
checks.append(('budget gate suppresses allow_relay and emits budget_limit',
               'if [ "$budget_exhausted" = "true" ] && [ "$allow" = "true" ] && [ "$budget_self_relay" != "true" ]; then' in fg
               and 'echo "budget_limit=true"' in fg))
checks.append(('R4039: failure_guard reads self_relay_available and lets budget_self_relay pass',
               "bself=$(printf '%s\\n' \"$bout\" | sed -n 's/^self_relay_available=//p' | tail -1)" in fg
               and 'budget_self_relay=false' in fg
               and 'if [ "$bself" = "true" ]; then' in fg
               and 'budget_self_relay=true' in fg
               and 'self-relay allowed' in fg
               and 'budget_self_relay' in fg))
checks.append(('R4039: clean recovery stays on cold auto threshold (budget_exhausted)',
               'if [ "$budget_exhausted" = "true" ]; then' in fg
               and 'not dispatching clean recovery' in fg))
checks.append(('R4039: relay successor stays relay=true + start_source=auto',
               'gh workflow run iterate.yml -f resume=true -f relay=true -f start_source=auto' in wf
               and "'relay' | 'auto'" not in wf))
checks.append(('recovery dispatch is blocked when budget is exhausted',
               'if [ "$budget_exhausted" = "true" ]; then' in fg
               and 'not dispatching clean recovery' in fg))
checks.append(('R3988: stop card delegates wait reason to helper, no hardcoded numbers',
               'run-budget.sh" wait-reason --resume-at "${budget_resume_at:-0}"' in wf
               and 'budget_div=' not in wf
               and 'budget_need_s=' not in wf
               and '自动续跑需剩余运行预算至少恢复 ${budget_need}' not in wf
               and '⏳ 等待运行预算恢复' in wf
               and '⚠ CI 运行预算暂不可用' in wf))
checks.append(('old stop card budget wording is gone',
               '已达运行预算上限（1 小时）' not in wf and '⏳ CI 运行预算已用尽' not in wf))
checks.append(('budget stop does not set CI_LOOP_PAUSED',
               'CI_LOOP_PAUSED --body true' not in
               fg[fg.index('if [ "$budget_in" = "false" ]; then'):fg.index('# R2620')]))
checks.append(('recovery dispatch marks start_source=auto',
               '-f start_source=auto \\' in fg))
relay = wf[wf.index('- name: Relay next run'):wf.index('- name: Notify loop stop')]
checks.append(('relay dispatch marks start_source=auto',
               'gh workflow run iterate.yml -f resume=true -f relay=true -f start_source=auto' in relay))
checks.append(('both iterate auto-dispatch calls carry start_source=auto',
               all('start_source=auto' in wf[m.start():m.start() + 240]
                   for m in re.finditer(r'gh workflow run iterate\.yml', wf))))

# Watchdog wiring and env defaults.
checks.append(('R3988: watchdog pipes the five budget knobs from repo vars without defaults',
               all(x in wd for x in (
                   'CI_RUN_BUDGET_LIMIT_SECONDS: ${{ vars.CI_RUN_BUDGET_LIMIT_SECONDS }}',
                   'CI_RUN_BUDGET_RECOVERY_DIVISOR: ${{ vars.CI_RUN_BUDGET_RECOVERY_DIVISOR }}',
                   'CI_RUN_BUDGET_TAIL_MARGIN_SECONDS: ${{ vars.CI_RUN_BUDGET_TAIL_MARGIN_SECONDS }}',
                   'CI_RUN_BUDGET_AUTO_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_AUTO_MIN_START_SECONDS }}',
                   'CI_RUN_BUDGET_USER_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_USER_MIN_START_SECONDS }}'))
               and not re.search(r'CI_RUN_BUDGET_(?:LIMIT_SECONDS|RECOVERY_DIVISOR|TAIL_MARGIN_SECONDS|AUTO_MIN_START_SECONDS|USER_MIN_START_SECONDS):.*\|\|', wd)))
checks.append(('watchdog checks out the budget helper from main',
               'uses: actions/checkout@v4' in wd and 'ref: main' in wd))
checks.append(('watchdog uses auto mode normally and user mode for /start wake',
               'budget_mode="auto"' in wd and 'dispatch_src="auto"' in wd
               and 'if [ "$wake" = "true" ]; then' in wd
               and 'budget_mode="user"' in wd and 'dispatch_src="user"' in wd))
checks.append(('watchdog budget check passes the selected mode before dispatch',
               'run-budget.sh check --mode "$budget_mode" --repo "$repo"' in wd
               and wd.index('run-budget.sh check --mode "$budget_mode"') < wd.index('gh workflow run iterate.yml')))
checks.append(('watchdog dispatch carries selected start_source (auto vs user wake)',
               'gh workflow run iterate.yml -f resume=true -f "start_source=$dispatch_src"' in wd))
checks.append(('watchdog skips dispatch while budget exhausted',
               'run budget has no capacity yet for mode=$budget_mode' in wd
               and 'watchdog will retry' in wd))
tail = wd[wd.index('# R3952: a budget hold'):]
checks.append(('watchdog budget branch never sets CI_LOOP_PAUSED',
               'CI_LOOP_PAUSED --body true' not in tail))

# run-opencode actual-runtime tracking and launch-time deadline anchor.
checks.append(('run-opencode reads launch-relative budget deadline offset',
               'CI_RUN_BUDGET_DEADLINE_OFFSET' in ro
               and 'RUN_BUDGET_DEADLINE="${CI_RUN_BUDGET_DEADLINE:-}"' not in ro))
checks.append(('run-opencode anchors the offset at the actual OpenCode launch',
               '_budget_anchor_now=$(date +%s)' in ro
               and '_budget_deadline=$(( _budget_anchor_now + CI_RUN_BUDGET_DEADLINE_OFFSET ))' in ro
               and 'run budget deadline anchored at opencode start' in ro))
checks.append(('run-opencode initializes active interval files on attempt 0',
               'OPENCODE_ACTIVE_FILE="$RUNNER_TEMP/opencode-active-intervals"' in ro
               and 'OPENCODE_ACTIVE_START_FILE="$RUNNER_TEMP/opencode-active-start"' in ro
               and ': > "$OPENCODE_ACTIVE_FILE"' in ro
               and 'rm -f "$OPENCODE_ACTIVE_START_FILE"' in ro))
checks.append(('run-opencode records start marker and finished interval',
               'printf \'%s\\n\' "$OPENCODE_STARTED_AT" > "$OPENCODE_ACTIVE_START_FILE"' in ro
               and 'printf \'%s:%s\\n\' "$OPENCODE_STARTED_AT" "$(( OPENCODE_STARTED_AT + OPENCODE_ELAPSED ))"' in ro
               and 'opencode runtime: start=$OPENCODE_STARTED_AT' in ro))
checks.append(('stale-run-guard replacement dispatch marks start_source=auto',
               'gh workflow run iterate.yml -f start_source=auto --ref main' in sg))

# R3975: budget stop cards must show the round-end reason next to the budget
# hold reason; real pauses keep priority and never get a budget card.
round_step = wf[wf.index('- name: Notify round end'):wf.index('- name: Relay next run')]
stop_step = wf[wf.index('- name: Notify loop stop'):wf.index('- name: Snapshot environment to sessions repository')]
checks.append(('R3975: shared helper owns reason/quota/reset derivation for both cards',
               wf.count('round-end-reason.sh') >= 2
               and all(x in rh for x in ('round_end_is_quota_round()',
                                         'round_end_reset_fields()',
                                         'round_end_reason_for()'))
               and '. "$helper"' in round_step and 'bash "$helper"' in round_step
               and '. "$helper"' in stop_step and 'bash "$helper"' in stop_step
               and 'round_end_is_quota_round "$watcher_reason" "$egress_retry" "$round_end_extra"' in round_step
               and 'round_end_is_quota_round "$watcher_reason" "$egress_retry" "$round_end_extra"' in stop_step))
checks.append(('R3975: stop card receives full round-end inputs and prestart hold marker',
               all(x in stop_step for x in (
                   'R2651_WATCHER_REASON: ${{ steps.run_opencode.outputs.watcher_reason }}',
                   'R2651_SILENT_EXIT: ${{ steps.failure_guard.outputs.silent_exit }}',
                   'R2651_HEALTHY_FAILURE: ${{ steps.failure_guard.outputs.healthy_failure }}',
                   'R2651_EGRESS_RETRY: ${{ steps.failure_guard.outputs.egress_retry }}',
                   'R2651_BUDGET_PRESTART_HOLD: ${{ steps.failure_guard.outputs.budget_prestart_hold }}',
                   'R2651_RECOVERY_RUN: ${{ github.event.inputs.recovery }}',
                   'prestart_hold="${R2651_BUDGET_PRESTART_HOLD:-}"',
                   'RER_PRESTART_HOLD="$prestart_hold"',
                   'RER_BUDGET_ERROR="$budget_error"'))
               and 'echo "budget_prestart_hold=true" >> "$GITHUB_OUTPUT"' in fg
               and fg.count('budget_prestart_hold=true') == 1))
checks.append(('R3975: budget stop card keeps budget 原因/title and appends 本轮结束原因',
               'if { [ "$budget_limit" = "true" ] || [ "$window_limit" = "true" ]; } && [ -n "$stop_round_reason" ]; then' in stop_step
               and '原因：%s\\n本轮结束原因：%s\\nrun %s' in stop_step
               and 'text=$(printf \'%s\\n原因：%s\\nrun %s\' "$title" "$reason" "${GITHUB_RUN_ID:-?}")' in stop_step
               and 'stop_round_reason=""' in stop_step
               and '⏳ 等待运行预算恢复' in stop_step
               and '⚠ CI 运行预算暂不可用' in stop_step))
gate = fg[fg.index('apply_budget_gate() {'):fg.index('emit_allow_relay() {')]
checks.append(('R3975: budget card only when gate suppresses an allowed relay (real pauses win)',
               'if [ "$budget_exhausted" = "true" ] && [ "$allow" = "true" ] && [ "$budget_self_relay" != "true" ]; then' in gate
               and 'budget_limit=true' in gate and 'allow=false' in gate
               and 'if [ "$budget_limit" = "true" ]; then' in stop_step
               and stop_step.index('if { [ "$budget_limit" = "true" ] || [ "$window_limit" = "true" ]; } && [ -n "$stop_round_reason" ]; then')
                   > stop_step.index('stop_round_reason=""')))

# R3978: automatic starts respect the CST start window (23-8 and 12-2
# blocked); window holds are separate from budget exhaustion and real pauses.
checks.append(('R3978/R4039: reserve gates all non-user modes on start-window before reserving budget',
               'if [ "$mode" != "user" ]; then' in res
               and 'start-window.sh' in res
               and res.index('start-window.sh') < res.index('run-budget.sh" reserve')
               and '--now "$now" --mode "$mode"' in res
               and 'window_blocked=$win_blocked' in res
               and 'window_next_at=$win_next' in res
               and 'window_error=$win_error' in res))
checks.append(('R3978: failure_guard window inputs stay separate from budget_exhausted',
               all(k in fg for k in ('R2651_WINDOW_BLOCKED', 'R2651_WINDOW_NEXT_AT',
                                     'R2651_WINDOW_ERROR', 'window_prestart_hold=true'))
               and 'window_limit=true' in fg
               and 'window_resume_at=' in fg
               and fg.index('if [ "$window_in" = "true" ]; then') <
                   fg.index('if [ "$budget_in" = "false" ]; then')))
checks.append(('R3978: window gate precedes budget gate in emit_allow_relay',
               'apply_start_window_gate\n            apply_budget_gate' in fg
               and 'if [ "$window_limit" = "true" ]; then' in fg
               and 'if [ "$budget_limit" = "true" ]; then' in fg))
checks.append(('R3978: relay re-checks window after sleep and exits 0 on hold',
               'sleep "$relay_delay"' in relay
               and relay.index('sleep "$relay_delay"') < relay.index('start-window.sh')
               and 'echo "relayed=false" >> "$GITHUB_OUTPUT"' in relay
               and 'echo "window_limit=true" >> "$GITHUB_OUTPUT"' in relay
               and 'if [ "$window_blocked" = "true" ]; then' in relay))
checks.append(('R3978: stop card separates window hold from budget and merges relay flag',
               'R2651_RELAY_WINDOW_LIMIT: ${{ steps.relay.outputs.window_limit }}' in stop_step
               and 'if [ "$window_limit" != "true" ] && [ "$relay_window_limit" = "true" ]; then' in stop_step
               and '⏳ 等待允许启动时段' in stop_step
               and '⚠ 启动时段状态不可用' in stop_step
               and 'start-window.sh" wait-reason --resume-at "${window_resume_at:-0}"' in stop_step
               and '不在允许自动启动时段（CST' not in stop_step
               and 'RER_WINDOW_PRESTART_HOLD="$window_prestart_hold"' in stop_step
               and 'RER_WINDOW_ERROR="$window_error"' in stop_step))
checks.append(('R3978/R4039: preflight gates automatic/relay non-smoke runs on start-window before stale guard',
               'if [ "${SMOKE:-false}" != "true" ] && [ "${CI_RUN_BUDGET_START_MODE:-auto}" != "user" ]; then' in pre
               and 'start-window.sh' in pre
               and pre.index('start-window.sh') < pre.index('stale-run-guard.sh')
               and 'elif [ "$window_blocked" = "true" ]; then' in pre))
checks.append(('R3978: watchdog automatic dispatch checks start-window first, /start wake bypasses it',
               'if [ "$dispatch_src" = "auto" ]; then' in wd
               and wd.index('start-window.sh') < wd.index('run-budget.sh check --mode "$budget_mode"')
               and 'bypassing the automatic start-window gate (budget gate still applies)' in wd))

for name, cond in checks:
    print(('PASS' if cond else 'FAIL') + '  ' + name)
sys.exit(0 if all(c for _, c in checks) else 1)
PY
pyrc=$?
total=$((total + 1))
if [ "$pyrc" -eq 0 ]; then :; else fail=1; fi

echo
if [ "$fail" -ne 0 ]; then echo "run-budget: FAIL"; exit 1; fi
echo "run-budget: PASS ($total checks)"
