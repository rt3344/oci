#!/usr/bin/env bash
# R3590: dynamic regression for `handle_quota` — the gate that decides whether a
# 429 line may end the round, blacklist an exit, and ask the Bot to fork.
#
# Every branch here is a previous incident:
#   * non-structured plugin lines that merely mention the error name must never
#     count (R2566: three fresh relays looked exhausted in R2565);
#   * a line from an upstream other than the selected one, or one whose embedded
#     timestamp predates selection, is stale evidence (R2607/R2650);
#   * a 429 from a stopped/halted Bot's synthetic or restored turn is ignored,
#     but a real user turn (user_initiated) or an active continuation is not
#     (R2785/R2795/R2886), with the rollover-seed successor as the one exception
#     (R2800);
#   * the blacklist reason and ttl differ by preflight mode and by whether a
#     healthy turn had already happened (R2619/R2620/R2622).
#
# The real function is eval'd with stubs for its side effects; no watcher, no
# network, no real blacklist file.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WATCH="$HERE/egress-watch.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/handle-quota.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

hq=$(sed -n '/^handle_quota()/,/^}/p' "$WATCH")
le=$(sed -n '/^line_epoch()/,/^}/p' "$WATCH")
ck "egress-watch defines handle_quota" "$([ -n "$hq" ] && echo 0 || echo 1)"
ck "egress-watch defines line_epoch" "$([ -n "$le" ] && echo 0 || echo 1)"
if [ -z "$hq" ] || [ -z "$le" ]; then
  echo "handle-quota: FAIL (functions missing)"
  exit 1
fi

SEL_ISO='2026-12-09T06:00:00Z'
SEL_EPOCH=$(date -u -d "$SEL_ISO" +%s)
AFTER_ISO='2026-12-09T06:00:30Z'
BEFORE_ISO='2026-12-09T05:59:00Z'

LOG="$TD/log"
log() { printf '%s\n' "$*" >> "$LOG"; }
egress_now() { printf '%s' "${NOW:-$SEL_EPOCH}"; }
BL=""
BL_RC=0
blacklist_selected() { BL="$1|${2:-}"; return "$BL_RC"; }
REC=""
record_quota() { REC="$1|${2:-}|${3:-}"; }
CUR_IP=""
current_egress_ip() { printf '%s' "$CUR_IP"; }
STOPPED_SIDS=""
sid_owner_stopped() { case " $STOPPED_SIDS " in *" $1 "*) return 0 ;; esac; return 1; }
SEED_CALL=""
SEED_RC=1
sid_owner_seed_pending() { SEED_CALL="$1|${2:-}"; return "$SEED_RC"; }
eval "$le"
eval "$hq"

# R3955: stub the rollover writer that handle_quota invokes for extra-exit
# 429s. It records args/env and writes both streams so the test can verify the
# caller's exact invocation and WATCH_LOG redirection without running the real
# writer.
STUB_DIR="$TD/scripts"
EVID="$TD/quota-429-evidence.json"
QUOTA_429_EVIDENCE_PATH="$EVID"
export QUOTA_429_EVIDENCE_PATH
STUB_CALLS="$TD/stub.calls"
STUB_RC_FILE="$TD/stub.rc"
WATCH_LOG="$TD/watch.log"
mkdir -p "$STUB_DIR"
cat > "$STUB_DIR/write-rollover-requests.sh" <<EOF
#!/usr/bin/env bash
{
  printf 'reason=%s\n' "\${1:-}"
  printf 'only=%s\n' "\${ROLLOVER_ONLY_SID-<unset>}"
  printf 'counter=%s\n' "\${ROLLOVER_429_COUNTER-<unset>}"
} >> "$STUB_CALLS"
printf '%s\n' 'stub-stdout'
printf '%s\n' 'stub-stderr' >&2
rc=0
[ -s "$STUB_RC_FILE" ] && rc=\$(cat "$STUB_RC_FILE")
exit "\$rc"
EOF
chmod +x "$STUB_DIR/write-rollover-requests.sh"

