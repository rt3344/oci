# CI 运行预算：渐进恢复、余额无上限与轮末自我接力（R3916 → R3952 → R3988 → R3989 → R4033 → R4039 → R4067）

日期：2026-12-16（R3916）；2026-12-17 更新（R3946 → R3952）；2026-12-21 更新（R3988 预算参数去硬编码；R3989 自动启动时段参数化与窗口停止卡动态文案）；2026-12-24 更新（R4033 账户余额不设容量上限、可跨天累计，单轮仍限 90 分钟；R4039 轮末早停自我接力）；2026-12-26 更新（R4067 控制面接入：预算/窗口闸门与 controller 动作分层）

## 现行规则（R3952/R4033/R4039）

- **账户余额不设容量上限（R4033）**：`CI_RUN_BUDGET_LIMIT_SECONDS` 默认 `5400` 秒（90 分钟）只作为**单轮上限**；账户余额可跨天/跨窗口持续累积，空闲恢复超过 90 分钟后不截断，也不引入容量变量。`reserve` 每轮只发放 `allowance = min(remaining, limit)`，多余余额留在账本。
- **渐进恢复**：每经过 `CI_RUN_BUDGET_RECOVERY_DIVISOR` 秒真实墙钟
  恢复 1 秒预算（由仓库变量配置；代码只保留未设置/非法时的兜底默认
  `10`；R3986/R3988）。运行中和空闲时都按真实时间恢复。
- **冷启动自动需要攒满 90 分钟**：schedule、watchdog 普通 tick、
  clean recovery、stale-run-guard 替换派发都按 `--mode auto` 检查，
  必须满足 `remaining >= CI_RUN_BUDGET_AUTO_MIN_START_SECONDS`（默认
  `5400`，即满额）才能启动；轮末自我接力后继按下方 R4039 的
  `--mode relay` 门槛判定。
- **用户启动至少要有 30 分钟**：手动 UI dispatch 与 Telegram `/start`
  唤醒按 `--mode user` 检查，必须满足
  `remaining >= CI_RUN_BUDGET_USER_MIN_START_SECONDS`（默认 `1800`）。
  不足时直接 hold，等待渐进恢复攒够门槛；**没有账本归零/重置或任何
  reset 旁路**。
- **轮末早停自我接力（R4039）**：早停且策略本来允许接力（`allow=true`，
  真实暂停/启动时段优先）时，若 `remaining >= self_relay_min_start`，
  `failure_guard` 立即放行并派发后继，不置 `budget_limit`。
  `self_relay_min_start = min(user_min, auto_min)`，默认沿用
  `CI_RUN_BUDGET_USER_MIN_START_SECONDS=1800s`（30 分钟），**不新增仓库变量**；
  后继仍带 `relay=true + start_source=auto`，`CI_RUN_BUDGET_START_MODE`
  推导为 `--mode relay`。
- **自我接力仍受约束**：`--mode relay` 只降低门槛，不绕过暂停优先、
  live 暂停复查、自动启动时段（preflight/Reserve 对所有 `mode != user`
  检查）、账本 fail-closed、失败计数与 `min(remaining, limit)` 单轮上限。
  满额跑满 90 分钟只剩 120s 尾留、或剩余不足 30 分钟时维持 hold，按
  cold auto `next_at` 等待渐进恢复；clean recovery 仍走 `--mode auto`
  冷启动 90 分钟门槛。
- 两个阈值都会钳制到 `[margin+1, limit]`（默认 margin 120），保证
  启动时至少留有非负的运行余量。
- `CI_RUN_BUDGET_START_MODE` 由事件、`start_source` 与 `relay` 推导：
  `relay=true + start_source=auto` 为 `relay`；其余 relay/recovery/
  watchdog 内部派发为 `auto`；手动 UI dispatch 与 `/start` 唤醒为
  `user`。缺失或未知值 fail-closed 到更严格的 `auto`。
