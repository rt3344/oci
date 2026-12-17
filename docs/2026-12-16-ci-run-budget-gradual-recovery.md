# CI 运行预算：渐进恢复与实际 OpenCode 计时（R3916 → R3946）

日期：2026-12-16（R3916）；2026-12-17 更新（R3946）

## 现行规则（R3946）

- 总预算 `CI_RUN_BUDGET_LIMIT_SECONDS` 默认 `3600` 秒（1 小时）。
- **渐进恢复**：每经过 `CI_RUN_BUDGET_RECOVERY_DIVISOR` 秒真实墙钟
  恢复 1 秒预算（默认 `10`，即每 10 秒恢复 1 秒）。运行中和空闲时都
  按真实时间恢复。
- **自动启动要求满 1 小时**：schedule、watchdog 普通 tick、relay、
  clean recovery、stale-run-guard 替换派发都标 `start_source=auto`，
  只有 `remaining >= CI_RUN_BUDGET_AUTO_MIN_START_SECONDS`（默认 `3600`）
  才可启动。
- **用户启动每轮至少 30 分钟**：手动 UI dispatch、Telegram `/start`
  唤醒属于用户启动（`start_source=user`）。`remaining >=
  CI_RUN_BUDGET_USER_MIN_START_SECONDS`（默认 `1800`）时按剩余额度
  启动；不足 30 分钟（或 `<= margin`）则把账本归零（`used=0`）并授予
  满额 `limit`。
- **只计实际 OpenCode 运行时间**：`run-opencode.sh` 为每次本地
  OpenCode attempt 记录真实 `start:end`，热切换 `exec` 追加后续
  attempt。restore/select/self-test/snapshot/relay 等准备和收尾时间
  不计费；OpenCode 未启动、被跳过或失败的轮次传空区间，按 0 时长
  结算。
- 没有“整点重置”或 12h 窗口；旧 `CI_RUN_BUDGET_WINDOW_SECONDS`、
  `CI_RUN_BUDGET_MIN_START_SECONDS`、`CI_RUN_BUDGET_EARLY_START_SECONDS`
  不再读取。

## 配置

| 仓库变量 | 默认 | 含义 |
| --- | --- | --- |
| `CI_RUN_BUDGET_LIMIT_SECONDS` | `3600` | 预算上限（秒） |
| `CI_RUN_BUDGET_RECOVERY_DIVISOR` | `10` | 每 `R` 秒真实时间恢复 1 秒；`<2` 或非数字回退 10 |
| `CI_RUN_BUDGET_TAIL_MARGIN_SECONDS` | `120` | 截止时间前留给收尾/抖动的余量；`>= limit` 时钳制为 `limit-1` |
| `CI_RUN_BUDGET_AUTO_MIN_START_SECONDS` | `3600` | 自动启动所需最低剩余额度；限制在 `margin+1 .. limit` |
| `CI_RUN_BUDGET_USER_MIN_START_SECONDS` | `1800` | 用户启动最低额度；低于它则账本归零并给满额；限制在 `limit` 内 |

脚本仍读取 `CI_RUN_BUDGET_LEDGER_VAR`（默认 `CI_RUN_BUDGET_LEDGER`）作为
账本变量名。`check/reserve` 输出会打印实际生效的
`limit/recovery_divisor/margin/auto_min_start/user_min_start`。

## 启动来源

`iterate.yml` 的 `workflow_dispatch` 新增 choice 输入 `start_source`
（`user` / `auto`，默认 `user`），并用顶层环境变量计算：

```yaml
CI_RUN_BUDGET_START_MODE: ${{ github.event_name == 'workflow_dispatch' && github.event.inputs.start_source != 'auto' && 'user' || 'auto' }}
```

- schedule 事件固定 `auto`。
- 手动 UI dispatch 及 watchdog `/start` 唤醒默认 `user`。
- relay、clean recovery、stale-run-guard 替换派发、watchdog 普通 tick
  显式传 `start_source=auto`。
- `Resume loop on manual dispatch` 只在非 auto 来源执行并清
  `CI_LOOP_PAUSED`/失败计数；自动派发（含 relay/恢复/watchdog）不能
  清掉运营者暂停。

## 账本模型

账本仍为 `token:start:end;...`，存放在 `CI_RUN_BUDGET_LEDGER`：

- `R = recovery_divisor`。每个区间在 `start` 时一次性记入
  `(end-start)*R` 的缩放债务；真实时间每过 1 秒债务减 1（即恢复
  `1/R` 秒预算），下限 0。
- 运行中净消耗 `(R-1)/R` 秒/秒（默认 `9/10`）；满额 3600s 在持续
  运行到 deadline 时最多跑 `floor((3600-120)*10/9) = 3866s`，结算后
  正好留下 120s 尾留。
- `reserve` 写入最坏情况毛时长区间
  `floor(allowance*R/(R-1))`（满额 4000s）。若 runner 在 `finalize`
  前被杀/取消，这条保守区间留在账本中，只能按 1/10 速度渐进恢复，
  无法靠崩溃绕过上限。
- `reserve` 输出的 `start` 是预留时刻，`deadline_offset` 是**从实际
  OpenCode 启动时刻起**的偏移
  `floor((allowance-margin)*R/(R-1))`（满额 3866s）。`run-opencode.sh`
  在首次 attempt 真正启动 OpenCode 前用当前时间加该偏移设置
  `RUN_OPENCODE_DEADLINE`，热切换 `exec` 继承同一绝对截止时间，不再
  重锚；准备阶段不再缩短 OpenCode 可运行时间。
