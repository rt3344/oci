#!/usr/bin/env bash
# R3978/R3989: pure automatic-start window for CI + automatic-only wiring.
#
# Allowed windows come from CI_AUTO_START_WINDOW_CST (comma-separated
# HH:MM-HH:MM CST intervals; fallback default 08:00-12:00,14:00-23:00).
# Boundaries are half-open [start, end). Manual UI dispatch and Telegram
# /start wake are explicit user starts and bypass only this window; they still
# obey the run budget. Every auto path (watchdog, preflight, reserve, relay,
# recovery, stale-run-guard replacement) is fail-closed on a
# missing/failed/malformed window helper or invalid window config.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/start-window.sh"
RER="$HERE/round-end-reason.sh"
SG="$HERE/stale-run-guard.sh"
SYNC=""
WF="$HERE/../workflows/iterate.yml"
WD="$HERE/../workflows/watchdog.yml"
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" -eq 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}
eq() {
  total=$((total + 1))
  if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (got='$2' want='$3')"; fail=1; fi
}
field() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1; }
cst_epoch() { TZ=Asia/Shanghai date -d "$1" +%s; }
win() { env -i PATH="$PATH" bash "$S" "$@"; }
rer() { env -i PATH="$PATH" "$@" bash "$RER"; }

ck "start-window.sh exists, is executable and passes bash -n" \
  "$([ -f "$S" ] && [ -x "$S" ] && bash -n "$S" 2>/dev/null && echo 0 || echo 1)"
ck "wiring targets exist" \
  "$([ -f "$WF" ] && [ -f "$WD" ] && [ -f "$SG" ] && [ -f "$RER" ] && echo 0 || echo 1)"
if [ ! -f "$WF" ] || [ ! -f "$WD" ]; then
  echo "start-window: FAIL ($total checks)"
  exit 1
fi

# --- boundary matrix ---------------------------------------------------------
check_at() { # <label> <CST datetime> <allowed true|false> [next CST datetime]
  local label="$1" dt="$2" want="$3" next_dt="${4:-}"
  local epoch out rc allowed status next next_cst now_cst reason want_next=0 want_next_cst=""
  epoch="$(cst_epoch "$dt")"
  out="$(win --now "$epoch" 2>&1)"; rc=$?
  allowed="$(field "$out" allowed)"
  status="$(field "$out" status)"
  next="$(field "$out" next_at)"
  next_cst="$(field "$out" next_at_cst)"
  now_cst="$(field "$out" now_cst)"
  reason="$(field "$out" reason)"
  if [ "$want" = "false" ]; then
    want_next="$(cst_epoch "$next_dt")"
    want_next_cst="$(TZ=Asia/Shanghai date -d "$next_dt" '+%Y-%m-%d %H:%M CST')"
  fi
  ck "$label: exits 0 with allowed=$want" \
    "$([ "$rc" -eq 0 ] && [ "$allowed" = "$want" ] && echo 0 || echo 1)"
  ck "$label: status matches" \
    "$([ "$status" = "$([ "$want" = "true" ] && echo allowed || echo blocked)" ] && echo 0 || echo 1)"
  ck "$label: now_cst=$now_cst" \
    "$([ "$now_cst" = "$(TZ=Asia/Shanghai date -d "$dt" '+%Y-%m-%d %H:%M CST')" ] && echo 0 || echo 1)"
  ck "$label: next_at=$next want=$want_next" \
    "$([ "$next" = "$want_next" ] && echo 0 || echo 1)"
  ck "$label: next_at_cst='$next_cst' want='$want_next_cst'" \
    "$([ "$next_cst" = "$want_next_cst" ] && echo 0 || echo 1)"
  if [ "$want" = "true" ]; then
    ck "$label: allowed reason names the window" \
      "$(printf '%s' "$reason" | grep -qF 'CST 08:00-12:00 / 14:00-23:00' && echo 0 || echo 1)"
  else
    ck "$label: blocked reason names the blocked window and next opening" \
      "$(printf '%s' "$reason" | grep -qF 'CST 23:00-08:00 / 12:00-14:00' \
        && printf '%s' "$reason" | grep -qF "$want_next_cst" && echo 0 || echo 1)"
  fi
}