- **只计实际 OpenCode 运行时间**：`run-opencode.sh` 为每次本地
  OpenCode attempt 记录真实 `start:end`，热切换 `exec` 追加后续
  attempt。restore/select/self-test/upload/publish/snapshot/relay/notify
  等准备和收尾时间不计费；OpenCode 未启动、被跳过或失败的轮次传空
  区间，按 0 时长结算。
- **被杀 attempt 的结束边界**：`Run OpenCode` 之后立即执行的
  `Mark OpenCode end` 步骤写入 `OPENCODE_END_T0`（早于上传、发布、
  通知）。若 attempt 被外部取消/杀掉而未写结束行，`failure_guard`
  用 `opencode-active-start -> OPENCODE_END_T0` 保守收尾，不把后续
  上传/发布/通知耗时计进 OpenCode 预算。
- **自动启动避开配置的 CST 禁止时段（R3978/R3989）**：自动启动只允许在
  `CI_AUTO_START_WINDOW_CST` 配置的 CST（Asia/Shanghai，UTC+8，无夏令时）
  区间内进行（逗号分隔 `HH:MM-HH:MM`，代码兜底默认
  `08:00-12:00,14:00-23:00`，`rt3344/oci` 仓库变量设为同值）。每个区间
  按半开区间 `[start, end)` 判定：开始时刻允许、结束时刻起禁止。手动 UI
  dispatch 与 Telegram `/start` 唤醒是显式用户启动，只绕过启动时段闸，
  仍受运行预算门槛约束。判据是独立纯 helper `scripts/start-window.sh`
  （非法输入/配置非零退出 fail-closed），所有自动调用点对缺失/失败/非法
  输出 fail-closed。
- 没有“整点重置”或 12h 窗口；旧 `CI_RUN_BUDGET_WINDOW_SECONDS`、
  `CI_RUN_BUDGET_EARLY_START_SECONDS`、`CI_RUN_BUDGET_MIN_START_SECONDS`
  不再读取。

## 配置

| 仓库变量 | 默认 | 含义 |
| --- | --- | --- |
| `CI_RUN_BUDGET_LIMIT_SECONDS` | `5400` | 单轮上限（秒，90 分钟）；账户余额无容量上限 |
| `CI_RUN_BUDGET_RECOVERY_DIVISOR` | `10` | 每 `R` 秒真实时间恢复 1 秒；`<2` 或非数字回退 10 |
| `CI_RUN_BUDGET_TAIL_MARGIN_SECONDS` | `120` | 截止时间前留给收尾/抖动的余量；`>= limit` 时钳制为 `limit-1` |
| `CI_RUN_BUDGET_AUTO_MIN_START_SECONDS` | `5400` | 冷启动自动门槛（攒满 90 分钟）；钳制在 `margin+1 .. limit`；自我接力门槛取 `min(user_min, auto_min)` 不新增变量 |
| `CI_RUN_BUDGET_USER_MIN_START_SECONDS` | `1800` | 用户启动所需最低剩余额度（30 分钟）；钳制在 `margin+1 .. limit` |
| `CI_AUTO_START_WINDOW_CST` | `08:00-12:00,14:00-23:00` | 自动启动允许的 CST 时段列表（`HH:MM-HH:MM`，逗号分隔）；非法配置 fail-closed |

五个预算参数全部由仓库变量提供：`iterate.yml` / `watchdog.yml` 只透传
`${{ vars.<NAME> }}`，不在工作流里重复写数字默认值；`run-budget.sh`
的 `DEFAULT_*` 常量是唯一兜底与归一化来源，未设置或非法时使用上表
兜底值（R3988）。运营配置以仓库变量为准。

`CI_AUTO_START_WINDOW_CST` 同样由仓库变量提供：`iterate.yml` /
`watchdog.yml` 只透传 `${{ vars.CI_AUTO_START_WINDOW_CST }}`；
`start-window.sh` 的 `DEFAULT_WINDOW_CST` 是唯一兜底默认，未设置或为空时
使用默认时段；格式非法（非 `HH:MM-HH:MM`）、越界、反向或时段重叠时非零
退出 fail-closed（R3989）。

