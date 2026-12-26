# CI 真源在 sessions，watchdog 校验并同步到 oci（R3941 / R3942）

2026-12-16

## 布局

- sessions `opencode/ci/` 是 CI 循环（`rt3344/oci`）的唯一真源：
  `workflows/iterate.yml`、`scripts/**`、`docs/**`、`opencode.json`、`sync.sh`。
- oci 只保留人工维护的 bootstrap `.github/workflows/watchdog.yml`；其余受管
  文件（含薄壳 `iterate.yml`）由 watchdog 的 `sync` job 调用 `sync.sh` 生成。
- sessions `.github/workflows/` 仍不得放 `iterate.yml`（R3799 化石禁令）。

## 同步契约

`sync.sh` 先校验必填清单、YAML（ruby/python yaml）、JSON（`json.tool`）、
全部 `scripts/**/*.sh` 的 `bash -n`，以及 `iterate.yml` 的 `preflight` 与
`iterate` 两个 job 都含 sessions 签出与运行时使用标记；然后只镜像：

```
.github/workflows/iterate.yml
.github/scripts/**
docs/**
opencode.json
```

R4067 起必填清单包含 `scripts/round_outcome.py` 与
`scripts/loop_controller.py`；缺少任一文件 `sync.sh --validate`/同步校验会
直接失败并保留 oci last-good（watchdog 若仍找不到 `loop_controller.py` 会
告警并拒绝派发，fail-closed）。

绝不触碰 `.github/workflows/watchdog.yml` 或任何未受管路径。无差异不提交；
有差异提交 `sync: CI source from sessions@<sha>` 并推 oci `main`；推送被拒时
fetch + rebase 重试一次；任何校验/提交/推送/变基失败都会回滚目标到 HEAD，
oci 保留 last-good 且脚本非 0 退出。`DRY_RUN=1` 只展示 diff；
`sync.sh --validate` 只做校验。

## watchdog 接线

`watchdog.yml` 新增 `sync` job：用 `CROSS_PAT` 签出 oci `main` 与 sessions
`main`，运行 `opencode/ci/sync.sh`；`watchdog` job 声明 `needs: sync` 与
`if: always()`，所以同步失败不会阻塞检查/补派。

推送凭据必须是带 `workflows` scope 的 `CROSS_PAT`（R3942）：`GITHUB_TOKEN`
即使 workflow 有 `contents: write`，也会因缺少 `workflows` 权限拒绝创建或
更新 `.github/workflows/iterate.yml`。推 main 不会触发 iterate/watchdog
（仅 dispatch/schedule）或 branch-tests（`branches-ignore: main`），没有
推送循环。

## 运行时

薄壳 `iterate.yml` 的 `preflight` 与 `iterate` job 都先签出 sessions，调用
`sync.sh --validate`，校验通过后用 sessions 的 `.github/scripts`、`docs`、
`opencode.json` 覆盖本次运行时副本；不可用或校验失败时告警并回退到 oci 内
由 watchdog 同步的 last-good 副本。

## 门禁

- `opencode/config/scripts/tests/ci-source-sync.test.sh`：动态覆盖校验拒绝
  （非法 YAML/JSON/bash 语法/缺必填/缺双 job 标记/脏目标）、受管镜像与旧文件
  删除、可执行位、watchdog/未受管文件不动、无差异、DRY_RUN、真实 bare origin
  推送、远端前进后 fetch+rebase 重试、变基冲突回滚 last-good。
- 已登记在 `run.sh`；`dev-contract.test.sh` R3941 锁布局/校验词法/双 job
  接线/文档。`development.md` 记录 R3941/R3942 过程与验证。
