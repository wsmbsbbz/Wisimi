## 兼容性/兜底

功能/代码优化不考虑无效的过往兼容性，禁止为此保留兜底代码。

## 代码质量

需求开发中发现代码质量需要提高时，应 relentlessly 建议尽早重构。

## 布局

以 `iPhone 16 Pro`（`6.3"` 基准尺寸、常规系统字号）为唯一验收标准。避免硬编码固定像素值；有真实多机型诉求前，不维护全机型或极端大字体矩阵。

## 开发与验证流程

- 改动通过 PR 合入 `main`，CI 全绿后再合并并打 `v*` tag 发布。
- PR 前基于独立上下文对照 [REVIEW.md](REVIEW.md) 完成最多 3 轮收敛预审。
- If using MobileBuildMCP, use the installed MobileBuildMCP skill before calling MobileBuildMCP tools.

## 规则与机械门禁表

| 规则 | 强制执行点 |
| --- | --- |
| `WisimiCore` 核心模块覆盖率 ≥80% | `make test`（`pre-push.sh`）→ `scripts/check-coverage.py --spm-only --spm-codecov` |
| `Wisimi.app` `REQUIRED_APP_MODULES` 覆盖率 ≥80%（避开 Xcode 27 beta `DTServiceHubClient` 挂起） | `make test-app-local`（`pre-push.sh` 检测到 App/测试/工程/Core/覆盖率脚本变更时自动触发）→ `scripts/run-app-tests.py` + `scripts/check-coverage.py --app-codecov`；CI 由 `ios-ci.yml` 执行 `xcresult` 复核 |
| 静态检查、格式、脚本单测与增量防退化 | `make lint`（`pre-push.sh` 与 `ios-ci.yml`） |
| 核心状态机变更附带行为测试 | `scripts/check-diff-guardrails.py`（`core-state-machine-tests`） |
| Workflow 禁止内联 `xccov` / `codecov` 逻辑 | `scripts/test_check_coverage.py` |