脚本仍读取 `CI_RUN_BUDGET_LEDGER_VAR`（默认 `CI_RUN_BUDGET_LEDGER`）作为
账本变量名。`check/reserve/finalize` 输出会打印实际生效的
`limit/recovery_divisor/margin/auto_min_start/user_min_start/self_relay_min_start/self_relay_available/start_mode`。
`--mode auto|user|relay` 选择生效门槛；`--current` 仅作为旧调用兼容参数存在，
不再改变判定或截止时间锚点。

## 启动来源

`iterate.yml` 的 `workflow_dispatch` 保留 choice 输入 `start_source`
（`user` / `auto`，默认 `user`），顶层 `CI_RUN_BUDGET_START_MODE` 从中
推导预算模式：

```yaml
CI_RUN_BUDGET_START_MODE: ${{ github.event_name == 'workflow_dispatch' && github.event.inputs.start_source == 'auto' && github.event.inputs.relay == 'true' && 'relay' || (github.event_name == 'workflow_dispatch' && github.event.inputs.start_source != 'auto' && 'user' || 'auto') }}
```

- schedule 事件为 `auto`。
- `relay=true + start_source=auto`（轮末自我接力后继）为 `relay`。
- 手动 UI dispatch 及 watchdog `/start` 唤醒为 `user`。
- relay、clean recovery、stale-run-guard 替换派发、watchdog 普通 tick
  显式传 `start_source=auto`。
- `Resume loop on manual dispatch` 只在非 auto 来源执行并清
  `CI_LOOP_PAUSED`/失败计数；自动派发（含 relay/恢复/watchdog）不能
  清掉运营者暂停。
- 预算检查按对应模式执行：冷启动自动需 `>= 5400s`，用户启动需
  `>= 1800s`，自我接力需 `>= min(user_min, auto_min)`（默认 1800s）；
  `Resume loop` 也在预算可用之后才执行。

## 账本模型

账本仍为 `token:start:end;...`，存放在 `CI_RUN_BUDGET_LEDGER`：

- `R = recovery_divisor`。每个区间在 `start` 时一次性记入
  `(end-start)*R` 的缩放债务；真实时间每过 1 秒债务减 1（即恢复
  `1/R` 秒预算）。R4033：债务**没有 0 下限**，负缩放债务就是累计信用
  （账户余额可超过 `limit` 并跨天累计）；`remaining_at` 不再按 `limit`
  截断，只有 `rem <= 0` 时余额为 0。`limit` 只限制单轮 `allowance`。
- 运行中净消耗 `(R-1)/R` 秒/秒（默认 `9/10`）；满额 5400s 在持续
  运行到 deadline 时最多跑 `floor((5400-120)*10/9) = 5866s`，结算后
  正好留下 120s 尾留，之后需逐步恢复到对应门槛才能再启动。
- `reserve` 写入最坏情况毛时长区间
  `floor(allowance*R/(R-1))`（满额 6000s）；R4033 起先取
  `allowance = min(remaining, limit)`，余额充足时单轮仍最多 90 分钟，
  未发放的余额保留在账本。若 runner 在 `finalize` 前被杀/取消，这条
  保守区间留在账本中，只能按 1/R 速度渐进恢复，无法靠崩溃绕过上限。
- **账本锚点折叠（R4033）**：写入时条目超过 12 条，会把已完成旧区间
  折叠为 `_carry:最早开始:最早开始+总时长` 锚点（保留负债务与最早时间
  起点；无下限模型下债务只取决于总时长与最早起点，数学等价）。当前
  `finalize` token 家族及仍在进行（`end > now`）的条目排除在折叠外，
  保证同一 token finalize 重试幂等。`live_start` 只在缩放债务恰为 0 时
  剪前缀；负债务（积攒余额）始终保留最早锚点。
- `reserve` 输出的 `start` 是预留时刻，`deadline_offset` 是**从实际
  OpenCode 启动时刻起**的偏移
  `floor((allowance-margin)*R/(R-1))`（满额 5866s）。`run-opencode.sh`
  在首次 attempt 真正启动 OpenCode 前用当前时间加该偏移设置
  `RUN_OPENCODE_DEADLINE`，热切换 `exec` 继承同一绝对截止时间，不再
  重锚；准备阶段不再缩短 OpenCode 可运行时间。
