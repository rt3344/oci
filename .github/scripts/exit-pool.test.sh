#!/usr/bin/env bash
# R3780: offline regression for the egress pool publisher/manager.
#
# Locks down the contract the bridge relies on:
#   * write-exit-slots.sh publishes every lane with a machine-readable reason;
#   * a bridge request provisions exactly one lane, serially, and disappears
#     once the lane is ready;
#   * an already-provisioned lane never spends another ~9s selection;
#   * a failed selection keeps the request but respects the cooldown, then
#     retries once the marker expires;
#   * stale/invalid request files are dropped, not acted on;
#   * R3803: an idle lane published `quota_blocked` is pre-rotated once, while
#     fresh claims, pending requests and cooldowns suppress the patrol.
#
# No network: the selector is a stub that writes the slot files directly.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WRITER="$HERE/write-exit-slots.sh"
MANAGER="$HERE/exit-pool-manager.sh"

fail=0
total=0
ck() {
  total=$((total + 1))
  local msg="$1" ok="$2"
  if [ "$ok" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi
}

TD="$(mktemp -d "${TMPDIR:-/tmp}/exit-pool.XXXXXX")"
trap 'rm -rf "$TD"' EXIT

STUB="$TD/select-stub.sh"
cat > "$STUB" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
lane="${EGRESS_EXTRA_LANE:?}"
printf 'call lane=%s port=%s provider=%s rotate=%s mode=%s max=%s\n' "$lane" "${EGRESS_EXTRA_PORT:-}" "${EGRESS_EXTRA_PROVIDER:-}" "${EGRESS_EXTRA_ROTATE:-0}" "${EGRESS_EXTRA_PREFLIGHT_MODE:-}" "${EGRESS_SELECT_MAX:-}" \
  >> "$STUB_CALLS"
if [ "${STUB_SELECT_MODE:-ok}" = "fail" ]; then
  # Real select-extra removes the slot on provisioning failure, but R3968
  # keeps the last upstream/state when an explicit rotation fails.
  if [ "${EGRESS_EXTRA_ROTATE:-0}" != "1" ]; then
    rm -f "$EGRESS_STATE_DIR/slots/$lane/upstream" "$EGRESS_STATE_DIR/slots/$lane/exit-proxy.json"
  fi
  echo "stub selection failure" >&2
  exit 2
fi
suffix=1
[ "${STUB_SELECT_MODE:-ok}" = "rotate" ] && suffix=2
mkdir -p "$EGRESS_STATE_DIR/slots/$lane"
printf 'relay:10.0.%s.%s:443\n' "$lane" "$suffix" > "$EGRESS_STATE_DIR/slots/$lane/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.%s.%s:443","egress_ip":"10.0.%s.%s","direct_ip":"5.6.7.8"}\n' \
  "$lane" "$suffix" "$lane" "$suffix" > "$EGRESS_STATE_DIR/slots/$lane/exit-proxy.json"
exit 0
STUB
chmod +x "$STUB"

export RUNNER_TEMP="$TD/rt"
export HOME="$TD/home"
export EGRESS_STATE_DIR="$RUNNER_TEMP/egress"
export EGRESS_GATEWAY_HEALTHCHECK=0
export EGRESS_EXTRA_LANES=16
export EGRESS_EXTRA_BASE_PORT=8101
export EGRESS_EXTRA_SELECT_SCRIPT="$STUB"
export STUB_CALLS="$TD/calls.txt"
export EGRESS_EXTRA_FAIL_COOLDOWN=300
export EGRESS_EXTRA_REQUEST_MAX_AGE=1800
REQ="$HOME/.config/opencode/exit-lane-requests"
SLOTS="$HOME/.config/opencode/exit-slots.json"

