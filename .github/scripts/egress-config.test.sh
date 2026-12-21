#!/usr/bin/env bash
# R3997: dynamic regression for the shared CI egress configuration helper and
# its wiring. Selection/preflight/hot-switch defaults live once in
# egress-config-lib.sh; consumers normalize empty/invalid values through it;
# workflows pass only repository variables (no fallback literals).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="$HERE/egress-config-lib.sh"
ELIB="$HERE/egress-lib.sh"
SEL="$HERE/select-proxy.sh"
ROT="$HERE/egress-rotate.sh"
RO="$HERE/run-opencode.sh"
EW="$HERE/egress-watch.sh"
PRE="$HERE/egress-preflight.sh"
GWPRE="$HERE/egress-preflight-gateway.sh"
ZGPRE="$HERE/egress-preflight-zengate.sh"
EXTRA="$HERE/select-extra-egress.sh"
POOL="$HERE/exit-pool-manager.sh"
QP="$HERE/egress-quota-probe.sh"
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

[ -f "$LIB" ] || { echo "FAIL  egress-config-lib.sh exists"; echo "egress-config: FAIL"; exit 1; }
# shellcheck source=egress-config-lib.sh
. "$LIB"

# --- single-source defaults ---------------------------------------------------
eq "IPv6 prefix default" "$(egress_ipv6_prefix "")" "24"
eq "candidate shuffle default" "$(egress_candidate_shuffle_enabled "")" "1"
eq "relay sample mode default" "$(egress_relay_sample_mode "")" "full-random"
eq "relay sample size default" "$(egress_relay_sample_size "")" "220"
eq "select preflight timeout default" "$(egress_select_preflight_timeout "")" "20"
eq "hot-switch preflight timeout default" "$(egress_hot_switch_preflight_timeout "")" "8"
eq "select preflight mode default" "$(egress_preflight_mode "")" "path"
eq "hot-switch preflight mode default" "$(egress_hot_switch_preflight_mode "")" "zengate"
eq "extra-lane preflight mode default" "$(egress_extra_preflight_mode "")" "path"
eq "extra-lane rotate preflight mode default" "$(egress_extra_rotate_preflight_mode "")" "zengate"
eq "hot-switch env default off" "$(egress_hot_switch_env_on "")" "0"
eq "hot-switch max default" "$(egress_hot_switch_max "")" "3"
eq "hot-switch timeout default" "$(egress_hot_switch_timeout "")" "180"
eq "short retry max default" "$(egress_short_retry_max "")" "300"
eq "rotate parallel default" "$(egress_rotate_parallel "")" "3"
eq "rotate priority max default" "$(egress_rotate_priority_max "")" "20"
eq "stop drain max default" "$(egress_stop_drain_max "")" "60"
eq "stop drain min default" "$(egress_stop_drain_min "")" "10"
eq "stop drain poll default" "$(egress_stop_drain_poll "")" "2"
eq "watch recheck default" "$(egress_watch_recheck_seconds "")" "300"
eq "wall window default" "$(egress_wall_window_seconds "")" "600"
eq "wall switch default" "$(egress_wall_switch "")" "1"
eq "quota probe enabled default" "$(egress_quota_probe_enabled "")" "1"
eq "quota probe timeout default" "$(egress_quota_probe_timeout "")" "15"
eq "quota probe start timeout default" "$(egress_quota_probe_start_timeout "")" "30"