reset_state() {
  : > "$LOG"
  : > "$WATCH_LOG"
  : > "$STUB_CALLS"
  rm -f "$STUB_RC_FILE" "$EVID"
  unset GITHUB_RUN_ID
  SCRIPT_DIR="$STUB_DIR"
  NOW=$SEL_EPOCH
  selected_at=$SEL_EPOCH
  CUR_UP="direct"
  Q_UP="direct"
  selected_egress="203.0.113.7"
  selected_preflight="200"
  healthy_turn_seen=0
  TG_TZ="UTC"
  BL=""
  BL_RC=0
  REC=""
  CUR_IP=""
  STOPPED_SIDS=""
  SEED_CALL=""
  SEED_RC=1
}
# A structurally valid quota line; callers override extra=... to break one gate.
qline() {
  local msg_at="${1:-$AFTER_ISO}" extra="${2:-}"
  printf 'src=auto-continue this_run=true msg_at=%s error=provider.free-limit upstream=%s session=ses_AbCdEf %s' \
    "$msg_at" "${Q_UP:-direct}" "$extra"
}
run() { handle_quota "$(qline "${1:-$AFTER_ISO}" "${2:-}")"; }
extra_line() {
  local sid="$1" prov="${2:-opencode-x9}" msg="${3:-$AFTER_ISO}"
  printf 'src=auto-continue this_run=true msg_at=%s error=provider.free-limit upstream=direct provider_id=%s, session=%s, retry_after_s=60, name=provider.free-limit' \
    "$msg" "$prov" "$sid"
}

ignored() { [ -z "$BL" ] && [ -z "$REC" ]; }
stub_count() { awk '/^reason=/{n++} END{print n+0}' "$STUB_CALLS" 2>/dev/null; }
took_action() { [ -n "$BL" ] && [ -n "$REC" ]; }

# ------------------------------------------------------------ source filters
reset_state
run "$AFTER_ISO" ""; ck "control: a valid structured line acts" "$(took_action; echo $?)"

reset_state
handle_quota "error=provider.free-limit this_run=true msg_at=$AFTER_ISO upstream=direct"
ck "a line without src=auto-continue is ignored" "$(ignored; echo $?)"
ck "the ignore names the missing source marker" \
  "$(grep -q 'quota-like line without src=auto-continue' "$LOG" && echo 0 || echo 1)"

reset_state
handle_quota "src=auto-continue this_run=false msg_at=$AFTER_ISO upstream=direct"
ck "a line with this_run!=true is ignored" "$(ignored; echo $?)"
ck "the ignore names the stale/unattributed reason" \
  "$(grep -q 'stale/unattributed quota line (this_run!=true)' "$LOG" && echo 0 || echo 1)"

reset_state
run "$AFTER_ISO" "provider_id=opencode-x1"; ck "R3770: an alias-lane 429 is ignored (canonical egress untouched)" "$(ignored; echo $?)"
ck "R3770: the alias-lane ignore names the provider" \
  "$(grep -q 'extra exit provider=opencode-x1' "$LOG" && echo 0 || echo 1)"

reset_state
run "$AFTER_ISO" "provider_id=opencode"; ck "R3770: canonical provider_id still acts" "$(took_action; echo $?)"

# R3872: plugin quota lines are comma-separated, so the provider field really
# ends with a comma. The earlier `[^ )]+` captured it and the alias guard never
# matched a live lane 429 (2026-12-14 17:34, lane 12 blacklisted canonical).
reset_state
run "$AFTER_ISO" "provider_id=opencode-x12,"; ck "R3872: trailing comma still identifies the alias lane" "$(ignored; echo $?)"
ck "R3872: the comma-shaped alias ignore names the provider" \
  "$(grep -q 'extra exit provider=opencode-x12' "$LOG" && echo 0 || echo 1)"

reset_state
run "$AFTER_ISO" "provider_id=opencode-x12, text=Free usage limit reached."; ck "R3872: comma plus following field still identifies the alias lane" "$(ignored; echo $?)"

reset_state
run "$AFTER_ISO" "provider_id=opencode,"; ck "R3872: comma-shaped canonical provider_id still acts" "$(took_action; echo $?)"

reset_state
run "$AFTER_ISO" "provider_id=opencode-x"; ck "R3770: a non-alias provider-like value is not ignored" "$(took_action; echo $?)"