fresh() {
  rm -rf "$HOME" "$RUNNER_TEMP" "$STUB_CALLS"
  mkdir -p "$REQ" "$EGRESS_STATE_DIR" "$HOME/.config/opencode"
  printf '{"kind":"relay","upstream":"relay:1.2.3.4:443","egress_ip":"1.2.3.4","direct_ip":"5.6.7.8"}\n' \
    > "$HOME/.config/opencode/exit-proxy.json"
}
calls() { [ -f "$STUB_CALLS" ] && wc -l < "$STUB_CALLS" | tr -d ' ' || echo 0; }
slot() { jq -c --argjson n "$1" '.slots[] | select(.lane==$n)' "$SLOTS" 2>/dev/null; }
slotready() { slot "$1" | jq -r '.available' 2>/dev/null; }
slotreason() { slot "$1" | jq -r '.reason // ""' 2>/dev/null; }
mkreq() { printf '%s\n' '{"v":1}' > "$REQ/lane-$1.json"; }
seed_lane() { # <lane> <upstream> <egress>
  mkdir -p "$EGRESS_STATE_DIR/slots/$1"
  printf '%s\n' "$2" > "$EGRESS_STATE_DIR/slots/$1/upstream"
  printf '{"kind":"relay","upstream":"%s","egress_ip":"%s","direct_ip":"5.6.7.8"}\n' \
    "$2" "$3" > "$EGRESS_STATE_DIR/slots/$1/exit-proxy.json"
}
claim_lane() { # <lane>
  mkdir -p "$RUNNER_TEMP/exit-lanes"
  printf '{"v":1,"lane":%s,"bot":"bot1","sid":"ses_claim000001","at":%s,"token":"t"}\n' \
    "$1" "$(date +%s000)" > "$RUNNER_TEMP/exit-lanes/lane-$1.json"
}

# ── publisher ────────────────────────────────────────────────────────────
fresh
bash "$WRITER" >/dev/null 2>&1
ck "R3780: publisher writes canonical + all 16 lanes" \
  "$([ "$(jq '.slots|length' "$SLOTS")" = 17 ] && echo 0 || echo 1)"
ck "R3780: unprovisioned lane is unavailable with a reason" \
  "$([ "$(slotready 2)" = false ] && [ "$(slotreason 2)" = not_provisioned ] && echo 0 || echo 1)"
ck "R3780: canonical lane stays available" \
  "$([ "$(slotready 0)" = true ] && echo 0 || echo 1)"
ck "R3780: a bridge request shows as provisioning" \
  "$(mkreq 3; bash "$WRITER" >/dev/null 2>&1; [ "$(slotreason 3)" = provisioning ] && echo 0 || echo 1)"
EGRESS_EXTRA_LANES=0 bash "$WRITER" >/dev/null 2>&1
ck "R3780: EGRESS_EXTRA_LANES=0 publishes canonical only" \
  "$([ "$(jq '.slots|length' "$SLOTS")" = 1 ] && echo 0 || echo 1)"

# ── manager: success ─────────────────────────────────────────────────────
fresh
mkreq 2
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: manager provisions a requested lane" \
  "$([ "$(slotready 2)" = true ] && [ "$(calls)" = 1 ] && echo 0 || echo 1)"
ck "R3780: ready lane records provider/port/upstream" \
  "$([ "$(slot 2 | jq -r '.provider')" = opencode-x2 ] \
     && [ "$(slot 2 | jq -r '.port')" = 8102 ] \
     && [ "$(slot 2 | jq -r '.upstream')" = 'relay:10.0.2.1:443' ] && echo 0 || echo 1)"
ck "R3789: initial provisioning keeps the zero-message path probe" \
  "$(grep -qF 'rotate=0 mode=path max=0' "$STUB_CALLS" && echo 0 || echo 1)"
ck "R3780: satisfied request is removed" \
  "$([ ! -e "$REQ/lane-2.json" ] && echo 0 || echo 1)"
mkreq 2
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: already-provisioned lane never selects again" \
  "$([ "$(calls)" = 1 ] && [ ! -e "$REQ/lane-2.json" ] && echo 0 || echo 1)"

# ── manager: failure + cooldown + retry ──────────────────────────────────
fresh
mkreq 3
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: failed selection records a failure marker" \
  "$([ -e "$EGRESS_STATE_DIR/slots/3/select-failed" ] && echo 0 || echo 1)"
ck "R3780: failed lane stays unavailable with provision_failed" \
  "$([ "$(slotready 3)" = false ] && [ "$(slotreason 3)" = provision_failed ] && echo 0 || echo 1)"