# --- valid overrides ----------------------------------------------------------
eq "IPv6 prefix custom" "$(egress_ipv6_prefix "64")" "64"
eq "IPv6 prefix lower boundary" "$(egress_ipv6_prefix "1")" "1"
eq "IPv6 prefix upper boundary" "$(egress_ipv6_prefix "128")" "128"
eq "candidate shuffle 0 disables" "$(egress_candidate_shuffle_enabled "0")" "0"
eq "candidate shuffle 1 stays enabled" "$(egress_candidate_shuffle_enabled "1")" "1"
eq "relay sample mode head" "$(egress_relay_sample_mode "head")" "head"
eq "relay sample size custom" "$(egress_relay_sample_size "25")" "25"
eq "relay sample size 0 keeps all" "$(egress_relay_sample_size "0")" "0"
eq "select preflight timeout custom" "$(egress_select_preflight_timeout "5")" "5"
eq "hot-switch preflight timeout custom" "$(egress_hot_switch_preflight_timeout "12")" "12"
eq "select preflight mode zengate" "$(egress_preflight_mode "zengate")" "zengate"
eq "select preflight mode curl" "$(egress_preflight_mode "curl")" "curl"
eq "hot-switch preflight mode path" "$(egress_hot_switch_preflight_mode "path")" "path"
eq "extra-lane preflight mode zengate" "$(egress_extra_preflight_mode "zengate")" "zengate"
eq "extra-lane rotate preflight mode path" "$(egress_extra_rotate_preflight_mode "path")" "path"
eq "hot-switch env 1" "$(egress_hot_switch_env_on "1")" "1"
eq "hot-switch env true" "$(egress_hot_switch_env_on "true")" "1"
eq "hot-switch env TRUE" "$(egress_hot_switch_env_on "TRUE")" "1"
eq "hot-switch env yes" "$(egress_hot_switch_env_on "yes")" "1"
eq "hot-switch env YES" "$(egress_hot_switch_env_on "YES")" "1"
eq "hot-switch env on" "$(egress_hot_switch_env_on "on")" "1"
eq "hot-switch env ON" "$(egress_hot_switch_env_on "ON")" "1"
eq "hot-switch env 0 stays off" "$(egress_hot_switch_env_on "0")" "0"
eq "hot-switch env false stays off" "$(egress_hot_switch_env_on "false")" "0"
eq "hot-switch max 0 allowed" "$(egress_hot_switch_max "0")" "0"
eq "hot-switch max custom" "$(egress_hot_switch_max "5")" "5"
eq "hot-switch timeout 0 allowed" "$(egress_hot_switch_timeout "0")" "0"
eq "hot-switch timeout custom" "$(egress_hot_switch_timeout "240")" "240"
eq "short retry max 0 allowed" "$(egress_short_retry_max "0")" "0"
eq "short retry max custom" "$(egress_short_retry_max "120")" "120"
eq "rotate parallel 1" "$(egress_rotate_parallel "1")" "1"
eq "rotate parallel 8" "$(egress_rotate_parallel "8")" "8"
eq "rotate parallel 0 clamps to 1" "$(egress_rotate_parallel "0")" "1"
eq "rotate parallel >8 clamps to 8" "$(egress_rotate_parallel "99")" "8"
eq "rotate priority max 0 allowed" "$(egress_rotate_priority_max "0")" "0"
eq "rotate priority max custom" "$(egress_rotate_priority_max "50")" "50"
eq "stop drain max 0 disables" "$(egress_stop_drain_max "0")" "0"
eq "stop drain min 0 allowed" "$(egress_stop_drain_min "0")" "0"
eq "stop drain poll custom" "$(egress_stop_drain_poll "5")" "5"
eq "watch recheck 0 allowed" "$(egress_watch_recheck_seconds "0")" "0"
eq "watch recheck custom" "$(egress_watch_recheck_seconds "120")" "120"
eq "wall window 0 allowed" "$(egress_wall_window_seconds "0")" "0"
eq "wall window custom" "$(egress_wall_window_seconds "900")" "900"
eq "wall switch 0" "$(egress_wall_switch "0")" "0"
eq "wall switch 1" "$(egress_wall_switch "1")" "1"
eq "quota probe exact 0 disables" "$(egress_quota_probe_enabled "0")" "0"
eq "quota probe invalid stays enabled" "$(egress_quota_probe_enabled "false")" "1"
eq "quota probe timeout custom" "$(egress_quota_probe_timeout "45")" "45"
eq "quota probe timeout 0 clamps to 10" "$(egress_quota_probe_timeout "0")" "10"
eq "quota probe timeout 3 clamps to 10" "$(egress_quota_probe_timeout "3")" "10"
eq "quota probe timeout 10 stays 10" "$(egress_quota_probe_timeout "10")" "10"
eq "quota probe start timeout custom" "$(egress_quota_probe_start_timeout "45")" "45"

