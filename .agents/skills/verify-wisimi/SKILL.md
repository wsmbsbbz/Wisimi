---
name: verify-wisimi
description: "Drive and verify the Wisimi iOS SwiftUI app on iOS Simulator like a real user using mobilebuildmcp ui-automation, debug launch fixtures, semantic snapshots, and screenshots. Reach for this skill when proving UI behavior, interactive flows, or visual/state regressions for Wisimi."
---

# Verify Wisimi

Scripted end-to-end verification skill for the **Wisimi** iOS app (`Wisimi.xcodeproj`, scheme `Wisimi`). Every command targets a real booted iOS Simulator driven through `mobilebuildmcp` semantic accessibility (`rs/1` `snapshot-ui` / `tap` / `wait-for-ui`), backed by [verify-wisimi.sh](./scripts/verify-wisimi.sh).

## Surface & Isolation

- **Primary surface:** Wisimi iOS SwiftUI app (`Wisimi.xcodeproj`, scheme `Wisimi`), verified on `iPhone 16 Pro` or `iPhone 17 Pro` (`6.3"` baseline, normal Dynamic Type).
- **Secondary surfaces:** Pure Swift core module tests (`make test`, `Packages/WisimiCore`) and app unit/integration tests (`make test-app` locally / `ios-ci.yml` on GitHub Actions).
- **Isolation rules:**
  - Only **one** Wisimi verification session may drive a given simulator UDID at a time. `.build/verify/.active-session.json` tracks the active run; `verify-wisimi.sh launch` refuses to overwrite a running session on a different `runId` or `simulatorId`.
  - Pass `SIM_UDID=<other-udid>` if you run a second session on another simulator.
  - Debug download/library fixtures (`WISIMI_DEBUG_SCREEN=downloads*`, `download-local-detail`, `ai-subtitle-sheet`) seed/replace work IDs `99999996..99999999` inside the target simulator's sandbox container; `downloads-empty` removes all local works in that container. Run destructive fixtures only on an isolated simulator.

## Launch

Start (or cleanly restart) Wisimi on the resolved simulator, extract the Simulator `CFBundleIdentifier` dynamically from `Wisimi.app/Info.plist`, apply optional `WISIMI_DEBUG_SCREEN` / `WISIMI_DEBUG_*` launch env vars, and block until UI settles:

```bash
# Clean user-flow launch (online works browser)
.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch

# Launch directly into a DEBUG fixture screen and wait until expected UI text appears
.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen ai-subtitle-sheet --wait-text "本地离线"
.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen player --env WISIMI_SLEEP_TIMER=1
```

Useful options: `--wait-text <str>` (wait until `snapshot-ui` includes substring), `--fresh-build` (wipe and rebuild `.build/DerivedDataSim`), `--run-id <id>`, `SIM_DEVICE="iPhone 16 Pro"`, `SIM_UDID=<UDID>`.

What `launch` does:
1. Boots the resolved simulator and ensures `Device Hub` (`mobilebuildmcp simulator open`) is open so background touch routing has a valid viewport.
2. Builds Debug `Wisimi.app` if missing or `--fresh-build` is requested, and extracts the dynamic Simulator `CFBundleIdentifier`.
3. Installs and terminates any prior instance, launches with `WISIMI_DEBUG_SCREEN` / `--env`, and polls `mobilebuildmcp ui-automation snapshot-ui` cleanly (immune to `wait-for-ui --predicate settled` timeouts on animated `ProgressView` or timer screens).

Supported `WISIMI_DEBUG_SCREEN` entries (`Wisimi/Features/Works/Debug/DebugLaunchConfig.swift`):

- Player & subtitles: `player`, `mini-player`, `video`, `narration`, `ai-subtitle`, `ai-subtitle-live` (plus `WISIMI_SLEEP_TIMER=1`)
- AI settings & subtitle UI: `ai-subtitle-sheet`, `tts-settings`, `ai-credentials`
- Local library & downloads: `local-library`, `local-detail` (with `WISIMI_DEBUG_LOCAL_ID=<uuid>`), `downloads`, `downloads-empty`, `downloads-many`, `download-local-detail`, `work-resume` (plus `WISIMI_DEBUG_DOWNLOAD_MINIPLAYER=1`)
- Online works & actions: `similar`, `similar-empty`, `similar-error`, `similar-pagination`, `similar-page-error` (plus `WISIMI_DEBUG_SIMILAR_MINIPLAYER=1`), `work-actions`, `list-error`
- Accessibility stress flag: `--env WISIMI_DEBUG_LARGE_TEXT=1`

