#!/usr/bin/env bash
# R3945: offline regression for the primary-Bot `/start` CI wake signal.
#
# The helper is driven with a fake curl and real JSON bodies. It must only match
# /start from an allowed chat, must use a non-consuming negative-offset peek,
# and must fail closed on bad credentials/HTTP/network/JSON. Static wiring checks
# lock the watchdog order: no poll while a run is live; poll before the pause and
# cancelled holds; workflow-disabled and budget gates still precede dispatch.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/tg-start-wake.sh"
WD="$HERE/../workflows/watchdog.yml"
WF="$HERE/../workflows/iterate.yml"
fail=0
total=0
ck() {
  total=$((total + 1))
  if [ "$2" -eq 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi
}
TD="$(mktemp -d "${TMPDIR:-/tmp}/tg-start-wake.XXXXXX")"
trap 'rm -rf "$TD"' EXIT
mkdir -p "$TD/bin"
cat > "$TD/bin/curl" <<'FAKE'
#!/usr/bin/env bash
out=""; url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="${2:-}"; shift 2 ;;
    --max-time|-w) shift 2 ;;
    -sS) shift ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "${CURL_LOG:?}"
[ "${FAKE_NET_FAIL:-0}" = "1" ] && exit 7
[ -n "$out" ] && cp "${FAKE_BODY:?}" "$out"
printf '%s' "${FAKE_HTTP:-200}"
FAKE
chmod +x "$TD/bin/curl"
LOG="$TD/curl.log"
body() { printf '%s\n' "$1" > "$TD/body"; }
run() {
  : > "$LOG"
  out=$(PATH="$TD/bin:$PATH" \
    TG_API_BASE="https://api.telegram.org" \
    TG_BOT_TOKEN="${TOKEN-111:test-token}" \
    TG_ALLOWED_CHAT="${ALLOWED-8104398008}" \
    TG_PUSH_CHAT="${PUSH-}" \
    FAKE_BODY="$TD/body" FAKE_HTTP="${HTTP-200}" \
    FAKE_NET_FAIL="${NET_FAIL-0}" CURL_LOG="$LOG" \
    bash "$S" 2>&1)
  rc=$?
}
has() { printf '%s\n' "$out" | grep -qxF "$1"; }

[ -x "$S" ] && ck "helper is executable" 0 || ck "helper is executable" 1
[ -f "$WD" ] && [ -f "$WF" ] && ck "workflows exist" 0 || ck "workflows exist" 1

# --- positive matches --------------------------------------------------------
body '{"ok":true,"result":[{"update_id":42,"message":{"chat":{"id":8104398008},"text":"/start"}}]}'
run
ck "allowed private chat /start wakes (rc=0)" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
ck "allowed private chat /start reports wake=true" "$(has 'wake=true' && echo 0 || echo 1)"
ck "helper uses a negative-offset non-consuming peek" "$(grep -q 'offset=-20&limit=20&timeout=0' "$LOG" && ! grep -Eq 'offset=[0-9]' "$LOG" && echo 0 || echo 1)"
ck "helper only asks for message updates" "$(grep -q 'allowed_updates=%5B%22message%22%5D' "$LOG" && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":43,"message":{"chat":{"id":-100123,"username":"ci_ops"},"text":"/start@CI_bot"}}]}'
ALLOWED='8104398008,-100123' run
ck "group /start@bot from allowed numeric chat wakes" "$([ "$rc" -eq 0 ] && has 'wake=true' && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":44,"message":{"chat":{"id":-100123,"username":"ci_ops"},"text":"/start menu"}}]}'
ALLOWED='@ci_ops' run
ck "/start payload and @username allowlist match" "$([ "$rc" -eq 0 ] && has 'wake=true' && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":41,"message":{"chat":{"id":8104398008},"text":"/start"}},{"update_id":42,"message":{"chat":{"id":8104398008},"text":"hello"}}]}'
run
ck "finds an older /start among recent pending updates" "$([ "$rc" -eq 0 ] && has 'wake=true' && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":45,"message":{"chat":{"id":8104398008},"text":"/started"}}]}'
run
ck "/started is not mistaken for /start" "$([ "$rc" -eq 0 ] && has 'wake=false' && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":46,"message":{"chat":{"id":999},"text":"/start"}}]}'
run
ck "unauthorized chat is ignored" "$([ "$rc" -eq 0 ] && has 'wake=false' && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":47,"callback_query":{"id":"cb","from":{"id":8104398008}}}]}'
run
ck "non-message updates do not wake" "$([ "$rc" -eq 0 ] && has 'wake=false' && echo 0 || echo 1)"