reset_state
run "$AFTER_ISO" "provider_id=?"; ck "R3770: unknown provider is treated as canonical" "$(took_action; echo $?)"

# ------------------------------------------------- R3955 extra-exit rollover
reset_state
rc=0; handle_quota "$(extra_line ses_ExtraA)" || rc=$?
ck "R3955 control: extra-exit 429 is still ignored for canonical stop/blacklist" \
  "$([ "$rc" -eq 0 ] && [ -z "$BL" ] && [ -z "$REC" ] && echo 0 || echo 1)"
ck "R3955: extra-exit 429 calls writer once with sid filter and zero counter" \
  "$([ "$(stub_count)" -eq 1 ] && grep -qx 'reason=429-extra-exit' "$STUB_CALLS" \
     && grep -qx 'only=ses_ExtraA' "$STUB_CALLS" && grep -qx 'counter=0' "$STUB_CALLS" && echo 0 || echo 1)"
ck "R3955: writer stdout/stderr are redirected to WATCH_LOG" \
  "$(grep -qx 'stub-stdout' "$WATCH_LOG" && grep -qx 'stub-stderr' "$WATCH_LOG" && echo 0 || echo 1)"

reset_state
rc=0
handle_quota "$(extra_line ses_ExtraA)" || rc=$?
handle_quota "$(extra_line ses_ExtraA)" || rc=$?
ck "R3955: consecutive extra-exit 429 lines each feed the writer" \
  "$([ "$rc" -eq 0 ] && [ -z "$BL" ] && [ -z "$REC" ] && [ "$(stub_count)" -eq 2 ] && echo 0 || echo 1)"

reset_state
handle_quota "src=auto-continue this_run=true msg_at=$AFTER_ISO provider_id=opencode-x12, session=ses_Space_9-z retry_after_s=60"
ck "R3955: session id is parsed from comma/space delimited log fields" \
  "$(grep -qx 'only=ses_Space_9-z' "$STUB_CALLS" && grep -qx 'reason=429-extra-exit' "$STUB_CALLS" && echo 0 || echo 1)"

reset_state
rc=0; handle_quota "$(extra_line 'ses_A/../evil')" || rc=$?
ck "R3955: malformed session id never calls the writer" \
  "$([ "$rc" -eq 0 ] && [ -z "$BL" ] && [ -z "$REC" ] && [ "$(stub_count)" -eq 0 ] && echo 0 || echo 1)"
ck "R3955: malformed session id still logs the extra-exit ignore" \
  "$(grep -q 'quota 429 on extra exit provider=opencode-x9; not canonical egress evidence; ignoring for stop/blacklist' "$LOG" && echo 0 || echo 1)"

reset_state
handle_quota "src=auto-continue this_run=true msg_at=$AFTER_ISO provider_id=opencode-x9, retry_after_s=60"
ck "R3955: missing session field never calls the writer" \
  "$([ -z "$BL" ] && [ -z "$REC" ] && [ "$(stub_count)" -eq 0 ] && echo 0 || echo 1)"

reset_state
handle_quota "$(extra_line not_a_session)"
ck "R3955: non-session owner value never calls the writer" \
  "$([ -z "$BL" ] && [ -z "$REC" ] && [ "$(stub_count)" -eq 0 ] && echo 0 || echo 1)"

reset_state
SCRIPT_DIR="$TD/missing-scripts"
rc=0; handle_quota "$(extra_line ses_Missing)" || rc=$?
ck "R3955: a missing writer script is non-fatal and does not blacklist" \
  "$([ "$rc" -eq 0 ] && [ -z "$BL" ] && [ -z "$REC" ] && echo 0 || echo 1)"

reset_state
printf '1\n' > "$STUB_RC_FILE"
rc=0; handle_quota "$(extra_line ses_FailStillOk)" || rc=$?
ck "R3955: writer failure never aborts handle_quota or changes canonical state" \
  "$([ "$rc" -eq 0 ] && [ -z "$BL" ] && [ -z "$REC" ] && [ "$(stub_count)" -eq 1 ] && echo 0 || echo 1)"