check_at "CST 07:59 before morning opening" "2026-12-21 07:59:00" false "2026-12-21 08:00:00"
check_at "CST 08:00 morning opening allowed" "2026-12-21 08:00:00" true
check_at "CST 11:59 end of morning allowed" "2026-12-21 11:59:00" true
check_at "CST 12:00 midday close blocked" "2026-12-21 12:00:00" false "2026-12-21 14:00:00"
check_at "CST 13:59 before afternoon opening" "2026-12-21 13:59:00" false "2026-12-21 14:00:00"
check_at "CST 14:00 afternoon opening allowed" "2026-12-21 14:00:00" true
check_at "CST 22:59 evening allowed" "2026-12-21 22:59:00" true
check_at "CST 23:00 evening close blocked" "2026-12-21 23:00:00" false "2026-12-22 08:00:00"
check_at "CST 23:59 rolls over to next day" "2026-12-21 23:59:00" false "2026-12-22 08:00:00"
check_at "CST 00:00 blocked until same-day morning" "2026-12-21 00:00:00" false "2026-12-21 08:00:00"
check_at "CST 00:30 blocked until same-day morning" "2026-12-21 00:30:00" false "2026-12-21 08:00:00"
check_at "CST 23:30 across year boundary" "2026-12-31 23:30:00" false "2027-01-01 08:00:00"

# UTC+8 has no DST: 00:00 UTC is 08:00 CST and allowed.
utc_epoch=$(date -u -d '2026-12-21 00:00:00' +%s)
out=$(win --now "$utc_epoch" 2>&1); rc=$?
eq "UTC 00:00 maps to CST 08:00 opening" "$(field "$out" now_cst)" "2026-12-21 08:00 CST"
eq "UTC 00:00 is allowed in CST" "$(field "$out" allowed)" "true"
ck "UTC 00:00 window decision exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

# --- invalid inputs fail closed ---------------------------------------------
out=$(win --bogus 2>&1); rc=$?
ck "unknown argument exits non-zero with error=invalid_argument" \
  "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=invalid_argument$' && echo 0 || echo 1)"
out=$(win --now 2>&1); rc=$?
ck "missing --now value exits non-zero with error=missing_now" \
  "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=missing_now$' && echo 0 || echo 1)"
out=$(win --now abc 2>&1); rc=$?
ck "non-numeric --now exits non-zero with error=invalid_now" \
  "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=invalid_now$' && echo 0 || echo 1)"
out=$(win --now '' 2>&1); rc=$?
ck "empty --now exits non-zero with error=invalid_now" \
  "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=invalid_now$' && echo 0 || echo 1)"
out=$(win --help 2>&1); rc=$?
ck "--help documents usage and exits 0" \
  "$([ "$rc" -eq 0 ] && printf '%s' "$out" | grep -qF 'usage: start-window.sh' && echo 0 || echo 1)"

# --- R3989: configurable windows + stop-card wait reason --------------------
win_cfg() { local cfg="$1"; shift; env -i PATH="$PATH" CI_AUTO_START_WINDOW_CST="$cfg" bash "$S" "$@"; }

epoch=$(cst_epoch "2026-12-21 09:00:00")
out=$(win_cfg "09:00-11:30,15:00-22:00" --now "$epoch" 2>&1); rc=$?
ck "R3989: custom window check exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
eq "R3989: custom window reports window list" "$(field "$out" window)" "CST 09:00-11:30,15:00-22:00"
eq "R3989: custom window allows first interval start" "$(field "$out" allowed)" "true"
ck "R3989: custom allowed reason names both intervals" \
  "$(printf '%s' "$(field "$out" reason)" | grep -qF 'CST 09:00-11:30 / 15:00-22:00' && echo 0 || echo 1)"