ck "R3780: failed request is kept for a later retry" \
  "$([ -e "$REQ/lane-3.json" ] && echo 0 || echo 1)"
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: cooldown suppresses an immediate retry" \
  "$([ "$(calls)" = 1 ] && echo 0 || echo 1)"
# Simulate the cooldown expiring: remove the marker, next pass retries.
rm -f "$EGRESS_STATE_DIR/slots/3/select-failed"
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: retry succeeds after the cooldown expires" \
  "$([ "$(calls)" = 2 ] && [ "$(slotready 3)" = true ] && [ ! -e "$REQ/lane-3.json" ] && echo 0 || echo 1)"

# ── manager: hygiene ─────────────────────────────────────────────────────
fresh
mkreq 4
touch -d '2 hours ago' "$REQ/lane-4.json"
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: stale request is dropped without spending a selection" \
  "$([ "$(calls)" = 0 ] && [ ! -e "$REQ/lane-4.json" ] && echo 0 || echo 1)"
mkreq 0
mkreq bad
mkreq 99
bash "$MANAGER" --once >/dev/null 2>&1
ck "R3780: out-of-range/garbage request files are dropped" \
  "$([ "$(calls)" = 0 ] && [ -z "$(ls -A "$REQ")" ] && echo 0 || echo 1)"
mkdir -p "$EGRESS_STATE_DIR/slots/1"
printf 'relay:9.9.9.9:443\n' > "$EGRESS_STATE_DIR/slots/1/upstream"
bash "$WRITER" >/dev/null 2>&1
ck "R3780: existing lane 1 upstream survives a refresh" \
  "$([ "$(slotready 1)" = true ] && [ "$(slot 1 | jq -r '.upstream')" = 'relay:9.9.9.9:443' ] && echo 0 || echo 1)"
printf 'a"b\\c\td\001e\013f\177g\n' > "$EGRESS_STATE_DIR/slots/1/upstream"
bash "$WRITER" >/dev/null 2>&1
ck "R4009: publisher JSON-escapes quote/backslash/control characters" \
  "$([ "$(slot 1 | jq -r '.upstream')" = "$(printf 'a"b\\c\td\001e\013f\177g')" ] && echo 0 || echo 1)"

# ── R3789: rotate request re-selects an existing lane ────────────────────
fresh
mkreq 2
bash "$MANAGER" --once >/dev/null 2>&1
printf '{"v":1,"mode":"rotate","lane":2,"provider":"opencode-x2","from":"relay:10.0.2.1:443","sid":"ses_rotate000001"}\n' \
  > "$REQ/lane-2.json"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3789: rotate request re-selects an already provisioned lane" \
  "$([ "$(calls)" = 2 ] && [ "$(slot 2 | jq -r '.upstream')" = 'relay:10.0.2.2:443' ] && echo 0 || echo 1)"
ck "R3789: successful rotation removes the request" \
  "$([ ! -e "$REQ/lane-2.json" ] && [ -z "$(cat "$EGRESS_STATE_DIR/slots/2/select-failed" 2>/dev/null)" ] && echo 0 || echo 1)"
printf '{"v":1,"mode":"rotate","lane":2,"from":"relay:10.0.2.1:443"}\n' > "$REQ/lane-2.json"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3789: stale rotate (lane already moved) spends no selection" \
  "$([ "$(calls)" = 2 ] && [ ! -e "$REQ/lane-2.json" ] && [ "$(slot 2 | jq -r '.upstream')" = 'relay:10.0.2.2:443' ] && echo 0 || echo 1)"
printf '{"v":1,"mode":"rotate","lane":2,"from":"relay:10.0.2.2:443"}\n' > "$REQ/lane-2.json"
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3789: failed rotation keeps the request for a retry" \
  "$([ -e "$REQ/lane-2.json" ] && [ -e "$EGRESS_STATE_DIR/slots/2/select-failed" ] && echo 0 || echo 1)"