reset_state
handle_quota "$(qline "$AFTER_ISO" "provider_id=opencode, session=ses_AbCdEf")"
ck "R3955: canonical 429 still acts and never invokes the writer" \
  "$(took_action && [ "$(stub_count)" -eq 0 ] && echo 0 || echo 1)"

# ------------------------------------------- R3967 truncated sid resolution
# The plugin log redacts session ids to 8 chars + ellipsis (`ses_Trun…`).
# The extra-exit writer needs the full id from durable evidence, resolved only
# when prefix + provider + current run identify exactly one session.
write_evidence() { # sid provider run
  jq -n --arg sid "$1" --arg prov "$2" --arg run "$3" \
    '{run:$run,sessions:{($sid):{first429At:1,last429At:2,streak:2,run:$run,provider:$prov}}}' > "$EVID"
}

reset_state
write_evidence ses_FullDirect01 opencode-x8 run-other
handle_quota "$(extra_line ses_FullDirect01 opencode-x9)"
ck "R3967: a complete valid session id still skips evidence resolution" \
  "$(grep -qx 'only=ses_FullDirect01' "$STUB_CALLS" && [ "$(stub_count)" -eq 1 ] && echo 0 || echo 1)"

reset_state
write_evidence ses_TrunAlpha01 opencode-x9 run-trunc
GITHUB_RUN_ID=run-trunc handle_quota "$(extra_line 'ses_Trun…' opencode-x9)"
ck "R3967: truncated sid resolves uniquely from evidence (prefix+provider+run)" \
  "$(grep -qx 'only=ses_TrunAlpha01' "$STUB_CALLS" && grep -qx 'reason=429-extra-exit' "$STUB_CALLS" && echo 0 || echo 1)"

reset_state
write_evidence ses_TrunAlpha01 opencode-x9 other-run
handle_quota "$(extra_line 'ses_Trun…' opencode-x9)"
ck "R3967: without GITHUB_RUN_ID the run filter is relaxed" \
  "$(grep -qx 'only=ses_TrunAlpha01' "$STUB_CALLS" && echo 0 || echo 1)"

reset_state
write_evidence ses_TrunAlpha01 opencode-x9 other-run
GITHUB_RUN_ID=current-run handle_quota "$(extra_line 'ses_Trun…' opencode-x9)"
ck "R3967: evidence from another run does not resolve the sid" \
  "$([ "$(stub_count)" -eq 0 ] && grep -q 'evidence match count=0' "$LOG" && echo 0 || echo 1)"

reset_state
write_evidence ses_TrunAlpha01 opencode-x8 run-trunc
GITHUB_RUN_ID=run-trunc handle_quota "$(extra_line 'ses_Trun…' opencode-x9)"
ck "R3967: evidence provider mismatch does not resolve the sid" \
  "$([ "$(stub_count)" -eq 0 ] && grep -q 'evidence match count=0' "$LOG" && echo 0 || echo 1)"

reset_state
jq -n --arg a ses_TrunAlpha01 --arg b ses_TrunBeta02 --arg prov opencode-x9 --arg run run-trunc \
  '{run:$run,sessions:{($a):{first429At:1,last429At:2,streak:2,run:$run,provider:$prov},($b):{first429At:1,last429At:2,streak:2,run:$run,provider:$prov}}}' > "$EVID"
GITHUB_RUN_ID=run-trunc handle_quota "$(extra_line 'ses_Trun…' opencode-x9)"
ck "R3967: ambiguous truncated sid fails closed (no writer call)" \
  "$([ "$(stub_count)" -eq 0 ] && grep -q 'evidence match count=2' "$LOG" && echo 0 || echo 1)"

reset_state
GITHUB_RUN_ID=run-trunc handle_quota "$(extra_line 'ses_Trun…' opencode-x9)"
ck "R3967: missing evidence fails closed (no writer call)" \
  "$([ "$(stub_count)" -eq 0 ] && grep -q 'evidence match count=0' "$LOG" && echo 0 || echo 1)"

