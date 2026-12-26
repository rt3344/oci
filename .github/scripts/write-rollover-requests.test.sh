#!/usr/bin/env bash
# R3578: dynamic regression for the rollover-request writer.
#
# `write-rollover-requests.sh` turns durable 429 evidence into exactly ONE
# session-switch request per round. Both callers run it with `|| true`, so a
# silent wrong decision never fails the round it just corrupted:
#   - switching on a lone session's FIRST 429 ignores the operator's
#     "第一次429只换IP" rule and burns the session for nothing;
#   - waiting on a SECOND 429 when the Bot can consume the request deadlocks
#     the loop behind a switch that never happens (R2780: bot5 starved 1h23m);
#   - switching on a rollover successor's own synthetic 429 chains rollovers
#     forever (R2797);
#   - promoting a stale/deferred leftover resurrects an old sequence (R2914).
# Everything below is a real invocation against fake HOME JSON.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
W="$HERE/write-rollover-requests.sh"
YML="$HERE/../workflows/iterate.yml"
RUNSH="$HERE/run-opencode.sh"
. "$HERE/fixtures/tg.sh"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

[ -x "$W" ] || { echo "FAIL  writer is executable"; echo "write-rollover-requests: FAIL"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "SKIP  jq is required"; echo "write-rollover-requests: SKIP"; exit 0; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
H="$tmp/home"
OC="$H/.config/opencode"
DIR="$OC/rollover-requests"
SEEDS="$OC/rollover-seeds"
RUNID=48240000001
NOW=$(date +%s%3N)

mkroot() { rm -rf "$H"; mkdir -p "$OC" "$SEEDS"; }
reg() { fx_tg_bots "$OC" '{"bots":[{"id":"primary"},{"id":"bot6"}]}'; }
# R4020: build the tiny fixture JSON directly instead of forking jq in every
# scenario setup.  The values are validated session ids/modes; the writer still
# parses real JSON files and the assertions below still verify with jq.
# chat <file> <front> <pinned> [mode] [on|off]
chat() {
  local file="$1" bot="-" body
  case "$file" in
    tg-chats-bot6.json) bot="bot6" ;;
    tg-chats.json) bot="-" ;;
  esac
  body="{\"front\":\"$2\",\"pinned\":\"$3\",\"halted\":[]"
  [ -n "${4:-}" ] && body+=",\"sessionMode\":\"$4\""
  [ "${5:-on}" = "off" ] && body+=",\"rollover429\":false"
  body+="}"
  fx_tg_chat "$OC" "$bot" "$body"
}
# R3784: bridge-written per-session exit assignment (lane 0 = canonical).
assign() { # assign <file> <sid> <lane> [at]
  local file="$1" sid="$2" lane="$3" at="${4:-1000}"
  [ -s "$OC/$file" ] || printf '{"sessions":{}}\n' > "$OC/$file"
  jq --arg sid "$sid" --argjson lane "$lane" --argjson at "$at" \
    '.sessions[$sid] = {lane:$lane, provider:(if $lane == 0 then "opencode" else "opencode-x\($lane)" end), reason:"tick", at:$at}' \
    "$OC/$file" > "$OC/$file.tmp" && mv "$OC/$file.tmp" "$OC/$file"
}
# ev <sid> <first> <last> <streak> [user] [cont] [healthy] [run] [egress_ip]
ev() {
  printf '{"sessions":{"%s":{"run":"%s","first429At":%s,"last429At":%s,"streak":%s,"userInitiated":%s,"continuation":%s,"healthyAt":%s,"egress_ip":"%s"}}}\n' \
    "$1" "${8:-$RUNID}" "$2" "$3" "$4" "${5:-false}" "${6:-false}" "${7:-0}" "${9:-}" \
    > "$OC/quota-429-evidence.json"
}
# ev_keep appends a second session to the evidence file.
ev_keep() {
  local t="$tmp/ev.$$"
  jq --arg sid "$1" --argjson first "$2" --argjson last "$3" --argjson st "$4" \
     --argjson u "${5:-false}" --arg run "${6:-$RUNID}" \
    '.sessions[$sid] = {run:$run, first429At:$first, last429At:$last, streak:$st,
                        userInitiated:$u, continuation:false, healthyAt:0}' \
    "$OC/quota-429-evidence.json" > "$t" && mv "$t" "$OC/quota-429-evidence.json"
}
streaks() { printf '%s\n' "$1" > "$OC/quota-429-streaks.json"; }
reqs() { ls "$DIR" 2>/dev/null | grep -c '\.json$' || true; }
req_has() { [ -s "$DIR/$1.json" ] && jq -e "$2" "$DIR/$1.json" >/dev/null 2>&1; }