body '{"ok":true,"result":[]}'
run
ck "empty queue is a clean wake=false" "$([ "$rc" -eq 0 ] && has 'wake=false' && echo 0 || echo 1)"

# --- allowlist precedence ----------------------------------------------------
body '{"ok":true,"result":[{"update_id":48,"message":{"chat":{"id":8104398008},"text":"/start"}}]}'
ALLOWED='' PUSH='8104398008' run
ck "TG_PUSH_CHAT is only a fallback when the allowlist is absent" "$([ "$rc" -eq 0 ] && has 'wake=true' && echo 0 || echo 1)"

body '{"ok":true,"result":[{"update_id":49,"message":{"chat":{"id":8104398008},"text":"/start"}}]}'
ALLOWED='999' PUSH='8104398008' run
ck "a configured allowlist is not widened by TG_PUSH_CHAT" "$([ "$rc" -eq 0 ] && has 'wake=false' && echo 0 || echo 1)"

# --- fail closed -------------------------------------------------------------
body '{"ok":true,"result":[]}'
TOKEN='' run
ck "missing bot token is an error, not a wake" "$([ "$rc" -ne 0 ] && has 'error=missing_bot_token' && ! has 'wake=true' && echo 0 || echo 1)"
ALLOWED='' PUSH='' run
ck "missing allowlist is an error, not a wake" "$([ "$rc" -ne 0 ] && has 'error=missing_allowed_chat' && ! has 'wake=true' && echo 0 || echo 1)"
HTTP=500 run
ck "HTTP failure is an error, not a wake" "$([ "$rc" -ne 0 ] && has 'error=http_500' && ! has 'wake=true' && echo 0 || echo 1)"
NET_FAIL=1 run
ck "network failure is an error, not a wake" "$([ "$rc" -ne 0 ] && has 'error=network' && ! has 'wake=true' && echo 0 || echo 1)"
body '{not-json'
run
ck "invalid JSON is an error, not a wake" "$([ "$rc" -ne 0 ] && has 'error=invalid_json' && ! has 'wake=true' && echo 0 || echo 1)"
body '{"ok":false,"description":"Unauthorized"}'
run
ck "Telegram ok=false is an error, not a wake" "$([ "$rc" -ne 0 ] && has 'error=telegram_not_ok' && ! has 'wake=true' && echo 0 || echo 1)"

# --- workflow wiring ---------------------------------------------------------
python3 - "$WD" "$WF" <<'PY'
import sys

wd = open(sys.argv[1], encoding="utf-8").read()
wf = open(sys.argv[2], encoding="utf-8").read()
checks = []
checks.append(("watchdog passes primary bot credentials to the wake step",
               all(x in wd for x in (
                   "TG_BOT_TOKEN: ${{ secrets.TG_BOT_TOKEN }}",
                   "TG_ALLOWED_CHAT: ${{ secrets.TG_ALLOWED_CHAT }}",
                   "TG_PUSH_CHAT: ${{ secrets.TG_PUSH_CHAT }}"))))
checks.append(("watchdog invokes the wake helper", "tg-start-wake.sh" in wd))
checks.append(("wake poll happens only after the live-run check",
               wd.index("live=$(gh run list") < wd.index("tg-start-wake.sh")))
checks.append(("wake poll happens before the pause and cancelled holds",
               wd.index("tg-start-wake.sh") < wd.index('paused=$(gh variable get CI_LOOP_PAUSED')
               and wd.index("tg-start-wake.sh") < wd.index('latest=$(gh run list')))
