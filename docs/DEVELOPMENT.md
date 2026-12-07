# 开发与验证指南

本文档面向参与构建、调试和验证 Wisimi 的开发者与 AI 协作代理。关于应用功能，请参阅 [README.md](../README.md)；PR 合入分级与预审标准见 [REVIEW.md](../REVIEW.md)；单机型界面夹具索引见 [FEATURE_MAP.md](FEATURE_MAP.md)。

## 开发环境要求

- macOS 27
- Xcode 27 + iOS 27 SDK（部署目标 `iOS 27.0+`）
- Homebrew 工具：`swiftlint`、`swiftformat`、`gh`

首次配置建议运行 `./scripts/install-hooks.sh` 安装本地 `pre-commit` 钩子。

## 常用工作流入口（`Makefile`）

所有日常验证、截图、真机冒烟与发版前检查均统一收口在根目录 `Makefile`：

| 命令 | 用途 | 耗时参考 |
| --- | --- | --- |
| `make test` | 运行 `Packages/WisimiCore` SwiftPM 单测并校验覆盖率门禁（`>= 80%`） | ~2.5s |
| `make lint` | 执行 `swiftlint lint --quiet`、`swiftformat ... --lint`、脚本单测与增量防退化门禁 | < 1s |
| `make snap SCREEN=player` | 在 6.3" Pro 基准模拟器构建、拉起 `WISIMI_DEBUG_SCREEN=$(SCREEN)` 并导出 `.build/snap/<fixture>.png` | ~15s |
| `make smoke-device` | 动态发现已连接 iPhone UDID，运行 `WisimiDeviceSmoke.xctestplan`（`@Test(.tags(.deviceSmoke))`） | 视真机构建而定 |
| `make pull-crash` | 从真机拉取最新 `Wisimi-*.ips`（或传 `IPS=<path>`）并解析崩溃摘要 | < 2s |
| `make release VERSION=x.y.z` | 校验工作区干净、`main` 与 `origin/main` 同步、HEAD 已过绿色 `iOS CI`、版本号与 `CHANGELOG.md` 一致后打 `v*` tag 并推送（支持 `DRY_RUN=1`） | < 3s |

## 架构分层与测试计划

- **`Packages/WisimiCore`（Swift 6 动态库）**：承载不依赖 `UIKit`/`SwiftUI` 的纯算法与领域状态（字幕解析、Silero VAD `Accelerate` 引擎与权重、声学切片、杂交对齐、队列与时间轴状态机）。脱离 Xcode 模拟器即跑即测，覆盖率由 `scripts/check-coverage.py --spm-codecov` 强校验。
- **`Wisimi.xctestplan`（默认测试计划）**：执行全量 `WisimiTests` 并开启覆盖率采集，由 GitHub Actions `iOS CI` / `iOS Release` 执行。
- **`WisimiDeviceSmoke.xctestplan`（真机硬件冒烟计划）**：通过 Swift Testing `Tag.deviceSmoke` 原生筛选硬件敏感用例（实机 Silero VAD 流式推理、AVFoundation 声学切片、播放器集成与 Keychain 映射），不在脚本中硬编码测试名单。

## 调试入口与单机型 UI 验收

依据 `AGENTS.md`，UI 验收以 `iPhone 16 Pro`（6.3" Pro 基准尺寸、常规系统字号；iOS 27 本机无 `iPhone 16 Pro` 模拟器时 `make snap` 自动选用同 6.3" 尺寸的 `iPhone 17 Pro`）为准，不维护多机型矩阵。可用夹具清单与预览命令请查阅 [docs/FEATURE_MAP.md](FEATURE_MAP.md)。

如需验证环境变量叠加，可使用 `SIMCTL_CHILD_` 前缀透传（例如 `SIMCTL_CHILD_WISIMI_SLEEP_TIMER=1 make snap SCREEN=player` 或 `SIMCTL_CHILD_WISIMI_DEBUG_LARGE_TEXT=1`）。

## CI 与安全发版流程

1. 所有改动通过 Pull Request 合入 `main`，合并前对照 [REVIEW.md](../REVIEW.md) 完成本地独立上下文预审并确保 GitHub Actions `iOS CI` 绿灯。
2. 合并后在同步后的 `main` 执行 `make release VERSION=x.y.z DRY_RUN=1` 预检，确认通过后执行 `make release VERSION=x.y.z` 推送 `v*` tag，触发 [.github/workflows/ios-release.yml](../.github/workflows/ios-release.yml) 生成未签名 `.ipa` 并发布 GitHub Release。
