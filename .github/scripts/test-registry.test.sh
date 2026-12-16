#!/usr/bin/env bash
# R3573: every test script must actually run in CI.
#
# The offline suite is only as good as its registration: adding
# `.github/scripts/foo.test.sh` and forgetting the `iterate.yml` step leaves a
# test that passes locally and never guards a round. That drift is invisible --
# exactly the class of failure this repo keeps paying for (a guard that exists
# but does not run).
#
# Pure and offline: parse the workflow once, compare with the directory listing.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WF="$(cd "$HERE/../.." && pwd)/.github/workflows/iterate.yml"
fail=0
ck() { local msg="$1" rc="$2"; if [ "$rc" -eq 0 ]; then echo "PASS  $msg"; else echo "FAIL  $msg"; fail=1; fi; }

ck "workflow exists" "$([ -f "$WF" ] && echo 0 || echo 1)"

missing=""
for t in "$HERE"/*.test.sh; do
  name="$(basename "$t")"
  grep -qF "$name" "$WF" || missing="$missing $name"
done
ck "every test script is registered in iterate.yml${missing:+ (missing:${missing})}" \
  "$([ -z "$missing" ] && echo 0 || echo 1)"

# A registration that names a removed script would fail the workflow itself, but
# only when the round starts; catch it here instead.
dangling=""
for ref in $(grep -oE '[A-Za-z0-9._-]+\.test\.sh' "$WF" | sort -u); do
  [ -f "$HERE/$ref" ] || dangling="$dangling $ref"
done
ck "no registered test is missing from the repo${dangling:+ (dangling:${dangling})}" \
  "$([ -z "$dangling" ] && echo 0 || echo 1)"

# Each script must be executable by bash regardless of the checkout bit.
not_exec=""
for t in "$HERE"/*.test.sh; do
  head -1 "$t" | grep -q 'bash' || not_exec="$not_exec $(basename "$t")"
done
ck "every test script has a bash shebang${not_exec:+ (bad:${not_exec})}" \
  "$([ -z "$not_exec" ] && echo 0 || echo 1)"

# R3583: registration is not enough if the step has no wall-clock cap. A hung
# test (a leftover fake server, a `wait` on a decoy) would stall the job until
# `timeout-minutes: 360`; the round would then be killed by the 6h cap this
# pipeline is built to never reach. Every invocation must be `timeout -k N T`.
bad_cap=""
while IFS= read -r line; do
  case "$line" in
    *\.test\.sh*)
      printf '%s\n' "$line" | grep -Eq '^ *# ' && continue
      printf '%s\n' "$line" | grep -Eq '^ +run: timeout (-k [0-9]+ )?[0-9]+ bash \.github/scripts/[A-Za-z0-9._-]+\.test\.sh$' \
        || bad_cap="$bad_cap ${line#*scripts/}"
      ;;
  esac
done < "$WF"
ck "every self-test step runs under an explicit timeout${bad_cap:+ (uncapped:${bad_cap})}" \
  "$([ -z "$bad_cap" ] && echo 0 || echo 1)"

# The cap must be generous enough for the slowest real test but small enough
# that one hang cannot eat a meaningful share of the job budget.
bad_range=""
while IFS= read -r ref; do
  n=$(grep -E "run: timeout (-k [0-9]+ )?[0-9]+ bash \.github/scripts/$ref\$" "$WF" \
        | sed -E 's/.*timeout (-k [0-9]+ )?([0-9]+) bash.*/\2/' | head -1)
  [ -n "$n" ] || continue
  { [ "$n" -ge 60 ] && [ "$n" -le 1800 ]; } || bad_range="$bad_range $ref=$n"
done < <(grep -oE '[A-Za-z0-9._-]+\.test\.sh' "$WF" | sort -u)
ck "self-test timeouts stay within 60..1800s${bad_range:+ (bad:${bad_range})}" \
  "$([ -z "$bad_range" ] && echo 0 || echo 1)"

# R3814: the shared offline fixtures are part of the suite's contract. The
# state-heavy tests must keep using them so schema/registry/write semantics do
# not drift back into per-test copies.
missing_fx=""
for lib in _common tg session; do
  [ -f "$HERE/fixtures/$lib.sh" ] || missing_fx="$missing_fx $lib"
done
ck "shared fixture libraries exist${missing_fx:+ (missing:${missing_fx})}" \
  "$([ -z "$missing_fx" ] && echo 0 || echo 1)"

not_adopted=""
for t in bot-sessions-active rollover-pending write-rollover-requests stop-drain \
         prepare-recovery unbound-startup no-progress-check step-gap-probe egress-auth-db; do
  grep -qE 'fixtures/(tg|session)\.sh' "$HERE/$t.test.sh" || not_adopted="$not_adopted $t"
done
ck "state-heavy tests source the shared fixtures${not_adopted:+ (inline:${not_adopted})}" \
  "$([ -z "$not_adopted" ] && echo 0 || echo 1)"

# R3915: 分支开发流程。非 main 分支 push 必须自动跑全量离线 self-test；
# 该 workflow 只读、无 secrets，直接调用 run-self-tests.sh 自动发现所有
# *.test.sh，所以分支 CI 不会漏掉未登记到 iterate.yml 的新测试。
ROOT="$(cd "$HERE/../.." && pwd)"
BRANCH_WF="$ROOT/.github/workflows/branch-tests.yml"
BRANCH_RUNNER="$HERE/run-self-tests.sh"
ck "branch-tests workflow exists" "$([ -f "$BRANCH_WF" ] && echo 0 || echo 1)"
ck "branch self-test runner exists" "$([ -f "$BRANCH_RUNNER" ] && echo 0 || echo 1)"
branch_push=0
if [ -f "$BRANCH_WF" ] \
  && grep -qE '^  push:' "$BRANCH_WF" \
  && grep -qE '^ +branches-ignore:' "$BRANCH_WF" \
  && grep -qE '^ +- +main$' "$BRANCH_WF"; then
  branch_push=0
else
  branch_push=1
fi
ck "branch-tests triggers on non-main pushes only" "$branch_push"
grep -qF 'bash .github/scripts/run-self-tests.sh' "$BRANCH_WF" 2>/dev/null
ck "branch-tests runs the shared runner" "$?"
grep -qF 'secrets.' "$BRANCH_WF" 2>/dev/null
ck "branch-tests uses no repository secrets" "$([ $? -ne 0 ] && echo 0 || echo 1)"
grep -qF '*.test.sh' "$BRANCH_RUNNER" 2>/dev/null
ck "branch runner discovers every self-test automatically" "$?"

if [ "$fail" -ne 0 ]; then
  echo "test-registry: FAIL"
  exit 1
fi
echo "test-registry: PASS"
