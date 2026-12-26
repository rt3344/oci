#!/usr/bin/env bash
# R4067: durable loop-controller decision table, CAS, ack/TTL/attempts,
# replay of the quiet quota restart accident, and fail-closed store errors.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LC="$HERE/loop_controller.py"
RO="$HERE/round_outcome.py"
TD="$(mktemp -d "${TMPDIR:-/tmp}/loop-controller.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
fail=0
ck() { if [ "$2" -eq 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
fld() { printf '%s\n' "$1" | sed -n "s/^$2=//p" | tail -1; }

[ -f "$LC" ] && ck "loop_controller.py exists" 0 || ck "loop_controller.py exists" 1

cat > "$TD/make_outcome.py" <<'PY'
import sys, json
sys.path.insert(0, sys.argv[1])
from round_outcome import canonicalize_outcome, make_route_lease_id, make_outcome_id, write_json_atomic
out, run, terminal, sid, provider, lane, now = sys.argv[2:9]
had = sys.argv[9] == "1" if len(sys.argv) > 9 else False
count = int(sys.argv[10]) if len(sys.argv) > 10 else 0
scope = "lane" if provider.startswith("opencode-x") else "canonical"
ended = f"2026-12-26T00:{int(now)//60%60:02d}:{int(now)%60:02d}Z"
lease = make_route_lease_id(scope, int(lane), provider, "relay:1.2.3.4:443", "1.2.3.4")
o = canonicalize_outcome({
    "schema_version": 1,
    "run_id": str(run),
    "terminal": terminal,
    "success": terminal == "healthy",
    "had_healthy_turn": had,
    "healthy_turn_count": count,
    "session_id": sid,
    "route_lease_id": lease,
    "scope": scope,
    "provider": provider,
    "lane": int(lane),
    "exit_ip": "1.2.3.4",
    "upstream": "relay:1.2.3.4:443",
    "error_streak": 3 if terminal == "quota_free_limit" else 0,
    "error_code": sys.argv[11] if len(sys.argv) > 11 else ("provider.free-limit" if terminal == "quota_free_limit" else ""),
    "ended_at": ended,
    "outcome_id": make_outcome_id(str(run), terminal, sid, lease, ended, ""),
})
write_json_atomic(out, o)
PY
mk() { # <file> <run> <terminal> <sid> <provider> <lane> <now> [had] [count]
  python3 "$TD/make_outcome.py" "$HERE" "$@"
}
write_roll() { # <file> <sid> <actionable bool> <waiting bool> <candidates> [reason]
  python3 - "$@" <<'PY'
import json,sys
f,sid,act,wait,cands=sys.argv[1:6]
reason=sys.argv[6] if len(sys.argv)>6 else ("actionable-rollover" if act=="true" else ("owner-not-actionable" if wait=="true" else "no-actionable-rollover"))
json.dump({"schema_version":1,"present":True,"chosen_sid":sid,"chosen_actionable":act=="true",
           "waiting":wait=="true","triggered":act=="true","candidates":int(cands),
           "actionable_count":1 if act=="true" else 0,"mode":"single","reason":reason,
           "updated_at":100}, open(f,"w"))
PY
}
SID="ses_d527abcdef0123456789"
PSID="ses_other0000000000000000"

# ── replay 51888052550 / 51889357824: owner-not-actionable quota -> pause ──
S1="$TD/state-accident.json"
mk "$TD/acc.json" 51888052550 quota_free_limit "$SID" opencode-x6 6 100 1 10
write_roll "$TD/acc-roll.json" "$SID" false true 1
out=$(python3 "$LC" decide --state-file "$S1" --outcome-file "$TD/acc.json" \
  --rollover-result-file "$TD/acc-roll.json" --now 100)
ck "accident: quota with healthy turns still pauses when owner-not-actionable" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" allow_relay)" = "false" ] \
       && [ "$(fld "$out" pause_loop)" = "true" ] && [ "$(fld "$out" reason)" = "owner-not-actionable" ] \
       && [ "$(fld "$out" no_progress_streak)" = "1" ] && echo 0 || echo 1)"
ck "accident: no idempotency/relay key created on pause" \
  "$( [ -z "$(fld "$out" relay_key)" ] && echo 0 || echo 1)"
ck "accident: pause reason names owner/route/next action and redacts session" \
  "$(grep -q 'owner-not-actionable' "$S1" && grep -q 'route_lease=' "$S1" && grep -q 'ses_d527…' "$S1" \
      && ! grep -q 'ses_d527abcdef' <(printf '%s' "$out") && echo 0 || echo 1)"

