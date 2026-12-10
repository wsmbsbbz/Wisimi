# Narration TTS

Users toggle optional AI voice narration while listening to subtitled tracks and configure narration voice, model, expression preset, and inline audio effects cleanly in AI Settings (with details hidden when disabled).

## Sub-features

- `narration-settings-folding`: open `AI 设置`, toggle `开启 AI 语音旁白` off/on, and verify `AI 语音旁白模型` / `旁白音色` / `表达预设` / `句内声音效果` expand cleanly only when enabled.
- `player-narration-preview`: launch `narration` preview, inspect `player-narration-toggle` and `narration-status`, and toggle narration state.
- `missing-subtitle-guard`: tap `player-narration-toggle` on a track with empty subtitles and verify the `当前音轨暂无字幕` alert offers `生成 AI 字幕并开启旁白` (local track) or `前往作品详情` (online track).

## How to get to it (user POV)

- Configure voice options from `菜单` -> `AI 设置` -> `AI 语音旁白` section, or from the player options menu.
- Enable/disable narration during playback via the narration button (`AI 语音旁白`) in `PlayerTransport` controls.
- For scripted simulator verification, launch `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen tts-settings` or `--screen narration`.

## Driving it with mobilebuildmcp

Preconditions:

- Session launched with `verify-wisimi.sh launch --screen tts-settings --wait-text "AI 设置"` and `verify-wisimi.sh doctor` passed.
- Simulator UDID resolved to `$SIM_ID`.

- **Inspect AI narration settings section.** Run `mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"`, run `verify-wisimi.sh swipe --direction up --distance 0.5` if `开启 AI 语音旁白` is below the fold, and capture `verify-wisimi.sh evidence narration-tts 01-tts-settings`.
- **Toggle narration off and on.** Run `verify-wisimi.sh tap --label "开启 AI 语音旁白" --role Switch` and `sleep 1`, verify detail pickers (`旁白模型`, `音色`, `表达`, `句内效果`) collapse when off, capture `02-narration-collapsed`, then run the same `tap` again to restore expanded pickers (`03-narration-expanded`).
- **Verify persisted preference.** Run `verify-wisimi.sh container` and inspect `Library/Preferences/` plist (via `plutil -p`) to confirm the narration toggle persists outside the view.
- **Inspect player narration state.** Re-launch cleanly with `verify-wisimi.sh launch --screen narration`, capture `04-player-narration`, verify `player-narration-toggle` and `narration-status` exist in `snapshot-ui`, run `verify-wisimi.sh tap --id player-narration-toggle --role Button`, and capture `05-narration-toggled`.

## Gotchas

- Paid OpenRouter TTS audio synthesis requires a valid OpenRouter API Key and live network; in unauthenticated simulator runs, verify UI toggle states, settings folding, status strip (`narration-status`), and missing-subtitle alerts rather than expecting synthesized remote audio.
- Turning `开启 AI 语音旁白` off collapses the voice/expression pickers completely; do not wait for `旁白音色` unless the switch value is `1`.
