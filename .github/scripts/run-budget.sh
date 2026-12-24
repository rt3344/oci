#!/usr/bin/env bash
# R3952: gradual-recovery run-time budget for the CI loop.
#
# Operator policy (2026-12-18; R4033/R4039 updated 2026-12-24):
#   * Budget recovers gradually at 1/R of elapsed wall time (default R=10):
#     every 10 seconds of wall clock restores 1 second of allowance, both
#     while a round is running and while it is idle.
#   * R4033: the account balance has NO capacity cap and accumulates across
#     days/windows. CI_RUN_BUDGET_LIMIT_SECONDS is only the per-round cap;
#     reserve grants allowance = min(remaining, limit) and leaves any surplus
#     in the ledger. Negative scaled debt is accumulated credit.
#   * Automatic cold starts (schedule, watchdog, clean recovery) need at
#     least 90m of accumulated allowance: remaining >=
#     CI_RUN_BUDGET_AUTO_MIN_START_SECONDS (default 5400).
#   * R4039: when a round ends early and the successor is an immediate
#     self-relay (--mode relay), it only needs
#     self_relay_min_start = min(user_min, auto_min) (default 1800s = 30m).
#     The cold-stop card/watchdog still use the auto threshold. Below the
#     self-relay threshold the relay is held until cold auto recovery.
#   * User starts (manual dispatch or Telegram /start) need at least 30m:
#     remaining >= CI_RUN_BUDGET_USER_MIN_START_SECONDS (default 1800).
#     There is no reset/bypass: a held start waits for gradual recovery.
#   * ONLY the Run OpenCode step is charged. The reserve gate writes a
#     conservative worst-case reservation so a crashed runner cannot bypass
#     the cap; finalize replaces it with the measured OpenCode intervals (zero
#     intervals when OpenCode was skipped or never launched). Restore/select,
#     self-tests, upload/publish, snapshot, relay and notify steps are free.
#
# State format: `token:start_epoch:end_epoch;...` in CI_RUN_BUDGET_LEDGER.
# Each interval charges its full duration at its start (conservative); the
# global scaled debt (debt*R) decays by 1 unit per elapsed second without a
# zero floor (negative debt = accumulated account credit). A reserved round
# stores `start=reserve_now`, `end=reserve_now+floor(allowance*R/(R-1))`.
# If the runner dies/cancels before finalize, that full reservation stays in
# the ledger and recovers only gradually. When more than 12 entries are
# written, completed old intervals fold into `_carry:earliest_start:
# earliest_start+total_duration` (same earliest anchor + total duration, so
# the no-floor balance is mathematically unchanged); the current finalize
# token is excluded so retries remain idempotent.
#
# The budget deadline handed to OpenCode is an offset from the ACTUAL OpenCode
# launch time: floor((allowance - margin) * R / (R - 1)). Setup/teardown wall
# time is not charged and does not shrink the round deadline.
#
# Operator knobs (CI_RUN_BUDGET_LIMIT_SECONDS, CI_RUN_BUDGET_RECOVERY_DIVISOR,
# CI_RUN_BUDGET_TAIL_MARGIN_SECONDS, CI_RUN_BUDGET_AUTO_MIN_START_SECONDS,
# CI_RUN_BUDGET_USER_MIN_START_SECONDS) come from repository variables; the
# DEFAULT_* constants below are only single-source fallbacks when unset/invalid.
# Callers must not duplicate those defaults.
#
# Usage:
#   run-budget.sh check      [--repo owner/repo] [--now epoch] [--mode auto|user|relay]
#   run-budget.sh reserve    [--repo owner/repo] [--now epoch] [--mode auto|user|relay] [--current epoch] [--token id]
#   run-budget.sh finalize   [--repo owner/repo] [--now epoch] [--mode auto|user|relay] --token id
#                            [--start epoch --end epoch | --intervals "s:e;s:e;..."]
#   run-budget.sh wait-reason [--resume-at epoch] [--mode auto|user|relay]
#
# --mode defaults to auto (the stricter cold-start gate); user starts pass
# --mode user; an early-ended round's self-relay passes --mode relay.
# --current is accepted as a compatibility no-op. Output is key=value on
# stdout; exits 0 on a decision, non-zero when the ledger cannot be
# read/validated/written (callers fail closed).
set -uo pipefail