# ── actionable rollover -> durable intent -> next run prepare ack/materialize ──
S2="$TD/state-recover.json"; H2="$TD/home2"
mk "$TD/q2.json" 200 quota_free_limit "$SID" opencode-x6 6 200 1 10
write_roll "$TD/roll2.json" "$SID" true false 1
out=$(python3 "$LC" decide --state-file "$S2" --outcome-file "$TD/q2.json" \
  --rollover-result-file "$TD/roll2.json" --now 200)
RID=$(fld "$out" recovery_id); RKEY=$(fld "$out" relay_key)
ck "actionable quota -> recover with intent + idempotency key" \
  "$( [ "$(fld "$out" action)" = "recover" ] && [ "$(fld "$out" allow_relay)" = "true" ] \
       && [ -n "$RID" ] && [[ "$RKEY" == relay:* ]] && echo 0 || echo 1)"

# Persistence must be independent of HOME: delete the whole HOME before prepare.
rm -rf "$H2"
mkdir -p "$H2/.config/opencode/rollover-requests" "$H2/.config/opencode/exit-lane-requests"
printf '{"sid":"ses_stalewaiting0000000000"}\n' > "$H2/.config/opencode/rollover-requests/ses_stalewaiting0000000000.json"
printf '{"v":1,"mode":"rotate","lane":99}\n' > "$H2/.config/opencode/exit-lane-requests/lane-99.json"
out=$(python3 "$LC" prepare --state-file "$S2" --run-id 201 --home "$H2" --now 205)
ck "next run prepare acks and materializes from durable state" \
  "$( [ "$(fld "$out" prepared)" = "true" ] && [ "$(fld "$out" materialized)" = "true" ] \
       && [ "$(fld "$out" recovery_id)" = "$RID" ] && [ "$(fld "$out" recovery_state)" = "acknowledged" ] \
       && [ "$(fld "$out" recovery_ack_run_id)" = "201" ] && [ "$(fld "$out" recovery_attempts)" = "1" ] && echo 0 || echo 1)"
REQ="$H2/.config/opencode/rollover-requests/$SID.json"
LANE="$H2/.config/opencode/exit-lane-requests/lane-6.json"
ck "prepare recreates rollover + lane request in a fresh HOME" \
  "$( [ -s "$REQ" ] && [ -s "$LANE" ] && echo 0 || echo 1)"
ck "prepare removes stale unowned/legacy requests from restored HOME" \
  "$( [ ! -e "$H2/.config/opencode/rollover-requests/ses_stalewaiting0000000000.json" ] \
       && [ ! -e "$H2/.config/opencode/exit-lane-requests/lane-99.json" ] && echo 0 || echo 1)"
python3 - "$REQ" "$LANE" "$SID" "$RID" <<'PY'
import json,sys
req=json.load(open(sys.argv[1])); lane=json.load(open(sys.argv[2]))
assert req["sid"]==sys.argv[3] and req["controller_recovery_id"]==sys.argv[4]
assert req["route_lease_id"].startswith("lease_lane_l6_")
assert lane["mode"]=="rotate" and lane["lane"]==6 and lane["controller_recovery_id"]==sys.argv[4]
assert lane["from"]=="relay:1.2.3.4:443"
PY
ck "materialized request carries complete ids and recovery id" "$?"

# prepare is idempotent for the same run id (no extra attempt increment).
out=$(python3 "$LC" prepare --state-file "$S2" --run-id 201 --home "$H2" --now 206)
ck "same-run prepare is idempotent" \
  "$( [ "$(fld "$out" recovery_attempts)" = "1" ] && echo 0 || echo 1)"

# Duplicate outcome decision never dispatches a second relay.
out=$(python3 "$LC" decide --state-file "$S2" --outcome-file "$TD/q2.json" \
  --rollover-result-file "$TD/roll2.json" --now 207)
ck "duplicate outcome is suppressed without relay" \
  "$( [ "$(fld "$out" action)" = "duplicate_suppressed" ] && [ "$(fld "$out" allow_relay)" = "false" ] \
       && [ "$(fld "$out" duplicate_suppressed)" = "true" ] && echo 0 || echo 1)"
out=$(python3 "$LC" confirm-relay --state-file "$S2" --key "$RKEY" --status dispatched --successor-run-id 201 --now 208)
ck "relay confirmation persists idempotency state" \
  "$( [ "$(fld "$out" status)" = "dispatched" ] && [ "$(fld "$out" successor_run_id)" = "201" ] && echo 0 || echo 1)"