out=""; rc=0
run_w() { out=$(HOME="$H" GITHUB_RUN_ID="$RUNID" ROLLOVER_RESULT_FILE="$tmp/rollover-result.json" bash "$W" "${1:-429-streak-1}" 2>&1); rc=$?; }
run_w_only() { out=$(HOME="$H" GITHUB_RUN_ID="$RUNID" ROLLOVER_ONLY_SID="$1" bash "$W" "${2:-429-streak-1}" 2>&1); rc=$?; }
grep_out() { grep -q -- "$1" <<< "$out"; }
marker() {
  jq -e --arg sid "$1" --arg run "$RUNID" --argjson first "$2" \
    '.sessions[$sid].requestedRun == $run and .sessions[$sid].requestedFirst429At == $first' \
    "$OC/quota-429-streaks.json" >/dev/null 2>&1
}

# --- disabled / no config --------------------------------------------------
mkroot
out=$(HOME="$H" ROLLOVER_ON_429=0 bash "$W" 2>&1); rc=$?
ck "ROLLOVER_ON_429=0 disables the writer" "$([ -e "$DIR" ] && echo 1 || echo 0)"
ck "disabled run reports rollover_triggered=0" "$(grep -q 'rollover_triggered=0' <<< "$out" && echo 0 || echo 1)"
rm -rf "$H"; mkdir -p "$H"
out=$(HOME="$H" bash "$W" 2>&1); rc=$?
ck "missing \$HOME/.config/opencode is a clean skip (exit 0)" "$([ "$rc" -eq 0 ] && grep -q 'skip' <<< "$out" && echo 0 || echo 1)"

# --- bound-session collection ---------------------------------------------
mkroot; reg; chat tg-chats.json "" "" unbound
ev ses_A 1000 1000 2; run_w
ck "unbound Bot contributes no bound session" "$(grep_out 'no bound session' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A "" "" off
ev ses_A 1000 1000 2; run_w
ck "rollover429=false Bot contributes no bound session" "$(grep_out 'no bound session' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json "ses_A/../evil" ""
run_w
ck "a front containing a path separator is refused (no traversal)" \
  "$(grep_out 'unsafe session id' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json "" ses_P
ev ses_P 1000 1000 2; run_w
ck "pinned is used when front is empty" "$(req_has ses_P '.sid == "ses_P"' && echo 0 || echo 1)"

# --- fresh-evidence filtering ---------------------------------------------
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
jq '.sessions.ses_A.run = "some-old-run"' "$OC/quota-429-evidence.json" > "$tmp/x" && mv "$tmp/x" "$OC/quota-429-evidence.json"
run_w
ck "evidence from another workflow run is ignored" "$(grep_out 'no session with 429 evidence' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2 true false 1500
run_w
ck "a healthy turn after the latest 429 cancels the switch" \
  "$(grep_out 'healthy turn after its latest 429' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

# --- single active session: first 429 only rotates the IP ------------------
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 1 false false 0 "$RUNID" "203.0.113.9"; run_w
ck "single session, streak=1: no request is written" "$([ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"
ck "single session, streak=1: mode=single and waiting for the 2nd 429" \
  "$(grep_out 'rollover_mode=single' && grep_out 'waiting for the second consecutive 429 (1/2)' && echo 0 || echo 1)"
ck "single session, streak=1: decision log shows wait + exit + run" \
  "$(grep_out 'rollover_candidate: sid=ses_A…' \
     && grep_out 'healthy=0 exit=203.0.113.9 run=48240000001 action=wait reason=single-first-429' \
     && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 1
ROLLOVER_429_COUNTER=2 run_w
ck "a stale global counter cannot elevate a known streak=1" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_mode=single' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2; run_w
ck "single session, streak=2: exactly one request is written" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"
ck "the request carries sid/ts/reason/run and the first 429" \
  "$(req_has ses_A '.sid == "ses_A" and .ts > 0 and .reason == "429-streak-1" and .first429At == 1000 and .run == "48240000001"' && echo 0 || echo 1)"
ck "streak=2 reports rollover_triggered=1" "$(grep_out 'rollover_triggered=1' && echo 0 || echo 1)"
ck "single session, streak=2: decision log shows rollover" \
  "$(grep_out 'action=rollover reason=single-second-429' && echo 0 || echo 1)"
