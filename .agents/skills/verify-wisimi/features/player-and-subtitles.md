# Player and Subtitles

The player lets users control audio/video playback, inspect and jump across tracks in the cross-work queue, switch subtitle sources (`原配` vs `AI`) and display modes, translate original foreign subtitles to Chinese, and return smoothly to the active subtitle line after manual scrolling.

## Sub-features

- `transport-controls`: skip backward/forward 15 seconds, cycle repeat mode (`单曲循环` capsule), toggle playback, and inspect sleep timer capsules.
- `seek-progress`: elapsed time and the slider thumb follow playback after a drag.
- `queue-sheet`: open the playback queue (`播放列表`), cycle repeat mode inside the sheet, clear upcoming tracks, and dismiss back to player.
- `subtitle-switch-and-scroll`: toggle subtitles (`player-subtitles`), cycle display modes (`player-subtitle-cycle`), switch `原配` / `AI` source pills, trigger `译为中文`, and verify `回到当前句` only appears after user scroll.
- `mini-player-resume`: launch with `mini-player` and tap the bottom `MiniPlayerBar` to open `PlayerView`.

## How to get to it (user POV)

- Open any local or online playable track from work detail, or tap the persistent `MiniPlayerBar` at the bottom of `WorksListView`.
- For scripted simulator verification, launch `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen player` (or `ai-subtitle`, `mini-player`, optionally `--env WISIMI_SLEEP_TIMER=1`).

## Driving it with mobilebuildmcp

Preconditions:

- Session launched with `verify-wisimi.sh launch --screen ai-subtitle` (or `--screen player --env WISIMI_SLEEP_TIMER=1`) and `verify-wisimi.sh doctor` passed.
- Simulator UDID resolved to `$SIM_ID`.

- **Capture baseline player UI.** Run `mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"` and `verify-wisimi.sh evidence player-and-subtitles 01-initial`. Targets include `快退 15 秒`, `快进 15 秒`, `播放列表` (`player-queue-button`), `切换字幕语言，…` (`player-subtitle-cycle`), and `返回画面`/`字幕` (`player-subtitles`).
- **Exercise ±15s transport and repeat option.** Run `verify-wisimi.sh tap --label "快进 15 秒" --role Button`, then `verify-wisimi.sh tap --label "播放选项" --role Button` and select single-track repeat. Refresh `snapshot-ui` and verify the `单曲循环` capsule appears; save `02-transport-repeat`.
- **Check progress after seeking.** While a track plays in the full player, drag `播放进度` several times. Verify that elapsed time and the slider thumb advance from the last target and stay in sync after background playback. Seek while paused and confirm both hold at the target until playback resumes.
- **Inspect queue sheet.** Run `verify-wisimi.sh tap --id player-queue-button --role Button`, verify `播放列表` appears via `mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"`, capture `03-queue-sheet`, then run `verify-wisimi.sh tap --label "完成" --role Button` to dismiss.
- **Verify subtitle source/scroll behavior.** Ensure `player-subtitles` is showing subtitles (`返回画面` visible as toolbar label), run `verify-wisimi.sh swipe --direction up --distance 0.5`, sleep 1, and verify `回到当前句` appears in `snapshot-ui` and returns to current cue when tapped (`verify-wisimi.sh tap --contains "回到当前句" --role Button`); save `04-subtitle-scroll`.
- **Verify mini-player entry.** Re-launch cleanly with `verify-wisimi.sh launch --screen mini-player`, capture `05-mini-player`, tap the mini-player bar via `verify-wisimi.sh tap --contains "正在播放"` (or title from `snapshot-ui`), wait for `播放器` heading via `snapshot-ui`, and capture `06-mini-player-opened`.

## Gotchas

- Toolbar subtitle toggle shares `accessibilityIdentifier("player-subtitles")`, while its accessible label flips between `字幕` (when hidden/video) and `返回画面` (when subtitles are shown). Match by `identifier` first.
- Simulator audio playback checks UI state and timeline updates; physical Bluetooth/CarPlay remote commands and background lock-screen audio interruption require a real iOS device.
- Watch subtitle cue changes before and after manually scrolling. Automatic scrolling alone must never show `回到当前句`.
