# CI 预算允许提前开跑（最多 30 分钟）

日期：2026-12-16（R3912）

## 问题

R3911 的预算闸门按 `next_at` 严格等待，但叫醒循环的不是常驻进程，而是
GitHub 的 scheduled workflow（`watchdog.yml`，cron `*/10 * * * *`）。
GitHub 托管 runner 的定时触发经常被合并/延迟，近期实测间隔是配置值的
4–6 倍。

2026-12-15/16 的事故链：

| 时间 (UTC) | 事件 |
| --- | --- |
| 12-15 17:02 | 上一轮结束，预算只剩 54s，`next_at=1797394505` = 12-16 **04:15:05** |
| 12-16 03:59 | watchdog 的 tick 看到预算仍不可用，按设计跳过并等下一拍 |
| 04:09–04:19 | 配置的下一次 tick 本应在这时运行 |
| **04:39:49** | GitHub 才真正创建下一次 watchdog run |
| 04:40:05 | 该 run 看到 `available=true`，dispatch iterate |

预算在 04:15:05 已准确释放，只是 watchdog 晚到约 25 分钟。把 cron 调密
并不能解决，因为延迟发生在平台侧，不在仓库配置里。

## 行为

新增配置 `CI_RUN_BUDGET_EARLY_START_SECONDS`：

- 默认 `0`：保持 R3911 的严格等待；
- 生产 workflow 默认 `1800`：允许最多提前 30 分钟开跑；
- 非数字回退 `0`；大于 `limit` 时钳制为 `limit`。

`check` / `reserve` / `finalize` 的判定：

1. 当前窗口有额度（`remaining > margin + min_start`）→ 和以前一样直接可用。
2. 当前不可用，但 `calc_next_at()` 给出的 `next_at` 距 `now` 不超过
   `early`，且 `next_at` 时刻的剩余额度仍大于 `margin + min_start` →
   视为可用，输出 `available=true`、`early_seconds=next_at-now`、
   `early_limit=<配置值>`。
3. 其余情况保持 `available=false`，`next_at` 仍是精确的最小可用时刻。

`reserve` 提前发放的额度：

```
allowance = early_seconds + rem_next
deadline  = next_at + rem_next - margin
```

- 起始时间仍是 job 起点（`PRE_OPENCODE_T0`），前置阶段照常计入；
- 截止时间与“正常在 `next_at` 预留”完全相同，因此提前开跑不会把
  OpenCode 的结束时间整体后移；
- 最坏情况预留区间按 `early + rem_next` 写入账本；`finalize` 再用实际
  区间替换并退回未用额度。runner 在结算前被杀时，保守预留仍占着预算；
- 前置阶段异常缓慢、`reserve` 时已越过 `deadline` 的，仍然 fail-closed：
  `available=false`，不写账本，走干净的预算 hold。

## 超支上界

提前开跑不是免费额度，但也不会无限叠加：

- 每次提前准入都要求 `next_at` 时刻的 `usage_at(next_at)` 至少比上限低
  `margin + min_start + 1`（默认 721s），即未来窗口确实有空间；
- 相对于正常在 `next_at` 预留，一次提前启动最多多记 `early` 秒；
  `finalize` 会按实际时长退回；
- 若上一次提前启动仍在 12h 窗口内，下一次提前准入用的是包含它的
  `usage_at(next_at)`，因此滚动窗口使用量始终被限制在
  `limit + early` 以内，不会每轮叠加 30 分钟；
- 生产参数下实际更紧：旧区间在提前窗口内滑出会 1:1 抵消本轮的消耗，
  而提前准入要求 `next_at` 时刻的剩余额度至少为
  `margin + min_start + 1 = 721s`，所以最多超出
  `early - 721`。`early=1800` 时约 1079s（18 分钟）；本次 16 分钟
  提前（953s）最多超出约 232s（4 分钟），低于 30 分钟的配置上界；
- 停止卡仍显示严格 `next_at` 作为“预计恢复”，实际可能提前最多
  `early` 秒启动；如果 tick 恰好落在窗口外，就仍按原逻辑等待。

需要恢复“绝不超上限”的口径时，把仓库变量
`CI_RUN_BUDGET_EARLY_START_SECONDS` 设为 `0`（不需要改 workflow）。

## Workflow 接线

`iterate.yml`：

- `env` 增加 `CI_RUN_BUDGET_EARLY_START_SECONDS: ${{ vars.CI_RUN_BUDGET_EARLY_START_SECONDS || '1800' }}`；
- preflight 的预算门控不变：`available=false` 才 `verdict=run=false`；
  early 放行时打印 `12h run budget is within the early-start window
  (early=<n>s); starting this run`；
- `Reserve rolling 12h run budget` 在日志和 `GITHUB_OUTPUT` 中带
  `early_seconds`，并照旧把 `deadline` 传给 `run-opencode.sh`。

`watchdog.yml`：

- 使用同一组默认参数；
- 预算检查仍在 dispatch 之前；`available=false` 时只记录 `next_at` 并
  退出 0；
- early 放行时打印 `rolling 12h budget is within the early-start window
  (early=<n>s); dispatching now`，然后执行原有的 `gh workflow run`。

## 测试

`.github/scripts/run-budget.test.sh` 新增：

- `early=1800` 时，距 `next_at` 正好 1800s 可用，1801s 仍等待；
- 提前 `reserve` 的 `allowance = early + rem_next`、
  `deadline = next_at + rem_next - margin`、账本区间与 `early_seconds`
  输出；
- 提前预留越过 `deadline` 时拒绝且不写账本；
- `early=0` 恢复严格等待；
- 非数字配置回退 0、大于 limit 时钳制；
- `iterate.yml` / `watchdog.yml` 的 1800 默认值与 early 日志接线。

运行：

```
bash .github/scripts/run-budget.test.sh
```

## 事故复盘要点

- 这不是预算算错，也不是循环暂停：04:15:05 是 `usage_at(t)` 第一次满足
  `remaining > margin + min_start` 的时刻；
- 真正的问题是“谁来在那一刻叫醒循环”。在 GitHub 托管 cron 上，仓库侧
  只能选择容忍延迟（提前开跑）或依赖外部定时器/常驻进程；
- 本次选择前者：最多提前 30 分钟，并用 `limit + early` 的明确上界换取
  更小的轮次空档。