# ── R3789: quota-blocked lanes are published unavailable ─────────────────
fresh
mkdir -p "$EGRESS_STATE_DIR/slots/2" "$EGRESS_STATE_DIR/slots/3" "$EGRESS_STATE_DIR/slots/4"
printf 'relay:10.0.2.1:443\n' > "$EGRESS_STATE_DIR/slots/2/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.2.1:443","egress_ip":"10.0.2.1","direct_ip":"5.6.7.8"}\n' \
  > "$EGRESS_STATE_DIR/slots/2/exit-proxy.json"
printf 'relay:10.0.3.1:443\n' > "$EGRESS_STATE_DIR/slots/3/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.3.1:443","egress_ip":"2602:fa00::1","direct_ip":"5.6.7.8"}\n' \
  > "$EGRESS_STATE_DIR/slots/3/exit-proxy.json"
printf 'relay:10.0.4.1:443\n' > "$EGRESS_STATE_DIR/slots/4/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.4.1:443","egress_ip":"10.0.4.1","direct_ip":"5.6.7.8"}\n' \
  > "$EGRESS_STATE_DIR/slots/4/exit-proxy.json"
printf 'relay:10.0.2.1:443\n2602:fa00::/24\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
bash "$WRITER" >/dev/null 2>&1
ck "R3789: upstream in quota-blocked list publishes unavailable" \
  "$([ "$(slotready 2)" = false ] && [ "$(slotreason 2)" = quota_blocked ] && echo 0 || echo 1)"
ck "R3789: IPv6 egress under a blocked prefix publishes unavailable" \
  "$([ "$(slotready 3)" = false ] && [ "$(slotreason 3)" = quota_blocked ] && echo 0 || echo 1)"
ck "R3789: lane with a clean exit stays available" \
  "$([ "$(slotready 4)" = true ] && [ "$(slot 4 | jq -r '.upstream')" = 'relay:10.0.4.1:443' ] && echo 0 || echo 1)"
ck "R3789: canonical lane is never hidden by a quota block" \
  "$([ "$(slotready 0)" = true ] && echo 0 || echo 1)"

# ── R3789: select-extra excludes own old upstream + blocked relays ───────
EX="$TD/sel-extra"
mkdir -p "$EX"
cp "$HERE/select-extra-egress.sh" "$EX/"
cp "$HERE/egress-config-lib.sh" "$EX/egress-config-lib.sh"
cat > "$EX/egress-lib.sh" <<'LIB'
. "$(dirname "${BASH_SOURCE[0]}")/egress-config-lib.sh"
LIB
cat > "$EX/egress-rotate.sh" <<'ROT'
#!/usr/bin/env bash
set -uo pipefail
cp "$EGRESS_STATE_DIR/candidates.tsv" "$STUB_CAPTURE" 2>/dev/null || true
printf 'relay:10.0.9.9:443\n' > "$EGRESS_STATE_DIR/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.9.9:443","egress_ip":"10.0.9.9","direct_ip":"5.6.7.8"}\n' \
  > "$EGRESS_STATE_DIR/exit-proxy.json"
exit 0
ROT
chmod +x "$EX/egress-rotate.sh"
SELSTATE="$TD/selstate"
mkdir -p "$SELSTATE/slots/2" "$SELSTATE/slots/5"
printf '{"kind":"relay","upstream":"relay:1.2.3.4:443","egress_ip":"1.2.3.4","direct_ip":"5.6.7.8"}\n' \
  > "$SELSTATE/canon.json"
printf 'relay\t10.0.2.1:443\t1\nrelay\t10.0.5.1:443\t2\nrelay\t10.0.6.1:443\t3\nrelay\t10.0.7.1:443\t4\n' \
  > "$SELSTATE/candidates.tsv"
printf 'relay:10.0.2.1:443\n' > "$SELSTATE/slots/2/upstream"
printf 'relay:10.0.5.1:443\n' > "$SELSTATE/slots/5/upstream"
printf 'relay:10.0.6.1:443\n' > "$SELSTATE/quota-blocked.txt"
CAP="$TD/captured.tsv"
EGRESS_STATE_DIR="$SELSTATE" EGRESS_STATE_FILE="$SELSTATE/canon.json" EGRESS_LOCAL_PORT=8089 \
  EGRESS_CANDIDATES_FILE="$SELSTATE/candidates.tsv" EGRESS_EXTRA_LANE=2 EGRESS_EXTRA_PORT=8102 \
  EGRESS_EXTRA_PROVIDER=opencode-x2 EGRESS_EXTRA_ROTATE=1 EGRESS_EXTRA_WRITE_SLOTS=0 \
  STUB_CAPTURE="$CAP" bash "$EX/select-extra-egress.sh" >/dev/null 2>&1