out=$(python3 "$LC" confirm-relay --state-file "$S2" --key "$RKEY" --status dispatched --successor-run-id 201 --now 209)
ck "duplicate dispatched confirmation is idempotent" \
  "$( [ "$(fld "$out" status)" = "dispatched" ] && [ "$(fld "$out" updated)" = "false" ] \
       && [ "$(fld "$out" reason)" = "already_dispatched" ] && echo 0 || echo 1)"
out=$(python3 "$LC" confirm-relay --state-file "$S2" --key "$RKEY" --status failed --now 210)
ck "late failed confirmation never downgrades a dispatched key" \
  "$( [ "$(fld "$out" status)" = "dispatched" ] && [ "$(fld "$out" updated)" = "false" ] \
       && [ "$(fld "$out" reason)" = "already_dispatched_no_downgrade" ] \
       && python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); e=st["dispatched_keys"][sys.argv[2]]; assert e["state"]=="dispatched" and e["successor_run_id"]=="201", e' "$S2" "$RKEY" \
       && echo 0 || echo 1)"
out=$(python3 "$LC" confirm-relay --state-file "$S2" --key "$RKEY" --status dispatched --successor-run-id 202 --now 211); rc=$?
ck "dispatched key rejects a conflicting successor run" \
  "$( [ "$rc" != "0" ] && [ "$(fld "$out" error)" = "relay_successor_conflict" ] \
       && python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); e=st["dispatched_keys"][sys.argv[2]]; assert e["state"]=="dispatched" and e["successor_run_id"]=="201", e' "$S2" "$RKEY" \
       && echo 0 || echo 1)"

# ── TTL expiry: unacked intent expires and pauses, never relays ────────────
S3="$TD/state-ttl.json"
out=$(CI_RECOVERY_TTL_SECONDS=10 python3 "$LC" decide --state-file "$S3" \
  --outcome-file "$TD/q2.json" --rollover-result-file "$TD/roll2.json" --now 300)
TRID=$(fld "$out" recovery_id)
mkdir -p "$TD/home3/.config/opencode/rollover-requests"
printf '{"sid":"%s","controller_recovery_id":"%s"}\n' "$SID" "$TRID" > "$TD/home3/.config/opencode/rollover-requests/$SID.json"
out=$(CI_RECOVERY_TTL_SECONDS=10 python3 "$LC" prepare --state-file "$S3" --run-id 301 --home "$TD/home3" --now 311)
ck "expired recovery intent pauses, removes stale materialized requests, and never relays" \
  "$( [ "$(fld "$out" prepared)" = "false" ] && [ "$(fld "$out" expired)" = "true" ] \
       && [ "$(fld "$out" loop)" = "paused" ] && [ ! -e "$TD/home3/.config/opencode/rollover-requests/$SID.json" ] && echo 0 || echo 1)"

# ── ack/attempts exhaustion (bounded across recovery runs) ─────────────────
S4="$TD/state-att.json"
mk "$TD/a1.json" 401 quota_free_limit "$SID" opencode-x6 6 400
mk "$TD/a2.json" 402 quota_free_limit "$SID" opencode-x6 6 410
mk "$TD/a3.json" 403 quota_free_limit "$SID" opencode-x6 6 420
CI_NO_PROGRESS_MAX=10 CI_RECOVERY_MAX_ATTEMPTS=2 python3 "$LC" decide --state-file "$S4" \
  --outcome-file "$TD/a1.json" --rollover-result-file "$TD/roll2.json" --now 400 >/dev/null
CI_NO_PROGRESS_MAX=10 CI_RECOVERY_MAX_ATTEMPTS=2 python3 "$LC" prepare --state-file "$S4" \
  --run-id 401 --home "$TD/home4" --now 401 >/dev/null
out1=$(CI_NO_PROGRESS_MAX=10 CI_RECOVERY_MAX_ATTEMPTS=2 python3 "$LC" decide --state-file "$S4" \
  --outcome-file "$TD/a1.json" --rollover-result-file "$TD/roll2.json" --now 400)
RID1=$(fld "$out1" recovery_id)
out=$(CI_NO_PROGRESS_MAX=10 CI_RECOVERY_MAX_ATTEMPTS=2 python3 "$LC" decide --state-file "$S4" \
  --outcome-file "$TD/a2.json" --rollover-result-file "$TD/roll2.json" --now 410)
ck "second actionable quota reuses intent and stays bounded" \
  "$( [ "$(fld "$out" action)" = "recover" ] && [ -n "$RID1" ] && [ "$(fld "$out" recovery_id)" = "$RID1" ] && echo 0 || echo 1)"