- `reserve` 的可用判定是 `remaining >= minimum`，其中 minimum 由
  `--mode` 选择 `auto_min_start`、`user_min_start` 或 `relay_min`
  （`min(user_min, auto_min)`；默认 5400 / 1800 / 1800）。
- `finalize` 用实际 OpenCode 区间替换该 token 的预留：
  - 正常结束：`run-opencode.sh` 每个 attempt 写一行 `start:end` 到
    `$RUNNER_TEMP/opencode-active-intervals`；多 attempt 追加为
    `token/token.2` 等账本条目。
  - 进程被杀未写结束行：残留 `opencode-active-start` 标记以
    `start -> OPENCODE_END_T0` 收尾；该边界在 `Run OpenCode` 之后
    立即写入，早于上传/发布/通知。
  - 未启动/被跳过/失败轮次：`failure_guard` 传 `--intervals ""`，
    0 时长，删除预留并释放额度，可立即自动重试/接力。
  - 既未传 `--intervals` 也缺少合法 `--start/--end` 时 `finalize`
    fail-closed（不删除预留）；写账本或读账本失败同样 fail-closed，
    原最坏情况预留保留。
  - 缺失预留时按实际区间保守补记；超长损坏/恶意区间被钳制，避免
    永久占满预算。
- `finalize --mode auto` 仍按冷启动 90 分钟门槛输出 `available`/`next_at`
  供停止卡/watchdog 口径；同时输出 `self_relay_available`（`remaining >=
  self_relay_min_start`）与 `self_relay_min_start`（R4039）。早停且阈值
  足够时 `failure_guard` 立即自我接力，后继以 `--mode relay` 预留；不足
  30 分钟或满额跑满 90 分钟只剩 120s 尾留时维持 hold，按 cold auto
  `next_at` 等渐进恢复。0 秒轮回到满额并允许立即自动接力。
- `reserve --mode relay` 的门槛是 `min(user_min, auto_min)`，但仍发放
  `allowance = min(remaining, limit)`，不突破单轮 90 分钟上限。

## 自动恢复与停止卡

- 预算不足**不是** `CI_LOOP_PAUSED`：预算 hold 不修改
  `CI_LOOP_PAUSED`，也不增加 `CI_FAIL_STREAK`。
- 一轮正常结束但结算后预算不足时：R4039 先看
  `self_relay_available=true`（且 `allow=true`、真实暂停/启动时段优先），
  满足则立即派发后继、不置 `budget_limit`（`budget_self_relay=true`）；
  否则 `failure_guard` 通过统一的 `emit_allow_relay` 抑制接力，输出
  `budget_limit=true` 与 `budget_resume_at/next_at`；停止卡标题为「⏳ 等待运行预算恢复」（状态
  不可用时「⚠ CI 运行预算暂不可用」），正文由
  `run-budget.sh wait-reason --resume-at ...` 按归一化后的实际
  `auto_min_start` / `recovery_divisor` 生成「至少恢复 N 分钟/秒（每 R
  秒恢复 1 秒）」并加预计时间；工作流不重复默认值、阈值或倍率逻辑
  （R3986/R3988）。
- R3975：预算停止卡在保留上述预算 `原因：` 行的同时，紧接着标注
  `本轮结束原因：...`（仅 `budget_limit=true` 的预算卡）。原因由共享纯
  helper `scripts/round-end-reason.sh` 推导，与「Notify round end」卡的
  `原因：` 同源（opencode 正常结束/失败/有健康回合的异常结束/silent exit/
  干净恢复结束/watcher/配额 429/环境还原失败/出口选择失败），避免两张卡
  口径漂移。启动前 `reserve` 被拒或账本状态不可用时 OpenCode 从未运行，
  标注为「启动前预留未通过（OpenCode 未运行）」，不误报为普通 skipped 轮。
