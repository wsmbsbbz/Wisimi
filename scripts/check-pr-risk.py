#!/usr/bin/env python3
"""Classify PR or working-tree changed paths into Low / Medium / High review risk tiers."""

from __future__ import annotations

import argparse
from collections.abc import Sequence
from dataclasses import dataclass
from enum import Enum
import fnmatch
import os
import subprocess

UI_VIEW_ROOTS = ("Wisimi/Features/Works/Views/", "Wisimi/Shared/UI/")


class RiskLevel(str, Enum):
    LOW = "Low"
    MEDIUM = "Medium"
    HIGH = "High"


RISK_RANK: dict[RiskLevel, int] = {
    RiskLevel.LOW: 0,
    RiskLevel.MEDIUM: 1,
    RiskLevel.HIGH: 2,
}

REVIEW_REQUIREMENTS: dict[RiskLevel, str] = {
    RiskLevel.LOW: "SwiftLint + CI 全绿；无需深度人工逐行复核",
    RiskLevel.MEDIUM: "本地独立上下文 AI 预审 + CI 全绿 + PR 作者确认 Evidence",
    RiskLevel.HIGH: "本地独立上下文深度 AI 预审（含安全与并发检查）+ 必须人工复核 Evidence 后方可合并",
}

UI_SCREENSHOT_REQUIREMENT = "UI 视图变更需附 iPhone 16 Pro 视觉截图 Evidence"
DEFAULT_MEDIUM_REASON = "常规功能或工程脚本变更"


@dataclass(frozen=True)
class RiskRule:
    level: RiskLevel
    pattern: str
    reason: str


RISK_RULES: tuple[RiskRule, ...] = (
    # High-risk structural / core runtime paths
    RiskRule(RiskLevel.HIGH, "Wisimi.xcodeproj/**", "Xcode 工程配置"),
    RiskRule(RiskLevel.HIGH, ".github/workflows/**", "CI / Release Workflow"),
    RiskRule(RiskLevel.HIGH, "Packages/WisimiCore/Package.swift", "SwiftPM 包清单与依赖"),
    RiskRule(RiskLevel.HIGH, "Wisimi/Features/Works/Player/**", "播放核心"),
    RiskRule(RiskLevel.HIGH, "Wisimi/Features/AI/Subtitle/**", "AI 字幕核心"),
    RiskRule(RiskLevel.HIGH, "Packages/WisimiCore/Sources/WisimiCore/AcousticChunker.swift", "声学分块核心"),
    RiskRule(RiskLevel.HIGH, "Packages/WisimiCore/Sources/WisimiCore/SileroVAD*", "VAD 语音检测核心"),
    RiskRule(RiskLevel.HIGH, "Packages/WisimiCore/Sources/WisimiCore/HybridSubtitleAligner*", "字幕对齐核心"),
    # Governance docs matched before Low *.md
    RiskRule(RiskLevel.MEDIUM, "AGENTS.md", "仓库治理规范"),
    RiskRule(RiskLevel.MEDIUM, "REVIEW.md", "代码审查规范"),
    # Low-risk tests and docs (matched before filename-wildcard storage rules)
    RiskRule(RiskLevel.LOW, "WisimiTests/**", "App 测试文件"),
    RiskRule(RiskLevel.LOW, "Packages/WisimiCore/Tests/**", "WisimiCore 测试文件"),
    RiskRule(RiskLevel.LOW, "scripts/test_*.py", "脚本单元测试"),
    RiskRule(RiskLevel.LOW, "docs/**", "项目文档"),
    RiskRule(RiskLevel.LOW, "CHANGELOG.md", "变更日志"),
    RiskRule(RiskLevel.LOW, "*.md", "Markdown 文档"),
    # High-risk storage / credential / persistence patterns outside tests and docs
    RiskRule(RiskLevel.HIGH, "*Keychain*", "Keychain 敏感存储"),
    RiskRule(RiskLevel.HIGH, "*Storage*", "存储层实现"),
    RiskRule(RiskLevel.HIGH, "*Persistence*", "持久化逻辑"),
    RiskRule(RiskLevel.HIGH, "*CredentialStore*", "凭证存储"),
    RiskRule(RiskLevel.HIGH, "PlaybackSnapshotStore*", "播放快照存储"),
)


@dataclass(frozen=True)
class MatchedPath:
    path: str
    level: RiskLevel
    reason: str


@dataclass(frozen=True)
class RiskReport:
    level: RiskLevel
    triggered_paths: tuple[MatchedPath, ...]
    requires_ui_screenshot: bool
    ui_view_paths: tuple[str, ...]
    requirements: tuple[str, ...]
    total_paths: int


def _normalize_path(raw_path: str) -> str:
    return raw_path.strip().replace("\\", "/").removeprefix("./")


def _matches_rule_pattern(path: str, pattern: str) -> bool:
    if pattern.endswith("/**"):
        return path.startswith(pattern[:-2])
    if "/" in pattern:
        path_dir, path_name = os.path.split(path)
        pat_dir, pat_name = os.path.split(pattern)
        return path_dir == pat_dir and fnmatch.fnmatchcase(path_name, pat_name)
    if pattern.startswith("*") and pattern.endswith("*"):
        return fnmatch.fnmatchcase(path, pattern)
    return fnmatch.fnmatchcase(os.path.basename(path), pattern)


