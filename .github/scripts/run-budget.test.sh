#!/usr/bin/env bash
# R3916: offline regression for the gradual-recovery run-time budget.
#
# The CI loop has a 3600s allowance that recovers 1/12 of elapsed wall time
# (both while running and while idle); there is no hardcoded 12h window.
# The ledger lives in a repository variable (`CI_RUN_BUDGET_LEDGER`) and is
# shared by preflight, the round, failure_guard and the watchdog. This test
# drives the real helper against a fake `gh` and a real temp ledger; it proves
# reserve/finalize, conservative pending reservations, exact gradual recovery
# (including in-run recovery extending the deadline), ledger corruption/API
# fail-closed behavior, and the workflow wiring that holds relay without
# pausing the loop.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
B="$HERE/run-budget.sh"
WF="$HERE/../workflows/iterate.yml"
WD="$HERE/../workflows/watchdog.yml"
RO="$HERE/run-opencode.sh"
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
[ -f "$WF" ] && [ -f "$WD" ] || { echo "FAIL  workflow files exist"; echo "run-budget: FAIL"; exit 1; }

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
      CI_RUN_BUDGET_TAIL_MARGIN_SECONDS CI_RUN_BUDGET_MIN_START_SECONDS \
      CI_RUN_BUDGET_LEDGER_VAR CI_RUN_BUDGET_NOW CI_RUN_BUDGET_TOKEN

run_rb() {
  : > "$TD/gh.log"
  env -u GITHUB_REPOSITORY -u CI_RUN_BUDGET_NOW -u CI_RUN_BUDGET_TOKEN \
    PATH="$TD/bin:$PATH" GITHUB_REPOSITORY="${TEST_REPO-owner/repo}" \
    GH_LOG="$TD/gh.log" GH_STATE_FILE="$TD/state" \
    GH_GET_FAIL="${GH_GET_FAIL:-0}" GH_SET_FAIL="${GH_SET_FAIL:-0}" \
    CI_RUN_BUDGET_LIMIT_SECONDS="${LIMIT:-3600}" \
    CI_RUN_BUDGET_RECOVERY_DIVISOR="${DIV:-12}" \
    CI_RUN_BUDGET_TAIL_MARGIN_SECONDS="${MARGIN:-120}" \
    CI_RUN_BUDGET_MIN_START_SECONDS="${MIN_START:-600}" \
    CI_RUN_BUDGET_LEDGER_VAR="${VARNAME:-CI_RUN_BUDGET_LEDGER}" \
    bash "$B" "$@"
}
set_state() { printf '%s' "$1" > "$TD/state"; }
state_now() { cat "$TD/state" 2>/dev/null || true; }
reset_case() { rm -f "$TD/state"; LIMIT=3600; DIV=12; MARGIN=120; MIN_START=600; VARNAME=CI_RUN_BUDGET_LEDGER; GH_GET_FAIL=0; GH_SET_FAIL=0; }

# --- empty / missing ledger -------------------------------------------------
reset_case
out=$(run_rb check --now 100000 2>&1); rc=$?
eq "missing ledger variable is an empty ledger (check succeeds)" "$rc" "0"
eq "empty ledger is available" "$(field "$out" available)" "true"
eq "empty ledger reports zero used time" "$(field "$out" used)" "0"
eq "empty ledger has full remaining allowance" "$(field "$out" remaining)" "3600"
eq "empty ledger reports recovery divisor 12" "$(field "$out" recovery_divisor)" "12"
eq "no window field is emitted" "$(field "$out" window)" ""
eq "empty ledger next_at is zero when available" "$(field "$out" next_at)" "0"
eq "empty ledger is serialized as '-'" "$(field "$out" ledger)" "-"
ck "check is read-only (never calls variable set)" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"