- `finalize` 用实际 OpenCode 区间替换该 token 的预留：
  - 正常结束：`run-opencode.sh` 每个 attempt 写一行 `start:end` 到
    `$RUNNER_TEMP/opencode-active-intervals`；多 attempt 追加为
    `token.1/token.2` 等账本条目。
  - 进程被杀未写结束行：残留 `opencode-active-start` 标记以
    `start -> post_t0` 保守收尾。
  - 未启动/被跳过/失败轮次：`failure_guard` 传 `--intervals ""`，
    0 时长，删除预留并释放额度，可立即自动重试/接力。
  - 缺失预留时按实际区间保守补记；写账本或读账本失败 fail-closed，
    原最坏情况预留保留。
  - 超过 `limit*R`（默认 36000s）的损坏/恶意区间被钳制，避免永久
    占满预算。
- `finalize` 固定以 `--mode auto` 结算：一轮有非零 OpenCode 运行时间
  后，通常剩余不足满 1h，`available=false` 并正常 hold relay；
  watchdog 每 10 分钟重查，等预算恢复满 1h 后才自动启动下一轮。
  0 秒轮则回到满额并允许立即自动接力。

## 自动恢复与停止卡

- 预算不足**不是** `CI_LOOP_PAUSED`：预算 hold 不修改
  `CI_LOOP_PAUSED`，也不增加 `CI_FAIL_STREAK`。
- 一轮正常结束但结算后预算不足时，`failure_guard` 通过统一的
  `emit_allow_relay` 抑制接力，输出 `budget_limit=true` 与
  `budget_resume_at/next_at`；停止卡标题为「⏳ 等待运行预算恢复」（状态
  不可用时「⚠ CI 运行预算暂不可用」），正文说明自动续跑需剩余运行预算
  恢复满 1 小时（每 10 秒恢复 1 秒）并给出预计时间。
- 真实暂停原因（空闲超时、连续 3 次失败、运营者暂停）与
  `CI_LOOP_PAUSED=true` 保持优先，不会被预算卡覆盖。
- `watchdog.yml` 每 10 分钟检查：普通自动派发使用 `--mode auto`
  （需满 1h）并派发 `start_source=auto`；检测到主 Bot `/start` 时使用
  `--mode user` 并派发 `start_source=user`，允许低于 30m 时由 reserve
  归零并授予满额。预算不足时打印 `next_at` 并跳过 dispatch，不写
  `CI_LOOP_PAUSED`。

## Workflow 接线

`iterate.yml`：

1. `preflight`（`Stale commit check`）在 stale-code 守卫之前先按
   `CI_RUN_BUDGET_START_MODE` 跑 `run-budget.sh check`；`SMOKE != true`
   时预算不足或检查失败直接 `verdict=run=false`，整个 iterate job 不启动。
   `smoke` 一次性测试绕过预算。
2. `Reserve run budget (gradual recovery)` 在 `Acquire lock` 之后、
   `Prepare target workspace` 之前执行，传 `--now "$now" --mode "$mode"`；
   输出 `available/token/start/allowance/deadline_offset/next_at/reset/error`。
   失败或不可用时不写失败计数，由 `failure_guard` 走干净的 hold。
3. `Run OpenCode` 接收 `CI_RUN_BUDGET_DEADLINE_OFFSET`；`run-opencode.sh`
   在真实 OpenCode 启动前锚定绝对截止时间并记录运行区间。
4. `failure_guard` 在进入任何策略分支前读取区间文件并调用
   `run-budget.sh finalize --mode auto --intervals ... --now "$post_t0"`；
   预算不足时先走策略前 hold 分支，再通过 `emit_allow_relay` 输出结果。
5. `maybe_dispatch_recovery` 在预算耗尽时不派发 clean recovery。
6. relay 与 clean recovery 派发均带 `start_source=auto`；该标记确保它们
   不会清掉运营者暂停，也不能绕过自动启动门槛。
7. `stale-run-guard.sh` 的替换派发同样带 `start_source=auto`。

`watchdog.yml`：

- 显式 checkout `ref: main`，使用与 iterate 相同的五个预算默认参数；
- 先查 live run、窥视 `/start`、处理暂停/取消与 workflow 状态，再按
  `wake` 选择 `budget_mode/dispatch_src`（普通 `auto`，`/start` 为
  `user`）检查预算并派发；预算检查在 dispatch 之前，失败/不足不派发
  也不暂停循环。

## 验证

`run-budget.test.sh` 覆盖：

- 默认配置 3600/10/120/3600/1800、非法配置回退与自定义上限/阈值；
- 自动启动需满 1h（3599s 拒绝、3600s 允许、`next_at` 精确）；
- 用户启动 >=30m 不归零；<30m 时账本归零并授予满额 3600s；
- 10 秒空闲恢复 1 秒、600s 运行净消耗 540s；
- 满额 3866s 到期正好留 120s 尾留；4000s 崩溃预留渐进恢复；
- 空区间 0 时长结算、跳过/失败轮次立即释放、多 attempt 区间合并、
  旧区间剪枝、损坏/超长区间与 API 失败 fail-closed；
- `iterate.yml`/`watchdog.yml`/`run-opencode.sh`/`stale-run-guard.sh`
  的来源标记、模式、阶段顺序与停止卡接线；
- 测试登记与超时限制由 `test-registry.test.sh` 检查。

`runtime-deadline.test.sh` 覆盖 6h 硬上限、job 起点锚定、热切换闸，
以及 R3946 的实际 OpenCode 启动偏移锚定、热切换不重锚、GITHUB_ENV
写入、real-runtime 起止记录与 active 区间文件接线。

`tg-start-wake.test.sh` 覆盖 `/start` 只读窥视 helper 与 watchdog
接线（顺序、暂停/取消保持、workflow/预算门、`user` vs `auto` 来源）。
