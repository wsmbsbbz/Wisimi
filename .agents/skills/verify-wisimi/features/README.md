# Wisimi verification map

This directory is the maintained source for verifying user-facing behavior in Wisimi on iOS Simulator. Read this index before driving the app, then follow the matching feature file.

## Baseline preconditions

- Start a clean session with `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh launch [--screen <name>]` so the simulator is booted, the latest Debug app is installed using its dynamic Simulator `CFBundleIdentifier`, and UI is settled.
- Use `SIM_UDID=<UDID>` whenever running concurrent verification sessions so two runs never share one simulator container.
- Run `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh doctor` before driving controls and verify every check passes.
- Never drive an already-running instance that belongs to another active session.

## Driving conventions

- Inspect controls with `mobilebuildmcp ui-automation snapshot-ui --simulator-id <UDID>` and drive taps/swipes via `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh tap` and `swipe` (do not rely on raw `mobilebuildmcp ui-automation tap` on Xcode 27.0 beta / `Device Hub`, as touches are silently dropped).
- Prefer exact `--id` / `--label` / `--contains` paired with `--role` over positional indices; refresh `snapshot-ui` after every navigation, sheet transition, or list update.
- When asserting transitions via `mobilebuildmcp ui-automation wait-for-ui`, pair `--role` with `--label`/`--text` to avoid `TARGET_AMBIGUOUS`, and prefer `exists` over `settled` on screens with active progress spinners or playback clocks.
- Treat quoted accessibility labels and environment names verbatim (`云端 AI（推荐）`, `本地离线（免费）`, `player-subtitles`, etc.).
- Run `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh cleanup` after each verification run; cleanup preserves `.build/verify/<run-id>/` proof artifacts.

## Proof and skip reporting

- Capture pre-action, interaction, and post-action states with `.agents/skills/verify-wisimi/scripts/verify-wisimi.sh evidence <feature-id> <step-name>` (`.ui.txt` + `.png` + `.meta.json`).
- When proving local persistence or generated files, check the app sandbox printed by `verify-wisimi.sh container`.
- Mark external dependencies honestly (`verified-unreachable` or `fixture-bounded`) if OpenRouter API keys, live `asmr.one` credentials, or hardware audio/lock-screen behaviors cannot run inside Simulator.
- Do not claim an unvisited entry point passed just because a sibling entry point succeeded.

## Feature entry contract

Each feature file starts with an H1 title and one summary paragraph, followed by exactly four H2 sections in this order:

1. `Sub-features` lists short IDs and one-line expected outcomes.
2. `How to get to it (user POV)` lists concrete user entry points.
3. `Driving it with mobilebuildmcp` starts with `Preconditions:` and pairs each action with literal commands and observable results.
4. `Gotchas` lists known simulator limits, state prerequisites, and traps.

## Features

- [Player and Subtitles](./player-and-subtitles.md) covers playback transport, repeat/sleep capsules, cross-work queue sheet, subtitle source switching, auto-scroll/return-to-current pill, and mini-player entry.
- [AI Subtitles and Settings](./ai-subtitles-and-settings.md) covers the AI subtitle task sheet, unconfigured OpenRouter key flow, hierarchical AI settings, OpenRouter 3-step onboarding wizard, and compact progress banner/queue sheet.
- [Local Library and Downloads](./local-library-and-downloads.md) covers local works browsing, folder breadcrumbs, download status & transfer controls, multi-track selection, and batch AI subtitle launching.
- [Works Browsing and Detail](./works-browsing-and-detail.md) covers online search & filter sheet, pagination error recovery, similar works pagination/errors, and review/playlist optimistic actions.
- [Narration TTS](./narration-tts.md) covers AI voice narration enablement, collapsed-when-off settings, player narration toggle, status strip, and missing-subtitle prompt.