epoch=$(cst_epoch "2026-12-21 12:00:00")
out=$(win_cfg "15:00-22:00,09:00-11:30" --now "$epoch" 2>&1); rc=$?
eq "R3989: unordered config is normalized" "$(field "$out" window)" "CST 09:00-11:30,15:00-22:00"
eq "R3989: custom gap is blocked" "$(field "$out" allowed)" "false"
eq "R3989: custom gap next opening" "$(field "$out" next_at_cst)" "2026-12-21 15:00 CST"
ck "R3989: custom blocked reason names complement windows" \
  "$(printf '%s' "$out" | grep -qF '自动启动禁止时段（CST 22:00-09:00 / 11:30-15:00）' && echo 0 || echo 1)"

epoch=$(cst_epoch "2026-12-21 22:00:00")
out=$(win_cfg "08:00-20:00" --now "$epoch" 2>&1)
eq "R3989: single interval config blocks after close" "$(field "$out" allowed)" "false"
eq "R3989: single interval config rolls to next day" "$(field "$out" next_at_cst)" "2026-12-22 08:00 CST"
ck "R3989: single interval blocked reason has one complement window" \
  "$(printf '%s' "$out" | grep -qF '自动启动禁止时段（CST 20:00-08:00）' && echo 0 || echo 1)"

for bad in "08:00" "12:00-08:00" "24:00-08:00" "08:00-12:00," "08:00-12:00,11:00-13:00" "08:00-12:00,08:15-09:00"; do
  out=$(win_cfg "$bad" --now 1000 2>&1); rc=$?
  ck "R3989: invalid config '$bad' exits non-zero with error=invalid_window" \
    "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=invalid_window$' && echo 0 || echo 1)"
done
out=$(env -i PATH="$PATH" CI_AUTO_START_WINDOW_CST="" bash "$S" --now "$(cst_epoch '2026-12-21 08:00:00')" 2>&1)
eq "R3989: empty window config falls back to default" "$(field "$out" window)" "CST 08:00-12:00,14:00-23:00"

out=$(env -i PATH="$PATH" TG_TZ=UTC bash "$S" wait-reason --resume-at 100000 2>&1); rc=$?
ck "R3989: wait-reason exits 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
eq "R3989: wait-reason uses default window and formatted resume hint" "$out" \
  "不在允许自动启动时段（CST 08:00-12:00 / 14:00-23:00），下次允许：1970-01-02 03:46 UTC"
out=$(env -i PATH="$PATH" bash "$S" wait-reason 2>&1)
eq "R3989: wait-reason omits hint without resume-at" "$out" \
  "不在允许自动启动时段（CST 08:00-12:00 / 14:00-23:00）"
out=$(env -i PATH="$PATH" CI_AUTO_START_WINDOW_CST="09:00-11:30,15:00-22:00" TG_TZ=UTC bash "$S" wait-reason --resume-at 100000 2>&1)
eq "R3989: wait-reason uses configured windows" "$out" \
  "不在允许自动启动时段（CST 09:00-11:30 / 15:00-22:00），下次允许：1970-01-02 03:46 UTC"
out=$(env -i PATH="$PATH" TG_TZ=UTC bash "$S" wait-reason --resume-at abc 2>&1)
eq "R3989: wait-reason ignores non-numeric resume-at" "$out" \
  "不在允许自动启动时段（CST 08:00-12:00 / 14:00-23:00）"
out=$(env -i PATH="$PATH" CI_AUTO_START_WINDOW_CST="bad" bash "$S" wait-reason 2>&1); rc=$?
ck "R3989: wait-reason fails closed on invalid window config" \
  "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=invalid_window$' && echo 0 || echo 1)"
out=$(env -i PATH="$PATH" bash "$S" wait-reason --resume-at 2>&1); rc=$?
ck "R3989: wait-reason missing --resume-at value exits non-zero" \
  "$([ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q '^error=missing_resume_at$' && echo 0 || echo 1)"