ck "R3789: rotation skips own old upstream, other lanes, and quota-blocked relays" \
  "$([ "$(cat "$CAP" 2>/dev/null)" = "$(printf 'relay\t10.0.7.1:443\t4')" ] && echo 0 || echo 1)"
: > "$CAP"
printf 'relay:10.0.2.1:443\n' > "$SELSTATE/slots/2/upstream"
EGRESS_STATE_DIR="$SELSTATE" EGRESS_STATE_FILE="$SELSTATE/canon.json" EGRESS_LOCAL_PORT=8089 \
  EGRESS_CANDIDATES_FILE="$SELSTATE/candidates.tsv" EGRESS_EXTRA_LANE=2 EGRESS_EXTRA_PORT=8102 \
  EGRESS_EXTRA_PROVIDER=opencode-x2 EGRESS_EXTRA_WRITE_SLOTS=0 \
  STUB_CAPTURE="$CAP" bash "$EX/select-extra-egress.sh" >/dev/null 2>&1
ck "R3789: non-rotate selection keeps the old own-upstream behavior" \
  "$(grep -qF 'relay	10.0.2.1:443' "$CAP" && echo 0 || echo 1)"

# ── R3803: idle quota-blocked lanes are pre-rotated ──────────────────────
fresh
seed_lane 2 relay:10.0.2.1:443 10.0.2.1
printf 'relay:10.0.2.1:443\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
bash "$WRITER" >/dev/null 2>&1
ck "R3803: blocked idle lane starts unavailable" \
  "$([ "$(slotreason 2)" = quota_blocked ] && echo 0 || echo 1)"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: patrol pre-rotates an idle quota-blocked lane" \
  "$([ "$(calls)" = 1 ] && grep -qF 'rotate=1' "$STUB_CALLS" \
     && [ "$(slot 2 | jq -r '.upstream')" = 'relay:10.0.2.2:443' ] && echo 0 || echo 1)"
ck "R3803: pre-rotated lane is available again" \
  "$([ "$(slotready 2)" = true ] && echo 0 || echo 1)"
ck "R3803: patrol verifies the replacement with a real zengate 200" \
  "$(grep -qF 'rotate=1 mode=zengate max=9' "$STUB_CALLS" && echo 0 || echo 1)"

fresh
seed_lane 2 relay:10.0.2.1:443 10.0.2.1
seed_lane 3 relay:10.0.3.1:443 10.0.3.1
printf 'relay:10.0.2.1:443\nrelay:10.0.3.1:443\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: one lane per patrol pass, lowest lane first" \
  "$([ "$(calls)" = 1 ] && [ "$(slot 2 | jq -r '.upstream')" = 'relay:10.0.2.2:443' ] \
     && [ "$(slot 3 | jq -r '.upstream')" = 'relay:10.0.3.1:443' ] && echo 0 || echo 1)"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: next pass rotates the next blocked lane" \
  "$([ "$(calls)" = 2 ] && [ "$(slot 3 | jq -r '.upstream')" = 'relay:10.0.3.2:443' ] && echo 0 || echo 1)"

fresh
seed_lane 4 relay:10.0.4.1:443 10.0.4.1
printf 'relay:10.0.4.1:443\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
claim_lane 4
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: a fresh claim suppresses patrol" \
  "$([ "$(calls)" = 0 ] && [ "$(slot 4 | jq -r '.upstream')" = 'relay:10.0.4.1:443' ] && echo 0 || echo 1)"
touch -d '20 minutes ago' "$RUNNER_TEMP/exit-lanes/lane-4.json"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: a stale claim counts as idle" \
  "$([ "$(calls)" = 1 ] && [ "$(slot 4 | jq -r '.upstream')" = 'relay:10.0.4.2:443' ] && echo 0 || echo 1)"

