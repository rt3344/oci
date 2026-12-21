# 预算严格等待（R3914）

日期：2026-12-16

> 历史文档：R3916/R3946 已用渐进恢复（当时默认每 10 秒恢复 1 秒；R3982 起现行默认每 8 秒恢复 1 秒）取代严格等待与提前启动窗口；现行规则见 `2026-12-16-ci-run-budget-gradual-recovery.md`。

## 结论

`rt3344/oci` 的滚动 12 小时预算只按 `next_at` 开跑，**不允许提前**。
R3912 引入的 `CI_RUN_BUDGET_EARLY_START_SECONDS`（生产默认 1800s）已整体
撤回；仓库变量即使残留也不会被读取。

## 撤回原因

R3912 的做法是：当 `next_at` 落在提前窗口内时，立刻在 `now` 预留
`lead + remaining_at_next_at`，`lead = next_at - now`。它希望“把提前量计入
最坏情况预留”，但这项预留本身就会超过上限：

- 设当前窗口内旧用量为 `U_now`，`next_at` 时刻的旧用量为 `U_next`；
- 对已经结算的区间，`usage_at(t)` 随时间单调不增，所以
  `U_now >= U_next`；
- `early_rem = limit - U_next`；
- 新预留的区间长度是 `lead + early_rem`；
- 因此 `now` 时刻的账本用量至少是
  `U_now + lead + early_rem >= limit + lead`。

也就是说，旧用量还没有滑出窗口时，提前开跑会让“旧用量 + 新回合”在同一
滚动窗口内超过 1 小时，超出量正好是提前的秒数。`finalize` 只能在回合结束后
按实际时长退款，无法消除运行期间已经发生的超支。

## 现行行为

- `preflight` 和 `watchdog` 都只认 `available`；容量不足时打印 `next_at`
  并跳过。watchdog 每 10 分钟一个 tick，所以实际开跑可能晚于 `next_at`
  最多一个 tick，这是有意的空闲，不向未来借额度。
- `run-budget.sh` 不再解析提前窗口；回归测试在 `next_at` 前 300 秒断言
  `available=false`，并断言两个 workflow 都没有
  `CI_RUN_BUDGET_EARLY_START_SECONDS`。
- 预算 hold 仍然不写 `CI_LOOP_PAUSED`、不增加 `CI_FAIL_STREAK`；容量释放
  后下一次 watchdog tick 自动恢复。

## 轮内续期

`2026-12-16-ci-run-budget-in-round-extension.md`（R3913）只是设计，未实现。
若以后实现，续期只能使用 `usage_at(now)` 已经滑出的额度，并且续期后的
账本用量必须仍 `<= limit`；不得用“未来的容量”提前开跑或延长当前回合。