# --- invalid values fall back to the single default --------------------------
for raw in "oops" "-5" "9o0" " 30"; do
  eq "IPv6 prefix invalid '$raw' falls back" "$(egress_ipv6_prefix "$raw")" "24"
  eq "relay sample size invalid '$raw' falls back" "$(egress_relay_sample_size "$raw")" "220"
  eq "select preflight timeout invalid '$raw' falls back" "$(egress_select_preflight_timeout "$raw")" "20"
  eq "hot-switch preflight timeout invalid '$raw' falls back" "$(egress_hot_switch_preflight_timeout "$raw")" "8"
  eq "hot-switch max invalid '$raw' falls back" "$(egress_hot_switch_max "$raw")" "3"
  eq "hot-switch timeout invalid '$raw' falls back" "$(egress_hot_switch_timeout "$raw")" "180"
  eq "short retry max invalid '$raw' falls back" "$(egress_short_retry_max "$raw")" "300"
  eq "rotate parallel invalid '$raw' falls back" "$(egress_rotate_parallel "$raw")" "3"
  eq "rotate priority max invalid '$raw' falls back" "$(egress_rotate_priority_max "$raw")" "20"
  eq "stop drain max invalid '$raw' falls back" "$(egress_stop_drain_max "$raw")" "60"
  eq "stop drain min invalid '$raw' falls back" "$(egress_stop_drain_min "$raw")" "10"
  eq "stop drain poll invalid '$raw' falls back" "$(egress_stop_drain_poll "$raw")" "2"
  eq "watch recheck invalid '$raw' falls back" "$(egress_watch_recheck_seconds "$raw")" "300"
  eq "wall window invalid '$raw' falls back" "$(egress_wall_window_seconds "$raw")" "600"
  eq "wall switch invalid '$raw' falls back" "$(egress_wall_switch "$raw")" "1"
  eq "quota probe timeout invalid '$raw' falls back" "$(egress_quota_probe_timeout "$raw")" "15"
  eq "quota probe start timeout invalid '$raw' falls back" "$(egress_quota_probe_start_timeout "$raw")" "30"
done
for raw in "0" "129" "256"; do
  eq "IPv6 prefix out of range '$raw' falls back" "$(egress_ipv6_prefix "$raw")" "24"
done
eq "candidate shuffle invalid keeps historical default" "$(egress_candidate_shuffle_enabled "false")" "1"
eq "relay sample mode invalid falls back" "$(egress_relay_sample_mode "bogus")" "full-random"
eq "select preflight mode invalid falls back" "$(egress_preflight_mode "bogus")" "path"
eq "extra-lane preflight mode invalid falls back" "$(egress_extra_preflight_mode "bogus")" "path"
eq "extra-lane rotate preflight mode invalid falls back" "$(egress_extra_rotate_preflight_mode "bogus")" "path"
eq "select preflight timeout 0 falls back" "$(egress_select_preflight_timeout "0")" "20"
eq "hot-switch preflight timeout 0 falls back" "$(egress_hot_switch_preflight_timeout "0")" "8"
eq "stop drain poll 0 falls back" "$(egress_stop_drain_poll "0")" "2"
eq "quota probe start timeout 0 falls back" "$(egress_quota_probe_start_timeout "0")" "30"