ck "the switched session's streak is reset to 0" \
  "$(jq -e '.sessions.ses_A.streak == 0' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

# --- per-exit rule (R3784) -------------------------------------------------
# A 429 is session+exit scoped: an active session on ANOTHER exit must not turn
# a lone session's first 429 into an immediate switch.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w
ck "another exit's active session does not switch a lone first 429" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_mode=single' \
     && grep_out 'rollover_active=2' && grep_out 'rollover_active_exit=1' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-primary.json ses_A 5
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w
ck "two active sessions sharing one exit switch on the first 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' \
     && grep_out 'rollover_mode=multi' && grep_out 'rollover_active_exit=2' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 2; ev_keep ses_B 2000 2000 1
run_w
ck "a lone exit still waits for its own second consecutive 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' \
     && grep_out 'action=rollover reason=single-second-429' && echo 0 || echo 1)"

# --- structured provider selection (R4067: no log sid lookup) --------------
prov_ev() { # prov_ev <file> <json-sessions>
  printf '{"sessions":%s}\n' "$2" > "$1"
}
run_w_prov() { out=$(HOME="$H" GITHUB_RUN_ID="$RUNID" ROLLOVER_ONLY_PROVIDER="$1" \
  ROLLOVER_RESULT_FILE="$tmp/rollover-result.json" bash "$W" "${2:-429-extra-exit}" 2>&1); rc=$?; }

mkroot; reg; chat tg-chats.json ses_LaneA ""
prov_ev "$OC/quota-429-evidence.json" "{\"ses_LaneA\":{\"run\":\"$RUNID\",\"first429At\":1000,\"last429At\":1000,\"streak\":2,\"provider\":\"opencode-x6\"}}"
rm -f "$tmp/rollover-result.json"
run_w_prov opencode-x6
ck "provider filter selects the unique evidence session and writes one request" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_LaneA '.sid == "ses_LaneA"' && echo 0 || echo 1)"
ck "provider-filtered writer emits structured rollover result (actionable)" \
  "$(jq -e --arg sid ses_LaneA '.schema_version == 1 and .present == true and .chosen_sid == $sid and .chosen_actionable == true and .waiting == false and .triggered == true and .candidates == 1 and .reason == "actionable-rollover"' "$tmp/rollover-result.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_LaneA ""
prov_ev "$OC/quota-429-evidence.json" "{\"ses_LaneA\":{\"run\":\"other-run\",\"first429At\":1000,\"last429At\":1000,\"streak\":2,\"provider\":\"opencode-x6\"}}"
rm -f "$tmp/rollover-result.json"
run_w_prov opencode-x6
ck "provider filter with no matching (provider, run) evidence fails closed" \
  "$([ "$rc" -eq 0 ] && [ "$(reqs)" -eq 0 ] && grep -q 'has 0 matching structured evidence' <<< "$out" \
     && jq -e '.chosen_sid == "" and .chosen_actionable == false and .candidates == 0' "$tmp/rollover-result.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_LaneA ""; chat tg-chats-bot6.json ses_LaneB ""
prov_ev "$OC/quota-429-evidence.json" "{\"ses_LaneA\":{\"run\":\"$RUNID\",\"first429At\":1000,\"last429At\":1000,\"streak\":2,\"provider\":\"opencode-x6\"},\"ses_LaneB\":{\"run\":\"$RUNID\",\"first429At\":2000,\"last429At\":2000,\"streak\":2,\"provider\":\"opencode-x6\"}}"
rm -f "$tmp/rollover-result.json"
run_w_prov opencode-x6
ck "provider filter rejects ambiguous evidence sessions (fail closed)" \
  "$([ "$rc" -eq 0 ] && [ "$(reqs)" -eq 0 ] && grep -q 'has 2 matching structured evidence' <<< "$out" \
     && jq -e '.chosen_actionable == false and .candidates == 0' "$tmp/rollover-result.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_LaneA ""
prov_ev "$OC/quota-429-evidence.json" "{\"ses_LaneA\":{\"run\":\"$RUNID\",\"first429At\":1000,\"last429At\":1000,\"streak\":2,\"provider\":\"opencode-x6\"}}"
rm -f "$tmp/rollover-result.json"
run_w_prov 'invalid provider'
ck "invalid provider filter fails closed" \
  "$([ "$rc" -eq 0 ] && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