CMD="${1:-}"
[ $# -gt 0 ] && shift

DEFAULT_LIMIT=5400
DEFAULT_RECOVERY_DIVISOR=10
DEFAULT_MARGIN=120
DEFAULT_AUTO_MIN=5400
DEFAULT_USER_MIN=1800

VAR="${CI_RUN_BUDGET_LEDGER_VAR:-CI_RUN_BUDGET_LEDGER}"
LIMIT="${CI_RUN_BUDGET_LIMIT_SECONDS:-$DEFAULT_LIMIT}"
RECOVERY_DIVISOR="${CI_RUN_BUDGET_RECOVERY_DIVISOR:-$DEFAULT_RECOVERY_DIVISOR}"
MARGIN="${CI_RUN_BUDGET_TAIL_MARGIN_SECONDS:-$DEFAULT_MARGIN}"
AUTO_MIN="${CI_RUN_BUDGET_AUTO_MIN_START_SECONDS:-$DEFAULT_AUTO_MIN}"
USER_MIN="${CI_RUN_BUDGET_USER_MIN_START_SECONDS:-$DEFAULT_USER_MIN}"
REPO="${GITHUB_REPOSITORY:-}"
NOW_ARG="${CI_RUN_BUDGET_NOW:-}"
TOKEN="${CI_RUN_BUDGET_TOKEN:-}"
START_ARG=""
END_ARG=""
INTV_ARG=""
INTV_GIVEN=0
GATE="${CI_RUN_BUDGET_MODE:-auto}"
CUR_ARG=""
RESUME_AT=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)  REPO="${2:-}"; shift 2 ;;
    --token) TOKEN="${2:-}"; shift 2 ;;
    --start) START_ARG="${2:-}"; shift 2 ;;
    --end)   END_ARG="${2:-}"; shift 2 ;;
    --intervals) INTV_ARG="${2:-}"; INTV_GIVEN=1; shift 2 ;;
    --now)   NOW_ARG="${2:-}"; shift 2 ;;
    --mode)  GATE="${2:-}"; shift 2 ;;
    --current) CUR_ARG="${2:-}"; shift 2 ;;
    --resume-at) RESUME_AT="${2:-}"; shift 2 ;;
    *)
      echo "run-budget: unknown argument: $1" >&2
      exit 64
      ;;
  esac
done

case "$CMD" in
  check|reserve|finalize|wait-reason) ;;
  *)
    echo "run-budget: usage: $0 check|reserve|finalize|wait-reason [options]" >&2
    exit 64
    ;;
esac
case "$GATE" in
  auto|user|relay) ;;
  *)
    echo "run-budget: invalid mode: $GATE (expected auto|user|relay)" >&2
    exit 64
    ;;
esac
case "$CUR_ARG" in
  ''|*[!0-9]*) ;;
  *)
    # Kept only so older callers passing --current still work; the deadline
    # is anchored at the actual OpenCode launch, not at reserve time.
    ;;
esac

