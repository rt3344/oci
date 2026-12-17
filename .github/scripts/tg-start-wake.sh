#!/usr/bin/env bash
# R3945: non-consuming Telegram peek used by the CI watchdog.
#
# When the loop is stopped (paused/cancelled), no bridge is polling the primary
# bot, so an operator /start would otherwise never be seen. The watchdog calls
# this helper only after proving no iterate run is in flight. A negative
# getUpdates offset is a read-only peek: it returns recent updates without
# advancing/confirming the bridge's offset, so normal messages are not lost.
#
# Output: `wake=true` when a `/start` (optionally `/start@bot` or `/start arg`)
# from an allowed chat is among the recent updates; otherwise `wake=false`.
# Exit 0 is a completed decision. Missing credentials, HTTP/network/JSON
# failures exit non-zero so the caller can log a warning and fall back to its
# normal rules (fail closed: never wake on an unverified signal).
set -uo pipefail

TOKEN="${TG_BOT_TOKEN:-}"
ALLOWED="${TG_ALLOWED_CHAT:-}"
# TG_ALLOWED_CHAT is authoritative. TG_PUSH_CHAT is only a fallback for the
# primary chat when the allowlist secret is absent (the bridge itself requires
# TG_ALLOWED_CHAT, so this does not widen authorization in normal operation).
if [ -z "$ALLOWED" ]; then ALLOWED="${TG_PUSH_CHAT:-}"; fi
API_BASE="${TG_API_BASE:-https://api.telegram.org}"
TIMEOUT="${TG_START_WAKE_TIMEOUT:-10}"
LIMIT="${TG_START_WAKE_LIMIT:-20}"

case "$TIMEOUT" in ''|*[!0-9]*) TIMEOUT=10 ;; esac
case "$LIMIT" in ''|*[!0-9]*) LIMIT=20 ;; esac
[ "$LIMIT" -ge 1 ] 2>/dev/null || LIMIT=20
[ "$LIMIT" -le 100 ] 2>/dev/null || LIMIT=20

if [ -z "$TOKEN" ]; then
  echo "error=missing_bot_token"
  exit 2
fi
if [ -z "$ALLOWED" ]; then
  echo "error=missing_allowed_chat"
  exit 2
fi
command -v curl >/dev/null 2>&1 || { echo "error=missing_curl"; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "error=missing_python"; exit 2; }

body="$(mktemp "${TMPDIR:-/tmp}/tg-start-wake.XXXXXX")" || {
  echo "error=mktemp_failed"
  exit 2
}
trap 'rm -f "$body"' EXIT

# Negative offset peeks at the newest LIMIT updates without confirming them.
url="${API_BASE%/}/bot${TOKEN}/getUpdates?offset=-${LIMIT}&limit=${LIMIT}&timeout=0&allowed_updates=%5B%22message%22%5D"
code="$(curl -sS --max-time "$TIMEOUT" -o "$body" -w '%{http_code}' "$url" 2>/dev/null)" || {
  echo "error=network"
  exit 2
}
case "$code" in
  200) ;;
  *) echo "error=http_${code:-unknown}"; exit 2 ;;
esac

TG_ALLOWED_CHAT="$ALLOWED" python3 - "$body" <<'PY'
import json
import os
import re
import sys


def fail(message):
    print("error=" + message)
    sys.exit(2)


allowed = set()
for raw in os.environ.get("TG_ALLOWED_CHAT", "").split(","):
    item = raw.strip().strip("\"'").lstrip("@").lower()
    if item:
        allowed.add(item)
if not allowed:
    fail("missing_allowed_chat")

try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        data = json.load(fh)
except Exception:
    fail("invalid_json")

if not isinstance(data, dict) or data.get("ok") is not True or not isinstance(data.get("result"), list):
    fail("telegram_not_ok")

pattern = re.compile(r"^/start(?:@[A-Za-z0-9_]+)?(?:\s|$)")
for update in reversed(data["result"]):
    if not isinstance(update, dict):
        continue
    message = update.get("message")
    if not isinstance(message, dict):
        continue
    chat = message.get("chat")
    if not isinstance(chat, dict):
        continue
    chat_id = str(chat.get("id", "")).lower()
    username = str(chat.get("username") or "").lstrip("@").lower()
    if chat_id not in allowed and (not username or username not in allowed):
        continue
    text = message.get("text")
    if isinstance(text, str) and pattern.match(text):
        print("wake=true")
        update_id = update.get("update_id")
        if isinstance(update_id, int):
            print(f"update_id={update_id}")
        sys.exit(0)
print("wake=false")
PY