- R3978：自动启动时段 hold 与预算不足完全分离：`window_limit=true` /
  `window_resume_at` / `window_error` 独立输出，绝不误报
  `budget_limit`。停止卡标题为「⏳ 等待允许启动时段」（状态不可用时
  「⚠ 启动时段状态不可用」），原因由
  `start-window.sh wait-reason --resume-at ...` 按归一化后的窗口配置与
  下次允许时间生成（工作流不重复窗口数字或时间格式化逻辑；R3989），并保留
  `本轮结束原因：` 行（新增启动前「不在允许启动时段，启动前检查未通过
  （OpenCode 未运行）」/「启动时段状态不可用，启动前检查未通过」）。
  启动前窗口 hold 不改变 `CI_FAIL_STREAK` / `CI_LOOP_PAUSED`；窗口 hold
  使 `allow_relay=false`，所以 `Notify round end` 不会先发「接力中」卡。
  真实暂停（空闲超时、3 连败、运营者取消/暂停、恢复已派发）仍保持优先。
- 真实暂停原因（空闲超时、连续 3 次失败、运营者暂停）与
  `CI_LOOP_PAUSED=true` 保持优先，不会被预算卡覆盖（`budget_limit` 只在
  `allow=true` 被预算闸抑制时置位）。
- **R4067 分层**：预算/窗口闸门与 loop controller 独立叠加。预算余额再大也
  不能绕过 controller 的 `paused` 权威状态或 quota no-progress/recovery
  attempts 上限；反之 controller 返回 `relay/recover/retry/retry_infra` 后，
  仍需通过启动窗口/预算门槛才能实际派发。预算不足/窗口 hold 不修改
  controller 的 recovery 计数、no_progress 或活跃 recovery intent（仅以
  `prestart-hold`/workflow hold 抑制本轮）。只有 controller 动作明确为
  `pause` 且 `pause_loop=true` 时才写 `CI_LOOP_PAUSED=true`；瞬时状态后端
  不可用是 fail-closed `hold`，不写成永久暂停。
- `watchdog.yml` 每 10 分钟检查：普通自动派发使用 `--mode auto`
  （需攒满 90m）并派发 `start_source=auto`；检测到主 Bot `/start` 时
  使用 `--mode user`（需至少 30m）并派发 `start_source=user`。预算检查
  通过后再读 `loop_controller.py status --watchdog --repair-expired`：
  controller 不可用告警退出，`paused` 时普通 tick 跳过；`/start` 可显式
  恢复 paused controller（随后 iterate Resume 步骤 `resume`）。派发失败先
  验证是否已有活跃 successor，无法验证不重复派发。预算不足时打印
  `next_at` 并跳过 dispatch，不写 `CI_LOOP_PAUSED`。普通 tick 先过自动
  启动时段闸（`allowed=false` 或 helper 缺失/失败/非法即干净跳过），`/start`
  用户启动只绕过时段闸，预算闸继续生效。

## Workflow 接线

`iterate.yml`：

1. `preflight`（`Stale commit check`）在 stale-code 守卫之前先按
   `CI_RUN_BUDGET_START_MODE` 检查启动时段（`auto` 且非 `smoke`），
   再跑 `run-budget.sh check --mode ...`；`SMOKE != true` 时预算不足
   或时段关闭/检查失败直接 `verdict=run=false`，整个 iterate job 不
   启动。`smoke` 一次性测试绕过预算与时段。
2. `Reserve run budget (gradual recovery)` 在 `Acquire lock` 之后、
   `Prepare target workspace` 之前执行；所有非 `user` 自动模式（`auto`/
   `relay`）先检查启动时段，关闭或异常时不预留预算，输出
   `available=false` 及独立的
   `window_blocked/window_next_at/window_error`。允许时才传
   `--now "$now" --mode "$mode"` 预留，输出
   `available/token/start/allowance/deadline_offset/next_at/error`。
   失败或不可用时跳过本轮，由 `failure_guard` 走干净的 hold，不写失败
   计数也不暂停循环。
3. `Run OpenCode` 接收 `CI_RUN_BUDGET_DEADLINE_OFFSET`；`run-opencode.sh`
   在真实 OpenCode 启动前锚定绝对截止时间并记录运行区间。