Ready criteria: `verify-wisimi.sh launch` exits `0`, `Device Hub` displays the target simulator, and `snapshot-ui` shows the expected screen controls. Always run `cleanup` when finished.

## Doctor

Before driving controls — or immediately if anything behaves unexpectedly — run the read-only health check:

```bash
.agents/skills/verify-wisimi/scripts/verify-wisimi.sh doctor
```

It verifies:
1. `mobilebuildmcp` and `cua-driver` CLI presence and versions.
2. Active Xcode developer path and `xcodebuild -version`.
3. Active session file `.build/verify/.active-session.json` validity.
4. Target simulator state is `Booted`.
5. Built `.app` exists and its dynamic `CFBundleIdentifier` matches the session (never hardcode `com.wsmbsbbz.wisimi` on Simulator builds — Debug Simulator builds resolve to `devplaceholder.<id>.Wisimi`).
6. Build freshness against `git HEAD` and `.built-head` marker vs modified `.swift` files (warns on stale build).
7. App sandbox `Data` container and live running process on the target simulator.
8. Live UI automation reachability (`mobilebuildmcp ui-automation snapshot-ui` succeeds) and a live `Device Hub` / `Simulator` window exists for the session simulator.

Known local environment diagnostics:
- **Cold `snapshot-ui` / `wait-for-ui` timeout:** The very first call after `mobilebuildmcp` daemon starts may return `Timed out creating the simulator remote automation session`. `verify-wisimi.sh` retries once automatically; if driving `mobilebuildmcp` directly, re-run once.
- **Local `WisimiTests` (`xcodebuild test` / `mobilebuildmcp simulator test`):** Probed live with `mobilebuildmcp simulator test ... -only-testing:WisimiTests/ModelsAndDecodingTests` on `Xcode 27.0 (27A5209h)` / `iOS 27.0` (`49EF7D93-BBA3-43CA-AD05-D78175EC2F4A`) — hung >90s at `Running tests...` (matching local `make test-app` `DTServiceHubClient` runner stall). Run `make lint && make test` + `xcodebuild build-for-testing -project Wisimi.xcodeproj -scheme Wisimi -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/DerivedDataTest CODE_SIGNING_ALLOWED=NO` locally, and verify full `WisimiTests` execution and coverage gates on GitHub Actions `ios-ci.yml`.

## Drive

Inspect the live accessibility tree with `snapshot-ui` before and after actions, and drive touches through `verify-wisimi.sh tap` / `verify-wisimi.sh swipe`:

```bash
V=".agents/skills/verify-wisimi/scripts/verify-wisimi.sh"
SIM_ID="$("$V" resolve-sim | cut -d'|' -f1)"

mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"
"$V" tap --contains "云端 AI（推荐）" --role Button
"$V" tap --id BackButton --label "AI 字幕" --role Button
"$V" swipe --direction up --distance 0.5
mobilebuildmcp ui-automation wait-for-ui --simulator-id "$SIM_ID" --predicate exists --role heading --label "高级模型与参数"
```

Why `verify-wisimi.sh tap` / `swipe` instead of raw `mobilebuildmcp ui-automation tap`:
- On **Xcode 27.0 beta (`iOS 27.0` / `Device Hub`)**, `mobilebuildmcp ui-automation tap` (backed by bundled `AXe 1.8.0`) reads the iOS accessibility tree accurately via `snapshot-ui`, **but silently drops touch injection** (`✅ Tap on elementRef simulated successfully` with zero UI mutation).
- `verify-wisimi.sh tap` and `swipe` resolve iOS element frames semantically from `axe describe-ui`, map them onto the exact `Device Hub` screen viewport via `cua-driver` (`get_window_state`), and inject events in non-focus-stealing `background` delivery mode (`--delivery-mode foreground` available if needed).
- When using `mobilebuildmcp ui-automation wait-for-ui`, always pair `--role` with `--label` / `--text` (`textContains` without `--role` frequently triggers `TARGET_AMBIGUOUS`), and avoid `--predicate settled` on screens with active `ProgressView` / timers (`ai-subtitle-sheet`, `downloads*`, `player`).
- For text input inside focused simulator fields, use `cua-driver` window focus + `type_text` or `xcrun simctl pbcopy` + paste, since `AXe` touch/key events may be dropped on iOS 27.0.

High-value stable handles:

| Area | Handle (`id` or exact `label`) |
| :--- | :--- |
| Navigation & chrome | `BackButton`, `作品来源` (`在线` / `本地`), `菜单`, `AI 设置`, `导入作品` |
| Player controls | `player-subtitles`, `player-subtitle-cycle`, `player-narration-toggle`, `player-queue-button`, `narration-status`, `video-close-fullscreen`, `快退 15 秒`, `快进 15 秒`, `上一曲`, `下一曲`, `播放选项`, `回到当前句`, `译为中文` |
| AI Subtitle Sheet | `云端 AI（推荐）`, `本地离线（免费）`, `同步生成中文双语`, `模型与参数`, `去配置 Key`, `改用本地离线`, `开始生成字幕`, `去配置 OpenRouter Key` |
| AI Settings & Key | `OpenRouter 凭据`, `默认方案`, `默认原声语言`, `默认生成中文双语`, `译文风格`, `开启 AI 语音旁白`, `从剪贴板粘贴`, `免费验证并保存`, `刷新额度（免费）`, `删除 API Key` |
| AI Progress Queue | `查看字幕任务队列，…`, `全部暂停`, `全部继续`, `重试失败`, `清除已完成` |
| Track Browser & Filter | `选择`, `AI 字幕`, `暂停全部`, `继续全部`, `重试失败项`, `筛选`, `清空搜索` |

## Evidence

Capture matched semantic UI hierarchy, lossless screenshot, and metadata for each step:

```bash
.agents/skills/verify-wisimi/scripts/verify-wisimi.sh evidence <feature-id> <step-name>
```

Artifacts are written to `.build/verify/<run-id>/<feature-id>/<step-name>.{ui.txt,png,meta.json}` (`.build/` is gitignored and survives `cleanup`).

Proof standards:
- Capture baseline + interaction + resulting state (`ui.txt` and `png`), not just an isolated end screen.
- For state persistence or file generation claims, inspect the sandbox directory printed by `verify-wisimi.sh container` (`Documents/`, `Library/Application Support/`, `Library/Preferences/`).
- Treat offline/mock fixtures (`DebugDownloadFixture`, `DebugSimilarWorksFixture`, `DebugPresentationFixture`) as boundary proofs for UI state/layout; never claim real remote `asmr.one` auth, OpenRouter billing/ASR, or physical hardware lock-screen behavior without testing against live dependencies.

## Cleanup

Stop only the Wisimi bundle launched for this verification session and clear `.active-session.json` while leaving `.build/verify/<run-id>/` proof artifacts intact:

```bash
.agents/skills/verify-wisimi/scripts/verify-wisimi.sh cleanup
```

Never terminate `Simulator.app` or kill processes by name. Verify after cleanup that `.build/verify/<run-id>/` files remain on disk.

## Helpers

All commands live in [scripts/verify-wisimi.sh](./scripts/verify-wisimi.sh):
- `resolve-sim` — Resolve target UDID and name (`SIM_UDID` / `SIM_DEVICE` / 6.3" Pro default)
- `build [--fresh]` — Build Debug `Wisimi.app` into `.build/DerivedDataSim`
- `launch [--screen <name>] [--wait-text <str>] [--env K=V ...] [--fresh-build] [--run-id <id>]` — Boot, open `Device Hub`, install, launch with dynamic bundle ID, wait until UI ready
- `doctor` — Read-only verification health check (CLI tools, session, build freshness, process, `snapshot-ui`, `Device Hub` window)
- `tap [--label <exact> | --contains <subtext> | --id <axId>] [--role <role>] [--delivery-mode background|foreground]` — Resolve iOS semantic element via `axe describe-ui` and click mapped `Device Hub` viewport point via `cua-driver`
- `swipe --direction <up|down|left|right> [--distance <0.1..0.8>] [--delivery-mode background|foreground]` — Drag inside the `Device Hub` iPhone viewport via `cua-driver`
- `evidence <feature-id> <step-name>` — Save `.ui.txt`, `.png`, `.meta.json`
- `container` — Print active sandbox Data directory path
- `cleanup` — Terminate recorded app bundle and remove active session lock (preserves evidence)

## Feature Map

Read [features/README.md](./features/README.md) and match your task to the target feature recipe:
- [player-and-subtitles.md](./features/player-and-subtitles.md) — Playback transport, repeat mode, queue, subtitle switching & scroll behavior
- [ai-subtitles-and-settings.md](./features/ai-subtitles-and-settings.md) — AI subtitle task sheet, settings hierarchy, OpenRouter wizard & progress queue
- [local-library-and-downloads.md](./features/local-library-and-downloads.md) — Local work tree, downloads, selection & batch AI subtitle entry
- [works-browsing-and-detail.md](./features/works-browsing-and-detail.md) — Online works search/filter, similar works, review & playlist actions
- [narration-tts.md](./features/narration-tts.md) — AI voice narration toggle, settings & player narration preview

Keep this skill and feature map honest over time with `/maintain-verification-skill`.