# --- reserve: worst-case gross reservation, in-run recovery deadline --------
reset_case
out=$(run_rb reserve --now 100000 --token r1 2>&1); rc=$?
eq "reserve succeeds on an empty ledger" "$rc" "0"
eq "reserve reports available=true" "$(field "$out" available)" "true"
eq "reserve returns the token" "$(field "$out" token)" "r1"
eq "reserve starts at the requested epoch" "$(field "$out" start)" "100000"
eq "reserve grants the full remaining allowance" "$(field "$out" allowance)" "3600"
# 3600s net / (11/12 net per active second) = 3796s deadline (margin 120 left).
eq "deadline includes in-run recovery (12/11 scaling)" "$(field "$out" deadline)" "103796"
# Reserved gross duration = floor(3600*12/11) = 3927s (covers deadline + tail).
eq "pending reservation stores max gross duration 3927s" "$(field "$out" ledger)" "r1:100000:103927"
eq "pending reservation blocks the full allowance" "$(field "$out" used)" "3600"
eq "pending reservation has no remaining budget" "$(field "$out" remaining)" "0"
ck "reserve calls gh variable set" "$(grep -q 'variable set CI_RUN_BUDGET_LEDGER' "$TD/gh.log" && echo 0 || echo 1)"

# A killed runner never finalizes; the full reservation stays and capacity
# recovers gradually at 1/12 of elapsed time (not a hard 12h reset).
out=$(run_rb check --now 100010 2>&1); rc=$?
eq "check while reservation is pending succeeds" "$rc" "0"
eq "pending interval still blocks full allowance" "$(field "$out" used)" "3600"
eq "pending interval blocks availability" "$(field "$out" available)" "false"
# debtR=47124-(t-100000) <= 43200-721*12=34548 => t=112576.
eq "pending reservation next_at uses gradual recovery (12576s)" "$(field "$out" next_at)" "112576"
ck "check does not rewrite the ledger" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"
out=$(run_rb check --now 112575 2>&1)
eq "one second before next_at is still unavailable" "$(field "$out" available)" "false"
eq "one second before next_at remaining is 720s" "$(field "$out" remaining)" "720"
eq "one second before next_at next_at is exact" "$(field "$out" next_at)" "112576"
out=$(run_rb check --now 112576 2>&1)
eq "at next_at gradual recovery frees just over margin+min_start" "$(field "$out" available)" "true"
eq "at next_at remaining is margin+min_start+1" "$(field "$out" remaining)" "721"

# --- reserve unavailable: no write, explains next availability --------------
out=$(run_rb reserve --now 112575 --token r2 2>&1); rc=$?
eq "reserve denied while exhausted still exits 0 with a decision" "$rc" "0"
eq "denied reserve reports available=false" "$(field "$out" available)" "false"
eq "denied reserve has no token" "$(field "$out" token)" ""
eq "denied reserve has no deadline" "$(field "$out" deadline)" ""
ck "denied reserve does not write the ledger" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"

# --- finalize: unused reservation refunded, runtime counts recovery --------
reset_case
run_rb reserve --now 100000 --token a >/dev/null 2>&1
out=$(run_rb finalize --now 100600 --token a --start 100000 --end 100600 2>&1); rc=$?
eq "finalize succeeds" "$rc" "0"
# 600s active: gross 600, recovery 600/12=50 => net used 550, remaining 3050.
eq "finalize counts in-run recovery (600s active costs 550s)" "$(field "$out" used)" "550"
eq "finalize remaining reflects gradual recovery" "$(field "$out" remaining)" "3050"
eq "finalize allows the next round while budget remains" "$(field "$out" available)" "true"
eq "finalize shrinks the reservation to actual end" "$(field "$out" ledger)" "a:100000:100600"
eq "finalize persists the settled ledger" "$(state_now)" "a:100000:100600"

# Idle time also recovers at 1/12: after 12 elapsed seconds, +1s balance.
out=$(run_rb check --now 100612 2>&1)
eq "12 idle seconds restore 1s of budget" "$(field "$out" remaining)" "3051"
out=$(run_rb check --now 100611 2>&1)
eq "11 idle seconds do not yet restore a whole second" "$(field "$out" remaining)" "3050"

# Deadline proof: a full-allowance round can run until deadline and finishes
# with exactly the tail margin left (runtime recovery extended it past 1h).
reset_case
out=$(run_rb reserve --now 200000 --token full 2>&1)
eq "full allowance deadline" "$(field "$out" deadline)" "203796"
out=$(run_rb finalize --now 203796 --token full --start 200000 --end 203796 2>&1)
eq "running to the deadline leaves the 120s tail margin" "$(field "$out" remaining)" "120"
eq "running to the deadline consumed allowance-margin net" "$(field "$out" used)" "3480"
eq "deadline run stayed within the 3600s cap" "$(field "$out" available)" "false"

