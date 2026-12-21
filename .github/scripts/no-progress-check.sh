#!/usr/bin/env bash
# R3088 (operator report 2026-11-29 18:55-19:41 local): decide whether the
# OpenCode host has stopped making progress while a turn is still active.
#
# The 2026-11-29 outage was a *global* host freeze: after the 10:53 hot switch
# the last DB write was 10:57:53 UTC and the next one was 11:41:31, yet the
# workflow kept waiting because `timeout` only guards the absolute run budget
# (hours) and egress-watch only reacts to log lines. This checker is the
# missing external liveness probe. It is deliberately conservative:
#   - no DB / no sqlite3 / unreadable DB  -> ok (never stop on diagnostics failure)
#   - no session with time_busy > time_idle -> ok (host is idle, not stuck)
#   - a running/pending tool             -> ok (long tools are legitimate)
#   - recent message/part write          -> ok
#   - otherwise, stale active turn       -> stop
#
# Usage: no-progress-check.sh [db] [threshold-seconds] [now-epoch]
# Output: one line, either `ok <reason>` or `stop <reason>`.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=watchdog-config-lib.sh
. "$HERE/watchdog-config-lib.sh"
DB="${1:-${OPENCODE_DB:-$HOME/.local/share/opencode/opencode.db}}"
THRESHOLD="$(watchdog_no_progress_stop_seconds "${2:-${NO_PROGRESS_STOP_SECONDS:-}}")"
NOW="${3:-$(date +%s)}"

case "$NOW" in ''|*[!0-9]*) NOW=$(date +%s) ;; esac

[ -f "$DB" ] || { echo "ok missing-db"; exit 0; }
command -v sqlite3 >/dev/null 2>&1 || { echo "ok missing-sqlite3"; exit 0; }

# Bound every query: a frozen host can hold the SQLite write lock. A timeout
# must fail open; killing a live round because the probe itself hung would be
# worse than the outage it is meant to catch.
q() {
  timeout 5 sqlite3 -readonly "$DB" "$1" 2>/dev/null
}

# Only sessions whose busy marker is newer than their idle marker count as
# active. A session with an idle row at/after time_busy is already finished;
# its stale time_idle must not keep the probe hot forever.
busy=$(q "select count(*) from session_v2 s
          where s.time_busy is not null
            and (s.time_idle is null or s.time_busy > s.time_idle)
            and not exists (
              select 1 from session_message m
              where m.session_id = s.id and m.type = 'idle'
                and m.time_created >= s.time_busy
            );")
case "$busy" in ''|*[!0-9]*) echo "ok db-unreadable"; exit 0 ;; esac
[ "$busy" -gt 0 ] || { echo "ok no-active-turn"; exit 0; }

# Running/pending tools are legitimate silence (the bridge's turn-stall
# watchdog excludes them for the same reason). Restrict to active sessions so
# a stale tool in an old session cannot mask a real freeze.
running=$(q "select count(*) from session_part p
             join session_message m on m.id = p.message_id
             join session_v2 s on s.id = m.session_id
             where p.type = 'tool'
               and json_extract(p.data, '\$.state.status') in ('running','pending')
               and s.time_busy is not null
               and (s.time_idle is null or s.time_busy > s.time_idle);")
case "$running" in ''|*[!0-9]*) echo "ok db-unreadable"; exit 0 ;; esac
[ "$running" -eq 0 ] || { echo "ok tool-running"; exit 0; }

# Progress = a host write to a message or a part. Do NOT use
# session_v2.time_updated: state saves can touch it without advancing a turn.
last=$(q "select max(t) from (
            select max(time_updated) t from session_message
            union all
            select max(time_updated) t from session_part
          );")
case "$last" in ''|*[!0-9]*) echo "ok db-unreadable"; exit 0 ;; esac
last_s=$((last / 1000))
age=$((NOW - last_s))
if [ "$age" -ge "$THRESHOLD" ]; then
  echo "stop no-progress ${age}s (busy=${busy}, last=${last_s}, threshold=${THRESHOLD}s)"
else
  echo "ok fresh ${age}s (busy=${busy}, threshold=${THRESHOLD}s)"
fi