CI_NO_PROGRESS_MAX=10 CI_RECOVERY_MAX_ATTEMPTS=2 python3 "$LC" prepare --state-file "$S4" \
  --run-id 402 --home "$TD/home4" --now 411 >/dev/null
out=$(CI_NO_PROGRESS_MAX=10 CI_RECOVERY_MAX_ATTEMPTS=2 python3 "$LC" decide --state-file "$S4" \
  --outcome-file "$TD/a3.json" --rollover-result-file "$TD/roll2.json" --now 420)
ck "attempt limit pauses quota recovery with no relay" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "recovery_attempts_exhausted" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && [ "$(fld "$out" pause_loop)" = "true" ] && echo 0 || echo 1)"

# ── no actionable / canonical route rotation / lane priority / invalid ─────
S5="$TD/state-none.json"
mk "$TD/c1.json" 501 quota_free_limit "$SID" opencode-x6 6 500
out=$(python3 "$LC" decide --state-file "$S5" --outcome-file "$TD/c1.json" --now 500)
ck "alias lane quota without a pending lane request pauses, zero relay" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "no-actionable-recovery" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && [ "$(fld "$out" pause_loop)" = "true" ] \
       && [ -z "$(fld "$out" relay_key)" ] && echo 0 || echo 1)"

# Canonical quota is an explicit canonical-route rotation (next run selects a
# fresh route after the previous exit was isolated/blacklisted).
SC="$TD/state-canon.json"
mk "$TD/canon.json" 511 quota_free_limit "$PSID" opencode 0 510
out=$(python3 "$LC" decide --state-file "$SC" --outcome-file "$TD/canon.json" --now 510)
ck "canonical quota creates explicit rotate_canonical recovery intent" \
  "$( [ "$(fld "$out" action)" = "recover" ] && [ "$(fld "$out" recovery_kind)" = "rotate_canonical" ] \
       && [ "$(fld "$out" allow_relay)" = "true" ] && [[ "$(fld "$out" relay_key)" == relay:* ]] && echo 0 || echo 1)"
out=$(python3 "$LC" prepare --state-file "$SC" --run-id 512 --home "$TD/home-canon" --now 511 --egress-dir "$TD/egress-canon")
ck "rotate_canonical ack materializes only the durable mirror (no in-run hot-switch request)" \
  "$( [ "$(fld "$out" recovery_state)" = "acknowledged" ] && [ "$(fld "$out" materialized)" = "true" ] \
       && [ -s "$TD/home-canon/.config/opencode/loop-recovery/$(fld "$out" recovery_id).json" ] \
       && [ ! -e "$TD/egress-canon/hot-switch.request" ] && echo 0 || echo 1)"

# Alias lane with a pending lane rotation request: route rotation wins over
# an owner-not-actionable rollover (lane recovery does not need the owner).
SL="$TD/state-lane.json"; LDIR="$TD/lane-req"; mkdir -p "$LDIR"
printf '{"v":1,"mode":"rotate","lane":6,"provider":"opencode-x6","from":"relay:1.2.3.4:443","sid":"%s"}\n' "$SID" > "$LDIR/lane-6.json"
mk "$TD/lane.json" 521 quota_free_limit "$SID" opencode-x6 6 520
out=$(python3 "$LC" decide --state-file "$SL" --outcome-file "$TD/lane.json" \
  --rollover-result-file "$TD/rwait.json" --lane-request-dir "$LDIR" --now 520)
ck "pending lane rotate request is actionable even when owner-not-actionable" \
  "$( [ "$(fld "$out" action)" = "recover" ] && [ "$(fld "$out" recovery_kind)" = "rotate_lane" ] \
       && [ "$(fld "$out" allow_relay)" = "true" ] && echo 0 || echo 1)"
out=$(python3 "$LC" prepare --state-file "$SL" --run-id 522 --home "$TD/home-lane" --now 521)
ck "lane rotation ack materializes lane request for the next run" \
  "$( [ "$(fld "$out" prepared)" = "true" ] && [ -s "$TD/home-lane/.config/opencode/exit-lane-requests/lane-6.json" ] && echo 0 || echo 1)"

