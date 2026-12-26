# 分支先跑 CI，绿了再合 main（R3915）

日期：2026-12-16（2026-12-26 更新：移除写死的离线自测数量）

## 问题

R3911 的滚动预算按整轮计费（从 job setup 算到 failure_guard），而
`iterate.yml` 在每轮 OpenCode 启动前串行重跑离线 self-test（步骤在
`iterate.yml` 中登记，由 `test-registry.test.sh` 校验登记/超时，分支 CI 的
`run-self-tests.sh` 自动发现全部 `*.test.sh`；数量不写死，耗时随机器负载变化）。
开发中的每次改动都直接在 main 上验证，要么消耗本轮/本窗口的 OpenCode 预算，
要么测试失败留在 main 上等下一轮才发现。

## 新规则

**所有代码/脚本/测试改动先推非 main 分支，由分支 CI 跑全量离线测试；
分支 CI 在同一个 commit 上全绿后，才允许合入 main。不得直接推 main。**

- 推荐分支名：`ci/<topic>`、`dev/<topic>`、`fix/<topic>`（任意非 main
  分支都会触发，无命名限制）。
- 测试入口：`.github/scripts/run-self-tests.sh`，自动发现
  `.github/scripts/*.test.sh` 并逐个以 `timeout -k 30 900` 运行。
- Workflow：`.github/workflows/branch-tests.yml`
  - 触发：`push` 任意非 main 分支；也可 `workflow_dispatch`。
  - 权限：`contents: read`，**不使用任何 secrets**，不跑 restore/OpenCode。
  - 并发：同一分支新 push 取消旧 run（`cancel-in-progress: true`）。
  - 不读写 `CI_RUN_BUDGET_LEDGER`，不占用 CI 运行预算，也不触发 watchdog 的 /start 唤醒。
- `iterate.yml` 的登记测试列表保持不变：`test-registry.test.sh` 仍要求每个
  `*.test.sh` 出现在 `iterate.yml`（生产轮开始前的最后一道门）；分支 CI
  用自动发现覆盖同一批测试，两边不会因为分支 CI 新增测试而漂移。

## 标准流程

```bash
# 1. 从最新 main 开分支
git fetch origin main
git switch -c ci/<topic> origin/main

# 2. 开发并提交（可多次提交）
git add -A && git commit -m "R<N>: ..."

# 3. 推分支，自动触发 branch-tests
git push -u origin ci/<topic>
```

等待并核对**同一 head SHA** 的分支 CI 结果：

```bash
sha=$(git rev-parse HEAD)
gh run list -R rt3344/oci -w branch-tests.yml --branch "ci/<topic>" \
  --json databaseId,headSha,status,conclusion \
  --jq ".[] | select(.headSha==\"$sha\") | [.databaseId,.status,.conclusion] | @tsv"
# 需要跟踪时：gh run watch <databaseId> -R rt3344/oci --exit-status
```

- 红：在分支上修，继续 commit/push；旧 run 被同分支并发取消，**不合并**。
- 绿（`conclusion == "success"`，且 `headSha` 等于要合并的提交）：
  以快进方式合入 main，保持线性历史：

```bash
git switch main
git pull --ff-only origin main
git merge --ff-only ci/<topic>
git push origin main
```

  main 期间若前进了，先 `git rebase origin/main`，**重新推分支并等新 head
  的 branch-tests 全绿**后再合并；不能把未在最终代码上验证过的提交推进 main。
- 合并后清理分支：

```bash
git push origin --delete ci/<topic>
```

## 例外与回退

- 无“紧急直推 main”例外；即使修 CI 本身也走分支，因为 push 分支时
  GitHub 直接执行该分支里的 `branch-tests.yml`，不需要它先在 main 上。
- 回退本流程：删除 `.github/workflows/branch-tests.yml` 与
  `run-self-tests.sh` 即可，账本和 main 循环不受影响；但按规则删除动作
  本身也应先在分支通过 branch-tests 再合入。