# structured owner-not-actionable waiting result for the loop controller
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
printf '{"bots":{"primary":{"stopped":true,"sids":[]}}}\n' > "$OC/loop-ctl.json"
run_w
ck "waiting owner result exposes owner-not-actionable to controller" \
  "$(jq -e '.waiting == true and .chosen_actionable == false and .chosen_sid == "ses_A" and .reason == "owner-not-actionable" and .candidates == 1' "$tmp/rollover-result.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 1
run_w
ck "single first-429 result is non-actionable (canonical route rotation only)" \
  "$(jq -e '.chosen_actionable == false and .waiting == false and .candidates == 1' "$tmp/rollover-result.json" >/dev/null && echo 0 || echo 1)"

# --- legacy evidence (no streak field) uses the global counter ------------
mkroot; reg; chat tg-chats.json ses_A ""
jq -n --argjson t "$NOW" '{sessions:{ses_A:{run:"48240000001",first429At:1000,last429At:1000}}}' \
  > "$OC/quota-429-evidence.json"
ROLLOVER_429_COUNTER=1 run_w
ck "legacy evidence + counter=1 still waits" "$([ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"
ROLLOVER_429_COUNTER=2 run_w
ck "legacy evidence + counter=2 switches" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

# --- multi-session: earliest 429 wins, the rest are deferred ---------------
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w
ck "two active sessions: mode=multi" "$(grep_out 'rollover_mode=multi' && echo 0 || echo 1)"
ck "two active sessions: one request, for the earliest 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' && echo 0 || echo 1)"
ck "the leftover session is marked deferred for a later round" \
  "$(jq -e '.sessions.ses_B.deferred == true' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"
ck "multi: decision log names the rollover and the deferred leftover" \
  "$(grep_out 'action=rollover reason=multi-earliest-429' \
     && grep_out 'action=defer reason=deferred-leftover' \
     && echo 0 || echo 1)"

# --- actionable filter: a stopped owner must not block an active one ------
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 2
printf '{"bots":{"primary":{"stopped":true,"sids":[]}}}\n' > "$OC/loop-ctl.json"
run_w
ck "a stopped earliest owner is skipped for the active session" \
  "$(grep_out 'skipping 1 waiting session(s)' && [ "$(reqs)" -eq 1 ] && req_has ses_B '.sid == "ses_B"' && echo 0 || echo 1)"
ck "the waiting session is still marked deferred" \
  "$(jq -e '.sessions.ses_A.deferred == true' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"
ck "stopped owner is visible as skip in the decision log" \
  "$(grep_out 'action=skip reason=owner-stopped-halted-offline' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
printf '{"stopped":true}\n' > "$OC/loop-ctl.json"
run_w
ck "no consumable owner: the request is kept as waiting, not triggered" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'rollover_waiting=1' && grep_out 'rollover_candidates_exit=2' && echo 0 || echo 1)"
ck "a waiting request does not reset the 429 counter" \
  "$(jq -e '.sessions.ses_A.streak == 1' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"
ck "waiting owner is visible as wait-owner in the decision log" \
  "$(grep_out 'action=wait-owner reason=owner-not-actionable' && echo 0 || echo 1)"
ck "F3: waiting request records waitingSince/waitingRuns/waitingLastRun" \
  "$(jq -e --arg run "$RUNID" '.sid == "ses_A" and .waitingSince == .ts and .waitingRuns == 1 and .waitingLastRun == $run and .waitingNoticeAt == 0' "$DIR/ses_A.json" >/dev/null && echo 0 || echo 1)"
ck "F3: same-run re-evaluation keeps waitingRuns at 1 and sends no summary" \
  "$( _w0=$(jq -r '.waitingSince' "$DIR/ses_A.json"); run_w; _ok=0; \
     jq -e '.waitingRuns == 1 and .waitingSince > 0' "$DIR/ses_A.json" >/dev/null && ! grep_out 'waiting owner summary' && echo 0 || echo 1)"
notify_log="$tmp/f3-notify.log"
notify_bin="$tmp/f3-tg-notify.sh"
cat > "$notify_bin" <<'EOS'
#!/usr/bin/env bash
set -u
body=$(cat)
printf '%s\t%s\n' "${1:-}" "$body" >> "$FAKE_NOTIFY_LOG"
EOS
chmod +x "$notify_bin"
rm -f "$notify_log"
_WAIT_RUN2=48240000002
ev ses_A 1000 1000 2 false false 0 "$_WAIT_RUN2"
out=$(HOME="$H" GITHUB_RUN_ID="$_WAIT_RUN2" TG_NOTIFY_BIN="$notify_bin" FAKE_NOTIFY_LOG="$notify_log" bash "$W" "429-streak-2" 2>&1); rc=$?
ck "F3: next waiting run increments waitingRuns and emits one owner summary" \
  "$([ "$rc" -eq 0 ] && jq -e --arg run "$_WAIT_RUN2" '.waitingRuns == 2 and .waitingLastRun == $run and .waitingNoticeAt > 0 and .waitingSince < .ts' "$DIR/ses_A.json" >/dev/null \
     && grep_out 'waiting owner summary once' && grep_out 'waitingRuns=2' && echo 0 || echo 1)"
