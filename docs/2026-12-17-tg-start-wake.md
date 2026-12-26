# 主 Bot `/start` 唤醒 CI（R3945；R3946 来源区分；R3952 双门槛预算门）

日期：2026-12-17

## 问题

循环被暂停、取消或空闲停轮后，主 Bot 的桥已不在运行；运营者在主 Bot 发
`/start` 只能看到「没有响应」，CI 也不会恢复。看门狗每 10 分钟检查一次，
此前只认活跃 run、`CI_LOOP_PAUSED`、取消与预算状态，没有任何「人已明确要求
启动」的信号。

## 方案

`watchdog.yml` 在确认**没有** iterate run 在飞（queued/in_progress/...）之后，
调用 `tg-start-wake.sh` 用主 Bot 凭据做一次只读 `getUpdates` 窥视：

- `offset=-20&limit=20&timeout=0`：负 offset 只从队尾取最近更新，不确认、
  不消费，桥的 offset 不变；因此不会丢掉用户消息。
- 只匹配允许 chat（`TG_ALLOWED_CHAT`，缺失时回退 `TG_PUSH_CHAT`）里的
  `message.text`：`/start`、`/start@bot`、`/start <payload>`；`/started` 不匹配。
- 命中后视为运营者的显式唤醒信号，跳过 `CI_LOOP_PAUSED` 与「最近 run 被取消」
  的保持；仍先检查 workflow 是否 active，再检查预算，然后照常
  `gh workflow run iterate.yml -f resume=true -f "start_source=$dispatch_src" --ref main --repo "$repo"`。
  命中时 `dispatch_src=user`、`budget_mode=user`：
  - 预算检查走用户门槛 `--mode user`：`remaining >= 1800`（默认 30 分钟，
    阈值钳制在 `margin+1 .. limit`），没有归零或 reset 旁路；不足时与
    其他来源一样等待渐进恢复攒够 30 分钟；
  - dispatch 的 `start_source=user` 会让 iterate 的
    `Resume loop on manual dispatch` 清掉暂停与失败 streak。
- 未命中时是普通看门狗自动启动：`dispatch_src=auto`、`budget_mode=auto`，
  走自动门槛 `--mode auto`：`remaining >= 5400`（默认攒满 90 分钟）；预算
  不足时跳过 dispatch，且 `start_source=auto` 不会清除运营者设置的
  `CI_LOOP_PAUSED`。
- 没有命中、凭据缺失或 Telegram/JSON 失败时保持原有看门狗行为；失败只告警，
  不把一次窥视故障当成启动信号。
- 有 iterate run 在飞时不窥视，避免与桥的 `getUpdates` 并发（Telegram 409）。

## 边界

- 不新增仓库变量/secret；复用 `TG_BOT_TOKEN`、`TG_ALLOWED_CHAT`、
  `TG_PUSH_CHAT`。
- 只唤醒主 Bot；其他 Bot 的 `/start` 不参与。
- 窥视窗口是最近 20 条未确认更新。桥正常消费后这些更新会从队列消失；
  因此旧的 `/start` 不会无限唤醒。
- 禁用 iterate workflow 仍是硬停止：`/start` 不会自动重新启用 workflow。

## 测试

`tg-start-wake.test.sh` 用假 `curl` 驱动真实脚本，覆盖允许/拒绝 chat、
`/start@bot`、payload、旧 `/start` 在多条更新中的匹配、`/started` 不误判、
负 offset 只读 URL、HTTP/网络/JSON/凭据失败 fail-closed，以及 watchdog
「先查活跃 run、再窥视、命中才绕过暂停/取消、仍保留 workflow/预算门」的接线，
同时锁定 `/start` 唤醒走用户门槛（30 分钟）、普通 watchdog 派发走自动门槛
（90 分钟），同时保留 `user` / `auto` 来源与预算模式的对应关系。
测试登记在 `iterate.yml`，由 `test-registry.test.sh` 检查超时与注册。
