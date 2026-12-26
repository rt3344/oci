# 统一 Round Outcome 与持久 Loop Controller（R4067）

日期：2026-12-26

## 问题

`iterate` 曾在配额 429 后反复自接力：旧控制面把「本轮是否成功」（粘性
`AC_ROUND_HAD_SUCCESS`）、配额证据（日志文本/截断 session id）、预算余额、
rollover 是否可执行、relay 是否允许分散在 plugin、watcher、workflow、预算与
watchdog 中，不同判定只要不一致就会走到默认 relay。

事故复盘（run `51888052550` / `51889357824`）：

- 本轮已有健康回合，`round_success=true`，但终态实际是
  `quota_free_limit`；`round_end_extra=true` 又跳过配额回退，watcher 汇总为
  `quota=0 stops=0`。
- 唯一受限会话 `ses_d527…` 处于 `owner-not-actionable`，rollover 没有可执行
  动作（`rollover_triggered=0`），但旧策略仍进入成功回合 relay 分支。
- R4033 累计余额为负 `used`（如 `-790s`），自动启动窗口内预算余额足够，预算
  闸门持续放行，于是约每 8–15 分钟重启一次。

## 修复范围

R4067 落地单一持久控制器与结构化终态，保留 R3770（alias lane 429 不误伤
canonical 出口）和 R4033（累计余额、无容量上限）语义。

### 1. schema-v1 Round Outcome

脚本：`.github/scripts/round_outcome.py`（真源
`opencode/ci/scripts/round_outcome.py`）。

- `terminal` 枚举：`healthy`、`quota_free_limit`、`rate_limit`、
  `transport_error`、`auth_error`、`internal_error`、`aborted`、
  `infra_error`。
- `success` 只表示 `terminal == "healthy"`；`had_healthy_turn` 与
  `healthy_turn_count` 单独记录，粘性成功/健康计数不能覆盖终态。
  `canonicalize_outcome` 强制按 `terminal == "healthy"` 规范化 `success`，
  不一致的输入 artifact 不会保留错误成功标记。
- 控制面使用完整 `session_id`（`ses_...`）与完整确定性
  `route_lease_id`（`lease_<scope>_l<lane>_<provider>_<hash>`），并带
  `scope`（`canonical | lane | session`）；公开日志只显示前 8 字符 + `…`。
- `outcome_id` 由 `run_id|terminal|session_id|route_lease_id|ended_at|error_code`
  经 UTF-16 code unit FNV-1a 64-bit（原文与 `salt:` 原文两段 32-bit 哈希）确定；
  Python 与 TypeScript 产出一致。
- plugin 在 `auto-continue.ts` 写 schema-v1 outcome 与 legacy
  `round-end.json`；`run-opencode.sh` 收尾时调用
  `round_outcome.py build-legacy` 合并 runner 事实；`failure_guard` 在策略
  分支前再次规范化，最终交给 controller 的 outcome 缺失/非法时由 controller
  fail-closed 暂停。
- `build-legacy` 是迁移桥：优先读取已有结构化 outcome/证据文件，对旧格式
  仍需读取 `errors.txt`/reason 文本兜底分类；controller 的控制输入是验证后的
  outcome JSON 与结构化 rollover/lane 请求，不再自行解析日志文本。runner 级
  终态事实（watcher stop/budget timeout/restore/select/cancel）会覆盖过期
  optimistic plugin outcome；已有非法 outcome 不会被覆盖，保持 fail-closed。

### 2. Route / Lease 身份

`v2lib/exit-attribution.ts` 的 `routeLeaseId()` 与 `round_outcome.py` 的
`make_route_lease_id()` 使用同一算法，对
`{scope, lane, provider, upstream, egress_ip}` 生成确定性 lease id；
`outcomeIdFor()` / `make_outcome_id()` 生成确定性 outcome id。黄金向量在
`exit-attribution.test.ts` 中与 Python 实现逐项比对。

当前 R4067 实现的是**身份与归属契约**，不是完整的运行时 lease 生命周期
（尚无独立 `active/rotating/failed` lease 表或 epoch 切换）；运行时进程内
切换仍属后续阶段。

### 3. 单一持久 Loop Controller

脚本：`.github/scripts/loop_controller.py`（真源
`opencode/ci/scripts/loop_controller.py`）。