ck "F3: waiting owner summary notification is actually sent once" \
  "$([ -f "$notify_log" ] && [ "$(wc -l < "$notify_log")" -eq 1 ] && grep -q 'rollover-waiting' "$notify_log" \
     && grep -q '请求已保留' "$notify_log" && grep -q '跨 2 轮' "$notify_log" && echo 0 || echo 1)"
_WAIT_NOTICE=$(jq -r '.waitingNoticeAt' "$DIR/ses_A.json")
_WAIT_SINCE=$(jq -r '.waitingSince' "$DIR/ses_A.json")
_WAIT_RUN3=48240000003
ev ses_A 1000 1000 2 false false 0 "$_WAIT_RUN3"
out=$(HOME="$H" GITHUB_RUN_ID="$_WAIT_RUN3" TG_NOTIFY_BIN="$notify_bin" FAKE_NOTIFY_LOG="$notify_log" bash "$W" "429-streak-2" 2>&1); rc=$?
ck "F3: subsequent waiting run keeps one-shot summary and original waitingSince" \
  "$([ "$rc" -eq 0 ] && jq -e --argjson notice "$_WAIT_NOTICE" --argjson since "$_WAIT_SINCE" '.waitingRuns == 3 and .waitingNoticeAt == $notice and .waitingSince == $since' "$DIR/ses_A.json" >/dev/null \
     && ! grep_out 'waiting owner summary once' && [ "$(wc -l < "$notify_log")" -eq 1 ] && echo 0 || echo 1)"
# owner recovers: same request is consumed, actionable trigger clears waiting fields
rm -f "$OC/loop-ctl.json"
ev ses_A 1000 1000 2
run_w
ck "F3: recovered owner consumes the waiting request on the next evaluation" \
  "$(grep_out 'rollover_triggered=1' && req_has ses_A '.sid == "ses_A" and (.waitingSince // null) == null and (.waitingRuns // null) == null' && echo 0 || echo 1)"

# F3: waiting over 10 minutes also emits the one-shot summary without waiting
# for a second run; the waiting counters stay durable and the request is kept.
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
printf '{"stopped":true}\n' > "$OC/loop-ctl.json"
mkdir -p "$DIR"
printf '{"sid":"ses_A","ts":%s,"first429At":1000,"reason":"429-streak-2","run":"old","waitingSince":%s,"waitingRuns":1,"waitingNoticeAt":0,"waitingLastRun":"old"}\n' \
  "$(( $(date +%s%3N) - 700000 ))" "$(( $(date +%s%3N) - 700000 ))" > "$DIR/ses_A.json"
rm -f "$notify_log"
out=$(HOME="$H" GITHUB_RUN_ID="$RUNID" TG_NOTIFY_BIN="$notify_bin" FAKE_NOTIFY_LOG="$notify_log" bash "$W" "429-streak-2" 2>&1)
ck "F3: waiting >=10min emits summary once while keeping the request" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'waiting owner summary once' \
     && jq -e '.waitingRuns == 2 and .waitingNoticeAt > 0' "$DIR/ses_A.json" >/dev/null \
     && [ -f "$notify_log" ] && [ "$(wc -l < "$notify_log")" -eq 1 ] && echo 0 || echo 1)"

# R3791: stopped owners on DIFFERENT exits must not use the global candidate
# count. 2026-12-12 11:29: bot5 alone on lane 1 (stopped) + six canonical
# candidates -> the old POOL_N>=2 fallback switched that lone session on its
# FIRST 429. Same-exit count is 1, so it must wait for its own second 429.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-primary.json ses_A 1
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
printf '{"stopped":true}\n' > "$OC/loop-ctl.json"
run_w
ck "stopped owners on different exits: lone exit waits for its second 429" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_mode=single' \
     && grep_out 'rollover_active_exit=0' && grep_out 'rollover_candidates_exit=1' \
     && grep_out 'waiting for the second consecutive 429 (1/2)' && echo 0 || echo 1)"
