# 2026-12-26 CI 干净恢复的 `CI_RECOVERY` 环境变量作用域

R2755 将 `CI_RECOVERY` 定义在 `iterate.yml` 的 workflow 级 `env`，导致
`recovery=true` 的 run 把它注入所有 job/step，包括全部 self-test 步骤。
`restore.py` 的 `restore_targets()` 以及快照恢复夹具看到 `CI_RECOVERY=1`
后会走干净恢复分支（清空 `TARGETS_DIR`、跳过 targets 还原），于是
`Self-test restore freshness guard` 在干净恢复 run 中失败并阻断后续步骤。

修复：

- 从 workflow 级 `env` 删除 `CI_RECOVERY`，只在两个生产步骤的 `env` 中注入：
  `Restore workspace snapshots, environment and toolchain (parallel)` 与
  `Run OpenCode`（子脚本 `restore-workspace.sh`、`run-opencode.sh` 均继承）。
- `restore-guard.test.sh` 开头 `unset CI_RECOVERY`，避免外部恢复环境泄漏到
  离线快照测试；并静态断言 workflow 仅在上述两个步骤中注入该变量。
- `recovery-mode.test.sh` 同步断言该变量不再出现在 workflow 级 env 中。

验证：`CI_REPO=<部署树> bash .github/scripts/restore-guard.test.sh` 全部通过，
包括带 `CI_RECOVERY=1` 显式运行的自测；`recovery-mode.test.sh` 的
`CI_RECOVERY` 作用域断言通过；干净恢复 run 的生产 restore 仍收到
`CI_RECOVERY=1` 并跳过 targets。
