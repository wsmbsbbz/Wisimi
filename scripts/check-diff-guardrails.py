#!/usr/bin/env python3
"""Enforce incremental anti-slop guardrails on added lines in Swift git diffs."""

from __future__ import annotations

import argparse
from collections.abc import Iterable
from dataclasses import dataclass
import fnmatch
import os
import re
import subprocess
import sys
from typing import Literal

PROD_ROOTS = ("Wisimi/", "Packages/WisimiCore/Sources/")
VIEW_ROOTS = ("Wisimi/Features/Works/Views/", "Wisimi/Shared/UI/")
DEBUG_ROOT = "Wisimi/Features/Works/Debug/"
SILENT_TRY_SCOPES = (
    "Wisimi/Features/Works/Views/",
    "Wisimi/Shared/UI/",
    "Wisimi/Features/Works/Download/",
    "Wisimi/Features/Works/Player/",
    "Wisimi/Features/Works/Networking/",
    "Wisimi/Features/AI/Subtitle/",
    "Wisimi/Features/AI/Narration/",
    "Packages/WisimiCore/Sources/",
)
USER_DEFAULTS_ALLOWED_FILES = {
    "Wisimi/Features/AI/AINarrationSettings.swift",
    "Wisimi/Features/AI/AISubtitlePreferences.swift",
    "Wisimi/Features/Works/Player/PlaybackSnapshotStore.swift",
}

RE_VIEW_SINGLETON = re.compile(r"\b([A-Z][A-Za-z0-9_]*\.shared|UserDefaults\.standard|FileManager\.default)\b")
RE_SILENT_TRY = re.compile(r"\btry\?")
RE_DEFER_CLEANUP_TRY = re.compile(r"^\s*defer\s*\{\s*(?:_?\s*=\s*)?try\?\s+[A-Za-z0-9_.]+\.removeItem\(")
RE_UNCHECKED_SENDABLE = re.compile(r"@unchecked\s+Sendable\b")
RE_SWIFTLINT_DISABLE = re.compile(r"(?://|/\*)\s*swiftlint:disable\b")
RE_VIEW_TIMER_OR_SLEEP = re.compile(r"\b(Task\.sleep|DispatchQueue\.main\.asyncAfter|Timer\.(scheduledTimer|publish))\b")
RE_USER_DEFAULTS_STANDARD = re.compile(r"\bUserDefaults\.standard\b")
RE_OBSERVABLE_OBJECT = re.compile(r"(\bObservableObject\b|@Published\b|@StateObject\b|@ObservedObject\b)")


@dataclass(frozen=True)
class StateMachineScope:
    name: str
    patterns: tuple[str, ...]
    excluded_patterns: tuple[str, ...]
    required_test_roots: tuple[str, ...]


APP_TEST_ROOTS = ("WisimiTests/",)
CORE_TEST_ROOTS = ("Packages/WisimiCore/Tests/", "WisimiTests/")
CORE_STATE_MACHINE_SCOPES = (
    StateMachineScope(
        name="app",
        patterns=(
            "Wisimi/Features/Works/State/*.swift",
            "Wisimi/Features/Works/Player/PlaybackState.swift",
            "Wisimi/Features/Works/Player/SleepTimer.swift",
            "Wisimi/Features/Works/Player/SubtitleTrackController.swift",
            "Wisimi/Features/Works/Player/WorkAudioPlayer*.swift",
            "Wisimi/Features/Works/Download/DownloadStore*.swift",
            "Wisimi/Features/AI/Subtitle/AISubtitleStore*.swift",
            "Wisimi/Features/AI/Subtitle/AISubtitleBackgroundCoordinator.swift",
            "Wisimi/Features/AI/Subtitle/BackgroundAIRequestTransport.swift",
            "Wisimi/Features/AI/Narration/TTSCoordinator.swift",
            "Wisimi/Features/AI/AIProviderAccountStore.swift",
        ),
        excluded_patterns=(
            "*+DebugChecks.swift",
            "*+DebugFixtures.swift",
        ),
        required_test_roots=APP_TEST_ROOTS,
    ),
    StateMachineScope(
        name="WisimiCore",
        patterns=(
            "Packages/WisimiCore/Sources/WisimiCore/AISubtitleQueueState.swift",
            "Packages/WisimiCore/Sources/WisimiCore/DownloadQueueCore.swift",
            "Packages/WisimiCore/Sources/WisimiCore/PlayerTimelineIndex.swift",
            "Packages/WisimiCore/Sources/WisimiCore/WorkPlaybackProgress.swift",
        ),
        excluded_patterns=(),
        required_test_roots=CORE_TEST_ROOTS,
    ),
)