ck "a lone exit is not marked deferred by other exits' candidates" \
  "$(jq -e '.sessions.ses_A.deferred == false and .sessions.ses_B.deferred == false' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

# --- R3955: extra-exit filter + queued-request idempotence ----------------
# An extra-exit 429 only knows its own session/lane. `ROLLOVER_ONLY_SID` must
# filter candidates only: another lane's earlier first-429 must not steal the
# request, while bound-session state, deferred merges and same-exit counting
# remain global.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 2; ev_keep ses_B 2000 2000 2
run_w
ck "R3955 control: unfiltered multi-session still picks the earliest 429" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 2; ev_keep ses_B 2000 2000 2
run_w_only ses_B
ck "R3955: ROLLOVER_ONLY_SID picks its session even when another 429 is earlier" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_B '.sid == "ses_B" and .first429At == 2000' \
     && grep_out 'rollover_candidates=1' && grep_out 'rollover_triggered=1' && echo 0 || echo 1)"
ck "R3955: filtered candidate does not defer or prune other bound sessions" \
  "$(jq -e '.sessions.ses_A.streak == 2 and .sessions.ses_A.deferred == false' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

# Per-session consecutive count (operator: "应该是基于会话计算连续429"): another
# session's longer streak must not advance this session's second-429 gate, and
# rotating this lane's egress IP between its 1st and 2nd 429 must not reset it.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 1 false false 0 "$RUNID" 198.51.100.1
ev_keep ses_B 900 1500 5
run_w_only ses_A "429-extra-exit"
ck "R3955: per-session count ignores another session's streak and waits on 1st 429" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_candidates=1' \
     && grep_out 'rollover_triggered=0' \
     && grep_out 'waiting for the second consecutive 429 (1/2)' && echo 0 || echo 1)"
ev ses_A 1000 2000 2 false false 0 "$RUNID" 198.51.100.2
ev_keep ses_B 900 1500 5
run_w_only ses_A "429-extra-exit"
ck "R3955: per-session second 429 after egress IP rotation triggers only that session" \
  "$([ "$(reqs)" -eq 1 ] \
     && req_has ses_A '.sid == "ses_A" and .first429At == 1000 and .reason == "429-extra-exit"' \
     && [ ! -e "$DIR/ses_B.json" ] \
     && grep_out 'rollover_triggered=1' && echo 0 || echo 1)"

# R3784 same-exit counting still sees the other active session on that lane.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-primary.json ses_A 5
assign exit-assign-bot6.json ses_B 5
ev ses_A 1000 1000 1; ev_keep ses_B 2000 2000 1
run_w_only ses_B
ck "R3955: ROLLOVER_ONLY_SID keeps same-exit active-session counting (R3784)" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_B '.sid == "ses_B"' \
     && grep_out 'rollover_mode=multi' && grep_out 'rollover_active_exit=2' && echo 0 || echo 1)"

# Deferred leftovers from an earlier round are still merged/persisted even
# when the extra-exit filter excludes them from selection.
mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
assign exit-assign-bot6.json ses_B 5
jq -n --argjson f 1000 --argjson l "$((NOW - 5000))" --argjson d "$((NOW - 4000))" \
  '{sessions:{ses_A:{streak:2,first429At:$f,last429At:$l,deferred:true,deferredAt:$d}}}' \
  > "$OC/quota-429-streaks.json"
ev ses_B 2000 2000 2
jq --argjson f 1000 --argjson l "$((NOW - 5000))" \
  '.sessions.ses_A={run:"old-run",first429At:$f,last429At:$l,streak:2,userInitiated:false,continuation:false,healthyAt:0}' \
  "$OC/quota-429-evidence.json" > "$tmp/x" && mv "$tmp/x" "$OC/quota-429-evidence.json"
run_w_only ses_B
ck "R3955: filter preserves deferred candidates merged from an earlier round" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_B '.sid == "ses_B"' \
     && jq -e '.sessions.ses_A.deferred == true' "$OC/quota-429-streaks.json" >/dev/null \
     && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
run_w_only ses_B
ck "R3955: valid filter with no fresh evidence selects nothing (no unfiltered fallback)" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'ROLLOVER_ONLY_SID' \
     && grep_out 'no fresh 429 candidate' && grep_out 'rollover_candidates=0' \
     && grep_out 'rollover_triggered=0' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
run_w_only ""
ck "R3955: empty ROLLOVER_ONLY_SID fails closed without a request" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'invalid ROLLOVER_ONLY_SID' \
     && grep_out 'rollover_candidates=0' && grep_out 'rollover_triggered=0' && echo 0 || echo 1)"