# --- round-end reason integration (R3975 helper extended for windows) -------
eq "R3978: window prestart hold reason" \
  "$(rer RER_OUTCOME=skipped RER_WINDOW_PRESTART_HOLD=true RER_WINDOW_ERROR=false)" \
  "不在允许启动时段，启动前检查未通过（OpenCode 未运行）"
eq "R3978: window prestart error reason" \
  "$(rer RER_OUTCOME=skipped RER_WINDOW_PRESTART_HOLD=true RER_WINDOW_ERROR=true)" \
  "启动时段状态不可用，启动前检查未通过（OpenCode 未运行）"
eq "R3978: window prestart hold wins over budget prestart markers" \
  "$(rer RER_OUTCOME=skipped RER_PRESTART_HOLD=true RER_BUDGET_ERROR=true RER_WINDOW_PRESTART_HOLD=true)" \
  "不在允许启动时段，启动前检查未通过（OpenCode 未运行）"
eq "R3978: live window error without prestart hold keeps actual round outcome" \
  "$(rer RER_OUTCOME=success RER_WINDOW_PRESTART_HOLD=false RER_WINDOW_ERROR=true)" \
  "opencode 正常结束"

# --- static wiring locks -----------------------------------------------------
python3 - "$WF" "$WD" "$SG" "$RER" <<'PY'
import sys
wf, wd, sg, rer = (open(p, encoding="utf-8").read() for p in sys.argv[1:5])
checks = []

pre = wf[wf.index("- name: Stale commit check"):wf.index("\n  iterate:\n")]
checks.append(("preflight gates automatic/relay non-smoke starts on start-window before stale guard",
               'if [ "${SMOKE:-false}" != "true" ] && [ "${CI_RUN_BUDGET_START_MODE:-auto}" != "user" ]; then' in pre
               and "start-window.sh" in pre
               and pre.index("start-window.sh") < pre.index("stale-run-guard.sh")))
checks.append(("preflight fails closed on missing/failed/malformed window helper",
               "start-window.sh unavailable; skipping this run (fail-closed)" in pre
               and "start-window check failed; skipping this run (fail-closed)" in pre
               and "start-window check returned no valid decision; skipping this run (fail-closed)" in pre))
checks.append(("preflight forces verdict run=false when window blocked (keeps budget branch)",
               'if [ "$budget_blocked" = "true" ]; then\n            verdict="run=false"' in pre
               and 'elif [ "$window_blocked" = "true" ]; then\n            verdict="run=false"' in pre))

res = wf[wf.index("- name: Reserve run budget (gradual recovery)"):wf.index("- name: Mark previous round card as relayed")]
checks.append(("reserve re-checks start window for all non-user modes before reserving budget",
               'if [ "$mode" != "user" ]; then' in res
               and res.index("start-window.sh") < res.index('run-budget.sh" reserve')
               and 'if [ "$win_blocked" = "true" ]; then\n            avail="false"' in res))
checks.append(("reserve emits window_blocked/window_next_at/window_error separately",
               all(('echo "%s=' % k) in res for k in
                   ("window_blocked", "window_next_at", "window_error"))
               and "window_blocked=$win_blocked" in res))
checks.append(("reserve fails closed on missing/failed/malformed window helper",
               "start-window.sh unavailable; not reserving budget (fail-closed)" in res
               and "start-window check failed; not reserving budget (fail-closed)" in res
               and "start-window check returned no valid decision; not reserving budget (fail-closed)" in res))