# Budget timeout is an intentional round boundary: relays without touching
# recovery attempts or no_progress counters, preserving an active intent.
SB="$TD/state-budget.json"
python3 "$LC" decide --state-file "$SB" --outcome-file "$TD/q2.json" --rollover-result-file "$TD/roll2.json" --now 530 >/dev/null
mk "$TD/bt.json" 531 internal_error "$SID" opencode-x6 6 535 0 0 budget_timeout
out=$(python3 "$LC" decide --state-file "$SB" --outcome-file "$TD/bt.json" --now 535)
ck "budget_timeout relays as round boundary preserving recovery/no-progress" \
  "$( [ "$(fld "$out" action)" = "relay" ] && [ "$(fld "$out" reason)" = "budget_timeout_round_boundary" ] \
       && [ "$(fld "$out" recovery_attempts)" = "0" ] && [ "$(fld "$out" no_progress_streak)" = "1" ] \
       && [ "$(fld "$out" recovery_state)" = "pending" ] && echo 0 || echo 1)"

# no_progress_limit bounds repeated quota endings even with huge budget credit.
SN="$TD/state-noprog.json"
mk "$TD/n1.json" 541 quota_free_limit "$SID" opencode-x6 6 540
mk "$TD/n2.json" 542 quota_free_limit "$SID" opencode-x6 6 550
mk "$TD/n3.json" 543 quota_free_limit "$SID" opencode-x6 6 560
CI_NO_PROGRESS_MAX=3 CI_RECOVERY_MAX_ATTEMPTS=9 python3 "$LC" decide --state-file "$SN" --outcome-file "$TD/n1.json" --rollover-result-file "$TD/roll2.json" --now 540 >/dev/null
CI_NO_PROGRESS_MAX=3 CI_RECOVERY_MAX_ATTEMPTS=9 python3 "$LC" prepare --state-file "$SN" --run-id 541 --home "$TD/home-np" --now 541 >/dev/null
CI_NO_PROGRESS_MAX=3 CI_RECOVERY_MAX_ATTEMPTS=9 python3 "$LC" decide --state-file "$SN" --outcome-file "$TD/n2.json" --rollover-result-file "$TD/roll2.json" --now 550 >/dev/null
CI_NO_PROGRESS_MAX=3 CI_RECOVERY_MAX_ATTEMPTS=9 python3 "$LC" prepare --state-file "$SN" --run-id 542 --home "$TD/home-np" --now 551 >/dev/null
out=$(CI_NO_PROGRESS_MAX=3 CI_RECOVERY_MAX_ATTEMPTS=9 python3 "$LC" decide --state-file "$SN" --outcome-file "$TD/n3.json" --rollover-result-file "$TD/roll2.json" --now 560)
ck "no_progress_streak limit pauses repeated quota rounds regardless of balance" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "no_progress_limit" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && [ "$(fld "$out" no_progress_streak)" = "3" ] && echo 0 || echo 1)"
out=$(printf '{"schema_version":1,"run_id":"1","terminal":"bogus"}' > "$TD/bad.json"; \
  python3 "$LC" decide --state-file "$TD/state-bad.json" --outcome-file "$TD/bad.json" --now 501)
ck "invalid outcome fails closed to pause" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "invalid_round_outcome" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && echo 0 || echo 1)"

# ── paused is authoritative until explicit resume ──────────────────────
S9="$TD/state-paused-guard.json"
mk "$TD/pg1.json" 611 quota_free_limit "$SID" opencode-x6 6 610
out=$(python3 "$LC" decide --state-file "$S9" --outcome-file "$TD/pg1.json" --now 610)
ck "paused guard setup: alias quota without action pauses" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" pause_loop)" = "true" ] && echo 0 || echo 1)"
mk "$TD/pg2.json" 612 healthy "$SID" opencode 0 620 1 10
out=$(python3 "$LC" decide --state-file "$S9" --outcome-file "$TD/pg2.json" --now 620)
ck "a later healthy outcome cannot revive a paused controller without resume" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "loop_paused" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && [ -z "$(fld "$out" relay_key)" ] \
       && grep -q '"loop": "paused"' "$S9" && echo 0 || echo 1)"
out=$(python3 "$LC" resume --state-file "$S9" --run-id 621 --now 621)
out=$(python3 "$LC" decide --state-file "$S9" --outcome-file "$TD/pg2.json" --now 622)
ck "explicit resume re-enables healthy relay" \
  "$( [ "$(fld "$out" action)" = "relay" ] && [ "$(fld "$out" allow_relay)" = "true" ] && echo 0 || echo 1)"