@dataclass(frozen=True)
class Violation:
    path: str
    line: int
    rule: str
    message: str
    snippet: str
    severity: Literal["error", "warning"] = "error"

    def format(self) -> str:
        header = f"{self.path}:{self.line}: {self.severity}: [{self.rule}] {self.message}"
        snippet = self.snippet.strip()
        if snippet:
            return f"{header}\n  > {snippet}"
        return header


@dataclass
class _ScanState:
    block_comment_depth: int = 0
    in_multiline_string: bool = False


def _strip_inline_comment(line: str, state: _ScanState | None = None) -> str:
    scan_state = state if state is not None else _ScanState()
    out: list[str] = []
    idx = 0
    length = len(line)
    in_single_string = False
    escaped = False

    while idx < length:
        if scan_state.in_multiline_string:
            if escaped:
                escaped = False
                idx += 1
                continue
            ch = line[idx]
            if ch == "\\":
                escaped = True
                idx += 1
                continue
            if line.startswith('"""', idx):
                scan_state.in_multiline_string = False
                idx += 3
                continue
            idx += 1
            continue

        if scan_state.block_comment_depth > 0:
            if line.startswith("/*", idx):
                scan_state.block_comment_depth += 1
                idx += 2
                continue
            if line.startswith("*/", idx):
                scan_state.block_comment_depth -= 1
                if scan_state.block_comment_depth == 0:
                    out.append(" ")
                idx += 2
                continue
            idx += 1
            continue

        if in_single_string:
            ch = line[idx]
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_single_string = False
            idx += 1
            continue

        if line.startswith("//", idx):
            break
        if line.startswith("/*", idx):
            scan_state.block_comment_depth += 1
            idx += 2
            continue
        if line.startswith('"""', idx):
            scan_state.in_multiline_string = True
            out.append(" ")
            idx += 3
            continue

        ch = line[idx]
        out.append(ch)
        if ch == '"':
            in_single_string = True
        idx += 1

    return "".join(out)


def _is_swift_file(path: str) -> bool:
    return path.endswith(".swift")


def _is_prod_swift(path: str) -> bool:
    return _is_swift_file(path) and path.startswith(PROD_ROOTS) and not path.startswith(DEBUG_ROOT)


def _is_view_swift(path: str) -> bool:
    return _is_swift_file(path) and path.startswith(VIEW_ROOTS)


def _is_all_project_swift(path: str) -> bool:
    return _is_swift_file(path) and (
        path.startswith(PROD_ROOTS) or path.startswith(("WisimiTests/", "Packages/WisimiCore/Tests/"))
    )


