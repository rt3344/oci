# 轮内预算续期（R3913 设计）

日期：2026-12-16

> 状态（R3914）：**未实现**。当前生产仍是 R3911/R3914 的固定 deadline。
> 后续（R3916/R3946）：轮内额度由渐进恢复模型统一处理，本设计不再实施；现行规则见 `2026-12-16-ci-run-budget-gradual-recovery.md`。
> 设计里的 `extend` 只允许使用 `usage_at(now)` 已经滑出的额度，且续期后
> 任意滚动窗口必须仍 `<= limit`；不得提前借未来额度。实现前必须补齐
> `run-budget.test.sh` 与 `runtime-deadline.test.sh` 的超支负例。

## 问题

R3911/R3912 的预算是“预约制”：`reserve` 时把当时的 `remaining` 一次性
记成最坏情况区间，`deadline = start + allowance - margin`，轮内不再变化。
滚动窗口里的旧用量会在轮中逐渐滑出，但已经固定的 deadline 不会延长。

2026-12-16 04:40 的实例：

| 时刻 (UTC) | 事件 | 数字 |
| --- | --- | --- |
| 04:40:19 | reserve | 旧用量 1365s，remaining=2235s，deadline=05:15:34 |
| 05:15:34 | 固定 deadline 到点 | opencode exit=124，按正常轮末收尾 |
| 05:15:39 | 旧用量完全滑出 | 释放 1365s + 未用 56s = 1421s |
| 05:16:13 | 后继轮 reserve | 拿到 1421s，deadline=05:41:04 |

本轮在额度滚回来前 4~5 秒被固定 deadline 结束，健康会话（30 个 200 回合）
被中断，额外付出 8m13s 的收尾/接力空窗。额度本身没有浪费（后继轮拿走了），
但同一轮本可以继续跑，不必重启会话。

## 目标

固定 deadline 到点时，如果滚动窗口已经释放出新的额度，就在**同一轮内**
续期并重启 opencode，而不是结束本轮去接力。

约束：

- 只使用“已经滚回来”的额度，不向未来借；
- 续期后账本的最坏情况区间仍然不超过 `limit`；
- 续期上限每轮最多 2 次，防止空转；
- clean-room recovery（`CI_RECOVERY=1`）不续期；
- 账本缺失/读写失败/额度不足时 fail closed，走原有轮末路径。

## 设计

### 1. `run-budget.sh extend`

新增子命令：

```
run-budget.sh extend --token <token> --now <epoch> --by <seconds>
```

语义：

1. 读取账本，找到 `token` 对应的预留区间 `[start, end]`；
   找不到 → `extended=false error=missing_token`，非零退出（fail closed）。
2. 计算 `base = usage_at(now)`（当前账本，含该预留的完整区间）。
3. `grant = min(by, limit - base - margin)`；`grant <= 0` → 不续期。
4. 新 end = `end + grant`，新 deadline = `end + grant - margin`。
5. 用新 end 重算 `usage_at(now)`，必须 `<= limit`；否则不续期。
6. 回写账本（只改该 token 的 end），输出：

```
extended=true
grant=<grant>
deadline=<end+grant-margin>
remaining=<limit - usage_at(now)>
ledger=<新的账本>
```

失败/不可续期时输出 `extended=false` 与原因，且**不修改账本**。

因为 `usage_at` 对预留区间按最坏情况计满，续期的 `grant` 会被当前窗口里
尚未滑出的旧用量严格限制；不会出现“先续期、后超支”。

### 2. `run-opencode.sh` 到点续期

在现有 deadline 分支（`exit_rc_class` 返回 `deadline`）里，先不要直接
`budget_timeout=true`：

1. 条件：`CI_RECOVERY != 1`、`R2651_BUDGET_TOKEN` 非空、
   `RUN_OPENCODE_BUDGET_EXTEND < 2`。
2. 调 `run-budget.sh extend --token "$R2651_BUDGET_TOKEN" --now "$(date +%s)" --by 900`。
3. `extended=true` 时：
   - `export RUN_OPENCODE_DEADLINE=<deadline>`
   - `export RUN_OPENCODE_BUDGET_EXTEND=$((RUN_OPENCODE_BUDGET_EXTEND + 1))`
   - 打印 `run budget extended: grant=<grant>s deadline=<deadline>`
   - `exec bash "${BASH_SOURCE[0]}" "$@"`（复用热切换同一个进程重启路径，
     会话与轮次状态保留；不新增 run，不走 snapshot/relay）。
4. `extended=false`：保持现状，输出 `budget_timeout=true` 并正常收尾。

重启后脚本从 `RUN_OPENCODE_DEADLINE` 读到新截止时间，`remaining_seconds`
自然变大；`RUN_OPENCODE_BUDGET_EXTEND` 通过 env 跨 `exec` 保留。

### 3. 结算

`failure_guard` 的 `finalize` 不变：它用实际区间
`start → post_t0 + 60` 替换预留。续期只改预留的 end，最终仍以实际结束
时间结算；未用完的续期额度照常退回。

### 4. 与热切换的关系

预算续期复用热切换的 `exec` 机制，但：

- 不轮换出口、不发出口卡片；
- 不改 `RUN_OPENCODE_HOT_ATTEMPT`；
- 只更新 `RUN_OPENCODE_DEADLINE` 和续期计数；
- 续期后如果又遇到 403，仍可正常热切换。

## 测试

`run-budget.test.sh`：

- 旧用量滑出后 extend 成功，账本 end 增加、deadline 正确；
- 窗口仍满时 extend 拒绝，账本不变；
- `grant` 被 `limit - usage - margin` 钳制；
- 缺失 token / 损坏账本 / 写入失败 → fail closed；
- extend 后 check 仍能看到正确 remaining/next_at；
- extend 幂等边界（重复 extend 只按新 usage 计算）。

`runtime-deadline.test.sh`：

- deadline 分支调用 extend，成功时 `exec` 且不写 `budget_timeout`；
- extend 失败/不可用/恢复模式 → 仍走 `budget_timeout=true`；
- 续期计数最多 2 次；
- 续期后 `RUN_OPENCODE_DEADLINE` 只增不减（仍受 job 硬上限约束）。

## 上线与验证

1. 实现 + 两个测试全绿；
2. commit/push `origin/main`；
3. 下一轮 CI 启动后确认日志出现
   `run budget extended: grant=... deadline=...`；
4. 若续期导致超支或循环，回滚到 R3912，固定 deadline 仍是安全默认。

## 回退

`CI_RUN_BUDGET_IN_ROUND_EXTEND=0`（或删除 `extend` 分支）即可恢复 R3911/R3912
的固定 deadline 行为；账本格式不变，无需迁移。
