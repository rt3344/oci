#!/usr/bin/env bash
# R3916: gradual-recovery run-time budget for the CI loop.
#
# Operator requirement: no hardcoded 12h window. Budget recovers gradually at
# 1/R of elapsed wall time (default R=12): every 12 seconds of wall clock
# restores 1 second of allowance. Elapsed time counts both while a round is
# running and while idle.
#
# State format: `token:start_epoch:end_epoch;...` in CI_RUN_BUDGET_LEDGER.
# Each interval charges its full duration at its start (conservative); the
# global debt then decays by 1/R second per elapsed second (scaled debtR =
# debt*R decays 1 unit per second). A reserved round stores end=start+B where
# B is the max gross active duration its allowance can fund with in-run
# recovery (`floor(allowance*R/(R-1))`); finalize replaces it with the actual
# end. If the runner dies/cancels before finalize, the full reservation stays
# in the ledger and still recovers only gradually.
#
# A round is admitted only when remaining allowance (floored seconds) is
# greater than tail margin + CI_RUN_BUDGET_MIN_START_SECONDS (default 600).
# Reserve also rejects a round when the computed absolute deadline has already
# passed at reserve time (--current, default --now), failing closed as a clean
# budget hold.
#
# Recovery divisor is configurable via CI_RUN_BUDGET_RECOVERY_DIVISOR
# (default 12; values < 2 or non-numeric fall back to 12). There is no window.
#
# Usage:
#   run-budget.sh check    [--repo owner/repo] [--now epoch]
#   run-budget.sh reserve  [--repo owner/repo] [--now epoch] [--current epoch] [--token id]
#   run-budget.sh finalize [--repo owner/repo] [--now epoch] --token id --start epoch --end epoch
#
# Output is key=value on stdout; exits 0 on a decision, non-zero when the
# ledger cannot be read/validated/written (callers fail closed).
set -uo pipefail

CMD="${1:-}"
[ $# -gt 0 ] && shift

VAR="${CI_RUN_BUDGET_LEDGER_VAR:-CI_RUN_BUDGET_LEDGER}"
LIMIT="${CI_RUN_BUDGET_LIMIT_SECONDS:-3600}"
RECOVERY_DIVISOR="${CI_RUN_BUDGET_RECOVERY_DIVISOR:-12}"
MARGIN="${CI_RUN_BUDGET_TAIL_MARGIN_SECONDS:-120}"
MIN_START="${CI_RUN_BUDGET_MIN_START_SECONDS:-600}"
REPO="${GITHUB_REPOSITORY:-}"
NOW_ARG="${CI_RUN_BUDGET_NOW:-}"
CUR_ARG=""
TOKEN="${CI_RUN_BUDGET_TOKEN:-}"
START_ARG=""
END_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)  REPO="${2:-}"; shift 2 ;;
    --token) TOKEN="${2:-}"; shift 2 ;;
    --start) START_ARG="${2:-}"; shift 2 ;;
    --end)   END_ARG="${2:-}"; shift 2 ;;
    --now)   NOW_ARG="${2:-}"; shift 2 ;;
    --current) CUR_ARG="${2:-}"; shift 2 ;;
    *)
      echo "run-budget: unknown argument: $1" >&2
      exit 64
      ;;
  esac
done

case "$CMD" in
  check|reserve|finalize) ;;
  *)
    echo "run-budget: usage: $0 check|reserve|finalize [options]" >&2
    exit 64
    ;;
esac

case "$LIMIT" in ''|*[!0-9]*) LIMIT=3600 ;; esac
[ "$LIMIT" -gt 0 ] 2>/dev/null || LIMIT=3600
case "$RECOVERY_DIVISOR" in ''|*[!0-9]*) RECOVERY_DIVISOR=12 ;; esac
if [ "$RECOVERY_DIVISOR" -lt 2 ] 2>/dev/null; then RECOVERY_DIVISOR=12; fi
case "$MARGIN" in ''|*[!0-9]*) MARGIN=120 ;; esac
# A tail margin >= the limit could never launch; clamp to limit-1 (0 when
# limit=1) so custom test/operator values still have a well-defined decision.
if [ "$MARGIN" -ge "$LIMIT" ]; then MARGIN=$((LIMIT - 1)); fi
case "$MIN_START" in ''|*[!0-9]*) MIN_START=600 ;; esac
# The minimum-start gate must never make a valid limit impossible to launch.
# Clamp it to limit-margin-1; tiny operator/test limits then degrade to the
# plain margin gate (min_start=0).
_min_max=$((LIMIT - MARGIN - 1))
[ "$_min_max" -lt 0 ] && _min_max=0
if [ "$MIN_START" -gt "$_min_max" ]; then MIN_START="$_min_max"; fi

case "$NOW_ARG" in
  ''|*[!0-9]*) NOW=$(date +%s) ;;
  *) NOW="$NOW_ARG" ;;