fg = wf[wf.index("- name: Update failure streak and stop policy"):wf.index("- name: Notify round end")]
checks.append(("failure_guard receives reserve window outputs",
               all(x in fg for x in (
                   "R2651_WINDOW_BLOCKED: ${{ steps.run_budget.outputs.window_blocked }}",
                   "R2651_WINDOW_NEXT_AT: ${{ steps.run_budget.outputs.window_next_at }}",
                   "R2651_WINDOW_ERROR: ${{ steps.run_budget.outputs.window_error }}",
                   'window_in="${R2651_WINDOW_BLOCKED:-}"',
                   'window_next_in="${R2651_WINDOW_NEXT_AT:-}"',
                   'window_error_in="${R2651_WINDOW_ERROR:-}"'))))
emit_start = fg.index("emit_allow_relay() {")
emit = fg[emit_start:fg.index('if [ "$window_in" = "true" ]; then', emit_start)]
checks.append(("emit checks start window before budget and emits window outputs",
               emit.index("apply_start_window_gate") < emit.index("apply_budget_gate")
               and all(x in emit for x in (
                   'echo "allow_relay=$allow" >> "$GITHUB_OUTPUT"',
                   'echo "window_limit=true" >> "$GITHUB_OUTPUT"',
                   'echo "window_resume_at=$window_resume_at" >> "$GITHUB_OUTPUT"',
                   'echo "window_error=$window_error_flag" >> "$GITHUB_OUTPUT"',
                   'echo "budget_limit=true" >> "$GITHUB_OUTPUT"'))))
checks.append(("prestart window hold branch precedes budget hold and never touches streaks/pause",
               'if [ "$window_in" = "true" ]; then' in fg
               and 'echo "window_prestart_hold=true" >> "$GITHUB_OUTPUT"' in fg
               and fg.count('echo "window_prestart_hold=true" >> "$GITHUB_OUTPUT"') == 1
               and 'window_limit=true\n            window_resume_at="$window_next_in"' in fg))
# The later prestart window branch must exit before the budget prestart branch.
tail_fg = fg[fg.index("emit_allow_relay() {"):]
checks.append(("prestart window hold branch precedes budget prestart hold",
               tail_fg.index('if [ "$window_in" = "true" ]; then')
               < tail_fg.index('if [ "$budget_in" = "false" ]; then')))
win_hold = tail_fg[tail_fg.index('if [ "$window_in" = "true" ]; then'):
                  tail_fg.index('if [ "$budget_in" = "false" ]; then')]
win_cmd = "\n".join(l for l in win_hold.splitlines() if not l.lstrip().startswith("#"))
checks.append(("prestart window hold does not set CI_LOOP_PAUSED or CI_FAIL_STREAK",
               "CI_LOOP_PAUSED" not in win_cmd and "CI_FAIL_STREAK" not in win_cmd))
mdr = fg[fg.index("maybe_dispatch_recovery() {"):fg.index('if [ "$restore_outcome" != "success" ]; then')]
checks.append(("recovery dispatch checks window before budget and suppresses allowed relay",
               "check_start_window_now" in mdr
               and mdr.index("check_start_window_now") < mdr.index('if [ "$budget_exhausted" = "true" ]; then')
               and "not dispatching clean recovery" in mdr
               and 'if [ "$allow" = "true" ]; then' in mdr
               and "window_limit=true" in mdr))
checks.append(("live window gate only fires when allow=true (real pauses keep priority)",
               'apply_start_window_gate() {\n            if [ "$allow" = "true" ]; then' in fg
               and 'if [ "$live_window_blocked" = "true" ]; then' in fg
               and 'allow=false\n                window_limit=true' in fg))

relay = wf[wf.index("- name: Relay next run"):wf.index("- name: Notify loop stop")]
checks.append(("relay re-checks window after backoff sleep and before dispatch",
               'sleep "$relay_delay"' in relay
               and "start-window.sh" in relay
               and relay.index('sleep "$relay_delay"') < relay.index("start-window.sh")
               and relay.index("start-window.sh") < relay.index("gh workflow run iterate.yml -f resume=true")))