# ── healthy clears recovery/no-progress; manual resume clears paused loop ──
S6="$TD/state-healthy.json"
mk "$TD/h1.json" 601 quota_free_limit "$SID" opencode-x6 6 600
write_roll "$TD/rwait.json" "$SID" false true 1
python3 "$LC" decide --state-file "$S6" --outcome-file "$TD/h1.json" --rollover-result-file "$TD/rwait.json" --now 600 >/dev/null
out=$(python3 "$LC" status --state-file "$S6" --now 601)
ck "paused state is not dispatch-eligible" \
  "$( [ "$(fld "$out" dispatch_allowed)" = "false" ] && [[ "$(fld "$out" reason)" == paused:* ]] && echo 0 || echo 1)"
out=$(python3 "$LC" resume --state-file "$S6" --run-id 602 --home "$TD/home6" --now 602)
ck "manual resume clears paused state" \
  "$( [ "$(fld "$out" resumed)" = "true" ] && echo 0 || echo 1)"
mk "$TD/h2.json" 602 healthy "$SID" opencode-x6 6 603 1 10
out=$(python3 "$LC" decide --state-file "$S6" --outcome-file "$TD/h2.json" --now 603)
HKEY=$(fld "$out" relay_key)
HOUT=$(jq -r .outcome_id "$TD/h2.json")
ck "healthy outcome relays with a (run, outcome, recovery) idempotency key" \
  "$( [ "$(fld "$out" action)" = "relay" ] && [ "$(fld "$out" allow_relay)" = "true" ] \
       && [ "$(fld "$out" no_progress_streak)" = "0" ] && [ "$(fld "$out" recovery_attempts)" = "0" ] \
       && [[ "$HKEY" == relay:* ]] \
       && python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); e=st["dispatched_keys"][sys.argv[2]]; assert e["state"]=="claimed" and e["run_id"]=="602" and e["outcome_id"]==sys.argv[3] and e["recovery_id"]=="", e' "$S6" "$HKEY" "$HOUT" \
       && echo 0 || echo 1)"
out=$(python3 "$LC" confirm-relay --state-file "$S6" --key "$HKEY" --status dispatched --successor-run-id 604 --now 604)
ck "healthy relay key can be confirmed dispatched" \
  "$( [ "$(fld "$out" status)" = "dispatched" ] && [ "$(fld "$out" successor_run_id)" = "604" ] && echo 0 || echo 1)"

# Idempotence survives decision-log trimming: seen_outcomes still blocks a
# second authorization for the same outcome.
python3 -c 'import json,sys; p=sys.argv[1]; st=json.load(open(p)); st["decisions"]=[]; json.dump(st,open(p,"w"))' "$S6"
out=$(python3 "$LC" decide --state-file "$S6" --outcome-file "$TD/h2.json" --now 605)
ck "trimmed decision log still suppresses duplicate outcome (no relay key)" \
  "$( [ "$(fld "$out" action)" = "duplicate_suppressed" ] && [ "$(fld "$out" reason)" = "outcome_already_seen" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && [ -z "$(fld "$out" relay_key)" ] && echo 0 || echo 1)"

# ── non-quota decision table ────────────────────────────────────────────────
S7="$TD/state-errors.json"
mk "$TD/e1.json" 701 auth_error "$SID" opencode-x6 6 700
out=$(python3 "$LC" decide --state-file "$S7" --outcome-file "$TD/e1.json" --now 700)
ck "auth_error pauses for operator" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "auth_error_requires_operator" ] && echo 0 || echo 1)"
mk "$TD/e2.json" 702 aborted "$SID" opencode-x6 6 710
out=$(python3 "$LC" decide --state-file "$TD/state-abort.json" --outcome-file "$TD/e2.json" --now 710)
ck "aborted without successor pauses" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "aborted_by_operator" ] && echo 0 || echo 1)"
out=$(python3 "$LC" decide --state-file "$TD/state-abort2.json" --outcome-file "$TD/e2.json" --now 710 --cancelled-successor 999)
ck "aborted with validated successor hands off without pausing" \
  "$( [ "$(fld "$out" action)" = "handoff" ] && [ "$(fld "$out" pause_loop)" = "false" ] && echo 0 || echo 1)"
mk "$TD/e3.json" 703 rate_limit "$SID" opencode-x6 6 720
out=$(CI_RETRY_BACKOFF_BASE_SECONDS=5 python3 "$LC" decide --state-file "$TD/state-rate.json" --outcome-file "$TD/e3.json" --now 720)
RKEY2=$(fld "$out" relay_key); ROUT=$(jq -r .outcome_id "$TD/e3.json")
ck "rate_limit gets bounded retry with backoff and tuple key" \
  "$( [ "$(fld "$out" action)" = "retry" ] && [ "$(fld "$out" allow_relay)" = "true" ] \
       && [ "$(fld "$out" retry_delay)" = "5" ] && [[ "$RKEY2" == relay:* ]] \
       && python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); e=st["dispatched_keys"][sys.argv[2]]; assert e["run_id"]=="703" and e["outcome_id"]==sys.argv[3] and e["recovery_id"]=="", e' "$TD/state-rate.json" "$RKEY2" "$ROUT" \
       && echo 0 || echo 1)"

