# AI Subtitles and Settings

Users configure AI subtitle tasks cleanly without exposing raw chunk telemetry or advanced model knobs on the task sheet: `AISubtitleSheet` focuses on service mode and task options, `AISettingsSheet` exposes three plain-language sections plus a dedicated advanced subpage, `OpenRouterCredentialsView` guides Key setup in 3 steps, and progress surfaces as a compact banner with an on-demand queue sheet.

## Sub-features

- `subtitle-sheet-modes`: toggle between `云端 AI（推荐）` and `本地离线（免费）`, toggle `同步生成中文双语`, and see unconfigured-Key inline prompt + dynamic bottom CTA (`去配置 OpenRouter Key` vs `开始生成字幕`).
- `settings-hierarchy`: open `模型与参数` (`AISettingsSheet`) from `AISubtitleSheet` or menu -> `AI 设置`, verify top-level 3 sections, and navigate to secondary `高级模型与参数`.
- `openrouter-wizard`: open `AI 服务商` (`ai-credentials`), inspect OpenRouter 3-step onboarding (`从剪贴板粘贴`, `免费验证并保存`) or configured status actions (`刷新额度（免费）`, `删除 API Key`), and custom OpenAI-compatible `/models` verification.
- `progress-banner-and-queue`: inspect `AISubtitleCompactBanner` and tap it (`查看字幕任务队列，…`) to open `AI 字幕队列` sheet (`全部暂停`, `全部继续`, `重试失败`, `清除已完成`).

## How to get to it (user POV)

- Inside a local work detail (`LocalWorkDetailView`), tap the top `AI 字幕` / `管理字幕` button, or tap `AI 生成字幕` inside `PlayerView`.
- Open `AI 设置` from the top-left `菜单` in `WorksListView` or from `PlayerTransport` options, or tap `模型与参数` in `AISubtitleSheet` toolbar.
- For scripted simulator verification, launch `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen ai-subtitle-sheet` (or `tts-settings`, `ai-credentials`).

## Driving it with mobilebuildmcp

Preconditions:

- Session launched with `verify-wisimi.sh launch --screen ai-subtitle-sheet --wait-text "本地离线"` and `verify-wisimi.sh doctor` passed.
- Simulator UDID resolved to `$SIM_ID`.

- **Inspect initial task sheet.** Run `mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"` and capture `verify-wisimi.sh evidence ai-subtitles-and-settings 01-sheet-initial`. Confirm `云端 AI（推荐）`, `本地离线（免费）`, `模型与参数`, and `同步生成中文双语` exist.
- **Switch between cloud and offline modes.** Run `verify-wisimi.sh tap --contains "云端 AI（推荐）" --role Button` and `sleep 1`. When no OpenRouter Key is stored in Keychain, `云端 AI 需要配置 OpenRouter API Key` with `去配置 Key` / `改用本地离线` and bottom CTA `去配置 OpenRouter Key` appear (`02-cloud-selected`). Run `verify-wisimi.sh tap --contains "本地离线（免费）" --role Button` and `sleep 1` to confirm warning collapses and `开始生成字幕` restores (`03-offline-selected`).
- **Navigate to advanced AI settings.** Run `verify-wisimi.sh tap --label "模型与参数" --role Button` and `sleep 1`. Verify `高级模型与参数` (`风格预设`, `预设模型`, `从音频模型目录选择`, `路由偏好`) renders cleanly, capture `04-advanced-settings`, then return with `verify-wisimi.sh tap --id BackButton --label "AI 字幕" --role Button` and capture `05-returned-to-sheet` (note: pass `--label "AI 字幕"` because underlying `LocalWorkDetailView` also has a `BackButton`).
- **Verify AI provider credentials view.** Launch `verify-wisimi.sh launch --screen ai-credentials --wait-text "OpenRouter"`, capture `06-openrouter-wizard`, and verify `从剪贴板粘贴` and `免费验证并保存` (or `账户状态` / `刷新额度（免费）` when a Key already exists).

## Gotchas

- Real OpenRouter balance lookup, transcription, and LLM translation require a valid OpenRouter API Key and outbound network; do not store real secrets in git or unredacted evidence artifacts.
- `ai-subtitle-sheet` seeds fixture work `99999999` (`01 晚安陪伴.mp4`) and also starts debug download/status fixtures visible behind the sheet; dismiss `取消` on the sheet if inspecting underlying `LocalWorkDetailView` banners.
- Apple offline speech recognition (`SFSpeechRecognizer` on-device) may lack downloaded offline speech models inside an iOS Simulator image, so treat actual offline ASR execution on simulator as `verified-unreachable` unless assets are provisioned.