case "$LIMIT" in ''|*[!0-9]*) LIMIT=$DEFAULT_LIMIT ;; esac
[ "$LIMIT" -gt 0 ] 2>/dev/null || LIMIT=$DEFAULT_LIMIT
case "$RECOVERY_DIVISOR" in ''|*[!0-9]*) RECOVERY_DIVISOR=$DEFAULT_RECOVERY_DIVISOR ;; esac
if [ "$RECOVERY_DIVISOR" -lt 2 ] 2>/dev/null; then RECOVERY_DIVISOR=$DEFAULT_RECOVERY_DIVISOR; fi
case "$MARGIN" in ''|*[!0-9]*) MARGIN=$DEFAULT_MARGIN ;; esac
# A tail margin >= the limit could never launch; clamp to limit-1 (0 when
# limit=1) so custom test/operator values still have a well-defined decision.
if [ "$MARGIN" -ge "$LIMIT" ]; then MARGIN=$((LIMIT - 1)); fi
case "$AUTO_MIN" in ''|*[!0-9]*) AUTO_MIN=$DEFAULT_AUTO_MIN ;; esac
case "$USER_MIN" in ''|*[!0-9]*) USER_MIN=$DEFAULT_USER_MIN ;; esac
# A launch always needs allowance > margin (else zero runway). Keep both
# thresholds above that floor and never above the cap.
_floor=$((MARGIN + 1))
if [ "$AUTO_MIN" -lt "$_floor" ]; then AUTO_MIN="$_floor"; fi
if [ "$USER_MIN" -lt "$_floor" ]; then USER_MIN="$_floor"; fi
if [ "$AUTO_MIN" -gt "$LIMIT" ]; then AUTO_MIN="$LIMIT"; fi
if [ "$USER_MIN" -gt "$LIMIT" ]; then USER_MIN="$LIMIT"; fi
# R4039: self-relay threshold reuses existing knobs (no new repository
# variable): min(user_min, auto_min), default 1800s.
RELAY_MIN="$USER_MIN"
if [ "$AUTO_MIN" -lt "$RELAY_MIN" ]; then RELAY_MIN="$AUTO_MIN"; fi

if [ "$CMD" = "wait-reason" ]; then
  if [ "$AUTO_MIN" -ge 60 ] && [ $((AUTO_MIN % 60)) -eq 0 ]; then
    _need="$((AUTO_MIN / 60)) 分钟"
  else
    _need="${AUTO_MIN} 秒"
  fi
  _hint=""
  case "$RESUME_AT" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$RESUME_AT" -gt 0 ]; then
        _hint=$(TZ="${TG_TZ:-Asia/Shanghai}" date -d "@$RESUME_AT" '+%Y-%m-%d %H:%M %Z' 2>/dev/null || true)
      fi
      ;;
  esac
  printf '自动续跑需剩余运行预算至少恢复 %s（每 %s 秒恢复 1 秒）' "$_need" "$RECOVERY_DIVISOR"
  [ -z "$_hint" ] || printf '（预计 %s）' "$_hint"
  printf '\n'
  exit 0
fi

case "$NOW_ARG" in
  ''|*[!0-9]*) NOW=$(date +%s) ;;
  *) NOW="$NOW_ARG" ;;
esac

if [ -z "$REPO" ]; then
  echo "error=missing_repo"
  exit 64
fi

if [ -z "$TOKEN" ]; then
  TOKEN="r${NOW}_$$"
fi
case "$TOKEN" in
  *[!A-Za-z0-9_.-]*|'')
    echo "error=invalid_token"
    exit 64
    ;;
esac

ERRF="$(mktemp "${TMPDIR:-/tmp}/run-budget.XXXXXX")" || {
  echo "error=mktemp_failed"
  exit 2
}
trap 'rm -f "$ERRF"' EXIT

# `gh variable get` prints "variable not found"/404 when the variable has
# never been created; that is an empty ledger. Any other API failure must not
# be mistaken for "no usage" (that would silently bypass the cap).
RAW=""
if out=$(gh variable get "$VAR" --repo "$REPO" 2>"$ERRF"); then
  RAW="$out"
else
  if grep -qiE 'not found|404|not Found' "$ERRF"; then
    RAW=""
  else
    cat "$ERRF" >&2
    echo "error=ledger_read_failed"
    exit 2
  fi
fi
RAW="$(printf '%s' "$RAW" | tr -d '\r\n' | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"