4. 紧随其后的 `Mark OpenCode end`（`if: always()`）写入
   `OPENCODE_END_T0`，位于上传/发布/通知之前。
5. `failure_guard` 在进入任何策略分支前读取区间文件并调用
   `run-budget.sh finalize --mode auto --token ... --intervals ... --now "$post_t0"`；
   被杀 attempt 用 `OPENCODE_END_T0` 收尾。预算不足时先走策略前 hold
   分支，再通过 `emit_allow_relay` 输出结果。R3978 增窗口输入与
   `window_prestart_hold` 早退分支（不触 streak/pause）；`emit_allow_relay`
   先过启动时段闸再过预算闸，窗口关闭/异常只发 `window_*` 字段。
   R4039：预算闸读取 finalize 的 `self_relay_available`，`budget_self_relay`
   时不抑制接力；clean recovery 仍受冷启动 `budget_exhausted` 约束。
   **R4067**：预start窗口/预算 hold 时设置 `controller_hold=true` 跳过本轮
   decide（不修改 controller 状态）；否则先 `round_outcome.py build-legacy`
   生成/校验 outcome，再调 `loop_controller.py decide`；`allow_relay` 只由
   已提交的 controller 动作授权，预算/窗口闸门仍在其上做最终抑制。
6. `Prepare loop controller recovery` 在 restore 之后、Select egress/OpenCode
   之前调用 `loop_controller.py prepare`：消费/物化活跃 recovery intent 并写
   ack，清理 stale 请求；状态不可用、暂停、过期或超限时拒绝启动本轮。恢复轮
   仍跳过 run-end 快照（R2755）。（R4067）
7. `maybe_dispatch_recovery` 在窗口关闭/异常或预算耗尽时不派发
   clean recovery（窗口优先），真实暂停优先于窗口标记；R4067 起仅当
   controller action 为 `retry`/`retry_infra` 时才允许派发，派发失败先验证
   后继，无法验证 fail-closed。
8. relay 在退避等待后、派发前二次检查启动时段；关闭/异常时输出
   `relayed=false` + `window_limit/window_resume_at/window_error` 并
   正常退出（`Notify loop stop` 合并这些标记显示等待时段卡）。R4067 起 relay
   不再等待 `snapshot-env.durable`/env-sync 锁收尾；派发失败先查活跃
   successor，无法验证则 fail-closed；成功/失败/不确定按规则写
   `confirm-relay`。
9. relay 与 clean recovery 派发均带 `start_source=auto`；relay 后继按
   `--mode relay`（`self_relay_min_start`）预留，clean recovery 仍按
   冷启动 `--mode auto`（90m）判定。
10. `stale-run-guard.sh` 的替换派发同样带 `start_source=auto`，且仅在
   上下文为 supersede 时先检查启动时段；关闭/缺失/失败/非法输出时
   不派发替换并 `emit false`（fail-closed idle）。

`watchdog.yml`：

- 显式 checkout `ref: main`，与 iterate 一样只透传预算与启动时段仓库变量，
  兜底默认与归一化统一由 `run-budget.sh` / `start-window.sh` 负责
  （R3988/R3989）；
- 先查 live run、窥视 `/start`、处理暂停/取消与 workflow 状态，再按
  来源选择预算模式（普通 tick `--mode auto`，`/start` 唤醒
  `--mode user`）。普通 tick 在预算检查前先检查启动时段，关闭/异常
  打印提示并跳过 dispatch；`/start` 用户启动打印绕过时段闸但继续走
  预算检查。`dispatch_src` 决定 `start_source`（普通 `auto`，`/start`
  为 `user`）。预算检查在 dispatch 之前，失败/不足不派发也不暂停循环。
  预算/窗口与 controller 状态均通过后才 dispatch：controller 状态读取最多
  尝试 3 次，不可用告警退出；`paused` 时普通 tick 跳过、`/start` 作为显式
  恢复继续；派发失败先验证活跃 successor，无法验证不重复派发（R4067）。

## 验证