- 生产状态后端：GitHub Contents API，默认仓库 `Hi0721yep/ocs` 的独立分支
  `ci-control-state`，路径 `.opencode-ci/loop/state.json`；使用文件 `sha`
  做乐观并发 CAS（冲突时整轮最多尝试 4 次，即初始 + 3 次重试），分支不存在时
  从 `main` 创建。仓库解析顺序为 `--state-repo` / `CI_CONTROL_STATE_REPO` →
  `SESSIONS_REPO` → `Hi0721yep/ocs`（不回退 `GITHUB_REPOSITORY`）；
  `--state-branch` / `CI_CONTROL_STATE_BRANCH` 与 `--state-path` /
  `CI_CONTROL_STATE_PATH` 可覆盖分支/路径；凭据取
  `GH_TOKEN` 或 `GITHUB_TOKEN`；`CI_CONTROL_API_BASE`（或 `--api-base`）可覆盖
  API 根地址。
- 离线测试/应急本地运行可用 `--state-file` 或
  `CI_CONTROL_STATE_FILE`，使用 `FileStateStore` 文件锁 + 原子替换 CAS。
- 状态（schema v1）包含：`loop`（`running|paused|recovering`）、
  `active_run`、`last_outcome`、`recovery`、`no_progress_streak`、
  `recovery_attempts`、`error_retry_count`、`infra_retry_count`、
  `paused_reason`/`paused_at`、`backoff_until`、`dispatched_keys`、
  `seen_outcomes`、`decisions`、`updated_at`。`seen_outcomes` 保留最近 128
  条、`decisions` 最近 64 条、`dispatched_keys` 最近 128 条。
- 控制器暂停（`loop=paused`）是权威状态，后续任何 outcome 都必须继续保持
  `pause`，直到显式 `resume`（手动 dispatch 或 `/start` 唤醒）。

#### 终态 → 动作

| 终态/输入 | 条件 | 动作 | 说明 |
| --- | --- | --- | --- |
| `healthy` | 正常完成 | `relay` | 将活跃 recovery 标为 `consumed`（`ack_run_id=run_id`）、清零所有错误/恢复/无进展计数；若 controller 已 `paused` 会先被前面的权威暂停分支短路，healthy 不会解除暂停；workflow 的窗口/预算闸门仍可最终抑制 |
| `quota_free_limit` | 有可执行恢复目标且未超限 | `recover` | 新建/复用 recovery intent，写 `relay_key`；workflow 派发下一普通 run，下一轮 `prepare` 消费并物化；同时递增 no-progress |
| `quota_free_limit` | 无动作、`owner-not-actionable`、TTL 过期、attempts 超限或 no-progress 超限 | `pause` | 不产生 `relay_key`，零 relay；暂停原因写明受限会话（脱敏）、lease 与下一步 |
| `rate_limit` / `transport_error` / `internal_error` | 非 `budget_timeout` | `retry` | `error_retry_count` 有界（上限取 `CI_RECOVERY_MAX_ATTEMPTS`，默认 3 次尝试，第 3 次即暂停，仅前 2 次退避）与退避（30s 指数增长，上限 600s） |
| `internal_error` + `error_code=budget_timeout` | 预算/内部截止时间边界 | `relay` | 不增加错误/恢复/无进展计数，保留活跃 recovery；workflow 窗口/预算闸门仍生效 |
| `auth_error` | — | `pause` | 需运营者处理 |
| `aborted` | 存在验证过的 `cancelled_successor` | `handoff` | 不暂停也不重复派发；`handoff` 本身不授权 relay |
| `aborted` | 无验证后继 | `pause` | 默认不自动重来 |
| `infra_error` | 未达上限 | `retry_infra` | 只增 `infra_retry_count`/设退避，不修改 quota recovery/no-progress 计数；达上限（默认 3）暂停 |
| 重复 outcome | `seen_outcomes`/`decisions` 已存在 | `duplicate_suppressed` | 不产生 relay 授权 |
| controller 已 `paused` | 任意后续 outcome | `pause` | 暂停为权威状态，只能显式 `resume` 解除 |
| `--prestart-hold` | 启动前窗口/预算 hold | `hold` | 不修改状态、不暂停、不放行 relay；当前 workflow 在窗口/预算 hold 时直接跳过 `decide`（`controller_hold=true`） |
| 非法/缺失 outcome 或状态不可用 | — | `pause`/`hold` | fail-closed，不 relay；瞬时状态后端不可用输出 `hold` 而非永久暂停 |

#### Recovery intent 生命周期

- `resolve_actionable()` 的解析顺序：显式 actionable 参数 → alias lane 的
  匹配 lane rotate 请求（`rotate_lane`；未匹配则继续向下）→ 同 run 的
  rollover 结果中的 actionable 会话（`rollover_session`）→ waiting
  （`owner-not-actionable` 则暂停）→ candidates>0 时：非 alias provider
  → canonical 路由轮换（`rotate_canonical`），alias provider 不可执行 →
  candidates==0 时非 alias provider 仍回落 `rotate_canonical`；alias lane
  最终无可执行动作时暂停。
