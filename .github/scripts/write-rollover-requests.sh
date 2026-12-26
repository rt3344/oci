#!/usr/bin/env bash
# R2649 (operator: "在连续两次429后自动创建新会话，切换并且注入：
# 阅读（原会话id）对话历史，继续任务 的提示词").
# R2675 (operator: "没有429的会话不需要换会话，多条会话同时429连续两轮时只换
# 先429（时间戳）的那个"): the old writer queued a rollover for EVERY bound bot
# session, including sessions that never hit 429. The plugin log cannot identify
# them (session ids are truncated), so auto-continue records durable per-session
# evidence under ~/.config/opencode (full sid + first/last 429 timestamps + run
# id). This script joins that evidence with the sessions currently bound to a
# bot, counts quota rounds per session, and writes exactly ONE request.
# R2700 (operator: "改成1就换会话，重置为0，同时显示两个计数器"): switch as soon
# as a bound session has 429 evidence this round (streak >= 1); after writing the
# request reset that session's streak to 0. Still one request per round — the
# earliest first-429 session wins, the rest wait for later rounds.
# R2797 (operator: "还是没有429换会话/重启ci"): a rollover-created successor
# whose injected seed prompt immediately 429'd must NOT chain another rollover.
# That synthetic 429 (userInitiated=false) is the DOA signal; resume-once owns
# exactly one recovery attempt via ~/.config/opencode/rollover-seeds/<sid>.json.
# Legacy evidence without an explicit userInitiated field keeps the old behavior.
# R2814 (operator: "先修429换会话问题，全面排查"): "immediately" must be proven,
# not assumed from a 24h marker. The guard now requires the durable first429At
# to fall inside the seed's own first-turn window (and attempts<1). Otherwise a
# successor that ran healthily for hours is misclassified as DOA forever.
# R2915 (operator: "1个活跃会话：第一次429：换IP，如果直接第二次429，就换ip+会话；
# 多个活跃会话，谁先429（绝对时间戳）就换谁会话并且换IP"):
#   * the first 429 on a lone session only rotates the exit IP. The workflow's
#     egress stop/relay (or hot switch) already does that; this writer must NOT
#     switch the session yet;
#   * the SAME session's second consecutive 429 switches IP + session. The
#     per-session `streak` is recorded by auto-continue in the evidence file,
#     because a hot switch can produce several 429s inside one CI run before
#     this script is even called once. Legacy evidence without `streak` falls
#     back to the post-increment ROLLOVER_429_COUNTER;
#   * multiple ACTIVE sessions on one exit: whichever one 429s first (earliest
#     absolute first429At) switches immediately together with the IP rotation;
#     it does not need a second consecutive 429. Leftovers are deferred across
#     runs exactly as R2914 established. The single-session second-429 rule
#     applies only when exactly one active session remains on that exit.
# R3784 (operator: "429判定应该是单出口活跃会话数"): "multiple" means multiple
# ACTIVE sessions on the SAME exit, not across all exits. The bridge records
# each session's lane in exit-assign-<bot>.json (lane 0 = canonical); a session
# alone on its lane follows the single-session rule even when other lanes have
# active sessions. Only a shared lane switches on its first 429.
# 429 is session+IP scoped, NOT a provider-account cooldown: `retry_after` is
# observation only and never blocks a rollover/seed (R2914 part 2 is revoked).
# R2914 part 1 (durable deferred multi-candidate leftovers, one per round,
# invalidated by a healthy turn) is retained in full.
#
# The request lives under $HOME/.config/opencode so the environment snapshot
# (env-sync / release pack) carries it across the CI restart. It is intentionally
# NOT under /tmp, which does not survive a run.
#
# Usage: write-rollover-requests.sh [reason]
# Env:   ROLLOVER_REQUEST_DIR     (default $HOME/.config/opencode/rollover-requests)
#        QUOTA_429_EVIDENCE_PATH  (default $HOME/.config/opencode/quota-429-evidence.json)
#        QUOTA_429_STREAKS_PATH   (default $HOME/.config/opencode/quota-429-streaks.json)
#        GITHUB_RUN_ID            current run (evidence freshness)
#        ROLLOVER_429_COUNTER     post-increment 429 counter (single-session gate)
#        ROLLOVER_ONLY_SID        extra-exit 429: evaluate only this session
#        ROLLOVER_ONLY_PROVIDER   extra-exit 429: select the unique session from
#                                 durable (provider, run) evidence (R4067)
#        ROLLOVER_ON_429=0        disables writing entirely
set +eu

# R2668 follow-up: Actions logs are world-readable. Never echo a complete
# session id; keep the same 8-character prefix used by run-opencode.sh.
redact_sid() {
  if [[ "$1" =~ ^(ses_[A-Za-z0-9_-]{4})[A-Za-z0-9_-]+$ ]]; then
    printf '%s…' "${BASH_REMATCH[1]}"
  else
    printf '%s' "$1"
  fi
}
# F3：owner 不可操作且等待到阈值时，发一次汇总提示（best-effort）。
# 仅在有 Telegram 凭据时调用默认 tg-notify；测试可用 TG_NOTIFY_BIN 指向假脚本。
notify_waiting_summary() { # <redacted-sid> <waitingSince-ms> <waitingRuns> <waitedMs>
  local sid="$1" since="$2" runs="$3" waited_ms="$4" bin text dur waited_s h m s
  waited_s=$((waited_ms / 1000))
  h=$((waited_s / 3600))
  m=$(((waited_s % 3600) / 60))
  s=$((waited_s % 60))
  if [ "$h" -gt 0 ]; then dur="${h}h${m}m"
  elif [ "$m" -gt 0 ]; then dur="${m}m${s}s"
  else dur="${s}s"
  fi
  text="⏳ 429 换会话请求暂时等待 owner 恢复（${sid}，已等待 ${dur}，跨 ${runs} 轮；请求已保留，owner 恢复后会自动消费）"
  bin="${TG_NOTIFY_BIN:-}"
  if [ -z "$bin" ]; then
    [ -n "${TG_BOT_TOKEN:-}" ] && [ -n "${TG_PUSH_CHAT:-}" ] || return 0
    bin="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/tg-notify.sh"
  fi
  [ -f "$bin" ] || return 0
  printf '%s\n' "$text" | TG_NOTIFY_CLASS="${TG_NOTIFY_CLASS:-quota}" bash "$bin" "rollover-waiting" >/dev/null 2>&1 || true
}