fresh
seed_lane 5 relay:10.0.5.1:443 10.0.5.1
printf 'relay:10.0.5.1:443\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
printf 'relay:10.0.5.2:443\n' >> "$EGRESS_STATE_DIR/quota-blocked.txt"
bash "$WRITER" >/dev/null 2>&1
ck "R3803: replacement exit can still publish as blocked" \
  "$([ "$(slotreason 5)" = quota_blocked ] && echo 0 || echo 1)"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: per-lane cooldown stops an immediate second rotation" \
  "$([ "$(calls)" = 1 ] && echo 0 || echo 1)"
rm -f "$EGRESS_STATE_DIR/slots/5/last-rotate"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: patrol rotates again after the cooldown expires" \
  "$([ "$(calls)" = 2 ] && echo 0 || echo 1)"

fresh
seed_lane 6 relay:10.0.6.1:443 10.0.6.1
printf 'relay:10.0.6.1:443\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: failed pre-rotation keeps the blocked lane visible" \
  "$([ "$(calls)" = 1 ] && [ "$(slot 6 | jq -r '.upstream')" = 'relay:10.0.6.1:443' ] \
     && [ "$(slotreason 6)" = quota_blocked ] && [ "$(slotready 6)" = false ] && echo 0 || echo 1)"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: failure cooldown suppresses an immediate patrol retry" \
  "$([ "$(calls)" = 1 ] && echo 0 || echo 1)"
rm -f "$EGRESS_STATE_DIR/slots/6/select-failed"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: patrol retries after the failure cooldown" \
  "$([ "$(calls)" = 2 ] && [ "$(slot 6 | jq -r '.upstream')" = 'relay:10.0.6.2:443' ] && echo 0 || echo 1)"

fresh
seed_lane 7 relay:10.0.7.1:443 10.0.7.1
printf 'relay:10.0.7.1:443\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
printf '{"v":1,"mode":"rotate","lane":7,"provider":"opencode-x7","from":"relay:10.0.7.1:443","sid":"ses_rotate000007"}\n' \
  > "$REQ/lane-7.json"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: an explicit request wins over patrol (single selection)" \
  "$([ "$(calls)" = 1 ] && [ ! -e "$REQ/lane-7.json" ] \
     && [ "$(slot 7 | jq -r '.upstream')" = 'relay:10.0.7.2:443' ] && echo 0 || echo 1)"
ck "R3803: an explicit rotation also requires a real zengate 200" \
  "$(grep -qF 'rotate=1 mode=zengate max=9' "$STUB_CALLS" && echo 0 || echo 1)"

fresh
seed_lane 8 relay:10.0.8.1:443 2602:fa00::1
printf '2602:fa00::/24\n' > "$EGRESS_STATE_DIR/quota-blocked.txt"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3803: idle lane under a blocked IPv6 prefix is pre-rotated" \
  "$([ "$(calls)" = 1 ] && [ "$(slot 8 | jq -r '.upstream')" = 'relay:10.0.8.2:443' ] && echo 0 || echo 1)"


# ── R3968: rotate failures keep lane state and retry quickly ────────────────
fresh
seed_lane 9 relay:10.0.9.1:443 10.0.9.1
bash "$WRITER" >/dev/null 2>&1
printf '{"v":1,"mode":"rotate","lane":9,"provider":"opencode-x9","from":"relay:10.0.9.1:443","sid":"ses_rotate000009"}\n' \
  > "$REQ/lane-9.json"
STUB_SELECT_MODE=fail bash "$MANAGER" --once >/dev/null 2>&1
ck "R3968: failed rotation keeps upstream/state for the next retry" \
  "$([ "$(head -n 1 "$EGRESS_STATE_DIR/slots/9/upstream")" = 'relay:10.0.9.1:443' ] \
     && [ -s "$EGRESS_STATE_DIR/slots/9/exit-proxy.json" ] && echo 0 || echo 1)"
ck "R3968: failed rotation publishes the lane unavailable as provision_failed" \
  "$([ "$(slotready 9)" = false ] && [ "$(slotreason 9)" = provision_failed ] && echo 0 || echo 1)"