# Hot-switch preflight mode is fail-closed: invalid returns non-zero and prints
# nothing so egress-rotate.sh can log the raw value and exit 64.
hs_out="$(egress_hot_switch_preflight_mode "bogus" 2>/dev/null)"; hs_rc=$?
ck "hot-switch preflight mode invalid is fail-closed" "$([ "$hs_rc" -ne 0 ] && [ -z "$hs_out" ] && echo 0 || echo 1)"
ck "preflight mode validator accepts path/zengate/curl only" \
  "$(egress_preflight_mode_valid path && egress_preflight_mode_valid zengate \
     && egress_preflight_mode_valid curl && ! egress_preflight_mode_valid bogus \
     && echo 0 || echo 1)"

# --- consumer wiring ----------------------------------------------------------
ck "egress-lib sources the helper next to itself and uses its normalizers" \
  "$(grep -qF '. "$_egress_lib_dir/egress-config-lib.sh"' "$ELIB" \
    && for fn in egress_ipv6_prefix egress_candidate_shuffle_enabled \
                 egress_relay_sample_mode egress_relay_sample_size \
                 egress_rotate_parallel egress_rotate_priority_max; do
         grep -qF "$fn" "$ELIB" || exit 1
       done && echo 0 || echo 1)"
ck "select-proxy normalizes timeout/mode/sample/retry through the helper" \
  "$(for fn in egress_select_preflight_timeout egress_preflight_mode \
              egress_relay_sample_mode egress_relay_sample_size \
              egress_short_retry_max; do
         grep -qF "$fn" "$SEL" || exit 1
       done && echo 0 || echo 1)"
ck "egress-rotate normalizes preflight timeout/mode/retry through the helper" \
  "$(for fn in egress_hot_switch_preflight_timeout egress_hot_switch_preflight_mode \
              egress_short_retry_max; do
         grep -qF "$fn" "$ROT" || exit 1
       done && echo 0 || echo 1)"
ck "run-opencode sources the helper and normalizes hot-switch/quota knobs" \
  "$(grep -qF '. "$SCRIPT_DIR/egress-config-lib.sh"' "$RO" \
    && for fn in egress_hot_switch_env_on egress_hot_switch_max \
                 egress_hot_switch_timeout egress_quota_probe_enabled; do
         grep -qF "$fn" "$RO" || exit 1
       done && echo 0 || echo 1)"
ck "egress-watch normalizes drain/wall/quota/recheck through the helper" \
  "$(for fn in egress_stop_drain_max egress_stop_drain_min egress_stop_drain_poll \
              egress_wall_window_seconds egress_wall_switch \
              egress_quota_probe_enabled egress_watch_recheck_seconds; do
         grep -qF "$fn" "$EW" || exit 1
       done && echo 0 || echo 1)"
ck "preflight scripts use the shared short-retry normalizer" \
  "$(grep -qF 'egress_short_retry_max' "$PRE" \
    && grep -qF '. "$SCRIPT_DIR/egress-config-lib.sh"' "$PRE" \
    && grep -qF 'egress_short_retry_max' "$GWPRE" \
    && grep -qF '. "$SCRIPT_DIR/egress-config-lib.sh"' "$GWPRE" \
    && grep -qF 'egress_short_retry_max' "$ZGPRE" && echo 0 || echo 1)"
ck "extra-lane consumers use the helper preflight-mode normalizers" \
  "$(grep -qF 'egress_extra_preflight_mode' "$EXTRA" \
    && grep -qF 'egress_extra_rotate_preflight_mode' "$POOL" \
    && grep -qF 'egress_extra_preflight_mode' "$POOL" && echo 0 || echo 1)"
ck "quota probe normalizes timeout/start/flag through the helper" \
  "$(for fn in egress_quota_probe_timeout egress_quota_probe_start_timeout \
              egress_quota_probe_enabled; do
         grep -qF "$fn" "$QP" || exit 1
       done && echo 0 || echo 1)"