ck "R3955: fail-closed evaluation still persists per-session state" \
  "$(jq -e '.sessions.ses_A.streak == 2' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
run_w_only 'ses_A/../evil'
ck "R3955: malformed ROLLOVER_ONLY_SID fails closed without a request" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'invalid ROLLOVER_ONLY_SID' \
     && grep_out 'rollover_candidates=0' && echo 0 || echo 1)"

# Idempotence for the exact (run, first429At) evidence.
mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2; run_w
ck "R3955: actionable trigger records the (run, first429At) marker" \
  "$([ "$(reqs)" -eq 1 ] && marker ses_A 1000 && echo 0 || echo 1)"
jq '.sentinel = "keep"' "$DIR/ses_A.json" > "$tmp/x" && mv "$tmp/x" "$DIR/ses_A.json"
run_w
ck "R3955: same evidence re-evaluation does not rewrite the queued request" \
  "$(req_has ses_A '.sentinel == "keep"' && grep_out 'already-queued request' \
     && grep_out 'rollover_triggered=0' && echo 0 || echo 1)"
ck "R3955: already-queued candidate stays counted so healthy cleanup keeps evidence" \
  "$(grep_out 'rollover_candidates=1' && grep_out 'rollover_mode=single' && echo 0 || echo 1)"
rm -f "$DIR/ses_A.json"
run_w
ck "R3955: same evidence cannot recreate a deleted/consumed request" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'rollover_triggered=0' && marker ses_A 1000 && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2; run_w
ev ses_A 2000 2000 2; run_w
ck "R3955: a new quota sequence clears the old marker and switches again" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.first429At == 2000' \
     && grep_out 'rollover_triggered=1' && marker ses_A 2000 && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
printf '{"stopped":true}\n' > "$OC/loop-ctl.json"
run_w
ck "R3955: waiting owner keeps request without writing the idempotence marker" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'rollover_waiting=1' \
     && ! marker ses_A 1000 \
     && [ "$(jq -r '.sessions.ses_A.requestedRun // ""' "$OC/quota-429-streaks.json")" = "" ] \
     && echo 0 || echo 1)"
rm -f "$OC/loop-ctl.json"
run_w
ck "R3955: waiting request becomes actionable on the same evidence" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'rollover_triggered=1' && marker ses_A 1000 \
     && req_has ses_A '.sid == "ses_A"' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
mkdir -p "$DIR"
jq -n '{sid:"ses_A",stale:true}' > "$DIR/ses_A.json"
run_w
ck "R3955: existing request file without marker does not suppress an actionable trigger" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'rollover_triggered=1' && marker ses_A 1000 \
     && req_has ses_A '.sid == "ses_A" and (.stale // false) == false and .first429At == 1000' \
     && echo 0 || echo 1)"

# --- deferred leftovers ----------------------------------------------------
mkroot; reg; chat tg-chats.json ses_A ""
jq -n --argjson f "$((NOW - 5000))" --argjson l "$((NOW - 3000))" \
  '{sessions:{ses_A:{run:"old-run",first429At:$f,last429At:$l}}}' \
  > "$OC/quota-429-evidence.json"
jq -n --argjson f "$((NOW - 5000))" --argjson l "$((NOW - 3000))" \
      --argjson d "$((NOW - 2000))" \
  '{sessions:{ses_A:{streak:2,first429At:$f,last429At:$l,deferred:true,deferredAt:$d}}}' \
  > "$OC/quota-429-streaks.json"
run_w
ck "a deferred leftover is promoted without fresh evidence" \
  "$(grep_out 'rollover_mode=deferred' && [ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"
ck "deferred promotion is visible in the decision log" \
  "$(grep_out 'action=rollover reason=deferred-promotion' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
jq -n --argjson old "$((NOW - 90000000))" '{sessions:{ses_A:{run:"old-run",first429At:1000,last429At:$old}}}' > "$OC/quota-429-evidence.json"
jq -n --argjson old "$((NOW - 90000000))" \
  '{sessions:{ses_A:{streak:2,first429At:1000,last429At:$old,deferred:true,deferredAt:2500}}}' \
  > "$OC/quota-429-streaks.json"
run_w
ck "a deferred leftover older than the TTL is not promoted" \
  "$([ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

