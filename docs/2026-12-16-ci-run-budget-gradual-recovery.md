# CI 运行预算：渐进恢复（R3916）

日期：2026-12-16

## 变更

R3911 的滚动 12 小时窗口（`CI_RUN_BUDGET_WINDOW_SECONDS=43200`）改为
**渐进恢复**，不再硬编码 12h 窗口：

- 总预算 `CI_RUN_BUDGET_LIMIT_SECONDS` 仍为 3600s。
- 每经过 `1/R` 秒的真实时间，恢复 1 秒预算（默认
  `CI_RUN_BUDGET_RECOVERY_DIVISOR=12`，即每 12 秒恢复 1 秒）。
- **运行时间和空闲时间都计入恢复**：一轮运行中的净消耗为
  `1 - 1/12 = 11/12` 秒/秒，因此满额 3600s 在持续运行时最多可用
  `3600 * 12/11 ≈ 3927s`，含 120s 尾留的 deadline 为
  `floor((allowance - margin) * 12 / 11)`。
- 没有“整点重置”或“12h 后释放”；旧消耗按每秒 `1/12` 连续衰减。
- 未 finalize 的预约仍按最坏情况计入：预约区间长度为
  `floor(allowance * R / (R - 1))`，最终由 finalize 替换为实际区间。
- 保留 `MIN_START` / `MARGIN` 门槛、严格等待（不到容量不提前启动）、
  账本失败 fail-closed 与崩溃保守计费。

## 配置

| 仓库变量 | 默认 | 含义 |
| --- | --- | --- |
| `CI_RUN_BUDGET_LIMIT_SECONDS` | `3600` | 预算上限（秒） |
| `CI_RUN_BUDGET_RECOVERY_DIVISOR` | `12` | 每 `R` 秒真实时间恢复 1 秒；`<2` 或非数字回退 12 |
| `CI_RUN_BUDGET_TAIL_MARGIN_SECONDS` | `120` | 轮末尾部余量 |
| `CI_RUN_BUDGET_MIN_START_SECONDS` | `600` | 启动最低可用额度门槛 |

旧的 `CI_RUN_BUDGET_WINDOW_SECONDS` 不再读取（残留仓库变量无效）。

## 账本模型

账本仍为 `token:start:end;...`，放在 `CI_RUN_BUDGET_LEDGER`：

- 每个区间在 `start` 时一次性记入 `(end-start)*R` 的缩放债务；
- 真实时间每过 1 秒，债务（缩放后）减少 1（即恢复 1/R 秒预算），下限 0；
- 已完全衰减的区间会从账本中剪掉；
- `reserve` 写入最坏情况区间 `start .. start+floor(allowance*R/(R-1))`；
- `finalize` 换成实际 `start..actual_end`，未用完的预约额度退回。

## 验证

`run-budget.test.sh` 覆盖：

- 12 秒空闲恰好恢复 1 秒；
- 600s 运行净消耗 550s（运行时恢复计入）；
- 满额轮运行到 deadline 正好剩下 120s 尾留；
- 预约未结算时按最坏情况占用并渐进恢复（不到 12h 重置）；
- 多区间合并恢复、旧区间剪枝、自定义 divisor、非法配置回退；
- workflow 不再接线 `CI_RUN_BUDGET_WINDOW_SECONDS` / early-start。