# Bounded retry: three consecutive non-quota errors pause on the third
# (attempts == limit), matching the loop's three-failure safety valve.
SR="$TD/state-retry-limit.json"
for n in 1 2 3; do mk "$TD/rl$n.json" 7$n$n rate_limit "$SID" opencode-x6 6 70$n; done
CI_RETRY_BACKOFF_BASE_SECONDS=5 python3 "$LC" decide --state-file "$SR" --outcome-file "$TD/rl1.json" --now 701 >/dev/null
CI_RETRY_BACKOFF_BASE_SECONDS=5 python3 "$LC" decide --state-file "$SR" --outcome-file "$TD/rl2.json" --now 702 >/dev/null
out=$(CI_RETRY_BACKOFF_BASE_SECONDS=5 python3 "$LC" decide --state-file "$SR" --outcome-file "$TD/rl3.json" --now 703)
ck "third bounded error retry pauses at the attempt limit" \
  "$( [ "$(fld "$out" action)" = "pause" ] && [ "$(fld "$out" reason)" = "rate_limit_attempts_exhausted" ] \
       && [ "$(fld "$out" allow_relay)" = "false" ] && [ "$(fld "$out" pause_loop)" = "true" ] && echo 0 || echo 1)"

# infra_error preserves active quota recovery and no_progress counters.
S8="$TD/state-infra.json"
python3 "$LC" decide --state-file "$S8" --outcome-file "$TD/q2.json" --rollover-result-file "$TD/roll2.json" --now 800 >/dev/null
python3 "$LC" prepare --state-file "$S8" --run-id 801 --home "$TD/home8" --now 801 >/dev/null
mk "$TD/i1.json" 801 infra_error "$SID" opencode-x6 6 802
out=$(python3 "$LC" decide --state-file "$S8" --outcome-file "$TD/i1.json" --now 802)
IRID=$(fld "$out" recovery_id); IKEY=$(fld "$out" relay_key); IOUT=$(jq -r .outcome_id "$TD/i1.json")
ck "infra_error bounded retry preserves recovery + no_progress" \
  "$( [ "$(fld "$out" action)" = "retry_infra" ] && [ -n "$IRID" ] && [ "$(fld "$out" no_progress_streak)" = "1" ] \
       && python3 -c 'import json,sys; st=json.load(open(sys.argv[1])); e=st["dispatched_keys"][sys.argv[2]]; assert e["run_id"]=="801" and e["outcome_id"]==sys.argv[3] and e["recovery_id"]==sys.argv[4], e' "$S8" "$IKEY" "$IOUT" "$IRID" \
       && echo 0 || echo 1)"
# A healthy turn with sticky healthy count must not clear an active quota intent
# until the terminal is actually healthy (previous quota did not clear it).
out=$(python3 "$LC" status --state-file "$S8" --now 803)
ck "infra_error left the active recovery intent alive" \
  "$( [ "$(fld "$out" recovery_state)" = "acknowledged" ] && echo 0 || echo 1)"

# ── CAS conflict + GitHub API 403 fail-closed + watchdog state reading ─────
python3 - "$HERE" "$TD" <<'PY'
import sys, os, json
sys.path.insert(0, sys.argv[1])
import loop_controller as lc
d=sys.argv[2]
st=lc.FileStateStore(d+"/cas.json")
tok=st.save(None, lc.empty_state(1))
st2=lc.FileStateStore(d+"/cas.json")
try:
    st2.save(None, lc.empty_state(2))
    raise SystemExit("expected conflict")
except lc.StateConflict:
    pass
s, t = st2.load()
assert s is not None and t == tok
s["updated_at"] = 2
newtok=st2.save(t, s)
assert newtok and newtok != t
print("OK")
PY
ck "file CAS rejects stale writes and accepts expected token" "$?"

# Fake GitHub API returns 403: controller must fail closed, alert, no relay.
python3 - "$HERE" "$TD" <<'PY'
import sys, threading, http.server, socketserver, subprocess, os
sys.path.insert(0, sys.argv[1]); d=sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(403); self.send_header("Content-Type","application/json"); self.end_headers()
        self.wfile.write(b'{"message":"API rate limit exceeded"}')
    def do_PUT(self):
        self.send_response(403); self.end_headers(); self.wfile.write(b'{"message":"API rate limit exceeded"}')
    def log_message(self, *a): pass