- 首次可执行配额终态创建 `recovery`（`state=pending`），默认 TTL 900s
  （`CI_RECOVERY_TTL_SECONDS`）、最大尝试 3 次
  （`CI_RECOVERY_MAX_ATTEMPTS`）、无进展上限 3 次
  （`CI_NO_PROGRESS_MAX`；每个 quota outcome 递增，达到上限即暂停）；
  `relay` 动作含幂等键 `relay:<hash(run_id|outcome_id|recovery_id)>`；
  所有可 relay 动作（`relay`/`recover`/`retry`/`retry_infra`）都会在
  `dispatched_keys` 记入该三元组（`state=claimed`）。
- 下一轮 `prepare` 在 restore 之后、OpenCode 启动前运行：先清理不属于当前
  active recovery 的旧 `rollover-requests/*.json`、
  `exit-lane-requests/lane-*.json`、`loop-recovery/*.json`；若 `loop=paused`
  直接返回 `prepared=false`（保留当前 active recovery 文件，不启动本轮）；
  若 intent 已过期或 attempts 超限则标记过期、暂停并清空所有该类请求，拒绝
  启动本轮；否则物化 `loop-recovery/<recovery_id>.json` 镜像，并按 kind 写
  legacy 通道：
  - `rollover_session`：`rollover-requests/<sid>.json`，`lane>0` 且
    `upstream` 非空时再写 `exit-lane-requests/lane-<lane>.json`；
  - `rotate_lane`：写匹配的 `exit-lane-requests/lane-<lane>.json`；
  - `rotate_canonical`：只写镜像，不写 `egress-dir/hot-switch.request`
    （避免下一轮额外触发进程内热切换，由下一轮出口选择处理 canonical 路由）。
  每个 run 首次消费时 `attempts += 1`、`state=acknowledged` 并记录
  `ack_run_id`；同一 run 重复 `prepare` 幂等，不重复计数。
- `healthy` 终态将活跃 recovery 标为 `consumed` 并清零计数；quota 终态递增
  `no_progress_streak`，达到上限暂停；TTL 到期或 attempts 超限也会过期并
  暂停。`decide` 时已 claim 的键由 `confirm-relay` 更新为
  `dispatched`/`failed`（`dispatched` 可带或补齐 `successor_run_id`）；
  已 `dispatched` 的键不会被迟到的 `failed` 降级，也不会接受不同的
  successor id。
- 支持环境变量覆盖默认参数：`CI_RECOVERY_TTL_SECONDS`、
  `CI_RECOVERY_MAX_ATTEMPTS`、`CI_NO_PROGRESS_MAX`、
  `CI_INFRA_RETRY_MAX`、`CI_RETRY_BACKOFF_BASE_SECONDS`（当前 workflow
  未将这些参数映射为仓库变量；`CI_RECOVERY_MAX_ATTEMPTS` 同时作为
  `rate_limit/transport_error/internal_error` 的错误重试上限）。

示例（状态 schema；公开文档把完整 session id 脱敏为 `ses_d527…`，实际状态
文件保存完整 `ses_*`；ID 与时间为确定性示意，字段以 controller 输出为准）：

