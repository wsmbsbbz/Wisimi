# Works Browsing and Detail

Users discover works in the online catalog using keyword search, multi-filter sheets, and playlist management, inspect work metadata and similar recommendations, and update review status or playlist membership with immediate UI feedback and error rollback.

## Sub-features

- `online-search-and-pagination-error`: enter keywords, tap `清空搜索`, open `筛选` (`WorksFilterSheet`), and inspect error/retry recovery (`list-error`).
- `similar-works-variants`: verify populated list (`similar`), empty state (`similar-empty`), initial load error (`similar-error`), paginated load (`similar-pagination`), and page-2 failure (`similar-page-error`).
- `review-and-playlist-actions`: exercise `ReviewActionButton`, `PlaylistActionButton`, and `WorksFilterSheet` optimistic updates and rollback (`work-actions`).

## How to get to it (user POV)

- Launch Wisimi (`在线` tab active by default), search or tap `筛选` in the browse bar, or tap any work card to open `WorkDetailView`.
- For scripted simulator verification, launch `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch --screen work-actions` (or `similar`, `similar-error`, `similar-page-error`, `list-error`).

## Driving it with mobilebuildmcp

Preconditions:

- Session launched with `verify-wisimi.sh launch --screen work-actions --wait-text "打开播放列表筛选"` and `verify-wisimi.sh doctor` passed.
- Simulator UDID resolved to `$SIM_ID`.

- **Inspect mocked work actions.** Run `mobilebuildmcp ui-automation snapshot-ui --simulator-id "$SIM_ID"` and capture `verify-wisimi.sh evidence works-browsing-and-detail 01-work-actions`. Verify `操作区域验收`, review controls, `打开播放列表筛选`, and `模拟标记加载中` appear.
- **Open playlist filter sheet and test mutation rollback.** Run `verify-wisimi.sh tap --label "打开播放列表筛选" --role Button`, wait via `mobilebuildmcp ui-automation wait-for-ui --simulator-id "$SIM_ID" --predicate exists --role Button --label "应用"`, capture `02-filter-sheet`, interact with playlist selection/removal (which intentionally simulates network failure on removal in `DebugPresentationFixture` to verify rollback & error presentation), then dismiss/apply (`应用` or `重置`).
- **Inspect similar works error & pagination.** Re-launch with `verify-wisimi.sh launch --screen similar-page-error`, run `verify-wisimi.sh swipe --direction up --distance 0.7`, wait 1 second, and capture `03-similar-page-error`.
- **Inspect list pagination error recovery.** Re-launch with `verify-wisimi.sh launch --screen list-error --wait-text "晚安"`, capture `04-list-error`, and verify error banner/retry button coexist cleanly with page-1 content (`晚安 · 轻声陪伴与耳边细语`).

## Gotchas

- `work-actions`, `similar*`, and `list-error` back HTTP requests with ephemeral `URLProtocol` stubs (`DebugPresentationFixture`, `DebugSimilarWorksFixture`, `DebugLaunchConfig`) so UI behavior can be verified deterministically without logging in or mutating remote `asmr.one` data.
- Live unmocked `asmr.one` browsing, login (`菜单` -> `登录`), and authenticated review mutations depend on external internet connectivity and real credentials; treat unauthenticated failures against `asmr.one` as `verified-unreachable` unless credentials are supplied out-of-band.
- Passing `--env WISIMI_DEBUG_SIMILAR_MINIPLAYER=1` overlays the bottom `MiniPlayerBar` on `similar*` screens so you can check bottom inset clearance.
