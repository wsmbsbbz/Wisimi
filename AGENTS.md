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