esac
case "$CUR_ARG" in
  ''|*[!0-9]*) CUR="$NOW" ;;
  *) CUR="$CUR_ARG" ;;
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
    -v min_start="$MIN_START" \
    -v cur="$CUR" \
    -v tok_arg="$TOKEN" \
    -v st_arg="$START_ARG" \
    -v end_arg="$END_ARG" '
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
  # per second (i.e. 1/div of elapsed time is recovered), floored at 0.
  function debt_r_at(t,    i, gap, d, last, any) {
    d = 0; any = 0; last = 0
    for (i = 1; i <= n; i++) {
      if (st[i] > t) continue
      if (!any) {
        last = st[i]; any = 1
      } else {
        gap = st[i] - last
        if (gap > 0) { d -= gap; if (d < 0) d = 0; last = st[i] }
      }
      d += (en[i] - st[i]) * div
    }
    if (any && t > last) {
      gap = t - last
      if (gap > 0) { d -= gap; if (d <= 0) d = 0 }
    }
    return d
  }
  function remaining_at(t,    remr) {
    remr = limit * div - debt_r_at(t)
    if (remr <= 0) return 0
    remr = int(remr / div)
    if (remr > limit) remr = limit
    return remr
  }
  function calc_next_at(    target, dnow, lo, hi, mid) {
    # Available when floor(remR/div) > margin+min_start, i.e.
    # debtR <= limit*div - (margin+min_start+1)*div.
    target = limit * div - (margin + min_start + 1) * div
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
  # Index of the first entry still affecting debt at now; earlier entries
  # decayed to zero before later charges and can be dropped safely.
  function live_start(    i, gap, d, last, any, keep) {
    d = 0; any = 0; last = 0; keep = 1
    for (i = 1; i <= n; i++) {
      if (st[i] > now) {
        if (!any) return i
        return keep
      }
      if (!any) {
        last = st[i]; any = 1; keep = i
      } else {
        gap = st[i] - last
        if (gap > 0) { d -= gap; if (d < 0) d = 0; last = st[i] }
        if (d <= 0) keep = i
      }
      d += (en[i] - st[i]) * div
    }
    if (any && now > last) {
      d -= (now - last)
      if (d <= 0) return n + 1
    }
    return keep
  }
  BEGIN {
    n = 0
    bad = 0
    runway_short = 0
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

    allowance = 0
    start_out = 0
    deadline = 0

    if (mode == "reserve") {
      rem = remaining_at(now)
      used = limit - rem
      avail = (rem > margin + min_start) ? 1 : 0
      if (avail) {
        allowance = rem
        start_out = now
        # Max gross active duration the allowance can fund with in-run
        # recovery: d * (div-1)/div <= allowance.
        max_gross = int(allowance * div / (div - 1))
        if (max_gross < allowance) max_gross = allowance
        deadline_off = int((allowance - margin) * div / (div - 1))
        if (deadline_off < 0) deadline_off = 0
        deadline = now + deadline_off
        # A job whose pre-reserve setup already consumed the runway must not
        # start restore/OpenCode; fail closed as a normal budget hold.
        if (cur >= deadline) {
          avail = 0
          runway_short = 1
        }
      }
      if (avail) {
        n++
        tk[n] = tok_arg
        st[n] = now
        en[n] = now + max_gross
        sort_entries()
        rem = remaining_at(now)
        used = limit - rem
      }
    } else if (mode == "finalize") {
      if (tok_arg == "" || st_arg == "" || end_arg == "" ||
          st_arg !~ /^[0-9]+$/ || end_arg !~ /^[0-9]+$/) {
        print "error=invalid_arguments"
        exit 64
      }
      found = 0
      for (i = 1; i <= n; i++) {
        if (tk[i] == tok_arg) {
          found = 1
          ne = end_arg + 0
          if (ne < st[i]) ne = st[i]
          # Corrupt/giant spans must not occupy budget forever; cap at the
          # full recovery horizon of one limit (limit*div seconds).
          if (ne > st[i] + limit * div) ne = st[i] + limit * div
          en[i] = ne
          break
        }
      }
      if (!found) {
        ns = st_arg + 0
        ne = end_arg + 0
        if (ne < ns) ne = ns
        if (ne > ns + limit * div) ne = ns + limit * div
        n++
        tk[n] = tok_arg
        st[n] = ns
        en[n] = ne
      }
      sort_entries()
      rem = remaining_at(now)
      used = limit - rem
      avail = (rem > margin + min_start) ? 1 : 0
    } else {
      rem = remaining_at(now)
      used = limit - rem
      avail = (rem > margin + min_start) ? 1 : 0
    }

    next_at = 0
    if (!avail && !runway_short) next_at = calc_next_at()

    k = live_start()
    out = ""
    for (i = k; i <= n; i++) {
      if (out != "") out = out ";"
      out = out tk[i] ":" st[i] ":" en[i]
    }
    if (out == "") out = "-"

    print "available=" (avail ? "true" : "false")
    print "used=" used
    print "remaining=" rem
    print "next_at=" next_at
    print "limit=" limit
    print "recovery_divisor=" div
    print "margin=" margin
    print "min_start=" min_start
    if (mode == "reserve" && avail) {
      print "token=" tok_arg
      print "start=" start_out
      print "allowance=" allowance
      print "deadline=" deadline
    }
    print "ledger=" out
  }
  '
)" || {
  printf '%s\n' "$AWK_OUT"
  exit 2
}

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
# finalize always persists the actual interval (and the pruning).
if [ "$CMD" = "finalize" ] || { [ "$CMD" = "reserve" ] && [ "$AVAIL" = "true" ]; }; then
  if ! gh variable set "$VAR" --body "$NEW_LEDGER" --repo "$REPO" >/dev/null 2>&1; then
    printf '%s\n' "$AWK_OUT"
    echo "error=ledger_write_failed"
    exit 2
  fi
fi

printf '%s\n' "$AWK_OUT"
exit 0