srv=socketserver.TCPServer(("127.0.0.1",0), H)
port=srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
env=dict(os.environ, GH_TOKEN="dummy", GITHUB_REPOSITORY="a/b")
p=subprocess.run(["python3", sys.argv[1]+"/loop_controller.py","status",
                  "--state-repo","a/b","--api-base",f"http://127.0.0.1:{port}",
                  "--now","1000","--watchdog"], cwd=sys.argv[1], env=env,
                 text=True, capture_output=True)
srv.shutdown()
assert p.returncode != 0, p.stdout
out=p.stdout
assert "state_unavailable=true" in out and "error=api_403" in out, out
assert "dispatch_allowed=false" in out and "alert=true" in out, out
assert "retry_after=1300" in out, out
# decide also fails closed without writing/relaying.
p2=subprocess.run(["python3", sys.argv[1]+"/loop_controller.py","decide",
                   "--state-repo","a/b","--api-base",f"http://127.0.0.1:{port}",
                   "--outcome-file",d+"/q2.json","--now","1000"], cwd=sys.argv[1], env=env,
                  text=True, capture_output=True)
assert p2.returncode != 0 and "allow_relay=false" in p2.stdout and "state_unavailable=true" in p2.stdout, p2.stdout
assert "pause_loop=true" in p2.stdout and "alert=true" in p2.stdout, p2.stdout
print("OK")
PY
ck "GitHub API 403 fails closed with alert/retry metadata (status + decide)" "$?"

# Watchdog status: recovery pending is dispatchable; expired repair pauses.
out=$(python3 "$LC" status --state-file "$S3" --now 900 --watchdog --repair-expired)
ck "watchdog repair marks expired intent paused and blocks dispatch" \
  "$( [ "$(fld "$out" state)" = "paused" ] && [ "$(fld "$out" dispatch_allowed)" = "false" ] \
       && [ "$(fld "$out" expired)" = "false" ] && echo 0 || echo 1)"

# ── workflow wiring: bounded/idempotent dispatch checks ───────────────────
WF="$HERE/../workflows/iterate.yml"
WD="$HERE/../workflows/watchdog.yml"
wfrelay=$(sed -n '/- name: Relay next run/,/- name: Notify loop stop/p' "$WF" 2>/dev/null || true)
ck "relay dispatch failure verifies a live successor before retrying" \
  "$( printf '%s' "$wfrelay" | grep -qF 'gh run list --repo "$repo" --workflow iterate.yml' \
      && printf '%s' "$wfrelay" | grep -qF 'already queued after failed dispatch output; treating dispatch as succeeded' \
      && printf '%s' "$wfrelay" | grep -qF 'relay_successor_id' \
      && printf '%s' "$wfrelay" | grep -qF 'databaseId' \
      && printf '%s' "$wfrelay" | grep -qF 'relay_uncertain' \
      && echo 0 || echo 1)"
ck "clean-recovery dispatch failure checks successor / fails closed" \
  "$( grep -qF 'clean recovery dispatch failed and run list unavailable' "$WF" \
      && grep -qF 'recovery_dispatch_uncertain' "$WF" \
      && grep -qF 'already queued after failed dispatch output; treating dispatch as succeeded' "$WF" && echo 0 || echo 1)"
if [ -f "$WD" ]; then
  ck "watchdog dispatch verifies successor and fails closed on unverifiable list" \
    "$( grep -qF 'successor already queued after failed dispatch output' "$WD" \
        && grep -qF 'dispatch failed and run list unavailable' "$WD" && echo 0 || echo 1)"
fi

# R4067 回归：prepare 步骤必须解析控制器 stdout 的 key=value，而不是把
# --out 的 JSON 当 key=value 用 sed 解析（曾导致每轮在 prepare 恒 fail-closed）。
prep=$(sed -n '/- name: Prepare loop controller recovery/,/- name: Select egress proxy/p' "$WF")
ck "prepare step reads stdout key=value, not JSON --out" \
  "$( printf '%s' "$prep" | grep -qF '> "$out" 2>&1' \
      && printf '%s' "$prep" | grep -qF 'cat "$out"' \
      && ! printf '%s' "$prep" | grep -qF -- '--out "$out"' \
      && printf '%s' "$prep" | grep -qF 'pf() { sed -n "s/^$1=//p" "$out"' \
      && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then echo "loop-controller: FAIL"; exit 1; fi
echo "loop-controller: PASS"