AWK_OUT="$(
  printf '%s' "$RAW" | awk \
    -v mode="$CMD" \
    -v raw="$RAW" \
    -v now="$NOW" \
    -v limit="$LIMIT" \
    -v div="$RECOVERY_DIVISOR" \
    -v margin="$MARGIN" \
    -v gate="$GATE" \
    -v auto_min="$AUTO_MIN" \
    -v user_min="$USER_MIN" \
    -v relay_min="$RELAY_MIN" \
    -v tok_arg="$TOKEN" \
    -v st_arg="$START_ARG" \
    -v end_arg="$END_ARG" \
    -v intv_arg="$INTV_ARG" \
    -v intv_given="$INTV_GIVEN" '
  function sort_entries(    i, j, kt, ks, ke) {
    for (i = 2; i <= n; i++) {
      kt = tk[i]; ks = st[i]; ke = en[i]
      j = i - 1
      while (j >= 1 && st[j] > ks) {
        tk[j + 1] = tk[j]; st[j + 1] = st[j]; en[j + 1] = en[j]
        j--
      }
      tk[j + 1] = kt; st[j + 1] = ks; en[j + 1] = ke
    }
  }
  # Scaled debt (seconds * div) at time t. Each interval charges its full
  # duration * div at its start; wall-clock time then decays debt by 1 unit
  # per second. R4033: no zero floor — negative debt is accumulated account
  # credit and carries across days/windows without a capacity cap.
  function debt_r_at(t,    i, gap, d, last, any) {
    d = 0; any = 0; last = 0
    for (i = 1; i <= n; i++) {
      if (st[i] > t) continue
      if (!any) {
        last = st[i]; any = 1
      } else {
        gap = st[i] - last
        if (gap > 0) { d -= gap; last = st[i] }
      }
      d += (en[i] - st[i]) * div
    }
    if (any && t > last) {
      gap = t - last
      if (gap > 0) d -= gap
    }
    return d
  }
  function remaining_at(t,    remr) {
    remr = limit * div - debt_r_at(t)
    if (remr <= 0) return 0
    # R4033: no cap at limit; limit only caps one round of allowance.
    return int(remr / div)
  }
  function calc_next_at(target_rem,    target, dnow, lo, hi, mid) {
    # Available when floor(remR/div) >= target_rem, i.e.
    # debtR <= (limit-target_rem)*div.
    target = (limit - target_rem) * div
    if (target < 0) target = 0
    dnow = debt_r_at(now)
    lo = now + 1
    hi = now + dnow + 1
    if (hi < lo) hi = lo
    while (lo < hi) {
      mid = int((lo + hi) / 2)
      if (debt_r_at(mid) <= target) hi = mid
      else lo = mid + 1
    }
    return lo
  }
  # Index of the first entry still affecting debt at now. R4033: negative
  # scaled debt is accumulated credit and must keep its earliest anchor, so
  # a prefix is dropped only when scaled debt is exactly zero at a boundary
  # (mathematically identical for all future times).
  function live_start(    i, gap, d, last, any, keep) {
    d = 0; any = 0; last = 0; keep = 1
    for (i = 1; i <= n; i++) {
      if (st[i] > now) return keep
      if (!any) {
        last = st[i]; any = 1; keep = i
      } else {
        gap = st[i] - last
        if (gap > 0) { d -= gap; last = st[i] }
        if (d == 0) keep = i
      }
      d += (en[i] - st[i]) * div
    }
    return keep
  }
  # R4033: fold completed old intervals into one `_carry` anchor when the
  # ledger exceeds 12 entries. With no zero floor, debt at t depends only on
  # total duration and the earliest start, so folding is exact. Exclude the
  # current finalize token family (idempotent retries) and entries still in
  # flight (end > now).
  function fold_entries(m,    i, eligible, carry_start, carry_dur, have_carry, km, kt2, ks2, ke2, kt3, ks3, ke3, kti, ksi, kei, j) {
    if (m <= 12) return m
    carry_start = 0; carry_dur = 0; have_carry = 0; km = 0
    split("", kt2); split("", ks2); split("", ke2)
    for (i = 1; i <= m; i++) {
      eligible = 1
      if (mode == "finalize" && (ot[i] == tok_arg || index(ot[i], tok_arg ".") == 1)) eligible = 0
      if (oe[i] > now && ot[i] != "_carry") eligible = 0
      if (eligible) {
        if (!have_carry || os[i] < carry_start) carry_start = os[i]
        carry_dur += oe[i] - os[i]
        have_carry = 1
      } else {
        km++
        kt2[km] = ot[i]; ks2[km] = os[i]; ke2[km] = oe[i]
      }
    }
    if (!have_carry) return m
    km++
    kt2[km] = "_carry"; ks2[km] = carry_start; ke2[km] = carry_start + carry_dur
    # sort folded list by start (stable enough for equal starts)
    for (i = 1; i <= km; i++) {
      kt3[i] = kt2[i]; ks3[i] = ks2[i]; ke3[i] = ke2[i]
    }
    for (i = 2; i <= km; i++) {
      kti = kt3[i]; ksi = ks3[i]; kei = ke3[i]; j = i - 1
      while (j >= 1 && ks3[j] > ksi) {
        ks3[j + 1] = ks3[j]; kt3[j + 1] = kt3[j]; ke3[j + 1] = ke3[j]
        j--
      }
      ks3[j + 1] = ksi; kt3[j + 1] = kti; ke3[j + 1] = kei
    }
    for (i = 1; i <= km; i++) {
      ot[i] = kt3[i]; os[i] = ks3[i]; oe[i] = ke3[i]
    }
    return km
  }
  BEGIN {
    n = 0
    bad = 0
    if (raw != "" && raw != "-") {
      m = split(raw, parts, ";")
      for (i = 1; i <= m; i++) {
        if (split(parts[i], f, ":") != 3) { bad = 1; continue }
        if (f[1] !~ /^[A-Za-z0-9_.-]+$/ || f[2] !~ /^[0-9]+$/ || f[3] !~ /^[0-9]+$/) {
          bad = 1; continue
        }
        s = f[2] + 0
        e = f[3] + 0
        if (e < s) { bad = 1; continue }
        n++
        tk[n] = f[1]
        st[n] = s
        en[n] = e
      }
    }
    if (bad) {
      print "error=invalid_ledger"
      exit 2
    }
    sort_entries()

    avail = 0
    rem = 0
    used = 0
    next_at = 0
    allowance = 0
    start_out = 0
    deadline_offset = 0
    active_seconds = 0
    avail_target = (gate == "auto" ? auto_min : (gate == "relay" ? relay_min : user_min))

    if (mode == "reserve") {
      rem = remaining_at(now)
      if (rem >= avail_target) {
        avail = 1
        # R4033: limit is the per-round cap only; surplus stays in the account.
        allowance = (rem > limit ? limit : rem)
      } else {
        avail = 0
        next_at = calc_next_at(avail_target)
      }
      if (avail) {
        start_out = now
        # Max gross active duration the allowance can fund with in-run
        # recovery: d * (div-1)/div <= allowance.
        max_gross = int(allowance * div / (div - 1))
        if (max_gross < allowance) max_gross = allowance
        deadline_offset = int((allowance - margin) * div / (div - 1))
        if (deadline_offset < 0) deadline_offset = 0
        n++
        tk[n] = tok_arg
        st[n] = now
        en[n] = now + max_gross
        sort_entries()
        rem = remaining_at(now)
        used = limit - rem
      } else {
        used = limit - rem
      }
    } else if (mode == "finalize") {
      if (tok_arg == "" || tok_arg !~ /^[A-Za-z0-9_.-]+$/) {
        print "error=invalid_arguments"
        exit 64
      }
      res_start = -1
      for (i = 1; i <= n; i++) {
        if (tk[i] == tok_arg) { res_start = st[i]; break }
      }
      # Parse measured Run OpenCode intervals. `--intervals ""` explicitly
      # means zero intervals (skipped OpenCode -> zero charge).
      ni = 0
      bad_int = 0
      if (intv_given) {
        if (intv_arg != "") {
          m = split(intv_arg, segs, ";")
          for (j = 1; j <= m; j++) {
            if (split(segs[j], f2, ":") != 2) { bad_int = 1; continue }
            if (f2[1] !~ /^[0-9]+$/ || f2[2] !~ /^[0-9]+$/) { bad_int = 1; continue }
            s2 = f2[1] + 0
            e2 = f2[2] + 0
            if (e2 < s2) { bad_int = 1; continue }
            # Never charge before the reservation; clamp clock skew/corrupt
            # starts and cap giant spans at one full recovery horizon.
            if (res_start >= 0 && s2 < res_start) s2 = res_start
            if (e2 > s2 + limit * div) e2 = s2 + limit * div
            if (e2 > s2) {
              ni++; ivs[ni] = s2; ive[ni] = e2
              active_seconds += e2 - s2
            }
          }
        }
      } else {
        if (st_arg == "" || end_arg == "" ||
            st_arg !~ /^[0-9]+$/ || end_arg !~ /^[0-9]+$/) {
          print "error=invalid_arguments"
          exit 64
        }
        s2 = st_arg + 0
        e2 = end_arg + 0
        if (e2 < s2) e2 = s2
        if (res_start >= 0 && s2 < res_start) s2 = res_start
        if (e2 < s2) e2 = s2
        if (e2 > s2 + limit * div) e2 = s2 + limit * div
        if (e2 > s2) {
          ni = 1; ivs[1] = s2; ive[1] = e2
          active_seconds = e2 - s2
        }
      }
      if (bad_int) {
        print "error=invalid_arguments"
        exit 64
      }

      # Replace the reservation token (and any previously derived intervals)
      # with the measured OpenCode interval(s).
      keep = 0
      for (i = 1; i <= n; i++) {
        if (tk[i] == tok_arg || index(tk[i], tok_arg ".") == 1) continue
        keep++
        tk[keep] = tk[i]; st[keep] = st[i]; en[keep] = en[i]
      }
      n = keep
      for (j = 1; j <= ni; j++) {
        n++
        if (j == 1) tk[n] = tok_arg
        else tk[n] = tok_arg "." j
        st[n] = ivs[j]
        en[n] = ive[j]
      }
      sort_entries()
      rem = remaining_at(now)
      used = limit - rem
      if (rem >= avail_target) {
        avail = 1
      } else {
        avail = 0
        next_at = calc_next_at(avail_target)
      }
    } else {
      rem = remaining_at(now)
      used = limit - rem
      if (rem >= avail_target) {
        avail = 1
      } else {
        avail = 0
        next_at = calc_next_at(avail_target)
      }
    }

    k = live_start()
    m = 0
    for (i = k; i <= n; i++) {
      m++
      ot[m] = tk[i]; os[m] = st[i]; oe[m] = en[i]
    }
    m = fold_entries(m)
    out = ""
    for (i = 1; i <= m; i++) {
      if (out != "") out = out ";"
      out = out ot[i] ":" os[i] ":" oe[i]
    }
    if (out == "") out = "-"
    self_relay_avail = (rem >= relay_min ? 1 : 0)

    print "available=" (avail ? "true" : "false")
    print "used=" used
    print "remaining=" rem
    print "next_at=" next_at
    print "self_relay_available=" (self_relay_avail ? "true" : "false")
    print "self_relay_min_start=" relay_min
    print "limit=" limit
    print "recovery_divisor=" div
    print "margin=" margin
    print "start_mode=" gate
    print "auto_min_start=" auto_min
    print "user_min_start=" user_min
    print "min_start=" avail_target
    if (mode == "reserve" && avail) {
      print "token=" tok_arg
      print "start=" start_out
      print "allowance=" allowance
      print "deadline_offset=" deadline_offset
    }
    if (mode == "finalize") {
      print "active_seconds=" active_seconds
    }
    print "ledger=" out
  }
  '
)"
AWK_RC=$?
if [ "$AWK_RC" -ne 0 ]; then
  printf '%s\n' "$AWK_OUT"
  exit "$AWK_RC"
fi

field() {
  printf '%s\n' "$AWK_OUT" | sed -n "s/^$1=//p" | tail -1
}

AVAIL="$(field available)"
NEW_LEDGER="$(field ledger)"
if [ -z "$AVAIL" ] || [ -z "$NEW_LEDGER" ]; then
  printf '%s\n' "$AWK_OUT"
  echo "error=empty_decision"
  exit 2
fi

# check is read-only; reserve only writes when it actually hands out budget;
# finalize always persists the actual intervals (and the pruning).
if [ "$CMD" = "finalize" ] || { [ "$CMD" = "reserve" ] && [ "$AVAIL" = "true" ]; }; then
  if ! gh variable set "$VAR" --body "$NEW_LEDGER" --repo "$REPO" >/dev/null 2>&1; then
    printf '%s\n' "$AWK_OUT"
    echo "error=ledger_write_failed"
    exit 2
  fi
fi

printf '%s\n' "$AWK_OUT"
exit 0