# --- overrun is recorded, not hidden ---------------------------------------
reset_case
run_rb reserve --now 100000 --token over >/dev/null 2>&1
out=$(run_rb finalize --now 110000 --token over --start 100000 --end 110000 2>&1); rc=$?
eq "overrun finalize succeeds" "$rc" "0"
eq "overrun is recorded as actual end beyond the reservation" "$(field "$out" ledger)" "over:100000:110000"
eq "overrun leaves zero remaining" "$(field "$out" remaining)" "0"
eq "overrun blocks availability" "$(field "$out" available)" "false"
# debtR at 110000 = 10000*12 - 10000 = 110000; target 34548 => +75452s.
eq "overrun next_at recovers gradually" "$(field "$out" next_at)" "185452"

# --- minimum-start gate: do not launch a round with less than 10min runway ---
reset_case
set_state 'used:100000:103200'
out=$(run_rb check --now 103840 2>&1)
eq "remaining 720s is not above margin+min_start (720s) and holds" "$(field "$out" available)" "false"
eq "min-start hold publishes next availability" "$(field "$out" next_at)" "103852"
out=$(run_rb check --now 103851 2>&1)
eq "one second before gate is still held" "$(field "$out" available)" "false"
out=$(run_rb check --now 103852 2>&1)
eq "remaining 721s satisfies margin+min_start and launches" "$(field "$out" available)" "true"
eq "min-start gate reports remaining allowance" "$(field "$out" remaining)" "721"

# --- strict wait: never admit before capacity actually recovers -----------
reset_case
set_state 'used:100000:103200'
out=$(run_rb check --now 103552 2>&1)
eq "capacity five minutes away is still held" "$(field "$out" available)" "false"
eq "strict hold publishes the exact next availability" "$(field "$out" next_at)" "103852"
ck "workflows do not configure an early-start allowance" \
  "$(grep -q 'CI_RUN_BUDGET_EARLY_START_SECONDS' "$WF" "$WD" && echo 1 || echo 0)"
reset_case
set_state 'used:100000:103200'
out=$(run_rb check --now 103800 2>&1)
eq "default min_start holds 716s remaining" "$(field "$out" available)" "false"
reset_case
LIMIT=3600 MARGIN=120 MIN_START=120
set_state 'used:100000:103200'
out=$(run_rb check --now 103800 2>&1)
eq "custom min_start lowers the admission threshold" "$(field "$out" available)" "true"
eq "custom min_start is reported" "$(field "$out" min_start)" "120"
eq "custom min_start remaining" "$(field "$out" remaining)" "716"

# --- reserve runway check: pre-reserve setup already past deadline -----------
reset_case
out=$(run_rb reserve --now 100000 --current 103796 --token late 2>&1); rc=$?
eq "reserve at/after the deadline still exits 0 with a decision" "$rc" "0"
eq "reserve at/after the deadline is unavailable" "$(field "$out" available)" "false"
eq "runway-denied reserve has no token" "$(field "$out" token)" ""
ck "runway-denied reserve does not write the ledger" "$(! grep -q 'variable set' "$TD/gh.log" && echo 0 || echo 1)"
out=$(run_rb reserve --now 100000 --current 103795 --token inline 2>&1)
eq "reserve just before the deadline is allowed" "$(field "$out" available)" "true"
eq "reserve just before the deadline keeps the computed deadline" "$(field "$out" deadline)" "103796"

# --- missing reservation on finalize: record conservatively ------------------
reset_case
out=$(run_rb finalize --now 101000 --token ghost --start 100000 --end 100500 2>&1); rc=$?
eq "finalize without a stored reservation still succeeds" "$rc" "0"
eq "missing reservation is recreated from measured arguments" "$(field "$out" ledger)" "ghost:100000:100500"
# active 500s, elapsed 1000s since start => net 500-1000/12=416.67 -> used 417.
eq "recreated interval counts measured time with recovery" "$(field "$out" used)" "417"
reset_case
out=$(run_rb finalize --now 101000 --token ghost --start 100000 --end 999999 2>&1)
eq "malicious/corrupt measured end is clamped to one recovery horizon" "$(field "$out" ledger)" "ghost:100000:143200"

