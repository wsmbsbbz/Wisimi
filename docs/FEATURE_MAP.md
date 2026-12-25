# Feature Map & 单机型 UI 验收索引

> 唯一验收基准：`iPhone 16 Pro`（6.3" Pro 基准尺寸、常规系统字号；若本机仅安装 `iOS 27` 模拟器，则 `make snap` 自动选用同 6.3" 尺寸的 `iPhone 17 Pro`，也可通过 `SIM_DEVICE=...` 显式指定）。依据 `AGENTS.md`，不维护多机型矩阵或像素回归截图对比。

快速导出单张 PNG 证据命令：

```sh
make snap SCREEN=<fixture>
# 输出路径：.build/snap/<fixture>.png

make snap-suite
# 一次编译后连续导出 player、mini-player、narration、ai-subtitle 四张核心截图
```

> 可选叠加环境变量需使用 `SIMCTL_CHILD_` 前缀传入，例如：`SIMCTL_CHILD_WISIMI_SLEEP_TIMER=1 make snap SCREEN=player`。对 `local-detail` 夹具需额外提供 `SIMCTL_CHILD_WISIMI_DEBUG_LOCAL_ID=<UUID>`。

| 业务界面 / 功能面 | 主要视图文件 | `WISIMI_DEBUG_SCREEN` 夹具 | 验收命令 | 备注 |
| --- | --- | --- | --- | --- |
| 播放器主界面（封面与播控） | `Wisimi/Features/Works/Views/PlayerView.swift`、`PlayerTransportControlsView.swift`、`PlayerSubtitleAndCoverViews.swift` | `player` | `make snap SCREEN=player` | 可叠加 `SIMCTL_CHILD_WISIMI_SLEEP_TIMER=1` |
| 迷你播放器浮条 | `Wisimi/Features/Works/Views/WorksListView.swift`（`MiniPlayerBar`） | `mini-player` | `make snap SCREEN=mini-player` | — |
| 视频播放器与字幕浮层 | `Wisimi/Features/Works/Views/PlayerVideoViews.swift` | `video` | `make snap SCREEN=video` | 本地生成的 MP4 夹具 |
| 字幕滚动列表与旁白状态条 | `Wisimi/Features/Works/Views/PlayerSubtitleAndCoverViews.swift`、`PlayerTransportControlsView.swift` | `narration` | `make snap SCREEN=narration` | 可叠加 `SIMCTL_CHILD_WISIMI_DEBUG_NARRATION_STATE=enabled` |
| AI 生成双语字幕预览 | `Wisimi/Features/Works/Views/PlayerSubtitleAndCoverViews.swift` | `ai-subtitle`、`ai-subtitle-live` | `make snap SCREEN=ai-subtitle` | 原配 vs AI 生成双语切换；`ai-subtitle-live` 预览增量字幕实时刷新 |
| AI 字幕任务队列表单 | `Wisimi/Features/Works/Views/AISubtitleSheet.swift`、`LocalWorksView.swift` | `ai-subtitle-sheet` | `make snap SCREEN=ai-subtitle-sheet` | 打开本地下载作品的 AI 字幕面板 |
| 本地作品库与下载队列 | `Wisimi/Features/Works/Views/LocalWorksView.swift` | `local-library`、`downloads`、`downloads-many`、`downloads-empty` | `make snap SCREEN=downloads` | `downloads-many` 填充 80 条记录 |
| 本地作品详情 | `Wisimi/Features/Works/Views/LocalWorksView.swift`（`LocalWorkDetailView`）、`TrackBrowserView.swift` | `download-local-detail`、`local-detail`、`work-resume` | `make snap SCREEN=download-local-detail` | `local-detail` 需传 `SIMCTL_CHILD_WISIMI_DEBUG_LOCAL_ID`；`work-resume` 预置续播进度条 |
| AI 旁白 / 服务商设置 | `Wisimi/Features/Works/Views/AISettingsView.swift`、`AIProviderCredentialsView.swift`、`AIModelPickerView.swift` | `tts-settings`、`ai-credentials` | `make snap SCREEN=tts-settings` | — |
| 相似作品与操作区 | `Wisimi/Features/Works/Views/WorkDetailView.swift` | `similar`、`similar-empty`、`similar-error`、`similar-page-error`、`similar-pagination`、`work-actions` | `make snap SCREEN=similar` | 可叠加 `SIMCTL_CHILD_WISIMI_DEBUG_SIMILAR_EXPANDED=1` |
| 作品列表错误恢复态 | `Wisimi/Features/Works/Views/WorksListView.swift` | `list-error` | `make snap SCREEN=list-error` | 保留首页数据时翻页失败状态 |