ck "R3968: failed rotation keeps the request queued" \
  "$([ -e "$REQ/lane-9.json" ] && [ -e "$EGRESS_STATE_DIR/slots/9/select-failed" ] && echo 0 || echo 1)"
# 10s old: past the 3s rotate retry cooldown, still inside the legacy 300s one.
touch -d '10 seconds ago' "$EGRESS_STATE_DIR/slots/9/select-failed"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3968: explicit rotate retries after 3s cooldown instead of waiting 5m" \
  "$([ "$(calls)" = 2 ] && [ "$(slot 9 | jq -r '.upstream')" = 'relay:10.0.9.2:443' ] \
     && [ "$(slotready 9)" = true ] && [ ! -e "$REQ/lane-9.json" ] && echo 0 || echo 1)"
ck "R3968: retried rotation still uses the real zengate probe" \
  "$(tail -n 1 "$STUB_CALLS" | grep -qF 'rotate=1 mode=zengate' && echo 0 || echo 1)"

# The incident lost lane state on failure and the next pass downgraded the
# rotate request to zero-message provisioning (mode=path). R3968 keeps rotate=1.
fresh
mkreq 10
printf '{"v":1,"mode":"rotate","lane":10,"provider":"opencode-x10","from":"relay:10.0.10.1:443","sid":"ses_rotate000010"}\n' \
  > "$REQ/lane-10.json"
STUB_SELECT_MODE=rotate bash "$MANAGER" --once >/dev/null 2>&1
ck "R3968: rotate request with missing state still probes with rotate=1" \
  "$(grep -qF 'lane=10' "$STUB_CALLS" \
     && grep -F 'lane=10' "$STUB_CALLS" | grep -qF 'rotate=1 mode=zengate max=9' && echo 0 || echo 1)"

# Loop tick + immediate publish: old manager slept 5s between ticks.
fresh
STUB_SELECT_MODE=ok EGRESS_POOL_PATROL=0 bash "$MANAGER" > "$TD/loop.log" 2>&1 &
mpid=$!
for _ in $(seq 1 40); do [ -s "$SLOTS" ] && break; sleep 0.05; done
t0=$(date +%s%N)
mkreq 11
loop_ok=0
for _ in $(seq 1 35); do
  if [ "$(slotready 11)" = true ]; then loop_ok=1; break; fi
  sleep 0.1
done
t1=$(date +%s%N)
loop_ms=$(( (t1 - t0) / 1000000 ))
kill "$mpid" 2>/dev/null || true
wait "$mpid" 2>/dev/null || true
[ "$loop_ok" = 1 ]
ck "R3968: loop manager picks up a fresh request on the 1s tick" $?
[ "$loop_ms" -lt 3000 ]
ck "R3968: fresh request provisions within 3s (${loop_ms}ms; old 5s tick would miss)" $?
kill "$(cat "$EGRESS_STATE_DIR/exit-pool-manager.pid" 2>/dev/null | awk '{print $1}')" 2>/dev/null || true

# ── R3968: select-extra merges root + slot quota lists, keeps state on fail ─
QS="$TD/qmerge"
mkdir -p "$QS/egress/slots/2" "$QS/home/.config/opencode"
printf '{"kind":"relay","upstream":"relay:1.2.3.4:443","egress_ip":"1.2.3.4","direct_ip":"5.6.7.8"}\n' \
  > "$QS/egress/canon.json"
printf 'relay\t10.0.5.1:443\t1\nrelay\t10.0.5.2:443\t2\nrelay\t10.0.5.3:443\t3\nrelay\t10.0.5.4:443\t4\n' \
  > "$QS/egress/candidates.tsv"
printf 'relay:10.0.5.1:443\n' > "$QS/egress/quota-blocked.txt"
printf 'relay:10.0.5.3:443\n' > "$QS/egress/slots/2/quota-blocked.txt"
printf 'relay:10.0.5.2:443\n' > "$QS/egress/slots/2/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.5.2:443","egress_ip":"10.0.5.2","direct_ip":"5.6.7.8"}\n' \
  > "$QS/egress/slots/2/exit-proxy.json"