json_escape_var() { # <value> <dest-var>
  local __s="$1" __ch __i __out=""
  __s=${__s//\\/\\\\}
  __s=${__s//\"/\\\"}
  __s=${__s//$'\t'/\\t}
  __s=${__s//$'\n'/\\n}
  __s=${__s//$'\r'/\\r}
  __s=${__s//$'\b'/\\b}
  __s=${__s//$'\f'/\\f}
  if [[ "$__s" == *[[:cntrl:]]* ]]; then
    for ((__i = 0; __i < ${#__s}; __i++)); do
      __ch="${__s:__i:1}"
      if [[ "$__ch" == [[:cntrl:]] ]]; then
        printf -v __ch '\\u%04x' "'$__ch"
      fi
      __out+="$__ch"
    done
    __s="$__out"
  fi
  printf -v "$2" '%s' "$__s"
}

REASON="${1:-429-streak-1}"
RUN="${GITHUB_RUN_ID:-}"
# Structured control-plane result (full ids stay in this private runner file;
# public stdout keeps the existing redacted diagnostic lines).
ROLLOVER_RESULT_FILE="${ROLLOVER_RESULT_FILE:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/rollover-result.json}"
write_rollover_result_file() {
  local chosen="${1:-}" actionable="${2:-false}" waiting="${3:-false}"
  local candidates="${4:-0}" actionable_n="${5:-0}" triggered="${6:-false}"
  local mode="${7:-none}" reason="${8:-}" ts tmp
  case "$candidates" in ''|*[!0-9]*) candidates=0 ;; esac
  case "$actionable_n" in ''|*[!0-9]*) actionable_n=0 ;; esac
  ts=$(date +%s)
  mkdir -p "$(dirname "$ROLLOVER_RESULT_FILE")" 2>/dev/null || true
  tmp="${ROLLOVER_RESULT_FILE}.tmp.$$"
  if jq -n \
      --arg chosen "$chosen" --argjson actionable "$actionable" \
      --argjson waiting "$waiting" --argjson triggered "$triggered" \
      --argjson candidates "$candidates" --argjson actionable_n "$actionable_n" \
      --arg mode "$mode" --arg reason "$reason" --arg run_id "$RUN" --argjson now "$ts" \
      '{schema_version:1,present:true,run_id:$run_id,chosen_sid:$chosen,chosen_actionable:$actionable,
        waiting:$waiting,triggered:$triggered,candidates:$candidates,
        actionable_count:$actionable_n,mode:$mode,reason:$reason,updated_at:$now}' \
      > "$tmp" 2>/dev/null && mv -f "$tmp" "$ROLLOVER_RESULT_FILE" 2>/dev/null; then
    :
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
}
if [ "${ROLLOVER_ON_429:-1}" = "0" ]; then
  echo "rollover disabled (ROLLOVER_ON_429=0)"
  echo "rollover_triggered=0"
  write_rollover_result_file "" false false 0 0 false none "rollover-disabled"
  exit 0
fi

CFG="$HOME/.config/opencode"
DIR="${ROLLOVER_REQUEST_DIR:-$CFG/rollover-requests}"
EVIDENCE="${QUOTA_429_EVIDENCE_PATH:-$CFG/quota-429-evidence.json}"
STREAKS="${QUOTA_429_STREAKS_PATH:-$CFG/quota-429-streaks.json}"
SEED_DIR="${ROLLOVER_SEED_DIR:-$CFG/rollover-seeds}"
# R2914: a deferred candidate survives across runs, but not forever. The clock
# is the latest real 429 (evidence.last429At), so an outage that keeps hitting
# 429 stays eligible; a stale counter from days ago does not.
DEFERRED_TTL_MS="${ROLLOVER_DEFERRED_TTL_MS:-86400000}"
case "$DEFERRED_TTL_MS" in ''|*[!0-9]*) DEFERRED_TTL_MS=86400000 ;; esac
[ "$DEFERRED_TTL_MS" -gt 0 ] || DEFERRED_TTL_MS=86400000
# R2814: a seed marker only suppresses a rollover when the 429 is still the
# seed's own first turn. A successor that ran healthily for hours is not DOA.
# The window is generous enough for queue/startup delays but far below the old
# 24h marker lifetime that swallowed the 2026-11-18 20:37 normal quota 429.
SEED_DOA_WINDOW_MS="${ROLLOVER_SEED_DOA_WINDOW_MS:-600000}"
case "$SEED_DOA_WINDOW_MS" in ''|*[!0-9]*) SEED_DOA_WINDOW_MS=600000 ;; esac
[ "$SEED_DOA_WINDOW_MS" -gt 0 ] || SEED_DOA_WINDOW_MS=600000
[ "$SEED_DOA_WINDOW_MS" -le 3600000 ] || SEED_DOA_WINDOW_MS=3600000
# R2780: reuse the exact "can the bridge consume this request now?" gate so a
# stopped/halted/offline Bot cannot monopolize the one request per round.
case "$0" in
  */*) _RO_PENDING_DIR="${0%/*}" ;;
  *) _RO_PENDING_DIR="." ;;
esac
_RO_PENDING="$_RO_PENDING_DIR/rollover-pending.sh"
ROLLOVER_PENDING_CACHE=1
[ -f "$_RO_PENDING" ] && . "$_RO_PENDING" 2>/dev/null || true
[ -d "$CFG" ] || { echo "rollover: no $CFG; skip"; echo "rollover_triggered=0"; write_rollover_result_file "" false false 0 0 false none "no-config"; exit 0; }
if ! mkdir -p "$DIR" 2>/dev/null; then
  echo "::warning::rollover: cannot create request dir $DIR"
  echo "rollover_triggered=0"
  write_rollover_result_file "" false false 0 0 false none "request-dir-unavailable"
  exit 0
fi

_ep_real="${EPOCHREALTIME:-}"
if [ -n "$_ep_real" ]; then
  _ep_real="${_ep_real//[.,]/}"
  TS=$((_ep_real / 1000))
else
  TS=$(date +%s%3N)
fi
# Collect only sessions currently bound to a Bot. Sessions that are not bound
# have nothing to switch, and sessions that left the registry (already switched)
# must not keep an old streak alive.
# R4029: the SIDS loop used to spawn jq per tg-chats file and then run the
# dedupe through awk. Use the rollover-pending cached state reader instead so
# its later actionable checks reuse the same parsed fields, and dedupe in the
# current shell (the loop must stay in the parent so the cache survives).
SIDS=""
declare -A _wr_seen_sid=()
for st in "$CFG"/tg-chats.json "$CFG"/tg-chats-*.json; do
  [ -f "$st" ] || continue
  st_mode=""; st_off=0; st_front=""; st_pinned=""
  if declare -F _ro_state_load >/dev/null 2>&1; then
    _ro_state_load "$st"
    st_mode="${_RO_STATE_MODE["$st"]:-}"
    st_off="${_RO_STATE_OFF["$st"]:-0}"
    st_front="${_RO_STATE_FRONT["$st"]:-}"
    st_pinned="${_RO_STATE_PINNED["$st"]:-}"
  else
    {
      IFS= read -r st_mode || true
      IFS= read -r st_off || true
      IFS= read -r st_front || true
      IFS= read -r st_pinned || true
    } < <(jq -r '
      (.sessionMode // ""),
      (if .rollover429 == false then "1" else "0" end),
      (.front // ""),
      (.pinned // "")
    ' "$st" 2>/dev/null)
  fi
  # R3085（D9）：unbound Bot 的 front/pinned 只是历史记录，不参与换会话。
  if [ "$st_mode" = "unbound" ]; then
    echo "rollover: skip ${st##*/} (sessionMode=unbound)" >&2
    continue
  fi
  # R2650: the per-Bot toggle lives in that Bot's state file (missing = on).
  # A Bot turned off via the TG menu must not get a switch request at all.
  if [ "$st_off" = "1" ]; then
    echo "rollover: skip ${st##*/} (rollover429=false)" >&2
    continue
  fi
  sid="$st_front"
  case "$sid" in ses_*) ;; *) sid="$st_pinned" ;; esac
  # R2651: only the exact session-id shape may become a filename. A corrupt
  # or forged `front` containing `/` or `..` would otherwise make the write
  # land outside the request directory.
  case "$sid" in
    ses_*) ;;
    *) continue ;;
  esac
  case "$sid" in
    *[!A-Za-z0-9_-]*) echo "rollover: skip unsafe session id ${sid:0:8}…" >&2 ;;
    *)
      # R4029: parent-shell dedupe preserves the old awk seen[$0]++ contract.
      if [ -z "${_wr_seen_sid[$sid]+x}" ]; then
        _wr_seen_sid["$sid"]=1
        SIDS+="${sid}"$'\n'
      fi
      ;;
  esac
done
SIDS="${SIDS%$'\n'}"
if [ -z "$SIDS" ]; then
  echo "rollover: no bound session in $CFG; skip"
  echo "rollover_triggered=0"
  write_rollover_result_file "" false false 0 0 false none "no-bound-session"
  exit 0
fi