```json
{
  "schema_version": 1,
  "loop": "recovering",
  "active_run": null,
  "last_outcome": {
    "outcome_id": "out_0f8f89e36c14f837",
    "run_id": "51888052550",
    "terminal": "quota_free_limit",
    "success": false,
    "scope": "lane",
    "provider": "opencode-x6",
    "lane": 6,
    "session_id": "ses_d527…",
    "route_lease_id": "lease_lane_l6_opencode-x6_54b283c029c058d4",
    "had_healthy_turn": true,
    "healthy_turn_count": 10,
    "error_streak": 7,
    "error_code": "provider.free-limit",
    "ended_at": "2026-12-26T03:18:00Z"
  },
  "recovery": {
    "id": "rec_7e860c1b7127a20b",
    "kind": "rollover_session",
    "scope": "session",
    "target": {
      "session_id": "ses_d527…",
      "route_lease_id": "lease_lane_l6_opencode-x6_54b283c029c058d4",
      "provider": "opencode-x6",
      "lane": 6,
      "scope": "session",
      "upstream": "relay:1.2.3.4:443",
      "exit_ip": "1.2.3.4",
      "source_run_id": "51888052550",
      "outcome_id": "out_0f8f89e36c14f837"
    },
    "state": "pending",
    "attempts": 0,
    "max_attempts": 3,
    "ttl_seconds": 900,
    "created_at": 1798262280,
    "updated_at": 1798262280,
    "expires_at": 1798263180,
    "ack_run_id": null,
    "ack_at": 0,
    "materialized_at": 0,
    "source_run_id": "51888052550",
    "outcome_id": "out_0f8f89e36c14f837",
    "failure_reason": "actionable-rollover"
  },
  "no_progress_streak": 1,
  "recovery_attempts": 0,
  "error_retry_count": 0,
  "infra_retry_count": 0,
  "paused_reason": null,
  "paused_at": 0,
  "backoff_until": 0,
  "dispatched_keys": {
    "relay:73f95746f40bca62": {
      "run_id": "51888052550",
      "outcome_id": "out_0f8f89e36c14f837",
      "recovery_id": "rec_7e860c1b7127a20b",
      "state": "claimed",
      "created_at": 1798262280
    }
  },
  "seen_outcomes": ["out_0f8f89e36c14f837"],
  "decisions": [
    {
      "action": "recover",
      "actionable": true,
      "actionable_reason": "actionable-rollover",
      "allow_relay": "true",
      "controller_allow_relay": "true",
      "decision_id": "dec_e98bfe811874f6d0",
      "duplicate_suppressed": "false",
      "infra_retry_count": "0",
      "no_progress_streak": "1",
      "outcome_id": "out_0f8f89e36c14f837",
      "pause_loop": "false",
      "reason": "quota_actionable_recovery:rollover_session",
      "recovery_attempts": "0",
      "recovery_expires_at": "1798263180",
      "recovery_id": "rec_7e860c1b7127a20b",
      "recovery_kind": "rollover_session",
      "recovery_state": "pending",
      "recovery_target_session": "ses_d527…",
      "relay_key": "relay:73f95746f40bca62",
      "retry_at": "0",
      "run_id": "51888052550",
      "schema_version": 1,
      "terminal": "quota_free_limit"
    }
  ],
  "updated_at": 1798262280
}
```

### 4. Workflow 接线

`iterate.yml`：

- `Resume loop on manual dispatch`：非 auto 来源的手动/用户启动清除 legacy
  暂停变量与失败计数，并调用 `loop_controller.py resume`：`resume` 将
  `loop=running`、清计数器，并把活跃 recovery 标为过期、删除当前 HOME 下带
  匹配 `controller_recovery_id` 的已物化请求文件；restore 回来的旧快照请求
  随后由 `prepare` 的 stale 清理移除。
- `Prepare loop controller recovery`：位于 restore 之后、OpenCode 之前；调用
  `loop_controller.py prepare` 后解析其 **stdout 的 `key=value`**（`--out`
  写的是 JSON，不用于该步骤解析）；状态不可用、`prepared!=true` 或已暂停时
  拒绝启动本轮（fail-closed）。
- `failure_guard`：先用 `round_outcome.py` 生成/校验 outcome，再调用
  `loop_controller.py decide`（窗口/预算 prestart hold 时
  `controller_hold=true` 跳过 decide）；只有已提交且
  `controller_allow_relay=true` 且 action 不是 `hold`/`pause` 时才允许进入
  Relay；clean recovery 额外只接受 `retry`/`retry_infra`。仅当
  `crc==0`、action 明确为 `pause` 且 `pause_loop=true` 时才写
  `CI_LOOP_PAUSED=true`；状态后端暂时不可用导致的 `hold` 不写成永久暂停。
- `Relay next run`：不再等待 `snapshot-env.durable` 或 env-sync 持锁收尾，
  recovery intent 的持久载体是 controller 状态；dispatch 失败后先查是否已有
  排队后继，查不到后继列表时 fail-closed 不重复派发；成功（含已验证后继）
  调用 `confirm-relay dispatched`，可验证无后继且 3 次尝试耗尽调用
  `confirm-relay failed`，不确定时保持 key `claimed` 且不重复派发；窗口
  hold 或 live 暂停早退不确认 key。
- `clean-room recovery`（`recovery=true`）仍独立保留，只允许在 controller
  动作为 `retry` / `retry_infra` 时派发；派发失败同样先验证后继、不可验证则
  fail-closed；可验证无后继时回落普通 round 策略（不把 key 标 `failed`）。

`watchdog.yml`：

- run 列表、`CI_LOOP_PAUSED`、最近结论、workflow 状态、预算/控制器状态等关键
  前置读取均最多尝试 3 次（失败间退避）并 fail-closed 告警；`/start` 唤醒仍
  绕过暂停/取消/自动启动时段，但不绕过 workflow 状态与预算闸门。
