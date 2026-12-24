#!/usr/bin/env bash
# R3787: shared offline stub for egress-preflight-zengate.sh.
# Sourced/copied only by tests; never shipped as a runtime helper.
#
# Env contract (all optional):
#   ZG_ARGS              dump argv, one per line
#   MOCK_LOG             append START <ns> <target> slot=<probe dir basename>
#   MOCK_SLEEP           sleep before answering
#   MOCK_SLEEPS          TSV <target> <sleep>; per-target sleep overrides MOCK_SLEEP
#   MOCK_RESULTS         TSV <target> <code> <reason> <egress>; overrides FAKE_*
#   FAKE_CODE/FAKE_REASON  default answer (200 / ok)
#   FAKE_RA              write retry_after=<v> into EGRESS_PREFLIGHT_META
#   EGRESS_PREFLIGHT_META metadata output path
set -u

target="${2:-}"

if [ -n "${ZG_ARGS:-}" ]; then
  : > "$ZG_ARGS"
  for a in "$@"; do
    printf '%s\n' "$a" >> "$ZG_ARGS"
  done
fi

if [ -n "${MOCK_LOG:-}" ]; then
  slot="${EGRESS_PROBE_DIR:-}"
  _start_ts="${EPOCHREALTIME//[.,]/}"
  printf 'START\t%s\t%s\tslot=%s\n' "$_start_ts" "$target" "${slot##*/}" >> "$MOCK_LOG"
fi

if [ -n "${MOCK_SLEEPS:-}" ] && [ -r "$MOCK_SLEEPS" ]; then
  while IFS=$'\t' read -r _st _sv _; do
    if [ "$_st" = "$target" ]; then
      [ -n "$_sv" ] && MOCK_SLEEP="$_sv"
      break
    fi
  done < "$MOCK_SLEEPS"
fi
if [ -n "${MOCK_SLEEP:-}" ]; then
  sleep "$MOCK_SLEEP"
fi

code="${FAKE_CODE-200}"
why="${FAKE_REASON-ok}"
egress=""
if [ -n "${MOCK_RESULTS:-}" ] && [ -r "$MOCK_RESULTS" ]; then
  _found=0
  while IFS=$'\t' read -r _rt _rc _rw _re _; do
    if [ "$_rt" = "$target" ]; then
      code="$_rc"; why="$_rw"; egress="$_re"; _found=1
      break
    fi
  done < "$MOCK_RESULTS"
  if [ "$_found" = 1 ]; then
    code="${code:-000}"
    why="${why:-transport}"
  fi
fi

if [ -n "${EGRESS_PREFLIGHT_META:-}" ]; then
  {
    printf 'mode=zengate\n'
    printf 'code=%s\n' "$code"
    printf 'egress=%s\n' "$egress"
    if [ -n "${FAKE_RA:-}" ]; then
      printf 'retry_after=%s\n' "$FAKE_RA"
    fi
  } > "$EGRESS_PREFLIGHT_META"
fi

printf '%s\t%s\n' "$code" "$why"