reset_state
handle_quota "src=auto-continue this_run=true upstream=direct"
ck "a line without msg_at is ignored" "$(ignored; echo $?)"
reset_state
run "?" ""
ck "msg_at=? is ignored" "$(ignored; echo $?)"
ck "the missing-msg_at ignore is logged" \
  "$(grep -q 'no parseable msg_at' "$LOG" && echo 0 || echo 1)"

reset_state
run "not-a-timestamp" ""
ck "an unparseable msg_at is ignored" "$(ignored; echo $?)"

# ------------------------------------------------------------- stale filters
reset_state
run "$BEFORE_ISO" ""
ck "a msg_at before selection is ignored" "$(ignored; echo $?)"
ck "the log says it predates selection" \
  "$(grep -q 'stale quota line msg_at=' "$LOG" && echo 0 || echo 1)"

# With no selection time the line cannot be proven current; the earlier
# "unverifiable" gate returns before blacklisting, so a legacy state file can
# never blacklist a candidate (or stop a round) on an unprovable 429.
reset_state
selected_at=0
run "$AFTER_ISO" ""
ck "legacy state (no selection time) never blacklists" "$([ -z "$BL" ] && echo 0 || echo 1)"
ck "legacy state never records the 429 either" "$([ -z "$REC" ] && echo 0 || echo 1)"
ck "the unverifiable gate explains both the epoch and selection time" \
  "$(grep -q "quota line unverifiable (msg_at=$AFTER_ISO epoch=.* selected_at=0)" "$LOG" && echo 0 || echo 1)"

reset_state
Q_UP="relay-b" run "$AFTER_ISO" ""
ck "a line from another upstream is ignored" "$(ignored; echo $?)"
ck "the ignore names both upstreams" \
  "$(grep -q 'stale quota line from upstream=relay-b (current=direct)' "$LOG" && echo 0 || echo 1)"

reset_state
CUR_UP="?"
Q_UP="relay-b" run "$AFTER_ISO" ""
ck "an unknown current upstream cannot call a line stale" "$(took_action; echo $?)"

# msg_at passes but an earlier prefix timestamp is older than the selection.
reset_state
handle_quota "$BEFORE_ISO prefix src=auto-continue this_run=true msg_at=$AFTER_ISO upstream=direct session=ses_AbCdEf"
ck "a line whose first timestamp predates selection is ignored" "$(ignored; echo $?)"
ck "the second stale filter is logged with both epochs" \
  "$(grep -q 'stale quota line predates selection (line_ts=' "$LOG" && echo 0 || echo 1)"

# ------------------------------------------------------- stopped-Bot gates
reset_state
STOPPED_SIDS="ses_AbCdEf"
run "$AFTER_ISO" "user_initiated=false continuation=false"
ck "synthetic turn from a stopped Bot is ignored" "$(ignored; echo $?)"
ck "the synthetic ignore names both flags" \
  "$(grep -q 'user_initiated=false, continuation=false' "$LOG" && echo 0 || echo 1)"

reset_state
STOPPED_SIDS="ses_AbCdEf"
run "$AFTER_ISO" "user_initiated=true"
ck "a real user turn from a stopped Bot is not ignored" "$(took_action; echo $?)"
ck "the user-turn exception is logged" \
  "$(grep -q 'quota 429 from a real user turn on stopped/halted Bot session ses_AbCdEf' "$LOG" && echo 0 || echo 1)"

reset_state
STOPPED_SIDS="ses_AbCdEf"
run "$AFTER_ISO" "continuation=true"
ck "an active continuation is not ignored" "$(took_action; echo $?)"
ck "the continuation exception is logged" \
  "$(grep -q 'quota 429 from an active continuation turn' "$LOG" && echo 0 || echo 1)"

reset_state
STOPPED_SIDS="ses_AbCdEf"
SEED_RC=0
run "$AFTER_ISO" ""
ck "a stopped Bot with an unrecovered seed successor ends the round" "$(took_action; echo $?)"
ck "the seed check receives the session and msg_at in ms" \
  "$([ "$SEED_CALL" = "ses_AbCdEf|$((SEL_EPOCH + 30))000" ] && echo 0 || echo 1)"
ck "the seed exception explains why it ends the round" \
  "$(grep -q 'its rollover seed successor is unrecovered' "$LOG" && echo 0 || echo 1)"