# --- multiple intervals: charges sum, global recovery is gradual ------------
reset_case
set_state 'a:100000:101800;b:102000:103800'
out=$(run_rb check --now 103800 2>&1)
# 3600 active - 3800/12=316.67 recovery = 3283.33 used (reported 3284).
eq "two completed rounds recover during and between runs" "$(field "$out" used)" "3284"
eq "two completed rounds block a new launch near threshold" "$(field "$out" available)" "false"
eq "multi-interval next_at uses gradual recovery" "$(field "$out" next_at)" "108652"
out=$(run_rb check --now 108651 2>&1)
eq "multi-interval one second before next_at held" "$(field "$out" available)" "false"
out=$(run_rb check --now 108652 2>&1)
eq "multi-interval capacity returns at next_at" "$(field "$out" available)" "true"
eq "multi-interval remaining at next_at is 721s" "$(field "$out" remaining)" "721"

# Old intervals whose debt fully decayed before the next event are dropped.
reset_case
set_state 'old:1:100;keep:60000:61000'
out=$(run_rb check --now 62000 2>&1)
eq "fully decayed intervals are dropped from the ledger" "$(field "$out" ledger)" "keep:60000:61000"
eq "pruning leaves only still-live usage" "$(field "$out" used)" "834"

# --- custom limit/divisor/margin --------------------------------------------
reset_case
LIMIT=7200 DIV=4 MARGIN=300
out=$(run_rb reserve --now 200000 --token c 2>&1)
eq "custom limit/divisor/margin allowance" "$(field "$out" allowance)" "7200"
eq "custom divisor is reported" "$(field "$out" recovery_divisor)" "4"
eq "custom recovery divisor sets max gross reservation (4/3)" "$(field "$out" ledger)" "c:200000:209600"
eq "custom tail margin and recovery set deadline" "$(field "$out" deadline)" "209200"
reset_case
LIMIT=10 MARGIN=999
out=$(run_rb reserve --now 300000 --token tiny 2>&1)
eq "margin >= limit is clamped to limit-1" "$(field "$out" margin)" "9"
eq "clamped margin still grants a positive deadline" "$(field "$out" deadline)" "300001"

# --- malformed config falls back to defaults --------------------------------
reset_case
LIMIT=abc DIV=xyz MARGIN=oops
out=$(run_rb reserve --now 400000 --token d 2>&1)
eq "non-numeric limit falls back to 3600s" "$(field "$out" allowance)" "3600"
eq "non-numeric recovery divisor falls back to 12" "$(field "$out" recovery_divisor)" "12"
eq "non-numeric margin falls back to 120s" "$(field "$out" margin)" "120"
eq "non-numeric min_start falls back to 600s" "$(field "$out" min_start)" "600"
reset_case
DIV=1
out=$(run_rb check --now 400000 2>&1)
eq "divisor < 2 falls back to 12" "$(field "$out" recovery_divisor)" "12"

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
out=$(run_rb finalize --now 100500 --token keep --start 100000 --end 100500 2>&1); rc=$?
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
out=$(run_rb finalize --now 100000 --token t --start bad --end 100 2>&1); rc=$?
ck "finalize rejects non-numeric measured start" "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q 'error=invalid_arguments' && echo 0 || echo 1)"
reset_case
out=$(run_rb bogus 2>&1); rc=$?
ck "unknown command exits usage error" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"

# --- workflow wiring: preflight gate before stale guard ---------------------
ck "iterate.yml defines the four budget knobs with defaults 3600/12/120/600" \
  "$(grep -qF "CI_RUN_BUDGET_LIMIT_SECONDS: \${{ vars.CI_RUN_BUDGET_LIMIT_SECONDS || '3600' }}" "$WF" \
    && grep -qF "CI_RUN_BUDGET_RECOVERY_DIVISOR: \${{ vars.CI_RUN_BUDGET_RECOVERY_DIVISOR || '12' }}" "$WF" \
    && grep -qF "CI_RUN_BUDGET_TAIL_MARGIN_SECONDS: \${{ vars.CI_RUN_BUDGET_TAIL_MARGIN_SECONDS || '120' }}" "$WF" \
    && grep -qF "CI_RUN_BUDGET_MIN_START_SECONDS: \${{ vars.CI_RUN_BUDGET_MIN_START_SECONDS || '600' }}" "$WF" \
    && echo 0 || echo 1)"