QCAP="$QS/captured.tsv"
HOME="$QS/home" RUNNER_TEMP="$QS/rt" EGRESS_STATE_DIR="$QS/egress" \
  EGRESS_STATE_FILE="$QS/egress/canon.json" EGRESS_LOCAL_PORT=8089 \
  EGRESS_CANDIDATES_FILE="$QS/egress/candidates.tsv" EGRESS_EXTRA_LANE=2 \
  EGRESS_EXTRA_PORT=8102 EGRESS_EXTRA_PROVIDER=opencode-x2 \
  EGRESS_EXTRA_ROTATE=1 EGRESS_EXTRA_WRITE_SLOTS=0 STUB_CAPTURE="$QCAP" \
  bash "$EX/select-extra-egress.sh" >/dev/null 2>&1
ck "R3968: select-extra filters both root and slot-local quota lists" \
  "$([ "$(cat "$QCAP" 2>/dev/null)" = "$(printf 'relay\t10.0.5.4:443\t4')" ] && echo 0 || echo 1)"

FX="$TD/sel-fail"
mkdir -p "$FX/scripts" "$FX/egress/slots/2" "$FX/home/.config/opencode"
cp "$HERE/select-extra-egress.sh" "$FX/scripts/"
cp "$HERE/egress-config-lib.sh" "$FX/scripts/egress-config-lib.sh"
cat > "$FX/scripts/egress-lib.sh" <<'LIB'
. "$(dirname "${BASH_SOURCE[0]}")/egress-config-lib.sh"
LIB
cat > "$FX/scripts/egress-rotate.sh" <<'ROT'
#!/usr/bin/env bash
exit 2
ROT
chmod +x "$FX/scripts/egress-rotate.sh"
printf '{"kind":"relay","upstream":"relay:1.2.3.4:443","egress_ip":"1.2.3.4","direct_ip":"5.6.7.8"}\n' \
  > "$FX/egress/canon.json"
printf 'relay\t10.0.6.1:443\t1\n' > "$FX/egress/candidates.tsv"
printf 'relay:10.0.6.2:443\n' > "$FX/egress/slots/2/upstream"
printf '{"kind":"relay","upstream":"relay:10.0.6.2:443","egress_ip":"10.0.6.2","direct_ip":"5.6.7.8"}\n' \
  > "$FX/egress/slots/2/exit-proxy.json"
cp "$FX/egress/slots/2/upstream" "$FX/upstream.before"
cp "$FX/egress/slots/2/exit-proxy.json" "$FX/state.before"
HOME="$FX/home" RUNNER_TEMP="$FX/rt" EGRESS_STATE_DIR="$FX/egress" \
  EGRESS_STATE_FILE="$FX/egress/canon.json" EGRESS_LOCAL_PORT=8089 \
  EGRESS_CANDIDATES_FILE="$FX/egress/candidates.tsv" EGRESS_EXTRA_LANE=2 \
  EGRESS_EXTRA_PORT=8102 EGRESS_EXTRA_PROVIDER=opencode-x2 \
  EGRESS_EXTRA_ROTATE=1 EGRESS_PROBE_MODEL=mock \
  bash "$FX/scripts/select-extra-egress.sh" >/dev/null 2>&1
fxrc=$?
[ "$fxrc" -ne 0 ] \
  && cmp -s "$FX/egress/slots/2/upstream" "$FX/upstream.before" \
  && cmp -s "$FX/egress/slots/2/exit-proxy.json" "$FX/state.before"
ck "R3968: failed select-extra rotation preserves upstream and exit state" $?
fxout="$FX/home/.config/opencode/exit-slots.json"
[ -s "$fxout" ] && [ "$(jq -r '.slots[] | select(.lane==2) | .available' "$fxout")" = false ] \
  && [ "$(jq -r '.slots[] | select(.lane==2) | .upstream' "$fxout")" = 'relay:10.0.6.2:443' ]
ck "R3968: failed select-extra rotation publishes the lane unavailable with its old upstream" $?

if [ "$fail" -ne 0 ]; then
  echo "exit-pool: FAIL"
  exit 1
fi
echo "exit-pool: PASS ($total checks)"