# --- seed DOA: never chain a rollover ------------------------------------
seed() { jq -n --arg sid ses_A --argjson at "$1" --argjson att "${2:-0}" \
  '{sid:$sid, at:$at, attempts:$att}' > "$SEEDS/ses_A.json"; }
seed_bound() { jq -n --arg sid ses_A --argjson at "$1" --argjson att "${2:-0}" --argjson first "$3" \
  '{sid:$sid, at:$at, attempts:$att, first429At:$first}' > "$SEEDS/ses_A.json"; }

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 1 false; seed $((NOW - 60000)) 0
run_w
ck "F1: successor first-turn first 429 (streak=1) is suppressed once" \
  "$(grep_out 'synthetic 429 on rollover successor' && grep_out 'reason=seed-first-429 streak=1' && [ "$(reqs)" -eq 0 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false; seed $((NOW - 60000)) 0
run_w
ck "F1: second consecutive 429 (streak=2) is never suppressed by seed" \
  "$([ "$(reqs)" -eq 1 ] && grep_out 'rollover_triggered=1' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
seed $((NOW - 60000)) 0
jq -n --argjson f "$((NOW - 30000))" --argjson l "$((NOW - 20000))" --arg run "$RUNID" \
  '{sessions:{ses_A:{run:$run,first429At:$f,last429At:$f},
             ses_B:{run:$run,first429At:$l,last429At:$l,streak:1}}}' > "$OC/quota-429-evidence.json"
run_w
ck "F1: legacy evidence without streak is not suppressed by seed (requires known streak=1)" \
  "$([ "$(reqs)" -eq 1 ] && req_has ses_A '.sid == "ses_A"' && ! grep_out 'reason=seed-first-429' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 1 false
seed_bound $((NOW - 60000)) 0 $((NOW - 30000))
run_w
ck "F1: bound seed with matching first429At suppresses the first 429" \
  "$([ "$(reqs)" -eq 0 ] && grep_out 'reason=seed-first-429' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false
seed_bound $((NOW - 60000)) 0 $((NOW - 55000))
run_w
ck "F1: bound seed with a new sequence first429At does not suppress" \
  "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""; chat tg-chats-bot6.json ses_B ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 1 false; seed $((NOW - 60000)) 0
ev_keep ses_B $((NOW - 20000)) $((NOW - 20000)) 2 false
run_w
ck "F1: seed-skipped candidate does not block another actionable candidate" \
  "$([ "$(reqs)" -eq 1 ] && [ -f "$DIR/ses_B.json" ] && grep_out 'rollover_triggered=1' && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 true; seed $((NOW - 60000)) 0
run_w
ck "a real user 429 is never treated as a synthetic seed 429" \
  "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false; seed $((NOW - 60000)) 1
run_w
ck "a consumed seed (attempts>=1) no longer suppresses" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 30000)) $((NOW - 30000)) 2 false; seed $((NOW - 90000000)) 0
run_w
ck "a seed older than 24h no longer suppresses" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A $((NOW - 300000)) $((NOW - 300000)) 2 false; seed $((NOW - 60000)) 0
run_w
ck "a first 429 long after the seed is a new sequence" "$([ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

# --- tolerance -------------------------------------------------------------
mkroot; reg; chat tg-chats.json ses_A ""
printf '{bad json' > "$OC/quota-429-evidence.json"
run_w
ck "corrupt evidence is treated as empty, not fatal" \
  "$([ "$rc" -eq 0 ] && grep_out 'no session with 429 evidence' && echo 0 || echo 1)"
ck "corrupt evidence still persists a valid streaks file" \
  "$(jq -e '.sessions == {}' "$OC/quota-429-streaks.json" >/dev/null && echo 0 || echo 1)"

mkroot; reg; chat tg-chats.json ses_A ""
ev ses_A 1000 1000 2
printf 'not-json' > "$OC/quota-429-streaks.json"
run_w
ck "corrupt streaks do not block a valid switch" \
  "$([ "$rc" -eq 0 ] && [ "$(reqs)" -eq 1 ] && echo 0 || echo 1)"

# --- wiring: the writer can never fail the round --------------------------
ck "iterate.yml runs the writer with || true" \
  "$(grep -q 'write-rollover-requests.sh" "\$reason" 2>&1 || true' "$YML" && echo 0 || echo 1)"
ck "the hot-switch path also swallows writer failure" \
  "$(grep -q 'bash "$_RO_SH" "quota-hot-switch" 2>&1 || true' "$RUNSH" && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "write-rollover-requests: PASS"; else echo "write-rollover-requests: FAIL"; fi
exit "$fail"
