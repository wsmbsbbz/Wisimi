# Local Library and Downloads

Users manage downloaded and imported works offline under the `本地` tab, browse multi-folder track hierarchies via breadcrumbs, monitor transfer and AI subtitle activity inline per track, and trigger batch AI subtitle jobs or directory-level translation.

## Sub-features

- `local-library-list`: switch to `本地` tab and browse saved local works plus top-level download/AI progress banners.
- `work-detail-tree-and-actions`: open a local work (`download-local-detail`), inspect `/` breadcrumb navigation and track status pills (`downloading` / `paused` / `failed`), and trigger `暂停全部` / `继续全部` / `重试失败项`.
- `batch-selection-and-subtitle-entry`: enter `选择` mode, toggle audio tracks or folders, and launch `AI 字幕` for selected tracks.
- `downloads-stress-states`: inspect empty local library (`downloads-empty`) and large 80-file scroll layout (`downloads-many`).

## How to get to it (user POV)

- Open Wisimi, tap `本地` in the `作品来源` segmented control at the top of `WorksListView`, then tap any local work card to open `LocalWorkDetailView`.
- For scripted simulator verification, launch `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen download-local-detail` (or `local-library`, `downloads`, `downloads-empty`, `downloads-many`).

## Driving it with mobilebuildmcp

Preconditions:

- Session launched with `verify-wisimi.sh launch --screen download-local-detail --wait-text "01 晚安陪伴.mp4"` and `verify-wisimi.sh doctor` passed on an isolated simulator.
- Simulator UDID resolved to `$SIM_ID`.

- **Inspect seeded local work detail.** Run `mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"` and capture `verify-wisimi.sh evidence local-library-and-downloads 01-local-detail`. Verify `01 晚安陪伴.mp4`, `01 晚安陪伴.vtt`, `02 雨声与轻声耳语 · 下载中.mp3`, `暂停全部`, `继续全部`, `重试失败项`, `AI 字幕`, and `选择` appear.
- **Enter and verify folder navigation.** Run `verify-wisimi.sh tap --contains "附加文件" --role Button` and `sleep 1`, verify breadcrumb updates and `cover.png` appears in `snapshot-ui`, capture `02-subfolder`, then run `verify-wisimi.sh tap --label "/" --role Button` to return to root.
- **Toggle selection mode.** Run `verify-wisimi.sh tap --label "选择" --role Button`, `sleep 1`, then `verify-wisimi.sh tap --contains "01 晚安陪伴.mp4" --role Button`, capture `03-selection-active`, then tap `AI 字幕` (`verify-wisimi.sh tap --label "AI 字幕" --role Button`) to confirm the sheet opens for selected tracks.
- **Verify sandbox persistence.** Run `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh container` and verify fixture media/subtitle files exist inside the returned sandbox `Library/Application Support` or `Documents` directory.
- **Verify empty & large-list fixtures.** Launch `verify-wisimi.sh launch --screen downloads-many`, run `verify-wisimi.sh swipe --direction up --distance 0.6`, and capture `04-downloads-many` (optionally `--env WISIMI_DEBUG_LARGE_TEXT=1` to confirm row wrapping does not truncate).

## Gotchas

- Launching `--screen downloads-empty` deletes all saved local works inside the target simulator container (`DownloadStore.prepareDebugDownloads`). Never run it against a simulator holding manual test imports you want to keep.
- Do not compare `LocalWorkDetailView` top banner visibility solely by counting banners: when only 1 active AI subtitle track is visible in the current directory, the top `AISubtitleCompactBanner` intentionally hides to avoid duplicating inline track progress.
- Subtitle rows in `TrackNodeRow` map both downloads and AI subtitle jobs through `TrackRowActivityStatus`; inspect `TrackNodeRow` accessibility labels directly in `.ui.txt` to confirm `"AI 字幕生成进度"` vs `"文件下载进度"`.