def evaluate_added_line(
    path: str,
    line_number: int,
    raw_line: str,
    state: _ScanState | None = None,
) -> list[Violation]:
    scan_state = state if state is not None else _ScanState()
    was_in_multiline = scan_state.in_multiline_string
    violations: list[Violation] = []
    if not was_in_multiline and _is_all_project_swift(path) and RE_SWIFTLINT_DISABLE.search(raw_line):
        violations.append(
            Violation(
                path=path,
                line=line_number,
                rule="no-new-swiftlint-disable",
                message="禁止在新增代码中通过 swiftlint:disable 绕过静态检查；请修复根因或收紧规则。",
                snippet=raw_line,
            )
        )

    code = _strip_inline_comment(raw_line, scan_state).strip()
    if not code:
        return violations

    if _is_view_swift(path):
        if RE_VIEW_SINGLETON.search(code):
            violations.append(
                Violation(
                    path=path,
                    line=line_number,
                    rule="no-new-view-singleton",
                    message="禁止在视图中新增 .shared 单例或底层全局存储依赖；请通过 init 注入或上层状态对象传递。",
                    snippet=raw_line,
                )
            )
        if RE_VIEW_TIMER_OR_SLEEP.search(code):
            violations.append(
                Violation(
                    path=path,
                    line=line_number,
                    rule="no-new-view-sleep-or-timer",
                    message="禁止在视图中新增 Task.sleep 或命令式定时器；请将延时逻辑下沉到状态对象或使用 .task(id:) 绑定状态迁移。",
                    snippet=raw_line,
                )
            )

    if _is_prod_swift(path) and path.startswith(SILENT_TRY_SCOPES):
        if RE_SILENT_TRY.search(code) and not RE_DEFER_CLEANUP_TRY.match(code):
            violations.append(
                Violation(
                    path=path,
                    line=line_number,
                    rule="no-new-silent-try",
                    message="禁止在视图、存储与字幕核心链路新增静默 try?（参见 REVIEW.md #2）；请改用 do/catch 抛出或记录 Logger。",
                    snippet=raw_line,
                )
            )

    if _is_prod_swift(path):
        if RE_UNCHECKED_SENDABLE.search(code):
            violations.append(
                Violation(
                    path=path,
                    line=line_number,
                    rule="no-new-unchecked-sendable",
                    message="禁止新增 @unchecked Sendable（参见 REVIEW.md #1）；请使用 actor、@MainActor 或不可变 Sendable 值类型。",
                    snippet=raw_line,
                )
            )
        if path not in USER_DEFAULTS_ALLOWED_FILES and RE_USER_DEFAULTS_STANDARD.search(code):
            violations.append(
                Violation(
                    path=path,
                    line=line_number,
                    rule="no-new-raw-userdefaults",
                    message="禁止在偏好设置 Store 外新增 UserDefaults.standard 直接读写；请封装为可注入存储以便测试隔离。",
                    snippet=raw_line,
                )
            )
        if RE_OBSERVABLE_OBJECT.search(code):
            violations.append(
                Violation(
                    path=path,
                    line=line_number,
                    rule="no-new-observable-object",
                    message="禁止在生产代码中新增 ObservableObject / @Published / @StateObject / @ObservedObject；请统一使用 @Observable。",
                    snippet=raw_line,
                )
            )

    return violations


def _matches_path_pattern(path: str, pattern: str) -> bool:
    if "/" not in pattern:
        return fnmatch.fnmatchcase(os.path.basename(path), pattern)
    path_dir, path_name = os.path.split(path)
    pat_dir, pat_name = os.path.split(pattern)
    return path_dir == pat_dir and fnmatch.fnmatchcase(path_name, pat_name)


def evaluate_state_machine_test_cochange(
    changed_paths: Iterable[str],
    severity: Literal["error", "warning"] = "error",
) -> list[Violation]:
    unique_paths = sorted({p.strip().removeprefix("./") for p in changed_paths if p.strip()})
    violations: list[Violation] = []
    for scope in CORE_STATE_MACHINE_SCOPES:
        triggered = [
            path
            for path in unique_paths
            if any(_matches_path_pattern(path, pattern) for pattern in scope.patterns)
            and not any(_matches_path_pattern(path, excluded) for excluded in scope.excluded_patterns)
        ]
        if not triggered:
            continue
        has_matching_test = any(
            _is_swift_file(path) and path.startswith(scope.required_test_roots) for path in unique_paths
        )
        if has_matching_test:
            continue
        expected_roots = " 或 ".join(scope.required_test_roots)
        for path in triggered:
            violations.append(
                Violation(
                    path=path,
                    line=1,
                    rule="core-state-machine-tests",
                    message=(
                        f"核心状态机变更未附带行为测试（参见 REVIEW.md #5）；请在 {expected_roots} 中补充或更新对应测试。"
                    ),
                    snippet="",
                    severity=severity,
                )
            )
    return violations


def evaluate_unified_diff(
    diff_text: str,
    *,
    cochange_severity: Literal["error", "warning"] = "error",
    extra_changed_paths: Iterable[str] = (),
) -> list[Violation]:
    violations: list[Violation] = []
    changed_paths: set[str] = {p for p in extra_changed_paths if p}
    current_file: str | None = None
    current_new_line = 0
    in_hunk = False
    scan_state = _ScanState()

    hunk_header_re = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")

    for line in diff_text.splitlines():
        if line.startswith("diff --git "):
            current_file = None
            in_hunk = False
            scan_state = _ScanState()
            continue
        if line.startswith("+++ "):
            target = line[4:].strip()
            current_file = None if target == "/dev/null" else target.removeprefix("b/")
            if current_file is not None:
                changed_paths.add(current_file)
            in_hunk = False
            scan_state = _ScanState()
            continue
        if line.startswith("--- "):
            continue
        match = hunk_header_re.match(line)
        if match:
            current_new_line = int(match.group(1))
            in_hunk = True
            scan_state = _ScanState()
            continue
        if not in_hunk or current_file is None:
            continue
        if line.startswith("+"):
            violations.extend(evaluate_added_line(current_file, current_new_line, line[1:], scan_state))
            current_new_line += 1
        elif line.startswith(" "):
            scan_state = _ScanState()
            current_new_line += 1
        # Deleted lines ('-') and '\ No newline at end of file' do not advance new line numbers.

    violations.extend(evaluate_state_machine_test_cochange(changed_paths, severity=cochange_severity))
    return violations


