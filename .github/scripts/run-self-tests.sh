#!/usr/bin/env bash
# R3915: 分支开发流程的测试入口。
#
# push 任意非 main 分支触发 .github/workflows/branch-tests.yml，本脚本自动
# 发现并运行 .github/scripts/ 下全部 *.test.sh（与 iterate.yml 的登记列表
# 无关，新增测试无需再改 workflow 就能在分支 CI 跑到）。全绿后才允许合入
# main；见 docs/2026-12-16-branch-ci-development.md。
#
# 可用参数指定子集（开发时手工复用）：
#   bash .github/scripts/run-self-tests.sh run-budget.test.sh runtime-deadline.test.sh
# 每个测试沿用仓库约定 `timeout -k 30 900`，可用 SELF_TEST_TIMEOUT 覆盖。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
LIMIT="${SELF_TEST_TIMEOUT:-900}"
KILL_AFTER="${SELF_TEST_KILL_AFTER:-30}"

tests=()
if [ "$#" -gt 0 ]; then
  for arg in "$@"; do
    if [ -f "$arg" ]; then
      tests+=("$arg")
    elif [ -f "$HERE/$arg" ]; then
      tests+=("$HERE/$arg")
    else
      echo "run-self-tests: unknown test: $arg" >&2
      exit 2
    fi
  done
else
  mapfile -t tests < <(find "$HERE" -maxdepth 1 -name '*.test.sh' -print | LC_ALL=C sort)
fi

if [ "${#tests[@]}" -eq 0 ]; then
  echo "run-self-tests: no *.test.sh found under $HERE" >&2
  exit 1
fi

passed=0
failed=()
started_all=$(date +%s)
for t in "${tests[@]}"; do
  name="$(basename "$t")"
  echo "::group::self-test $name"
  t0=$(date +%s)
  timeout -k "$KILL_AFTER" "$LIMIT" bash "$t"
  rc=$?
  dt=$(( $(date +%s) - t0 ))
  echo "::endgroup::"
  if [ "$rc" -eq 0 ]; then
    echo "PASS  $name (${dt}s)"
    passed=$((passed + 1))
  else
    echo "FAIL  $name (rc=$rc, ${dt}s)"
    failed+=("$name")
  fi
done

total=$(( $(date +%s) - started_all ))
echo "run-self-tests: ${passed} passed, ${#failed[@]} failed, ${total}s total"
if [ "${#failed[@]}" -ne 0 ]; then
  printf 'failed: %s\n' "${failed[@]}"
  exit 1
fi