checks.append(("pause/cancel checks are conditional on wake=false",
               'if [ "$wake" != "true" ]; then' in wd
               and wd.index('if [ "$wake" != "true" ]; then') < wd.index('paused=$(gh variable get CI_LOOP_PAUSED')))
checks.append(("workflow-disabled gate still precedes dispatch",
               wd.index('state=$(gh workflow list') < wd.index('gh workflow run iterate.yml')))
checks.append(("budget gate uses the selected mode and still precedes dispatch",
               'run-budget.sh check --mode "$budget_mode" --repo "$repo"' in wd
               and wd.index('run-budget.sh check --mode "$budget_mode" --repo "$repo"') < wd.index('gh workflow run iterate.yml')))
checks.append(("dispatch remains a manual workflow_dispatch on main with source marker",
               'gh workflow run iterate.yml -f resume=true -f "start_source=$dispatch_src" --ref main --repo "$repo"' in wd))
checks.append(("/start wake is a user start and normal watchdog dispatch is auto",
               'budget_mode="auto"' in wd and 'dispatch_src="auto"' in wd
               and 'if [ "$wake" = "true" ]; then' in wd
               and 'budget_mode="user"' in wd and 'dispatch_src="user"' in wd
               and wd.index('dispatch_src="user"') < wd.index('gh workflow run iterate.yml')))
checks.append(("/start wake gets the 30m user gate and normal tick the 90m auto gate",
               'CI_RUN_BUDGET_AUTO_MIN_START_SECONDS' in wd
               and 'CI_RUN_BUDGET_USER_MIN_START_SECONDS' in wd
               and 'CI_RUN_BUDGET_LIMIT_SECONDS: ${{ vars.CI_RUN_BUDGET_LIMIT_SECONDS }}' in wd
               and 'CI_RUN_BUDGET_AUTO_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_AUTO_MIN_START_SECONDS }}' in wd
               and 'CI_RUN_BUDGET_USER_MIN_START_SECONDS: ${{ vars.CI_RUN_BUDGET_USER_MIN_START_SECONDS }}' in wd
               and 'vars.CI_RUN_BUDGET_LIMIT_SECONDS ||' not in wd))
checks.append(("self-test is registered in iterate.yml with a wall-clock cap",
               'timeout 300 bash .github/scripts/tg-start-wake.test.sh' in wf))
checks.append(("R3978: watchdog auto dispatch checks automatic start window before budget and dispatch",
               'if [ "$dispatch_src" = "auto" ]; then' in wd
               and "start-window.sh" in wd
               and wd.index('if [ "$dispatch_src" = "auto" ]; then') < wd.index('run-budget.sh check --mode "$budget_mode" --repo "$repo"')
               and wd.index('run-budget.sh check --mode "$budget_mode" --repo "$repo"') < wd.index('gh workflow run iterate.yml')
               and "outside automatic start window (${wwin:-window unknown}); watchdog will retry later" in wd
               and "CI_AUTO_START_WINDOW_CST: ${{ vars.CI_AUTO_START_WINDOW_CST }}" in wd
               and "vars.CI_AUTO_START_WINDOW_CST ||" not in wd
               and "start-window.sh missing; skipping automatic dispatch (fail-closed)" in wd))
checks.append(("R3978: /start wake is a user start bypassing only the start-window gate",
               'dispatch_src="user"' in wd
               and wd.index('if [ "$wake" = "true" ]; then') < wd.index('if [ "$dispatch_src" = "auto" ]; then')
               and 'bypassing the automatic start-window gate (budget gate still applies)' in wd))
for name, cond in checks:
    print(("PASS" if cond else "FAIL") + "  " + name)
sys.exit(0 if all(c for _, c in checks) else 1)
PY
pyrc=$?
total=$((total + 1))
[ "$pyrc" -eq 0 ] || fail=1

echo
if [ "$fail" -ne 0 ]; then echo "tg-start-wake: FAIL ($total checks)"; exit 1; fi
echo "tg-start-wake: PASS ($total checks)"
