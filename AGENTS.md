## 兼容性/兜底

功能/代码优化不应该考虑过往的兼容性，不能因为保证无效的过往兼容而多写兼容性代码

## 代码质量

在需求开发过程中，如果看出代码质量需要提高，可以relentlessly建议进行重构，在越早期发现的问题越容易解决、收益也越高。

## 布局

以 `iPhone 16 Pro`（`6.3"` 基准尺寸、常规系统字号）为主要验收标准。避免硬编码固定像素值，在有真实多机型用户诉求前，无需为全机型或极端大字体矩阵做额外维护。

## 开发与验证流程

- 所有改动优先通过 Pull Request 合入 `main`，经 CI 门禁绿灯后再合并与打 `v*` tag 发布。
- 合入标准与风险分级见 [REVIEW.md](REVIEW.md)；PR 前应基于独立上下文对照 `REVIEW.md` 完成最多 3 轮收敛预审。
- 提交/推送前确保 `swiftlint lint --quiet`、`swiftformat Wisimi WisimiTests Packages/WisimiCore/Sources Packages/WisimiCore/Tests --lint` 与 `swift test --package-path Packages/WisimiCore` 通过（运行 `scripts/install-hooks.sh` 安装本地 `pre-commit` 与 `pre-push` hook；PR 前可运行 `make ci` 做完整本地预检）。
- 覆盖率校验统一维护在 `scripts/check-coverage.py`（禁止在 workflow 中复制内联脚本）。

## OpenSpec

所有 OpenSpec change 的 proposal、design、specs 和 tasks 均应使用中文描述。OpenSpec 语法要求的固定关键字、模型 ID、API 路径、代码标识符及其他不应翻译的技术名称保留原文。
- If using MobileBuildMCP, use the installed MobileBuildMCP skill before calling MobileBuildMCP tools.