def evaluate_paths(paths: list[str]) -> list[Violation]:
    violations: list[Violation] = []
    for path in paths:
        if not os.path.isfile(path):
            continue
        scan_state = _ScanState()
        with open(path, encoding="utf-8", errors="replace") as fh:
            for idx, line in enumerate(fh, start=1):
                violations.extend(evaluate_added_line(path, idx, line.rstrip("\r\n"), scan_state))
    return violations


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


def _resolve_auto_diff() -> tuple[str, list[str]]:
    untracked = [
        line
        for line in _run_git(["ls-files", "--others", "--exclude-standard", "--", "*.swift"]).splitlines()
        if line.strip()
    ]
    staged = _run_git(["diff", "--cached", "-U0", "--diff-filter=ACMR"])
    if staged.strip():
        return staged, untracked
    working = _run_git(["diff", "HEAD", "-U0", "--diff-filter=ACMR"])
    if working.strip() or untracked:
        return working, untracked
    branch = _run_git(["rev-parse", "--abbrev-ref", "HEAD"]).strip()
    if branch != "main" and _git_succeeds(["rev-parse", "--verify", "origin/main"]):
        return _run_git(["diff", "-U0", "--diff-filter=ACMR", "origin/main...HEAD"]), []
    return "", []


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Check newly added Swift lines against incremental anti-slop guardrails.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--auto", action="store_true", help="Auto-detect staged, working tree, or branch diff against origin/main.")
    mode.add_argument("--staged", action="store_true", help="Inspect staged changes (`git diff --cached`).")
    mode.add_argument("--base", help="Inspect diff between `<base>...HEAD`.")
    mode.add_argument("--range", dest="diff_range", help="Inspect explicit git diff range (e.g. `HEAD~1..HEAD`).")
    mode.add_argument("--diff-file", help="Read unified diff from file path (or '-' for stdin).")
    args = parser.parse_args(argv)

    untracked_paths: list[str] = []
    if args.diff_file:
        if args.diff_file == "-":
            diff_text = sys.stdin.read()
        else:
            with open(args.diff_file, encoding="utf-8") as fh:
                diff_text = fh.read()
    elif args.staged:
        diff_text = _run_git(["diff", "--cached", "-U0", "--diff-filter=ACMR"])
    elif args.base:
        diff_text = _run_git(["diff", "-U0", "--diff-filter=ACMR", f"{args.base}...HEAD"])
    elif args.diff_range:
        diff_text = _run_git(["diff", "-U0", "--diff-filter=ACMR", args.diff_range])
    else:
        diff_text, untracked_paths = _resolve_auto_diff()

    cochange_severity: Literal["error", "warning"] = "warning" if args.staged else "error"
    violations = evaluate_unified_diff(
        diff_text,
        cochange_severity=cochange_severity,
        extra_changed_paths=untracked_paths,
    ) + evaluate_paths(untracked_paths)
    errors = [v for v in violations if v.severity == "error"]
    warnings = [v for v in violations if v.severity == "warning"]

    if warnings:
        print("\n".join(v.format() for v in warnings), file=sys.stderr)
    if errors:
        print("\n".join(v.format() for v in errors), file=sys.stderr)
        suffix = f" ({len(warnings)} warning(s))" if warnings else ""
        print(f"\nDiff guardrails failed: {len(errors)} violation(s) found{suffix}.", file=sys.stderr)
        return 1
    if warnings:
        print(f"\nDiff guardrails passed with {len(warnings)} warning(s).", file=sys.stderr)
        return 0

    print("Diff guardrails passed.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