- 在预算检查后读取
  `loop_controller.py status --watchdog --repair-expired --now ...`：状态不可用则告警
  不派发；`paused` 时普通自动 tick 不派发；`/start` 命中且 controller 为
  paused 时作为显式用户恢复继续派发，由 iterate 的 Resume 步骤清除暂停。
- dispatch 最多尝试 3 次，每次失败先检查是否已有活跃 successor；无法
  验证 run 列表时不重复派发，告警并退出；3 次尝试均无后继则告警退出。

`egress-watch.sh` / `write-rollover-requests.sh`：

- alias lane 429 仍只作为 lane-scoped 结构化证据，不进入 canonical
  stop/blacklist（R3770 不变）。
- writer 写入 `rollover-result.json`（chosen sid、actionable、waiting、
  candidates 等）供 controller 决策；extra-exit 选择改为按 durable
  `(provider, run)` 证据查找唯一 session，不再从日志里的截断 session id
  反查。

### 5. 兼容性与边界

- 保留 R3770 的 alias lane 隔离与 R4033 的累计余额/无容量上限语义。
- 旧 `round_success`、`round_end_extra`、`CI_FAIL_STREAK` 等字段仍保留用于
  展示与迁移兼容；controller action 是 relay 的唯一授权，旧字段不覆盖它。
- 未完成/非范围：
  - 运行时进程内 lane upstream 轮换、session rollover 与 lease/epoch 并发生命
    周期尚未由 controller 直接操控；当前仍通过下一轮 `prepare` 物化 legacy
    请求文件交给现有 bridge 消费。
  - `build-legacy` 对旧格式仍有文本兜底；旧 workflow 分支与展示计数器未删除。
  - `$HOME` 快照仍保存 legacy 请求/429 证据；env-sync `rc=75` 持锁与 snapshot
    打包机制本身未重写（只是 relay 不再依赖其完成）。
  - 尚未执行线上 GitHub Actions 真实多轮观察或 `gh variable set` 等线上写操作；
    首次启用需要配置/确认状态分支权限和 `CROSS_PAT` 内容写权限。

## 验证

- `round_outcome.test.sh`：schema 校验、非法/截断/缺 lease 拒绝、事故回放
  （粘性 success/healthy count 不覆盖 quota 终态）、budget_timeout 归类、
  runner 事实覆盖过期 healthy outcome。
- `loop_controller.test.sh`：决策表全分支、事故无动作暂停零 relay、actionable
  rollover 创建 intent→下一轮 prepare 物化/ack、重复 outcome 抑制、TTL 过期、
  attempts/no-progress 上限、canonical rotate_canonical、lane 优先级、
  `budget_timeout` 保留计数、infra_error 保留 recovery、paused 权威且需显式
  resume、CAS 冲突与 GitHub API 403 fail-closed、relay key 确认语义、workflow
  与 watchdog 后继验证静态锁。
- `handle-quota.test.sh` / `write-rollover-requests.test.sh`：alias lane 结构化
  证据选择、截断 session id 不参与控制、rollover-result 写入与 fail-closed。
- `exit-attribution.test.ts`：R4067 TS/Python `routeLeaseId` / `outcomeIdFor`
  黄金向量一致。
- `ci-source-sync.test.sh`：sync 必填清单含新增 Python 模块且 managed 镜像
  校验通过。
- 本地 CI 镜像（含手维护 `watchdog.yml`）全量 shell 测试 60/60 PASS；
  `start-window.test.sh` 依赖 watchdog 存在，只在 oci 镜像通过。
- `ci-check.sh` 的 `tsc` parse/compile、缺失名语义门禁（tg-bridge 与
  R2939 模块）、core typecheck、相对 import 解析通过。
- TypeScript 全量 `opencode/config/scripts/tests/run.sh`：439/442 命令通过
  （9712 项 PASS），余 3 项为缺本地运行态的环境性失败
  （`state-consistency`、`loop-pointer`、`loop-hash-witness`）。
- 配置定向回归（`relay-snapshot-wait`、`env-restore-contract`、`rollover-429`、
  `egress-watch`、`dev-contract`、`module-reuse`、`ci-source-sync`、
  `cancelled-successor`、`bot-sessions-active`、`recovery-mode`、
  `egress-hot-switch`、`env-backup-verify`、`env-backup-excludes`、`nested-git`、
  `repo-defaults`）通过；`sync.sh --validate`、`py_compile`、`bash -n`、
  `iterate.yml`/`watchdog.yml` YAML 解析通过。
