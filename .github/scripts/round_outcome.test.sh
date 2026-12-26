#!/usr/bin/env bash
# R4067: unified schema-v1 Round Outcome contract + legacy migration tests.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
RO="$HERE/round_outcome.py"
TD="$(mktemp -d "${TMPDIR:-/tmp}/round-outcome.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
fail=0
ck() { if [ "$2" -eq 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }
has() { printf '%s\n' "$1" | grep -qF -- "$2"; }

[ -f "$RO" ] && ck "round_outcome.py exists" 0 || ck "round_outcome.py exists" 1

mkdir -p "$TD/art" "$TD/home/.config/opencode"
printf '10\n' > "$TD/art/round-200-count"
: > "$TD/art/round-had-success"
cat > "$TD/art/round-end.json" <<'EOF'
{"reason":"3 consecutive errors (last=provider.free-limit); anonymous free quota is egress-IP-scoped","success":true,"source":"error-streak","provider":"opencode-x6","extraExit":true}
EOF
cat > "$TD/home/.config/opencode/quota-429-evidence.json" <<'EOF'
{"sessions":{"ses_d527abcdef0123456789":{"streak":7,"first429At":1798261000000,"last429At":1798262000000,"provider":"opencode-x6","lane":6,"upstream":"relay:1.2.3.4:443","egress_ip":"1.2.3.4","run":"51888052550"},"ses_other0000000000000000":{"streak":1,"provider":"opencode","lane":0,"upstream":"relay:5.6.7.8:443","egress_ip":"5.6.7.8","run":"51888052550"}}}
EOF
cat > "$TD/home/.config/opencode/exit-proxy.json" <<'EOF'
{"kind":"relay","upstream":"relay:5.6.7.8:443","egress_ip":"5.6.7.8"}
EOF

# Replay the 51888052550 quiet-accident artifacts: sticky success=true and
# healthy_turn_count=10 must NOT turn a quota-forced termination into healthy.
out=$(python3 "$RO" build-legacy --out "$TD/outcome.json" \
  --artifacts-dir "$TD/art" --home "$TD/home" --run-id 51888052550 --now 1798262000 \
  --outcome success --watcher-stop true \
  --watcher-reason 'auto-continue: 3 consecutive errors (last=provider.free-limit)' \
  --round-success true --round-200-count 10 --round-end-extra true --exit-code 0 2>&1)
rc=$?
ck "replay build-legacy succeeds" "$rc"
ck "replay terminal is quota_free_limit" "$(has "$out" 'terminal=quota_free_limit' && echo 0 || echo 1)"
ck "replay success marker is normalized false" "$(has "$out" 'success=False' && echo 0 || echo 1)"
ck "replay preserves healthy count separately" "$(has "$out" 'had_healthy_turn=True' && has "$out" 'healthy_turn_count=10' && echo 0 || echo 1)"
ck "replay scope is lane 6 / opencode-x6" "$(has "$out" 'scope=lane' && has "$out" 'provider=opencode-x6' && has "$out" 'lane=6' && echo 0 || echo 1)"
ck "replay public summary redacts session id" "$(has "$out" 'session=ses_d527…' && ! has "$out" 'ses_d527abcdef' && echo 0 || echo 1)"
pyout=$(python3 - "$TD/outcome.json" <<'PY'
import json,sys
o=json.load(open(sys.argv[1]))
assert o["session_id"]=="ses_d527abcdef0123456789", o["session_id"]
assert o["scope"]=="lane" and o["lane"]==6 and o["provider"]=="opencode-x6"
assert o["terminal"]=="quota_free_limit" and o["success"] is False
assert o["had_healthy_turn"] is True and o["healthy_turn_count"]==10
assert o["route_lease_id"].startswith("lease_lane_l6_opencode-x6_")
assert o["upstream"]=="relay:1.2.3.4:443" and o["exit_ip"]=="1.2.3.4"
assert o["outcome_id"].startswith("out_") and len(o["outcome_id"])>16
assert o["round_success_legacy"] is True and o["round_end_extra"] is True
print("OK")
PY
)
[ "$pyout" = OK ] && ck "outcome JSON has complete structured identities" 0 || ck "outcome JSON has complete structured identities" 1

# Deterministic outcome id on replay with same ended_at (existing file).
first_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["outcome_id"])' "$TD/outcome.json")
cp "$TD/outcome.json" "$TD/existing.json"
out2=$(python3 "$RO" build-legacy --out "$TD/outcome.json" --existing "$TD/existing.json" \
  --artifacts-dir "$TD/art" --home "$TD/home" --run-id 51888052550 --now 1798262999 \
  --outcome success --watcher-stop true --watcher-reason 'auto-continue: 3 consecutive errors (last=provider.free-limit)' \
  --round-success true --round-200-count 10 --exit-code 0 2>&1)
second_id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["outcome_id"])' "$TD/outcome.json")
ck "existing valid outcome keeps identity across retry" "$([ "$first_id" = "$second_id" ] && echo 0 || echo 1)"

