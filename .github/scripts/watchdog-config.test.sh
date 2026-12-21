#!/usr/bin/env bash
# R3996: dynamic regression for the shared CI watchdog configuration helper and
# its wiring. Threshold/poll defaults live once in watchdog-config-lib.sh;
# consumers normalize empty/invalid values through it; workflows pass only
# repository variables (no numeric fallback literals).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="$HERE/watchdog-config-lib.sh"
EW="$HERE/egress-watch.sh"
IDLE="$HERE/idle-session-check.sh"
NP="$HERE/no-progress-check.sh"
NO="$HERE/no-output-check.sh"
RO="$HERE/run-opencode.sh"
YML="$HERE/../workflows/iterate.yml"
fail=0
ck() {
  local msg="$1" rc="$2"
  if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}
eq() {
  local msg="$1" got="$2" want="$3"
  if [ "$got" = "$want" ]; then
    echo "PASS  $msg"
  else
    echo "FAIL  $msg (got='$got' want='$want')"
    fail=1
  fi
}

[ -f "$LIB" ] || { echo "FAIL  watchdog-config-lib.sh exists"; echo "watchdog-config: FAIL"; exit 1; }
# shellcheck source=watchdog-config-lib.sh
. "$LIB"

# --- single-source defaults ---------------------------------------------------
eq "idle stop default" "$(watchdog_idle_stop_seconds "")" "300"
eq "idle poll default" "$(watchdog_idle_poll_seconds "")" "60"
eq "no-progress stop default" "$(watchdog_no_progress_stop_seconds "")" "900"
eq "no-progress poll default" "$(watchdog_no_progress_poll_seconds "")" "60"
eq "no-output stop default" "$(watchdog_no_output_stop_seconds "")" "900"
eq "no-output poll default" "$(watchdog_no_output_poll_seconds "")" "60"

# --- valid overrides ----------------------------------------------------------
eq "idle stop custom value" "$(watchdog_idle_stop_seconds "120")" "120"
eq "idle poll custom value" "$(watchdog_idle_poll_seconds "15")" "15"
eq "idle stop 0 disables" "$(watchdog_idle_stop_seconds "0")" "0"
eq "no-progress stop custom value" "$(watchdog_no_progress_stop_seconds "1500")" "1500"
eq "no-progress poll custom value" "$(watchdog_no_progress_poll_seconds "30")" "30"
eq "no-progress stop 0 disables" "$(watchdog_no_progress_stop_seconds "0")" "0"
eq "no-output stop custom value" "$(watchdog_no_output_stop_seconds "600")" "600"
eq "no-output poll custom value" "$(watchdog_no_output_poll_seconds "20")" "20"
eq "no-output stop 0 disables" "$(watchdog_no_output_stop_seconds "0")" "0"

# --- invalid values fall back to the single default --------------------------
for raw in "oops" "-5" "9o0" " 30"; do
  eq "idle stop invalid '$raw' falls back" "$(watchdog_idle_stop_seconds "$raw")" "300"
  eq "idle poll invalid '$raw' falls back" "$(watchdog_idle_poll_seconds "$raw")" "60"
  eq "no-progress stop invalid '$raw' falls back" "$(watchdog_no_progress_stop_seconds "$raw")" "900"
  eq "no-progress poll invalid '$raw' falls back" "$(watchdog_no_progress_poll_seconds "$raw")" "60"
  eq "no-output stop invalid '$raw' falls back" "$(watchdog_no_output_stop_seconds "$raw")" "900"
  eq "no-output poll invalid '$raw' falls back" "$(watchdog_no_output_poll_seconds "$raw")" "60"
done
for raw in "0" "000"; do
  eq "idle poll zero '$raw' falls back" "$(watchdog_idle_poll_seconds "$raw")" "60"
  eq "no-progress poll zero '$raw' falls back" "$(watchdog_no_progress_poll_seconds "$raw")" "60"
  eq "no-output poll zero '$raw' falls back" "$(watchdog_no_output_poll_seconds "$raw")" "60"
done

# --- consumer wiring ----------------------------------------------------------
ck "egress-watch sources the helper and normalizes all six knobs" \
  "$(grep -qF '. "$SCRIPT_DIR/watchdog-config-lib.sh"' "$EW" \
    && for fn in watchdog_idle_stop_seconds watchdog_idle_poll_seconds \
                 watchdog_no_progress_stop_seconds watchdog_no_progress_poll_seconds \
                 watchdog_no_output_stop_seconds watchdog_no_output_poll_seconds; do
         grep -qF "$fn" "$EW" || exit 1
       done && echo 0 || echo 1)"
ck "probe consumers source the helper and use its stop normalizer" \
  "$(grep -qF '. "$HERE/watchdog-config-lib.sh"' "$IDLE" \
    && grep -qF 'watchdog_idle_stop_seconds' "$IDLE" \
    && grep -qF '. "$HERE/watchdog-config-lib.sh"' "$NP" \
    && grep -qF 'watchdog_no_progress_stop_seconds' "$NP" \
    && grep -qF '. "$HERE/watchdog-config-lib.sh"' "$NO" \
    && grep -qF 'watchdog_no_output_stop_seconds' "$NO" && echo 0 || echo 1)"
ck "run-opencode normalizes the stalled-host threshold through the helper" \
  "$(grep -qF '. "$SCRIPT_DIR/watchdog-config-lib.sh"' "$RO" \
    && grep -qF 'NO_OUTPUT_STOP_SECONDS="$(watchdog_no_output_stop_seconds' "$RO" \
    && ! grep -qF 'NO_OUTPUT_STOP_SECONDS:-900' "$RO" && echo 0 || echo 1)"
ck "probe scripts carry no duplicated numeric fallback literals" \
  "$(! grep -qF 'THRESHOLD=300' "$IDLE" \
    && ! grep -qF 'THRESHOLD=900' "$NP" "$NO" \
    && ! grep -Eq '(CI_IDLE|NO_PROGRESS|NO_OUTPUT)_(STOP|POLL)_SECONDS:-(300|60|900)([^0-9]|$)' "$EW" \
    && echo 0 || echo 1)"

# --- workflow pass-through only ----------------------------------------------
wf_ok=0
for v in CI_IDLE_STOP_SECONDS CI_IDLE_POLL_SECONDS \
         NO_PROGRESS_STOP_SECONDS NO_PROGRESS_POLL_SECONDS \
         NO_OUTPUT_STOP_SECONDS NO_OUTPUT_POLL_SECONDS; do
  grep -qF "          $v: \${{ vars.$v }}" "$YML" || wf_ok=1
  grep -Eq "^ +$v:.*\|\|" "$YML" && wf_ok=1
done
ck "iterate.yml passes all six watchdog vars from repo variables only" "$wf_ok"
ck "watchdog-config self-test is registered with a timeout" \
  "$(grep -qF 'timeout 300 bash .github/scripts/watchdog-config.test.sh' "$YML" && echo 0 || echo 1)"

echo
if [ "$fail" -ne 0 ]; then echo "watchdog-config: FAIL"; exit 1; fi
echo "watchdog-config: PASS"