`run-budget.test.sh` 覆盖：

- 默认配置 5400/10/120/5400/1800、非法配置回退与自定义上限/阈值；
- 自动门槛：5399s 拒绝、5400s 允许；用户门槛：1400s/1799s 拒绝、
  1800s 允许，且不足时保持账本不变、没有 reset 旁路；
- R4033：空闲一天余额超过单轮上限（120→10920 等场景）、单轮仍只发
  `min(remaining,limit)`、多日空闲继续无封顶累计、超过 12 条折叠 `_carry`
  后余额/used 精确不变、同 token finalize 重试幂等、旧“完全衰减丢弃”
  改为保留负债务/最早锚点；
- R4039：87s 早停剩 5324s 时 `available=false` 但 `self_relay_available=true`、
  `--mode relay` 立即预留；1800s 允许/1799s 拒绝与恢复 `next_at`；
  `min(user_min,auto_min)`；满额 90m 轮剩 120s 禁止自我接力；
  `relay=true+start_source=auto → mode=relay`、preflight/Reserve 对
  `auto/relay` 检查启动时段、预算闸仅在 `budget_self_relay != true` 时抑制；
- 10 秒空闲恢复 1 秒、600s 运行净消耗 540s、长轮次等待恢复；
- 满额 5866s 到期正好留 120s 尾留；6000s 崩溃预留渐进恢复；
- 空区间 0 时长结算、跳过/失败轮次立即释放、多 attempt 区间合并、
  旧区间剪枝、损坏/超长区间与 API 失败 fail-closed；
- `iterate.yml` 的 `OPENCODE_END_T0` 边界顺序、`watchdog.yml` 双模式
  预算门、`run-opencode.sh` 运行区间记录与 `stale-run-guard.sh` 来源标记；
- R3988：`wait-reason` 动态阈值/倍率/预计时间、非整分钟显示秒、非法倍率
  归一化、环境未设置时回落单一默认常量，以及工作流零硬编码默认值、
  停止卡调用 helper 的静态锁；
- R3975：`round-end-reason.sh` 各结束原因/无健康回合/干净恢复/watcher/
  配额 429/reset hint/启动前 hold 动态判定，以及停止卡预算行 + `本轮结束
  原因：` 渲染、env 接线和真实暂停不误标；
- 测试登记与超时限制由 `test-registry.test.sh` 检查。

`runtime-deadline.test.sh` 覆盖 6h 硬上限、job 起点锚定、热切换闸，
以及 R3946/R3952 的实际 OpenCode 启动偏移锚定、热切换不重锚、
`GITHUB_ENV` 写入、real-runtime 起止记录、独立 `OPENCODE_END_T0`
边界与 active 区间文件接线。

`tg-start-wake.test.sh` 覆盖 `/start` 只读窥视 helper 与 watchdog
接线（顺序、暂停/取消保持、workflow/双模式预算门、`user` vs `auto`
来源与门槛）。

`start-window.test.sh` 覆盖 R3978：CST 边界矩阵（07:59/08:00、11:59/
12:00、13:59/14:00、22:59/23:00、23:59/00:00、跨日与跨年、
`next_at/next_at_cst`、UTC 映射）、非法参数/错误码、`round-end-reason.sh`
窗口启动前原因与优先级，以及 iterate/watchdog/guard/sync 静态接线锁；
R3989 增自定义时段/乱序归一/单时段跨日/非法配置 fail-closed、`wait-reason`
动态窗口与预计时间，以及 iterate/watchdog 只透传仓库变量、通知与停止卡
动态生成窗口文案的静态锁；
`run-budget.test.sh` / `stale-run-guard.test.sh` / `tg-start-wake.test.sh`
补充 window 与预算隔离、supersede 门禁与 `/start` 绕过的动态/静态验证；
`relay-snapshot-wait.test.sh` 动态验证自动接力（R4067 起不再等待/调用快照）
在窗口关闭时输出 `relayed=false/window_limit/window_resume_at` 并正常退出、
不派发且不确认 relay key，以及正常派发/成功后继验证/`confirm-relay` 语义。