# Strict validation: truncation/unknown terminal/missing lease fail closed.
python3 - "$TD" <<'PY'
import copy,json,sys
d=sys.argv[1]
base=json.load(open(d+"/outcome.json"))
cases={
 "truncated_session": lambda o: o.update(session_id="ses_d527…"),
 "unknown_terminal": lambda o: o.update(terminal="reboot_forever"),
 "missing_lease": lambda o: o.pop("route_lease_id"),
 "bool_lane": lambda o: o.update(lane=True),
 "bad_count": lambda o: o.update(healthy_turn_count=-1),
}
for name,mut in cases.items():
    o=copy.deepcopy(base); mut(o)
    json.dump(o,open(f"{d}/{name}.json","w"))
PY
for c in truncated_session unknown_terminal missing_lease bool_lane bad_count; do
  python3 "$RO" validate --file "$TD/$c.json" >/dev/null 2>&1
  rc=$?
  ck "invalid outcome rejected: $c" "$([ "$rc" -ne 0 ] && echo 0 || echo 1)"
done

# Contract normalization: even if an artifact carries an inconsistent success
# flag, canonicalization derives success only from terminal == healthy.
python3 - "$TD" <<'PY'
import json,sys
d=sys.argv[1]
o=json.load(open(d+"/outcome.json"))
o["success"]=True
json.dump(o,open(d+"/success-mismatch.json","w"))
PY
out=$(python3 "$RO" validate --file "$TD/success-mismatch.json" 2>&1)
ck "canonicalize enforces success only for healthy terminal" \
  "$(has "$out" 'terminal=quota_free_limit' && has "$out" 'success=False' && echo 0 || echo 1)"

# Invalid plugin outcome exists: build-legacy must not overwrite/paper over it.
cp "$TD/truncated_session.json" "$TD/bad-existing.json"
python3 "$RO" build-legacy --out "$TD/bad-existing.json" --existing "$TD/bad-existing.json" \
  --artifacts-dir "$TD/art" --home "$TD/home" --run-id 1 --now 1 >/dev/null 2>&1
rc=$?
ck "invalid existing outcome fails closed without rewrite" "$([ "$rc" -ne 0 ] && python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$TD/bad-existing.json" && echo 0 || echo 1)"

# Healthy completion keeps success=true and sticky boolean out of terminal logic.
mkdir -p "$TD/healthy/art"
printf '12\n' > "$TD/healthy/art/round-200-count"
: > "$TD/healthy/art/round-had-success"
out=$(python3 "$RO" build-legacy --out "$TD/healthy/outcome.json" --artifacts-dir "$TD/healthy/art" \
  --home "$TD/home" --run-id 2 --now 1000 --outcome success --round-200-count 12 --exit-code 0 2>&1)
ck "healthy outcome validates as healthy" "$(has "$out" 'terminal=healthy' && has "$out" 'success=True' && echo 0 || echo 1)"

# Quota without healthy turns: budget_timeout maps to explicit bounded retry
# terminal, never healthy, and preserves had_healthy_turn=false.
out=$(python3 "$RO" build-legacy --out "$TD/timeout/outcome.json" --artifacts-dir "$TD/empty-art" \
  --home "$TD/home" --run-id 3 --now 1000 --outcome success --budget-timeout true --exit-code 0 2>&1)
ck "budget timeout normalizes to non-healthy internal_error" "$(has "$out" 'terminal=internal_error' && has "$out" 'success=False' && echo 0 || echo 1)"

# Runner-level terminal facts override a stale/optimistic plugin outcome:
# a quota-forced watcher stop can never remain healthy because the plugin said
# so, and an explicit deadline ends as budget_timeout, not the earlier file.
cp "$TD/healthy/outcome.json" "$TD/override-healthy.json"
out=$(python3 "$RO" build-legacy --out "$TD/override-healthy.json" --existing "$TD/override-healthy.json" \
  --artifacts-dir "$TD/healthy/art" --home "$TD/home" --run-id 4 --now 2000 \
  --outcome success --watcher-stop true \
  --watcher-reason 'auto-continue: 3 consecutive errors (last=provider.free-limit)' \
  --round-success true --round-200-count 12 --exit-code 0 2>&1)
ck "quota watcher stop overrides an optimistic healthy outcome" \
  "$(has "$out" 'terminal=quota_free_limit' && has "$out" 'success=False' && has "$out" 'healthy_turn_count=12' && echo 0 || echo 1)"

cp "$TD/outcome.json" "$TD/override-quota.json"
out=$(python3 "$RO" build-legacy --out "$TD/override-quota.json" --existing "$TD/override-quota.json" \
  --artifacts-dir "$TD/art" --home "$TD/home" --run-id 51888052550 --now 2100 \
  --outcome success --budget-timeout true --exit-code 0 2>&1)
ck "budget timeout overrides an earlier quota outcome with explicit code" \
  "$(has "$out" 'terminal=internal_error' && has "$out" 'error_code=budget_timeout' && has "$out" 'success=False' && echo 0 || echo 1)"

if [ "$fail" -ne 0 ]; then echo "round-outcome: FAIL"; exit 1; fi
echo "round-outcome: PASS"