ck "consumers carry no duplicated fallback assignments for centralized knobs" \
  "$(! grep -qF 'EGRESS_BLACKLIST_IPV6_PREFIX="${EGRESS_BLACKLIST_IPV6_PREFIX:-24}"' "$ELIB" \
    && ! grep -qF 'EGRESS_ROTATE_PARALLEL="${EGRESS_ROTATE_PARALLEL:-3}"' "$ELIB" \
    && ! grep -qF 'PREFLIGHT_TMO="${EGRESS_PREFLIGHT_TIMEOUT:-20}"' "$SEL" \
    && ! grep -qF 'PREFLIGHT_MODE="${EGRESS_PREFLIGHT_MODE:-path}"' "$SEL" \
    && ! grep -qF 'PROBE_ENGINE="${EGRESS_HOT_SWITCH_PREFLIGHT_MODE:-zengate}"' "$ROT" \
    && ! grep -qF 'STOP_DRAIN_MAX="${EGRESS_STOP_DRAIN_SECONDS:-60}"' "$EW" \
    && ! grep -qF 'STOP_DRAIN_MIN="${EGRESS_STOP_DRAIN_MIN_SECONDS:-10}"' "$EW" \
    && ! grep -qF 'STOP_DRAIN_POLL="${EGRESS_STOP_DRAIN_POLL_SECONDS:-2}"' "$EW" \
    && ! grep -qF 'WALL_WINDOW_SECONDS="${EGRESS_WALL_WINDOW_SECONDS:-600}"' "$EW" \
    && ! grep -qF 'RECHECK_SECONDS="${EGRESS_WATCH_RECHECK_SECONDS:-300}"' "$EW" \
    && ! grep -qF 'EXTRA_MODE="${EGRESS_EXTRA_PREFLIGHT_MODE:-path}"' "$EXTRA" \
    && ! grep -qF 'TMO="${EGRESS_QUOTA_PROBE_TIMEOUT:-15}"' "$QP" \
    && ! grep -qF 'START_TMO="${EGRESS_QUOTA_PROBE_START_TIMEOUT:-30}"' "$QP" \
    && ! grep -qF 'HOT_SWITCH_MAX="${EGRESS_HOT_SWITCH_MAX:-3}"' "$RO" \
    && ! grep -qF 'HOT_SWITCH_TIMEOUT="${EGRESS_HOT_SWITCH_TIMEOUT:-180}"' "$RO" \
    && echo 0 || echo 1)"

# --- workflow pass-through only ----------------------------------------------
wf_ok=0
for v in EGRESS_RELAY_URL EGRESS_BLACKLIST_IPV6_PREFIX \
         EGRESS_CANDIDATE_SHUFFLE EGRESS_RELAY_SAMPLE_MODE \
         EGRESS_RELAY_SAMPLE_SIZE EGRESS_PREFLIGHT_TIMEOUT \
         EGRESS_PREFLIGHT_MODE EGRESS_HOT_SWITCH_PREFLIGHT_MODE \
         EGRESS_QUOTA_PROBE EGRESS_HOT_SWITCH EGRESS_HOT_SWITCH_MAX \
         EGRESS_HOT_SWITCH_TIMEOUT; do
  grep -qF "          $v: \${{ vars.$v }}" "$YML" || wf_ok=1
  grep -Eq "^ +$v:.*\|\|" "$YML" && wf_ok=1
done
ck "iterate.yml passes all egress vars from repo variables only" "$wf_ok"
ck "iterate.yml has no hardcoded select preflight timeout" \
  "$(! grep -qF 'EGRESS_PREFLIGHT_TIMEOUT: "20"' "$YML" && echo 0 || echo 1)"
ck "egress-config self-test is registered with a timeout" \
  "$(grep -qF 'timeout 300 bash .github/scripts/egress-config.test.sh' "$YML" && echo 0 || echo 1)"

echo
if [ "$fail" -ne 0 ]; then echo "egress-config: FAIL"; exit 1; fi
echo "egress-config: PASS"