ck "no hardcoded window knob remains in workflows/helper" \
  "$(! grep -q 'CI_RUN_BUDGET_WINDOW_SECONDS' "$WF" "$WD" "$B" && echo 0 || echo 1)"
ck "self-test is registered in iterate.yml with a wall-clock cap" \
  "$(grep -qF 'timeout 300 bash .github/scripts/run-budget.test.sh' "$WF" && echo 0 || echo 1)"

python3 - "$WF" "$WD" "$RO" <<'PY'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
pre = s[s.index('- name: Stale commit check'):s.index('\n  iterate:\n')]
checks = []
checks.append(('preflight checks budget before stale-run-guard',
               pre.index('run-budget.sh') < pre.index('stale-run-guard.sh')))
checks.append(('preflight gates only non-smoke runs',
               'if [ "${SMOKE:-false}" != "true" ]; then' in pre))
checks.append(('preflight fails closed when helper is missing',
               'run-budget.sh unavailable; skipping this run (fail-closed)' in pre))
checks.append(('preflight fails closed when ledger check fails',
               'run-budget check failed; skipping this run (fail-closed)' in pre))
checks.append(('preflight forces verdict run=false when budget blocked',
               'if [ "$budget_blocked" = "true" ]; then\n            verdict="run=false"' in pre))
# Reserve must be after Acquire lock, before restore/OpenCode.
checks.append(('Acquire lock precedes Reserve',
               s.index('- name: Acquire lock') < s.index('- name: Reserve run budget (gradual recovery)')))
checks.append(('Reserve precedes Prepare target workspace',
               s.index('- name: Reserve run budget (gradual recovery)') < s.index('- name: Prepare target workspace')))
res = s[s.index('- name: Reserve run budget (gradual recovery)'):s.index('- name: Mark previous round card as relayed')]
checks.append(('reserve skips smoke and requires lock', 'github.event.inputs.smoke != \'true\'' in res and "steps.lock.outputs.acquired == 'true'" in res))
checks.append(('reserve anchors to job start PRE_OPENCODE_T0', 'job_start="${PRE_OPENCODE_T0:-}"' in res and '--now "$job_start"' in res))
checks.append(('reserve passes actual current time for runway check', '--current "$now"' in res))
checks.append(('reserve emits token/start/deadline/next_at/error outputs',
               all(('echo "%s=' % k) in res for k in ('available', 'token', 'start', 'allowance', 'deadline', 'next_at', 'error'))))
checks.append(('Run OpenCode receives CI_RUN_BUDGET_DEADLINE',
               'CI_RUN_BUDGET_DEADLINE: ${{ steps.run_budget.outputs.deadline }}' in s))
# Restore / select / OpenCode are all gated on budget availability.
for step in ('Prepare target workspace', 'Setup Node 24', 'Restore workspace snapshots, environment and toolchain (parallel)', 'Select egress proxy', 'Run OpenCode'):
    block = s[s.index('- name: ' + step):]
    line = next((ln for ln in block.splitlines() if ln.strip().startswith('if:')), '')
    checks.append((step + ' is gated on budget availability', "steps.run_budget.outputs.available != 'false'" in line))
# Finalize must run before any policy early-exit and all allow_relay writes go through emit_allow_relay.
fg = s[s.index('- name: Update failure streak and stop policy'):s.index('- name: Notify round end')]
checks.append(('failure_guard receives budget reservation state',
               all(k in fg for k in ('R2651_BUDGET_AVAILABLE', 'R2651_BUDGET_TOKEN', 'R2651_BUDGET_START', 'R2651_BUDGET_NEXT_AT', 'R2651_BUDGET_ERROR'))))