checks.append(("relay window hold outputs relayed=false + window keys and exits 0",
               'echo "relayed=false" >> "$GITHUB_OUTPUT"' in relay
               and 'echo "window_limit=true" >> "$GITHUB_OUTPUT"' in relay
               and 'echo "window_resume_at=$window_next_at" >> "$GITHUB_OUTPUT"' in relay
               and 'echo "window_error=$window_error" >> "$GITHUB_OUTPUT"' in relay
               and 'if [ "$window_blocked" = "true" ]; then' in relay
               and "exit 0" in relay[relay.index('if [ "$window_blocked" = "true" ]; then'):]))
checks.append(("relay fails closed on missing/failed/malformed window helper",
               "start-window.sh unavailable; suppressing relay (fail-closed)" in relay
               and "start-window check failed; suppressing relay (fail-closed)" in relay
               and "start-window check returned no valid decision; suppressing relay (fail-closed)" in relay))

round_step = wf[wf.index("- name: Notify round end"):wf.index("- name: Relay next run")]
stop_step = wf[wf.index("- name: Notify loop stop"):wf.index("- name: Snapshot environment to sessions repository")]
checks.append(("Notify round end still fires only on allow_relay=true (window hold suppresses it)",
               "steps.failure_guard.outputs.allow_relay == 'true'" in
               round_step.splitlines()[next(i for i, l in enumerate(round_step.splitlines()) if l.strip().startswith("if:"))]))
checks.append(("Notify loop stop receives failure_guard window outputs and relay window outputs",
               all(x in stop_step for x in (
                   "R2651_WINDOW_LIMIT: ${{ steps.failure_guard.outputs.window_limit }}",
                   "R2651_WINDOW_RESUME_AT: ${{ steps.failure_guard.outputs.window_resume_at }}",
                   "R2651_WINDOW_ERROR: ${{ steps.failure_guard.outputs.window_error }}",
                   "R2651_WINDOW_PRESTART_HOLD: ${{ steps.failure_guard.outputs.window_prestart_hold }}",
                   "R2651_RELAY_WINDOW_LIMIT: ${{ steps.relay.outputs.window_limit }}",
                   "R2651_RELAY_WINDOW_RESUME_AT: ${{ steps.relay.outputs.window_resume_at }}",
                   "R2651_RELAY_WINDOW_ERROR: ${{ steps.relay.outputs.window_error }}",
                   'if [ "$window_limit" != "true" ] && [ "$relay_window_limit" = "true" ]; then'))))
checks.append(("stop card has window titles/reason distinct from budget",
               "⏳ 等待允许启动时段" in stop_step
               and "⚠ 启动时段状态不可用" in stop_step
               and 'start-window.sh" wait-reason --resume-at "${window_resume_at:-0}"' in stop_step
               and "不在允许自动启动时段（CST" not in stop_step
               and "启动时段状态不可用，暂不自动启动（稍后自动重试）" in stop_step
               and "⏳ 等待运行预算恢复" in stop_step
               and "⚠ CI 运行预算暂不可用" in stop_step))
checks.append(("R3989: iterate/watchdog pass the window repo var through without defaults",
               "CI_AUTO_START_WINDOW_CST: ${{ vars.CI_AUTO_START_WINDOW_CST }}" in wf
               and "CI_AUTO_START_WINDOW_CST: ${{ vars.CI_AUTO_START_WINDOW_CST }}" in wd
               and "vars.CI_AUTO_START_WINDOW_CST ||" not in wf
               and "vars.CI_AUTO_START_WINDOW_CST ||" not in wd))
checks.append(("R3989: workflow notices derive window text from helper output",
               "wwin=$(printf '%s\\n' \"$window_out\" | sed -n 's/^window=//p' | tail -1)" in wf
               and "outside automatic start window (${wwin:-window unknown}); skipping this run" in wf
               and 'win_window=$(field "$wout" window)' in wf
               and "automatic start window closed (${win_window:-window unknown}); not reserving budget" in wf
               and "wwin=$(printf '%s\\n' \"$window_out\" | sed -n 's/^window=//p' | tail -1)" in wd
               and "outside automatic start window (${wwin:-window unknown}); watchdog will retry later" in wd))