# Previous per-session streaks (durable across runs, like the evidence file).
# R4029: read both raw files in pure bash and normalize them in one jq call
# (the old path spawned one jq per file on every writer invocation).
PREV='{}'
EVID_JSON='{}'
if [ -f "$STREAKS" ] || [ -s "$EVIDENCE" ]; then
  _prev_raw=""
  _ev_raw=""
  if [ -f "$STREAKS" ]; then
    IFS= read -r -d '' _prev_raw < "$STREAKS" || true
  fi
  if [ -s "$EVIDENCE" ]; then
    IFS= read -r -d '' _ev_raw < "$EVIDENCE" || true
  fi
  {
    IFS= read -r PREV || true
    IFS= read -r EVID_JSON || true
  } < <(jq -nr --arg p "$_prev_raw" --arg e "$_ev_raw" '
    ($p | try fromjson catch null | if type == "object" then tojson else "{}" end),
    ($e | try fromjson catch null | if type == "object" then tojson else "{}" end)
  ' 2>/dev/null || true)
  [ -n "$PREV" ] || PREV='{}'
  [ -n "$EVID_JSON" ] || EVID_JSON='{}'
fi

# R3955: an extra-exit 429 only knows which session's lane hit quota. The
# caller passes ROLLOVER_ONLY_SID so an earlier first-429 session on another
# lane cannot hide this lane's candidate. Apply the filter ONLY to the
# candidate list below: SIDS/NEW rebuild, deferred merge, active-exit counting
# and streaks persistence must still see every bound session. A set-but-empty
# or malformed value fails closed (no candidate) instead of falling back to an
# unfiltered switch.
ONLY_SET=0
ONLY_VALID=0
ONLY_SID=""
if [ "${ROLLOVER_ONLY_SID+x}" = "x" ]; then
  ONLY_SET=1
  ONLY_SID="$ROLLOVER_ONLY_SID"
  if [[ "$ONLY_SID" =~ ^ses_[A-Za-z0-9_-]+$ ]]; then
    ONLY_VALID=1
  else
    echo "rollover: invalid ROLLOVER_ONLY_SID; selecting no candidate" >&2
  fi
elif [ "${ROLLOVER_ONLY_PROVIDER+x}" = "x" ]; then
  # Structured lane-scoped selection: identify the session from durable 429
  # evidence by (provider, run), never from a truncated log id or log prose.
  ONLY_SET=1
  ONLY_PROVIDER="$ROLLOVER_ONLY_PROVIDER"
  if [[ "$ONLY_PROVIDER" =~ ^opencode-x[0-9]+$ ]]; then
    _only_matches=""
    if [ -s "$EVIDENCE" ]; then
      _only_matches=$(jq -r --arg p "$ONLY_PROVIDER" --arg run "$RUN" '
        (.sessions // {}) | if type == "object" then to_entries[] else empty end
        | select((.value.provider // "") == $p)
        | select((.value.run // "") == $run)
        | select(.key | test("^ses_[A-Za-z0-9_-]+$"))
        | .key
      ' "$EVIDENCE" 2>/dev/null | sort -u || true)
    fi
    _only_count=0
    while IFS= read -r _only_line; do
      [ -n "$_only_line" ] || continue
      _only_count=$((_only_count + 1))
      ONLY_SID="$_only_line"
    done <<< "$_only_matches"
    if [ "$_only_count" = "1" ] && [[ "$ONLY_SID" =~ ^ses_[A-Za-z0-9_-]+$ ]]; then
      ONLY_VALID=1
    else
      echo "rollover: ROLLOVER_ONLY_PROVIDER=$ONLY_PROVIDER has ${_only_count:-0} matching structured evidence session(s); selecting no candidate" >&2
      ONLY_SID=""
    fi
  else
    echo "rollover: invalid ROLLOVER_ONLY_PROVIDER; selecting no candidate" >&2
  fi
fi

# Rebuild from the current bound set only: a session without 429 evidence in
# THIS run gets no entry (streak broken), regardless of older evidence.
json_escape_var "$RUN" _run_esc
NEW="{\"updatedAt\":$TS,\"run\":\"$_run_esc\",\"sessions\":{}}"
_NEW_RAW=$(jq -crn \
  --argjson ts "$TS" --arg run "$RUN" --arg sids "$SIDS" \
  --argjson prev "$PREV" --argjson ev "$EVID_JSON" '
  def uint:
    if type == "number" then (if . >= 0 and floor == . then . else 0 end)
    elif type == "string" and test("^[0-9]+$") then tonumber
    else 0 end;
  def redact:
    if test("^ses_[A-Za-z0-9_-]{4}[A-Za-z0-9_-]+$") then .[0:8] + "…" else . end;
  ($sids | split("\n") | map(select(length > 0))) as $bound
  | ($prev.sessions // {} | if type == "object" then . else {} end) as $ps
  | ($ev.sessions // {} | if type == "object" then . else {} end) as $es
  | reduce $bound[] as $sid ({state:{updatedAt:$ts,run:$run,sessions:{}},warn:[]};
      (if ($es[$sid]? | type) == "object" and (($es[$sid].run // "") == $run)
       then $es[$sid] else null end) as $e
      | if $e == null then .
        else
          (($e.first429At // 0) | uint) as $first
          | (($e.last429At // 0) | uint) as $last
          | (($e.streak // 0) | uint) as $evstreak
          | ($e.userInitiated == true) as $user
          | ($e.continuation == true) as $cont
          | ($e | has("userInitiated")) as $known
          # R3142: EV_USER_KNOWN / EV_CONT_KNOWN track explicit evidence
          # fields; legacy entries without them keep the PREV fallback.
          | ($e | has("continuation")) as $contknown
          | (($e.healthyAt // 0) | uint) as $healthy
          | if $last > 0 and $healthy >= $last then
              .warn += ["rollover: skip \($sid | redact) (healthy turn after its latest 429; no switch needed)"]
            else
              (($ps[$sid] // {}) | if type == "object" then . else {} end) as $p
              | .state.sessions[$sid] = {
                  # R2915: the plugin records the authoritative consecutive count, so
                  # never advance it just because the writer runs twice in one run
                  # (hot switch + round end). For legacy evidence without `streak`,
                  # count a new last429At once and otherwise keep the previous count.
                  streak:
                    (if $evstreak > 0 then $evstreak
                     elif $last > ($p.last429At // 0) then ([ ($p.streak // 0) + 1, 1 ] | max)
                     else ([ ($p.streak // 0), 1 ] | max)
                     end),
                  streakKnown: ($evstreak > 0 or ($p.streakKnown // false)),
                  # R3162（D9）：健康回合后插件已把 first429At 重置为新序列；写入器
                  # 不能再和上一序列的 PREV 取 min。证据的首个 429 晚于 PREV 的最后
                  # 一个 429，只可能是新序列，必须直接采用；否则多活跃会话按
                  # first429At 排序会选错会话（选到已恢复的那个），请求里的
                  # first429At 也会污染通知去重与 seed 首回合窗口。
                  first429At:
                    (if $first > ($p.last429At // 0) then $first
                     else ([ ($p.first429At // 0), $first ] | map(select(. > 0)) | min // 0)
                     end),
                  last429At: ([ ($p.last429At // 0), $last ] | map(select(. > 0)) | max // 0),
                  # R3142: fresh evidence with explicit identity fields is the
                  # authority. R3112 resets userInitiated/continuation when a healthy
                  # turn ends the previous quota sequence; OR-ing PREV here resurrected
                  # the old sequence and let a synthetic 429 bypass /loop stop. Keep
                  # the OR only for legacy evidence that predates these fields.
                  userInitiated: (if $known then $user else (($p.userInitiated // false) or $user) end),
                  continuation: (if $contknown then $cont else (($p.continuation // false) or $cont) end),
                  userInitiatedKnown: (($p.userInitiatedKnown // false) or $known),
                  deferred: (($p.deferred // false) == true),
                  deferredAt: ($p.deferredAt // 0),
                  # R3955: idempotence marker for the exact (run, first429At)
                  # evidence that already produced a request. Keep it across
                  # rebuilds; a new quota sequence starts clean.
                  requestedRun:
                    (if $first > ($p.last429At // 0) then "" else ($p.requestedRun // "") end),
                  requestedFirst429At:
                    (if $first > ($p.last429At // 0) then 0 else ($p.requestedFirst429At // 0) end),
                  sourceRun: $run
                }
            end
      end)
  | (.warn[]), .state
' 2>/dev/null || true)
NEW="${_NEW_RAW##*$'\n'}"
if [ -n "$_NEW_RAW" ] && [ "$_NEW_RAW" != "$NEW" ]; then
  printf '%s\n' "${_NEW_RAW%$'\n'*}" >&2
fi
[ -n "$NEW" ] || NEW="{\"updatedAt\":$TS,\"run\":\"$_run_esc\",\"sessions\":{}}"

# R2914: promote the leftovers of an earlier multi-session round even when this
# run produced no fresh 429 evidence for them (typically the Bot was stopped).
# Guard rails keep the original invariant intact:
#   * only sessions still bound to a Bot (the `SIDS` set);
#   * the durable 429 evidence entry must still exist - deleting the evidence
#     file intentionally ends the sequence (old-run ordinary evidence alone
#     never gets a `deferred` flag in the first place);
#   * no healthy turn after the latest 429 (per-session recovery);
#   * latest 429 no older than DEFERRED_TTL_MS.
if [ "$PREV" != "{}" ] && [ "$EVID_JSON" != "{}" ]; then
  _MERGE_RAW=$(printf '%s' "$NEW" | jq -r \
    --argjson prev "$PREV" --argjson ev "$EVID_JSON" --arg sids "$SIDS" \
    --argjson now "$TS" --argjson ttl "$DEFERRED_TTL_MS" '
      ($sids | split("\n") | map(select(length > 0))) as $bound
      | reduce (
          (($prev.sessions // {}) | to_entries[])
          | .key as $sid | .value as $p
          | select(($p.deferred // false) == true)
          | select($bound | index($sid))
          | ((($ev.sessions // {})[$sid] // {})) as $e
          | (($e.first429At // 0) | tonumber) as $first
          | (($e.last429At // 0) | tonumber) as $last
          | (($e.healthyAt // 0) | tonumber) as $healthy
          | select($last > 0)
          | select($healthy < $last)
          | select(($now - $last) <= $ttl)
          | {sid: $sid, entry: {
              streak: ([($p.streak // 1), 1] | max),
              # R3162（D9）：deferred 合并与主线同口径：证据的首个 429 晚于
              # PREV 的最后 429 就是新序列，直接采用，不能与旧序列取 min。
              first429At:
                (if $first > ($p.last429At // 0) then $first
                 else ([($p.first429At // 0), $first] | map(select(. > 0)) | min // 0)
                 end),
              last429At: ([($p.last429At // 0), $last] | map(select(. > 0)) | max // 0),
              # R3142: a deferred candidate can outlive the sequence that made
              # it deferred. If the evidence carries explicit identity fields,
              # trust the (possibly reset) evidence instead of OR-ing PREV.
              userInitiated: (if ($e | has("userInitiated")) then ($e.userInitiated == true) else (($p.userInitiated // false) or ($e.userInitiated == true)) end),
              continuation: (if ($e | has("continuation")) then ($e.continuation == true) else (($p.continuation // false) or ($e.continuation == true)) end),
              userInitiatedKnown: (($p.userInitiatedKnown // false) or ($e | has("userInitiated"))),
              deferred: true,
              deferredAt: ($p.deferredAt // $now),
              requestedRun:
                (if $first > ($p.last429At // 0) then "" else ($p.requestedRun // "") end),
              requestedFirst429At:
                (if $first > ($p.last429At // 0) then 0 else ($p.requestedFirst429At // 0) end),
              sourceRun: ($e.run // $p.sourceRun // "")
            }}
        ) as $d (.; if .sessions[$d.sid] then . else .sessions[$d.sid] = $d.entry end)
      | ([.sessions[] | select(.deferred == true)] | length), tojson
    ' 2>/dev/null || true)
  if [ -n "$_MERGE_RAW" ] && [[ "$_MERGE_RAW" == *$'\n'* ]]; then
    DEFERRED_N="${_MERGE_RAW%%$'\n'*}"
    NEW="${_MERGE_RAW#*$'\n'}"
    case "$DEFERRED_N" in ''|*[!0-9]*) DEFERRED_N=0 ;; esac
    [ "$DEFERRED_N" -gt 0 ] && echo "rollover: $DEFERRED_N deferred candidate(s) carried from an earlier round"
  fi
fi

# R2700/R2769: streak >= 1 means the session has fresh 429 evidence. Order by
# the earliest first-429 (sid only as a deterministic tie-break). Exactly one
# request per invocation even when several sessions have 429 evidence.
# R4029: one jq call emits the filtered count, the compact candidate JSON and
# the TSV rows consumed by the seed/actionability checks below. Filtering by
# ROLLOVER_ONLY_SID happens in the same pass instead of two more jq processes.
CANDIDATE_N=0
CANDIDATES='[]'
_CAND_TSV=""
if [ "$ONLY_SET" = "1" ] && [ "$ONLY_VALID" != "1" ]; then
  # Invalid ROLLOVER_ONLY_SID fails closed without spawning jq.
  :
else
  {
    IFS= read -r CANDIDATE_N || true
    IFS= read -r CANDIDATES || true
    while IFS= read -r _cand_row || [ -n "$_cand_row" ]; do
      [ -n "$_cand_row" ] && _CAND_TSV+="${_cand_row}"$'\n'
    done
  } < <(printf '%s' "$NEW" | jq -r \
    --arg sid "$ONLY_SID" --argjson only_set "$ONLY_SET" --arg run "$RUN" '
    [ .sessions | to_entries[]
      | select((.value.streak | type) == "number" and .value.streak >= 1)
      | select((.value.first429At | type) == "number" and .value.first429At > 0)
      | {sid: .key, first: .value.first429At, user: (.value.userInitiated == true),
         continuation: (.value.continuation == true),
         userKnown: (.value.userInitiatedKnown == true),
         deferred: (.value.deferred == true),
         streak: (.value.streak // 0),
         streakKnown: (.value.streakKnown == true),
         reqAlready:
           (if ((.value.requestedRun // "") == $run)
               and ((.value.requestedFirst429At // 0) > 0)
               and ((.value.requestedFirst429At // 0) == (.value.first429At // 0))
            then "1" else "0" end)} ]
    | sort_by([.first, .sid])
    | (if $only_set == 1 then map(select(.sid == $sid)) else . end) as $c
    | ($c | length),
      ($c | tojson),
      ($c[] | [.sid, (.first|tostring), (.user|tostring), (.userKnown|tostring),
               (.continuation|tostring), (.deferred|tostring), (.streak|tostring),
               (.streakKnown|tostring), .reqAlready] | @tsv)
  ' 2>/dev/null || true)
fi
case "$CANDIDATE_N" in ''|*[!0-9]*) CANDIDATE_N=0 ;; esac
[ -n "$CANDIDATES" ] || CANDIDATES='[]'
if [ "$ONLY_SET" = "1" ] && [ "$ONLY_VALID" = "1" ] && [ "$CANDIDATE_N" -eq 0 ]; then
  echo "rollover: ROLLOVER_ONLY_SID $(redact_sid "$ONLY_SID") has no fresh 429 candidate" >&2
fi

# R2797: do not chain a rollover from the synthetic 429 produced by the previous
# rollover's seed prompt. Legacy evidence (no explicit userInitiated) keeps the
# old behavior: it may still switch. A real-user 429 (user=true) always may.
# R4020: an empty seed directory cannot suppress any candidate. Skipping the
# round-trip here avoids three jq processes on every normal rollover writer
# invocation while keeping the exact filter when seed markers exist.
if [ -d "$SEED_DIR" ] && [ "$CANDIDATE_N" -gt 0 ] \
   && compgen -G "$SEED_DIR/*.json" >/dev/null; then
  if [ -n "${EPOCHREALTIME:-}" ]; then
    _ep_real="${EPOCHREALTIME//[.,]/}"
    _NOW_MS=$((_ep_real / 1000))
  else
    _NOW_MS=$(date +%s%3N)
  fi
  _FILTERED_TSV=""
  while IFS=$'\t' read -r _sid _first _user _known _cont _defer _streak _sknown _req_already; do
    [ -n "$_sid" ] || continue
    _skip=0
    case "$_sid" in
      ses_*[!A-Za-z0-9_-]*|ses_) _skip=0 ;;
      ses_*)
        if [ "$_known" = "true" ] && [ "$_user" != "true" ]; then
          _seed="$SEED_DIR/$_sid.json"
          if [ -s "$_seed" ]; then
            _seed_at=0; _seed_attempts=0; _seed_first=0
            {
              IFS= read -r _seed_at || true
              IFS= read -r _seed_attempts || true
              IFS= read -r _seed_first || true
            } < <(jq -r '(.at // 0), (.attempts // 0), (.first429At // 0)' "$_seed" 2>/dev/null)
            case "$_seed_at" in ''|*[!0-9]*) _seed_at=0 ;; esac
            case "$_seed_attempts" in ''|*[!0-9]*) _seed_attempts=0 ;; esac
            case "$_seed_first" in ''|*[!0-9]*) _seed_first=0 ;; esac
            case "$_first" in ''|*[!0-9]*) _first=0 ;; esac
            case "$_streak" in ''|*[!0-9]*) _streak=0 ;; esac
            # R2814/F1: only an **unconsumed** seed, whose *first* 429 is in the
            # seed's own first-turn window and still the first of the sequence
            # (streak==1), may suppress the switch. The bound first429At (when
            # present) must match exactly; legacy seeds fall back to the window.
            # The second consecutive 429 (streak>=2) always proceeds normally.
            if [ "$_seed_at" -gt 0 ] \
               && [ $((_NOW_MS - _seed_at)) -le 86400000 ] \
               && [ "$_seed_attempts" -lt 1 ] \
               && [ "$_sknown" = "true" ] \
               && [ "$_streak" -eq 1 ] \
               && [ "$_first" -gt 0 ] \
               && [ "$_first" -ge $((_seed_at - 10000)) ] \
               && [ $((_first - _seed_at)) -le "$SEED_DOA_WINDOW_MS" ] \
               && { [ "$_seed_first" -le 0 ] || [ "$_first" -eq "$_seed_first" ]; }; then
              _skip=1
            fi
          fi
        fi
        ;;
    esac
    if [ "$_skip" = 1 ]; then
      echo "rollover: skip $(redact_sid "$_sid") (synthetic 429 on rollover successor's first turn; reason=seed-first-429 streak=${_streak} first429At=${_first} seedAt=${_seed_at}; resume-once owns the one-shot retry)" >&2
      continue
    fi
    _FILTERED_TSV="${_FILTERED_TSV}${_sid}"$'\t'"${_first}"$'\t'"${_user}"$'\t'"${_known}"$'\t'"${_cont}"$'\t'"${_defer}"$'\t'"${_streak}"$'\t'"${_sknown}"$'\t'"${_req_already}"$'\n'
  done <<< "$_CAND_TSV"
  CANDIDATE_N=0
  CANDIDATES='[]'
  {
    IFS= read -r CANDIDATE_N || true
    IFS= read -r CANDIDATES || true
  } < <(printf '%s' "$_FILTERED_TSV" | jq -Rrs '
    split("\n") | map(select(length > 0) | split("\t") as $f
      | {sid:$f[0], first:(($f[1] // "0") | tonumber? // 0),
         user:($f[2] == "true"), continuation:($f[4] == "true"),
         userKnown:($f[3] == "true"), deferred:($f[5] == "true")})
    | length, tojson' 2>/dev/null || true)
  case "$CANDIDATE_N" in ''|*[!0-9]*) CANDIDATE_N=0 ;; esac
  [ -n "$CANDIDATES" ] || CANDIDATES='[]'
  _CAND_TSV="$_FILTERED_TSV"
fi

# R2780 (2026-11-18): bot6 was stopped with the earliest-429 session, so every
# round wrote a request the bridge could only keep waiting in. The active bot5
# session (later 429) never got its own request and kept hitting quota for
# 1h23m. Prefer the earliest session whose owner can consume the switch NOW;
# if none can, keep the legacy waiting request so it survives until the Bot
# resumes.
# R4029: actionability consumes the candidate TSV directly and records the
# actionable SIDs; no JSON->TSV->JSON round trips or per-step length jq.
_ACT_TSV=""
_ACT_SIDS=""
ACTIONABLE_N=0
if [ "$CANDIDATE_N" -gt 0 ]; then
  if declare -F rollover_sid_actionable >/dev/null 2>&1; then
    while IFS=$'\t' read -r _sid _first _user _known _cont _defer _streak _sknown _req_already; do
      [ -n "$_sid" ] || continue
      case "$_first" in ''|*[!0-9]*) _first=0 ;; esac
      [ "$_user" = "true" ] || _user=false
      [ "$_known" = "true" ] || _known=false
      [ "$_cont" = "true" ] || _cont=false
      [ "$_defer" = "true" ] || _defer=false
      if rollover_sid_actionable "$_sid" false "$_user" "$_cont"; then
        _ACT_TSV+="${_sid}"$'\t'"${_first}"$'\t'"${_user}"$'\t'"${_known}"$'\t'"${_cont}"$'\t'"${_defer}"$'\t'"${_streak}"$'\t'"${_sknown}"$'\t'"${_req_already}"$'\n'
        _ACT_SIDS+="${_sid}"$'\n'
        ACTIONABLE_N=$((ACTIONABLE_N + 1))
      fi
    done <<< "$_CAND_TSV"
  else
    # Older/partial checkout without rollover-pending.sh: preserve the legacy
    # behavior (treat every candidate as actionable) instead of marking all as
    # waiting forever.
    _ACT_TSV="$_CAND_TSV"
    while IFS=$'\t' read -r _sid _rest; do
      [ -n "$_sid" ] || continue
      _ACT_SIDS+="${_sid}"$'\n'
      ACTIONABLE_N=$((ACTIONABLE_N + 1))
    done <<< "$_CAND_TSV"
  fi
fi
case "$ACTIONABLE_N" in ''|*[!0-9]*) ACTIONABLE_N=0 ;; esac

POOL_N="$CANDIDATE_N"
CHOSEN_ACTIONABLE=0
if [ "$ACTIONABLE_N" -gt 0 ]; then
  POOL_N="$ACTIONABLE_N"
  CHOSEN_ACTIONABLE=1
  if [ "$CANDIDATE_N" -gt "$ACTIONABLE_N" ]; then
    echo "rollover: skipping $((CANDIDATE_N - ACTIONABLE_N)) waiting session(s) (stopped/halted/offline owner); active 429 session takes the switch"
  fi
fi

# R2915/R3784 (operator: "429判定应该是单出口活跃会话数"): the single-vs-multi
# decision counts ACTIVE sessions on the SAME EXIT (lane), not every active
# session. 429 is session + exit-IP scoped: with >=2 active sessions sharing an
# exit, the first 429 switches that session immediately (the shared IP is
# already burned for the others); a session alone on its exit keeps the
# single-session rule (first 429 rotates that exit's IP, the same session's
# second consecutive 429 switches). Stopped/halted/offline/other-exit sessions
# must not turn a lone exit into the multi branch.
if declare -F _ro_active_session_count_assign >/dev/null 2>&1; then
  _ro_active_session_count_assign ACTIVE_N
elif declare -F rollover_active_session_count >/dev/null 2>&1; then
  ACTIVE_N=$(rollover_active_session_count)
else
  # Older/partial checkout without rollover-pending.sh: bound sessions are the
  # best available activity signal.
  ACTIVE_N=0
  while IFS= read -r _asid; do
    [ -n "$_asid" ] && ACTIVE_N=$((ACTIVE_N + 1))
  done <<< "$SIDS"
fi
case "$ACTIVE_N" in ''|*[!0-9]*) ACTIVE_N=0 ;; esac
echo "rollover_active=$ACTIVE_N"

COUNTER="${ROLLOVER_429_COUNTER:-0}"
case "$COUNTER" in ''|*[!0-9]*) COUNTER=0 ;; esac

MODE=none
CHOSEN=""
ACTIVE_EXIT=0
# R4029: the selected candidate and its NEW metadata come from the TSV row and
# one jq read; the old path spawned separate jq for sid, deferred, streak and
# the chosen marker/identity fields.
POOL_STREAK=0
POOL_KNOWN=false
POOL_SID=""
POOL_DEFERRED=false
_POOL_REQ_ALREADY=0
_POOL_USER=false
_POOL_CONT=false
_POOL_FIRST=0
if [ "$POOL_N" -ge 1 ]; then
  if [ "$CHOSEN_ACTIONABLE" = "1" ]; then
    _pool_row="${_ACT_TSV%%$'\n'*}"
  else
    _pool_row="${_CAND_TSV%%$'\n'*}"
  fi
  IFS=$'\t' read -r POOL_SID _pr_first _pr_user _pr_known _pr_cont _pr_defer \
    POOL_STREAK _pr_sknown _POOL_REQ_ALREADY <<< "$_pool_row"
  [ "$_pr_defer" = "true" ] && POOL_DEFERRED=true || POOL_DEFERRED=false
  if [ -n "$POOL_SID" ]; then
    case "$POOL_STREAK" in ''|*[!0-9]*) POOL_STREAK=0 ;; esac
    [ "$_pr_sknown" = "true" ] && POOL_KNOWN=true || POOL_KNOWN=false
    [ "$_POOL_REQ_ALREADY" = "1" ] || _POOL_REQ_ALREADY=0
    [ "$_pr_user" = "true" ] && _POOL_USER=true || _POOL_USER=false
    [ "$_pr_cont" = "true" ] && _POOL_CONT=true || _POOL_CONT=false
    case "$_pr_first" in ''|*[!0-9]*) _POOL_FIRST=0 ;; *) _POOL_FIRST="$_pr_first" ;; esac
  fi
  if [ -n "$POOL_SID" ] && declare -F _ro_active_exit_count_assign >/dev/null 2>&1; then
    _ro_active_exit_count_assign "$POOL_SID" ACTIVE_EXIT
  elif [ -n "$POOL_SID" ] && declare -F rollover_active_exit_count >/dev/null 2>&1; then
    ACTIVE_EXIT=$(rollover_active_exit_count "$POOL_SID")
  else
    # Older/partial checkout without rollover-pending.sh: keep the old global
    # count instead of turning every exit into the single-session branch.
    ACTIVE_EXIT="$ACTIVE_N"
  fi
  case "$ACTIVE_EXIT" in ''|*[!0-9]*) ACTIVE_EXIT=0 ;; esac
  echo "rollover_active_exit=$ACTIVE_EXIT"
  # R3791: with no ACTIVE owner on that exit (ACTIVE_EXIT=0), the multi fallback
  # must count candidates on the SAME exit, not every candidate in the round.
  # 2026-12-12 11:29 incident: bot5 was stopped and alone on lane 1, while six
  # other candidates sat on canonical. The old `POOL_N>=2` fallback treated that
  # as multi and switched the lone session on its FIRST 429. Same-exit count 1
  # falls through to the single-session second-429 rule; >=2 keeps the R2780
  # durable waiting request for a genuinely shared (but currently stopped) exit.
  POOL_EXIT_N=0
  if [ -n "$POOL_SID" ] && declare -F _ro_exit_lane_assign >/dev/null 2>&1; then
    _ro_exit_lane_assign "$POOL_SID" POOL_LANE
    while IFS=$'\t' read -r _exit_sid _exit_rest; do
      [ -n "$_exit_sid" ] || continue
      _ro_exit_lane_assign "$_exit_sid" _exit_lane
      [ "$_exit_lane" = "$POOL_LANE" ] && POOL_EXIT_N=$((POOL_EXIT_N + 1))
    done <<< "$_CAND_TSV"
  elif [ -n "$POOL_SID" ] && declare -F _ro_exit_lane_for >/dev/null 2>&1; then
    POOL_LANE=$(_ro_exit_lane_for "$POOL_SID")
    while IFS=$'\t' read -r _exit_sid _exit_rest; do
      [ -n "$_exit_sid" ] || continue
      [ "$(_ro_exit_lane_for "$_exit_sid")" = "$POOL_LANE" ] && POOL_EXIT_N=$((POOL_EXIT_N + 1))
    done <<< "$_CAND_TSV"
  else
    # Older/partial checkout without rollover-pending.sh: keep the old global
    # fallback instead of changing the waiting-request behavior.
    POOL_EXIT_N="$POOL_N"
  fi
  case "$POOL_EXIT_N" in ''|*[!0-9]*) POOL_EXIT_N=0 ;; esac
  echo "rollover_candidates_exit=$POOL_EXIT_N"
  # R2914: a deferred leftover was already selected in an earlier multi round;
  # the counter gate does not apply again, otherwise it would wait forever when
  # this run has no fresh 429 (e.g. the Bot stayed stopped).
  if [ "$POOL_DEFERRED" = "true" ]; then
    MODE=deferred
    CHOSEN="$POOL_SID"
    [ -n "$CHOSEN" ] && echo "rollover: promoting the deferred 429 session from an earlier multi round"
  elif [ "$ACTIVE_EXIT" -ge 2 ] \
       || { [ "$ACTIVE_EXIT" -eq 0 ] && [ "$POOL_EXIT_N" -ge 2 ]; }; then
    # R3784: another active session shares this exit -> the first 429 on this
    # exit switches immediately; there is no need to wait for a second 429.
    # ACTIVE_EXIT=0 means every owner is stopped/halted/offline: keep the R2780
    # durable waiting request only when several candidates share THIS exit;
    # candidates on other exits must not promote a lone session to multi.
    MODE=multi
    CHOSEN="$POOL_SID"
    [ -n "$CHOSEN" ] && echo "rollover: ${ACTIVE_EXIT} active sessions on this exit (${POOL_EXIT_N} candidates); first 429 switches that session + IP (next round)"
  else
    MODE=single
    # R2915 (operator: "第一次429：换IP；直接第二次429：换ip+会话"):
    # a lone session only switches on its SECOND consecutive 429. The first 429
    # is already handled by the workflow's egress rotation (relay or hot switch).
    # The plugin's per-session streak is authoritative. The post-increment global
    # counter is only a fallback for legacy evidence that predates `streak`
    # (otherwise a stale global counter could switch a fresh first 429).
    EFFECTIVE_STREAK="$POOL_STREAK"
    if [ "$POOL_KNOWN" != "true" ] && [ "$EFFECTIVE_STREAK" -lt "$COUNTER" ]; then
      EFFECTIVE_STREAK="$COUNTER"
    fi
    if [ "$EFFECTIVE_STREAK" -ge 2 ]; then
      CHOSEN="$POOL_SID"
      [ -n "$CHOSEN" ] && echo "rollover: single 429 session; consecutive=$EFFECTIVE_STREAK/2 reached, switching IP+session in the new round"
    else
      echo "rollover: single 429 session; first 429 already rotates the exit IP, waiting for the second consecutive 429 ($EFFECTIVE_STREAK/2)"
    fi
  fi
fi
echo "rollover_candidates=$CANDIDATE_N"
echo "rollover_actionable=$ACTIONABLE_N"
echo "rollover_mode=$MODE"

# R2915: no account-level provider cooldown gate. `retry_after` is observation
# only; 429 is session+IP scoped and the round relay already rotated the IP.
TRIGGERED=0
WAITING=0
if [ -n "$CHOSEN" ]; then
  case "$CHOSEN" in
    ses_*) ;;
    *) CHOSEN="" ;;
  esac
fi
# R3691 (operator: "为什么 botX 没换"): observation-only decision log, one line
# per candidate. The existing mode/count lines cannot explain a wait/skip (the
# evidence is overwritten every round), so this line keeps sid/streak/health/
# exit/run and the resolved action in the round log. It changes no state and
# never affects the request written below.
if [ "$CANDIDATE_N" -gt 0 ]; then
  printf '%s' "$CANDIDATES" | jq -r \
    --argjson new "$NEW" \
    --argjson ev "$EVID_JSON" \
    --arg chosen "$CHOSEN" \
    --arg mode "$MODE" \
    --argjson chosen_actionable "$CHOSEN_ACTIONABLE" \
    --arg act_sids "$_ACT_SIDS" '
      ($act_sids | split("\n") | map(select(length > 0))) as $act
      | .[]
      | .sid as $sid
      | ($new.sessions[$sid] // {}) as $n
      | ($ev.sessions[$sid] // {}) as $e
      | ($n.streak // 0) as $streak
      | (if $sid == $chosen then
           (if $chosen_actionable == 1 then "rollover" else "wait-owner" end)
         elif ($act | index($sid)) == null then "skip"
         elif $mode == "single" then "wait"
         else "defer" end) as $action
      | (if $sid == $chosen then
           (if $chosen_actionable != 1 then "owner-not-actionable"
            elif $mode == "single" then "single-second-429"
            elif $mode == "multi" then "multi-earliest-429"
            elif $mode == "deferred" then "deferred-promotion"
            else "chosen" end)
         elif ($act | index($sid)) == null then "owner-stopped-halted-offline"
         elif $mode == "single" then "single-first-429"
         elif $mode == "multi" or $mode == "deferred" then "deferred-leftover"
         else $mode end) as $reason
      | "rollover_candidate: sid=\($sid[0:8])… streak=\($streak) first429=\($n.first429At // 0) last429=\($n.last429At // 0) healthy=\($e.healthyAt // 0) exit=\($e.egress_ip // "-") run=\($e.run // "-") action=\($action) reason=\($reason)"
    ' 2>/dev/null || true
fi
# R3955: repeated evaluation of the same evidence (e.g. an extra-exit 429
# followed by the canonical hot switch / round end) must not rewrite or
# re-trigger a request that was already queued for this exact (run,
# first429At). Only an actionable trigger sets the marker below; a waiting
# request leaves no marker so it can still become actionable later. The
# candidate stays visible in rollover_candidates so a healthy round does not
# mistake the already-queued request for stale evidence and delete it.
REQUESTED_ALREADY=0
CHOSEN_USER=false
CHOSEN_CONT=false
CHOSEN_FIRST=0
if [ -n "$CHOSEN" ]; then
  if [ "$CHOSEN" = "$POOL_SID" ]; then
    REQUESTED_ALREADY="$_POOL_REQ_ALREADY"
    CHOSEN_USER="$_POOL_USER"
    CHOSEN_CONT="$_POOL_CONT"
    CHOSEN_FIRST="$_POOL_FIRST"
  else
    # Defensive fallback for a hypothetical caller-selected session that was
    # not the pool head; normally CHOSEN is always POOL_SID.
    {
      IFS= read -r REQUESTED_ALREADY || true
      IFS= read -r CHOSEN_USER || true
      IFS= read -r CHOSEN_CONT || true
      IFS= read -r CHOSEN_FIRST || true
    } < <(printf '%s' "$NEW" | jq -r --arg sid "$CHOSEN" --arg run "$RUN" '
      (.sessions[$sid] // {}) as $s
      | (if (($s.requestedRun // "") == $run)
             and (($s.requestedFirst429At // 0) > 0)
             and (($s.requestedFirst429At // 0) == ($s.first429At // 0))
          then "1" else "0" end),
        ($s.userInitiated == true),
        ($s.continuation == true),
        ($s.first429At // 0)' 2>/dev/null)
  fi
  [ "$REQUESTED_ALREADY" = "1" ] || REQUESTED_ALREADY=0
  [ "$CHOSEN_USER" = "true" ] || CHOSEN_USER=false
  [ "$CHOSEN_CONT" = "true" ] || CHOSEN_CONT=false
  case "$CHOSEN_FIRST" in ''|*[!0-9]*) CHOSEN_FIRST=0 ;; esac
fi
# R4029: fold the chosen-session reset/marker into the deferred-marking jq
# below so a trigger/requeue mutates NEW once instead of twice.
_RESET_CHOSEN=0
_MARK_REQUESTED=0
if [ -n "$CHOSEN" ]; then
  FILE="$DIR/$CHOSEN.json"
  TMP="$FILE.tmp.$$"
  # F3：waiting 请求保留时记录 waitingSince / waitingRuns（跨 run 累计在请求文件里），
  # 并在 waitingRuns>=2 或等待超过 10 分钟时只发一次 owner 汇总提示标记。
  _WAIT_SINCE="$TS"
  _WAIT_RUNS=1
  _WAIT_NOTICE=0
  _WAIT_SUMMARY=0
  _WAIT_LAST_RUN="$RUN"
  if [ "$CHOSEN_ACTIONABLE" != "1" ] && [ -s "$FILE" ] && command -v jq >/dev/null 2>&1; then
    _prev_since=0; _prev_runs=0; _prev_notice=0; _prev_last_run=""
    {
      IFS= read -r _prev_since || true
      IFS= read -r _prev_runs || true
      IFS= read -r _prev_notice || true
      IFS= read -r _prev_last_run || true
    } < <(jq -r '(.waitingSince // 0), (.waitingRuns // 0), (.waitingNoticeAt // 0), (.waitingLastRun // "")' "$FILE" 2>/dev/null)
    case "$_prev_since" in ''|*[!0-9]*) _prev_since=0 ;; esac
    case "$_prev_runs" in ''|*[!0-9]*) _prev_runs=0 ;; esac
    case "$_prev_notice" in ''|*[!0-9]*) _prev_notice=0 ;; esac
    [ "$_prev_since" -gt 0 ] && [ "$_prev_since" -le "$TS" ] && _WAIT_SINCE="$_prev_since"
    # 同一 run 多次重评只计一次 waitingRuns；跨 run 才递增并触发一次性提示。
    if [ -n "$_prev_last_run" ] && [ "$_prev_last_run" = "$RUN" ] && [ "$_prev_runs" -gt 0 ]; then
      _WAIT_RUNS="$_prev_runs"
    else
      _WAIT_RUNS=$((_prev_runs + 1))
    fi
    _WAIT_NOTICE="$_prev_notice"
  fi
  if [ "$CHOSEN_ACTIONABLE" != "1" ] && [ "$_WAIT_NOTICE" -eq 0 ] \
     && { [ "$_WAIT_RUNS" -ge 2 ] || [ "$TS" -ge $((_WAIT_SINCE + 600000)) ]; }; then
    _WAIT_NOTICE="$TS"
    _WAIT_SUMMARY=1
  fi
  if [ "$REQUESTED_ALREADY" = "1" ]; then
    echo "rollover: request already queued for $(redact_sid "$CHOSEN") (reason=$REASON, first429At=$CHOSEN_FIRST, run=$RUN); not rewriting or re-triggering"
    _RESET_CHOSEN=1
  elif {
      # R4029: pure-bash equivalent of the old jq request object
      # {sid:$sid,ts:$ts,first429At:$first,reason:$reason,run:$run,
      #  userInitiated:$user,continuation:$cont}; every value is escaped here.
      json_escape_var "$CHOSEN" _ch_esc
      json_escape_var "$REASON" _reason_esc
      json_escape_var "$RUN" _req_run_esc
      if [ "$CHOSEN_ACTIONABLE" = "1" ]; then
        printf '{"sid":"%s","ts":%s,"first429At":%s,"reason":"%s","run":"%s","userInitiated":%s,"continuation":%s}\n' \
          "$_ch_esc" "$TS" "$CHOSEN_FIRST" "$_reason_esc" "$_req_run_esc" "$CHOSEN_USER" "$CHOSEN_CONT" > "$TMP"
      else
        printf '{"sid":"%s","ts":%s,"first429At":%s,"reason":"%s","run":"%s","userInitiated":%s,"continuation":%s,"waitingSince":%s,"waitingRuns":%s,"waitingNoticeAt":%s,"waitingLastRun":"%s"}\n' \
          "$_ch_esc" "$TS" "$CHOSEN_FIRST" "$_reason_esc" "$_req_run_esc" "$CHOSEN_USER" "$CHOSEN_CONT" \
          "$_WAIT_SINCE" "$_WAIT_RUNS" "$_WAIT_NOTICE" "$_req_run_esc" > "$TMP"
      fi
    } 2>/dev/null && mv -f "$TMP" "$FILE" 2>/dev/null; then
    if [ "$CHOSEN_ACTIONABLE" = "1" ]; then
      TRIGGERED=1
      # R2700 (operator: "重置为0"): reset the switched session's counter to 0;
      # the remaining sessions wait for later rounds instead of all switching at once.
      # R2914: the chosen one is no longer deferred; the leftover candidates are
      # marked below so they survive the next run.
      # R3955: persist the idempotence marker only for an actionable trigger.
      _RESET_CHOSEN=1
      _MARK_REQUESTED=1
      echo "rollover request written: $(redact_sid "$CHOSEN") (reason=$REASON, dir=$DIR)"
    else
      # R2780: the owner is stopped/halted/offline. Keep the request durable so
      # it switches when the Bot resumes, but do NOT report it as a completed
      # switch or reset the 429 counter.
      WAITING=1
      echo "rollover request kept for waiting session: $(redact_sid "$CHOSEN") (reason=$REASON, dir=$DIR, waitingSince=$_WAIT_SINCE, waitingRuns=$_WAIT_RUNS)"
      if [ "$_WAIT_SUMMARY" = "1" ]; then
        echo "rollover: waiting owner summary once for $(redact_sid "$CHOSEN") (waitingSince=$_WAIT_SINCE, waitingRuns=$_WAIT_RUNS, waitedMs=$((TS - _WAIT_SINCE)))"
        notify_waiting_summary "$(redact_sid "$CHOSEN")" "$_WAIT_SINCE" "$_WAIT_RUNS" "$((TS - _WAIT_SINCE))"
      fi
    fi
  else
    rm -f "$TMP" 2>/dev/null || true
    echo "::warning::rollover request write failed: $(redact_sid "$CHOSEN") (dir=$DIR)"
  fi
fi

# R2914: pin the leftovers as deferred. Only candidates from this round are
# touched (a seed-DOA filtered or healthy session must never be resurrected).
# R2915: a selected-but-not-written candidate (write failure) keeps every
# candidate deferred for the next attempt; there is no provider cooldown path.
MARK_ALL=0
MARK_EXCEPT=""
if [ -n "$CHOSEN" ] && { [ "$TRIGGERED" = "1" ] || [ "$WAITING" = "1" ] || [ "$REQUESTED_ALREADY" = "1" ]; }; then
  MARK_EXCEPT="$CHOSEN"
elif [ -n "$CHOSEN" ]; then
  MARK_ALL=1
fi
if [ "$CANDIDATE_N" -gt 0 ] && { [ "$MARK_ALL" = "1" ] || [ -n "$MARK_EXCEPT" ]; }; then
  NEW=$(printf '%s' "$NEW" | jq -c --argjson ts "$TS" --argjson cands "$CANDIDATES" \
    --argjson all "$MARK_ALL" --arg exclude "$MARK_EXCEPT" \
    --arg sid "$CHOSEN" --arg run "$RUN" --argjson first "$CHOSEN_FIRST" \
    --argjson reset "$_RESET_CHOSEN" --argjson mark "$_MARK_REQUESTED" '
      ($cands | map(.sid)) as $cs
      | (if $reset == 1 and $sid != "" then .sessions[$sid].streak = 0 else . end)
      | .sessions |= with_entries(
          .key as $k
          | if $k == $sid and $mark == 1 then
              .value.requestedRun = $run
              | .value.requestedFirst429At = $first
            else . end
          | if ($cs | index($k)) == null then .
            elif ($all == 1) or ($k != $exclude) then
              .value.deferred = true
              | .value.deferredAt = ((.value.deferredAt // 0) as $d | if $d > 0 then $d else $ts end)
            else
              .value.deferred = false
              | .value.deferredAt = 0
            end
        )' 2>/dev/null || printf '%s' "$NEW")
fi

# Persist the per-session counters even when nothing was selected: the next
# quota round rebuilds from fresh evidence, so a round without 429 clears it.
TMP_S="$STREAKS.tmp.$$"
if printf '%s\n' "$NEW" > "$TMP_S" 2>/dev/null && mv -f "$TMP_S" "$STREAKS" 2>/dev/null; then
  :
else
  rm -f "$TMP_S" 2>/dev/null || true
  echo "::warning::rollover: cannot persist $STREAKS"
fi

if [ "$TRIGGERED" = "1" ]; then
  write_rollover_result_file "$CHOSEN" true false "$CANDIDATE_N" "$ACTIONABLE_N" true "$MODE" "actionable-rollover"
  echo "rollover_triggered=1"
else
  RES_ACTIONABLE=false
  RES_WAITING=false
  RES_REASON=""
  if [ -n "$CHOSEN" ]; then
    if [ "$CHOSEN_ACTIONABLE" = "1" ] && [ "$REQUESTED_ALREADY" = "1" ]; then
      RES_ACTIONABLE=true
      RES_REASON="actionable-rollover-existing"
    elif [ "$CHOSEN_ACTIONABLE" != "1" ]; then
      RES_WAITING=true
      RES_REASON="owner-not-actionable"
    else
      RES_REASON="rollover-write-failed"
    fi
  elif [ "$WAITING" = "1" ]; then
    RES_WAITING=true
    RES_REASON="owner-not-actionable"
  elif [ "$CANDIDATE_N" -gt 0 ]; then
    RES_REASON="no-actionable-rollover"
  else
    RES_REASON="no-candidates"
  fi
  write_rollover_result_file "$CHOSEN" "$RES_ACTIONABLE" "$RES_WAITING" "$CANDIDATE_N" "$ACTIONABLE_N" false "$MODE" "$RES_REASON"
  if [ "$WAITING" = "1" ]; then
    echo "rollover: request queued for a waiting session; switch happens after the Bot resumes"
    echo "rollover_waiting=1"
  elif [ "$REQUESTED_ALREADY" = "1" ]; then
    echo "rollover: $CANDIDATE_N candidate(s) include an already-queued request (mode=$MODE); keeping it without rewriting"
  elif [ "$CANDIDATE_N" -gt 0 ]; then
    echo "rollover: $CANDIDATE_N session(s) with 429 evidence but no switch this round (mode=$MODE)"
  else
    echo "rollover: no session with 429 evidence this round; nothing to switch"
  fi
  echo "rollover_triggered=0"
fi