fin = fg.index('run-budget.sh" finalize')
checks.append(('finalize runs before rollover/healthy policy', fin < fg.index('rollover_policy "rollover-round"')))
checks.append(('finalize runs before restore-failure branch', fin < fg.index('if [ "$restore_outcome" != "success" ]')))
checks.append(('finalize runs before watcher_stop branch', fin < fg.index('if [ "$watcher_stop" = "true" ]')))
checks.append(('finalize credits conservative 60s post-open tail', 'budget_end=$((post_t0 + 60))' in fg and '--end "$budget_end"' in fg))
checks.append(('inside failure_guard no direct allow_relay write bypasses emit',
               fg.count('echo "allow_relay=') == 1 and 'emit_allow_relay() {' in fg))
checks.append(('early unavailable hold is a clean budget_limit hold',
               'budget_limit=true' in fg and 'run budget unavailable before start; holding the relay without touching failure streaks' in fg))
hold = fg[fg.index('run budget unavailable before start; holding the relay without touching failure streaks'):fg.index('# R2620')]
checks.append(('early hold does not touch pause or failure streak', 'CI_LOOP_PAUSED' not in hold and 'CI_FAIL_STREAK' not in hold))
checks.append(('budget gate suppresses allow_relay and emits budget_limit',
               'if [ "$budget_exhausted" = "true" ] && [ "$allow" = "true" ]; then' in fg and 'echo "budget_limit=true"' in fg))
checks.append(('recovery dispatch is blocked when budget is exhausted',
               'if [ "$budget_exhausted" = "true" ]; then' in fg and 'not dispatching clean recovery' in fg))
checks.append(('stop card has budget-specific reason and title',
               '已达运行预算上限（1 小时），渐进恢复后自动续跑' in s and '⏳ CI 运行预算已用尽' in s and '⚠ CI 运行预算暂不可用' in s))
checks.append(('budget stop does not set CI_LOOP_PAUSED',
               'CI_LOOP_PAUSED --body true' not in fg[fg.index('if [ "$budget_in" = "false" ]; then'):fg.index('# R2620')]))
# Watchdog.
checks.append(('watchdog configures the same budget knobs',
               all(x in open(sys.argv[2], encoding='utf-8').read() for x in (
                   "CI_RUN_BUDGET_LIMIT_SECONDS: ${{ vars.CI_RUN_BUDGET_LIMIT_SECONDS || '3600' }}",
                   "CI_RUN_BUDGET_RECOVERY_DIVISOR: ${{ vars.CI_RUN_BUDGET_RECOVERY_DIVISOR || '12' }}",
                   "CI_RUN_BUDGET_TAIL_MARGIN_SECONDS: ${{ vars.CI_RUN_BUDGET_TAIL_MARGIN_SECONDS || '120' }}",
                   "CI_RUN_BUDGET_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_MIN_START_SECONDS || '600' }}"))))
wd = open(sys.argv[2], encoding='utf-8').read()
checks.append(('watchdog checks out the budget helper from main', 'uses: actions/checkout@v4' in wd and 'ref: main' in wd))
checks.append(('watchdog budget check precedes dispatch', wd.index('run-budget.sh check') < wd.index('gh workflow run iterate.yml')))
checks.append(('watchdog skips dispatch while budget exhausted', 'run budget has no capacity yet' in wd and 'watchdog will retry' in wd))
tail = wd[wd.index('# R3916: a budget hold'):]
checks.append(('watchdog budget branch never sets CI_LOOP_PAUSED', 'CI_LOOP_PAUSED --body true' not in tail))
# run-opencode deadline helper wiring.
checks.append(('run-opencode reads budget deadline', 'RUN_BUDGET_DEADLINE="${CI_RUN_BUDGET_DEADLINE:-}"' in open(sys.argv[3], encoding='utf-8').read()))
for name, cond in checks:
    print(('PASS' if cond else 'FAIL') + '  ' + name)
sys.exit(0 if all(cond for _, cond in checks) else 1)
PY
pyrc=$?
total=$((total + 1))
if [ "$pyrc" -eq 0 ]; then :; else fail=1; fi

echo
if [ "$fail" -ne 0 ]; then echo "run-budget: FAIL"; exit 1; fi
echo "run-budget: PASS ($total checks)"