checks.append(("R3989: workflows do not hardcode the CST window schedule in runtime output",
               "CST 08:00-12:00" not in wf
               and "CST 08:00-12:00" not in wd))
checks.append(("stop card appends 本轮结束原因 for budget OR window holds with RER window inputs",
               'if { [ "$budget_limit" = "true" ] || [ "$window_limit" = "true" ]; } && [ -n "$stop_round_reason" ]; then' in stop_step
               and 'RER_WINDOW_PRESTART_HOLD="$window_prestart_hold"' in stop_step
               and 'RER_WINDOW_ERROR="$window_error"' in stop_step
               and "本轮结束原因：%s" in stop_step))

checks.append(("watchdog auto dispatch checks start-window before budget and dispatch",
               'if [ "$dispatch_src" = "auto" ]; then' in wd
               and "start-window.sh" in wd
               and wd.index('if [ "$dispatch_src" = "auto" ]; then') < wd.index('run-budget.sh check --mode "$budget_mode"')
               and wd.index("start-window.sh") < wd.index("gh workflow run iterate.yml")))
checks.append(("watchdog automatic window block retries later; missing/failed/malformed helpers alert and fail closed",
               "outside automatic start window (${wwin:-window unknown}); watchdog will retry later" in wd
               and 'alert_watchdog "start-window.sh missing; skipping automatic dispatch (fail-closed)"' in wd
               and 'alert_watchdog "start-window check failed (API 403/transient); skipping automatic dispatch (fail-closed)"' in wd
               and 'alert_watchdog "start-window check returned no valid decision; skipping automatic dispatch (fail-closed)"' in wd
               and wd.count('alert_watchdog "start-window') == 3
               and "exit 1" in wd))
checks.append(("watchdog /start wake is user start and bypasses only the window gate",
               'if [ "$wake" = "true" ]; then' in wd
               and wd.index('if [ "$wake" = "true" ]; then') < wd.index('if [ "$dispatch_src" = "auto" ]; then')
               and "bypassing the automatic start-window gate (budget gate still applies)" in wd))

sup = sg[sg.index("    supersede)"):sg.index("    *)\n      echo \"::warning::stale-run-guard: unexpected verdict")]
checks.append(("stale-run-guard checks window on supersede before replacement dispatch",
               "window_allows_auto_start" in sg
               and "if ! window_allows_auto_start; then" in sup
               and sup.index("window_allows_auto_start") < sup.index("gh workflow run iterate.yml")
               and "emit false" in sup[sup.index("if ! window_allows_auto_start; then"):sup.index("gh workflow run iterate.yml")]))
checks.append(("stale-run-guard window check fails closed on missing/failed/malformed helper",
               "start-window.sh missing; not dispatching a replacement (fail-closed idle)" in sg
               and "start-window check failed; not dispatching a replacement (fail-closed idle)" in sg
               and "start-window check returned no valid decision; not dispatching a replacement (fail-closed idle)" in sg))

checks.append(("start-window self-test is registered with a timeout",
               "timeout 300 bash .github/scripts/start-window.test.sh" in wf))
checks.append(("round-end helper documents and implements window prestart reason",
               "RER_WINDOW_PRESTART_HOLD" in rer
               and "RER_WINDOW_ERROR" in rer
               and "不在允许启动时段，启动前检查未通过（OpenCode 未运行）" in rer
               and "启动时段状态不可用，启动前检查未通过（OpenCode 未运行）" in rer))

for name, cond in checks:
    print(("PASS" if cond else "FAIL") + "  " + name)
sys.exit(0 if all(c for _, c in checks) else 1)
PY
pyrc=$?
total=$((total + 1))
[ "$pyrc" -eq 0 ] || fail=1

echo
if [ "$fail" -ne 0 ]; then echo "start-window: FAIL ($total checks)"; exit 1; fi
echo "start-window: PASS ($total checks)"