reset_state
STOPPED_SIDS="ses_Other"
run "$AFTER_ISO" ""
ck "a different stopped Bot does not affect this session" "$(took_action; echo $?)"

# ----------------------------------------------------- blacklist reason/ttl
reset_state
run "$AFTER_ISO" "retry_after_s=3600"
ck "a preflight-200 429 before any healthy turn blacklists the candidate" \
  "$([ "$BL" = 'quota-after-preflight-200|21600' ] && echo 0 || echo 1)"
ck "the preflight-200 wording is used" \
  "$(grep -q 'selected egress answered 200 in preflight but quota 429 arrived before any healthy turn' "$LOG" && echo 0 || echo 1)"
ck "record_quota gets the line, the retry hint and msg_at" \
  "$(case "$REC" in *"|3600|$AFTER_ISO") echo 0 ;; *) echo 1 ;; esac)"

reset_state
selected_preflight="path"
run "$AFTER_ISO" ""
ck "a path-only preflight uses its own blacklist reason" \
  "$([ "$BL" = 'quota-after-path-check|21600' ] && echo 0 || echo 1)"
ck "the path-only wording avoids claiming a quota 200" \
  "$(grep -q 'path-only preflight made no quota claim' "$LOG" && echo 0 || echo 1)"

reset_state
healthy_turn_seen=1
run "$AFTER_ISO" ""
ck "a 429 after a healthy turn uses the healthy-window reason" \
  "$([ "$BL" = 'quota-after-healthy-window|21600' ] && echo 0 || echo 1)"
ck "the healthy-turn wording is used" \
  "$(grep -q 'quota 429 after a healthy turn' "$LOG" && echo 0 || echo 1)"

reset_state
healthy_turn_seen=1
run "$AFTER_ISO" "retry_after_s=60000"
ck "a longer Retry-After becomes the blacklist ttl" \
  "$([ "$BL" = 'quota-after-healthy-window|60000' ] && echo 0 || echo 1)"
ck "record_quota still sees the provider's retry hint" \
  "$(case "$REC" in *"|60000|$AFTER_ISO") echo 0 ;; *) echo 1 ;; esac)"

reset_state
run "$AFTER_ISO" "retry_after_s=abc"
ck "a non-numeric Retry-After falls back to the default ttl" \
  "$([ "$BL" = 'quota-after-preflight-200|21600' ] && echo 0 || echo 1)"

reset_state
run "$AFTER_ISO" "retry_after_s=100"
ck "a shorter Retry-After never lowers the 6h floor" \
  "$([ "$BL" = 'quota-after-preflight-200|21600' ] && echo 0 || echo 1)"

# ------------------------------------------------------- egress rotation note
reset_state
CUR_IP="198.51.100.9"
run "$AFTER_ISO" ""
ck "a rotated exit is reported as a warning" \
  "$(grep -q 'relay egress rotated after selection (selected=203.0.113.7 current=198.51.100.9)' "$LOG" && echo 0 || echo 1)"

reset_state
CUR_IP="203.0.113.7"
run "$AFTER_ISO" ""
ck "an unchanged exit produces no rotation warning" \
  "$(! grep -q 'relay egress rotated after selection' "$LOG" && echo 0 || echo 1)"

reset_state
CUR_IP=""
run "$AFTER_ISO" ""
ck "an unreadable current exit is logged as ?" \
  "$(grep -q 'current_egress=?' "$LOG" && echo 0 || echo 1)"

# --------------------------------------------------------------- robustness
reset_state
BL_RC=1
rc=0; run "$AFTER_ISO" "" || rc=$?
ck "a failed blacklist write does not abort the quota path" \
  "$([ "$rc" -eq 0 ] && [ -n "$REC" ] && echo 0 || echo 1)"
ck "the blacklist attempt is still visible to the caller" "$([ -n "$BL" ] && echo 0 || echo 1)"

reset_state
rc=0; run "$AFTER_ISO" "" || rc=$?
ck "handle_quota always returns 0" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"

if [ "$fail" -eq 0 ]; then echo "handle-quota: PASS ($total checks)"; else echo "handle-quota: FAIL ($total checks)"; fi
exit "$fail"