def _classify_single_path(path: str) -> MatchedPath:
    for rule in RISK_RULES:
        if _matches_rule_pattern(path, rule.pattern):
            return MatchedPath(path=path, level=rule.level, reason=rule.reason)
    return MatchedPath(path=path, level=RiskLevel.MEDIUM, reason=DEFAULT_MEDIUM_REASON)


def classify_paths(paths: Sequence[str]) -> RiskReport:
    unique_paths = sorted({p for raw in paths if (p := _normalize_path(raw))})
    if not unique_paths:
        return RiskReport(
            level=RiskLevel.LOW,
            triggered_paths=(),
            requires_ui_screenshot=False,
            ui_view_paths=(),
            requirements=(REVIEW_REQUIREMENTS[RiskLevel.LOW],),
            total_paths=0,
        )

    matched = [_classify_single_path(path) for path in unique_paths]
    highest = max((entry.level for entry in matched), key=lambda lvl: RISK_RANK[lvl])
    triggered = tuple(entry for entry in matched if entry.level == highest)
    ui_view_paths = tuple(path for path in unique_paths if path.startswith(UI_VIEW_ROOTS))
    requires_ui_screenshot = bool(ui_view_paths)

    requirements = [REVIEW_REQUIREMENTS[highest]]
    if requires_ui_screenshot:
        requirements.append(UI_SCREENSHOT_REQUIREMENT)

    return RiskReport(
        level=highest,
        triggered_paths=triggered,
        requires_ui_screenshot=requires_ui_screenshot,
        ui_view_paths=ui_view_paths,
        requirements=tuple(requirements),
        total_paths=len(unique_paths),
    )


def format_text_report(report: RiskReport) -> str:
    lines = [
        f"PR Risk Level: {report.level.value} ({report.total_paths} changed path(s))",
        f"UI Screenshot Required (iPhone 16 Pro): {'Yes' if report.requires_ui_screenshot else 'No'}",
    ]
    if report.triggered_paths:
        lines.append("Triggered Paths:")
        for entry in report.triggered_paths:
            lines.append(f"  - {entry.path} ({entry.reason})")
    else:
        lines.append("Triggered Paths: none (empty diff)")
    if report.ui_view_paths:
        lines.append("UI View Paths:")
        for path in report.ui_view_paths:
            lines.append(f"  - {path}")
    lines.append("Review Requirements:")
    for req in report.requirements:
        lines.append(f"  - {req}")
    return "\n".join(lines)


def format_markdown_summary(report: RiskReport) -> str:
    lines = [
        "## PR Path Risk Classification",
        "",
        f"- **Risk Level**: `{report.level.value}` ({report.total_paths} changed path(s))",
        f"- **iPhone 16 Pro UI Screenshot Required**: `{'Yes' if report.requires_ui_screenshot else 'No'}`",
        "",
        "### Review Requirements",
    ]
    for req in report.requirements:
        lines.append(f"- {req}")
    lines.append("")
    lines.append("### Triggered Paths")
    if report.triggered_paths:
        for entry in report.triggered_paths:
            lines.append(f"- `{entry.path}` ({entry.reason})")
    else:
        lines.append("- None (empty diff)")
    if report.ui_view_paths:
        lines.append("")
        lines.append("### UI View Paths")
        for path in report.ui_view_paths:
            lines.append(f"- `{path}`")
    lines.append("")
    return "\n".join(lines)


def _run_git(args: list[str]) -> str:
    return subprocess.check_output(["git", *args], text=True)


def _git_succeeds(args: list[str]) -> bool:
    return (
        subprocess.run(
            ["git", *args],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        ).returncode
        == 0
    )


def _lines(raw: str) -> list[str]:
    return [line.strip() for line in raw.splitlines() if line.strip()]


def _resolve_auto_paths() -> list[str]:
    untracked = _lines(_run_git(["ls-files", "--others", "--exclude-standard"]))
    staged = _lines(_run_git(["diff", "--cached", "--name-only"]))
    if staged:
        return sorted(set(staged) | set(untracked))
    working = _lines(_run_git(["diff", "HEAD", "--name-only"]))
    if working or untracked:
        return sorted(set(working) | set(untracked))
    branch = _run_git(["rev-parse", "--abbrev-ref", "HEAD"]).strip()
    if branch != "main" and _git_succeeds(["rev-parse", "--verify", "origin/main"]):
        return _lines(_run_git(["diff", "--name-only", "origin/main...HEAD"]))
    return []


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Classify changed file paths into Low / Medium / High review risk.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--auto", action="store_true", help="Auto-detect staged, working tree, or branch diff against origin/main.")
    mode.add_argument("--staged", action="store_true", help="Inspect staged changes (`git diff --cached --name-only`).")
    mode.add_argument("--base", help="Inspect diff between `<base>...HEAD`.")
    mode.add_argument("--range", dest="diff_range", help="Inspect explicit git diff range (e.g. `HEAD~1..HEAD`).")
    mode.add_argument("--paths", nargs="*", help="Classify explicit file paths without invoking git.")
    args = parser.parse_args(argv)

    if args.paths is not None:
        paths = args.paths
    elif args.staged:
        paths = _lines(_run_git(["diff", "--cached", "--name-only"]))
    elif args.base:
        paths = _lines(_run_git(["diff", "--name-only", f"{args.base}...HEAD"]))
    elif args.diff_range:
        paths = _lines(_run_git(["diff", "--name-only", args.diff_range]))
    else:
        paths = _resolve_auto_paths()

    report = classify_paths(paths)
    print(format_text_report(report))

    summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
    if summary_path:
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write(format_markdown_summary(report))

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
