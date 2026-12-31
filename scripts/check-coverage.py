#!/usr/bin/env python3
"""Enforce minimum line coverage across Wisimi's app and WisimiCore package modules."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys

REQUIRED_APP_MODULES = (
    "TTSCoordinator.swift",
    "WorksBrowserState.swift",
    "WorksNavigation.swift",
    "SimilarWorksState.swift",
    "PlaylistCatalog.swift",
    "PlaylistMembershipState.swift",
    "WorkDetailPageState.swift",
    "KeychainItem.swift",
    "AINarrationSettings.swift",
    "AICredentialStore.swift",
    "AIProviderAccountStore.swift",
    "AISubtitlePreferences.swift",
    "PlaybackSnapshotStore.swift",
    "TrackBrowserSupport.swift",
    "WorksPageState.swift",
    "LocalWorkModels.swift",
    "DLsiteMetadataClient.swift",
    "MultimodalAudioWireAdapter.swift",
)

REQUIRED_CORE_PACKAGE_MODULES = (
    "AIModelCatalog.swift",
    "AIModelCatalogService.swift",
    "AIProviderModels.swift",
    "AISubtitleError.swift",
    "AISubtitleIncrementalPreview.swift",
    "AISubtitleModels.swift",
    "AISubtitleQueueState.swift",
    "AcousticChunker.swift",
    "AmbientPalette.swift",
    "DiagnosticLog.swift",
    "DownloadQueueCore.swift",
    "HybridSubtitleAligner.swift",
    "HybridSubtitleAligner+Alignment.swift",
    "JapanesePhoneticTokenizer.swift",
    "NarrationSkipMap.swift",
    "PlaybackMachine.swift",
    "PlayerTimelineIndex.swift",
    "SileroVADEngine.swift",
    "SubtitleCueSegmenter.swift",
    "SubtitleFileNaming.swift",
    "SubtitleParser.swift",
    "SubtitlePostProcessor.swift",
    "WorkPlaybackProgress.swift",
)


def _check_module_map(
    coverage_by_file: dict[str, float],
    required_modules: tuple[str, ...],
    min_coverage: float,
    scope_label: str,
) -> list[str]:
    required = set(required_modules)
    missing = sorted(required - set(coverage_by_file))
    failures = [f"[{scope_label}] {name}: missing from coverage report" for name in missing]
    for name in sorted(required & set(coverage_by_file)):
        cov = coverage_by_file[name]
        if cov < min_coverage:
            failures.append(f"[{scope_label}] {name}: line coverage {cov:.2f}% < {min_coverage:.0f}%")
    return failures


def evaluate_report(
    report: dict,
    min_coverage: float = 80.0,
    required_modules: tuple[str, ...] = REQUIRED_APP_MODULES,
) -> list[str]:
    files = {
        os.path.basename(f["path"]): f["lineCoverage"] * 100.0
        for target in report.get("targets", [])
        if target.get("name") == "Wisimi.app"
        for f in target.get("files", [])
    }
    return _check_module_map(files, required_modules, min_coverage, "Wisimi.app")


COVERAGE_INLINE_TOKENS = (
    "xccov",
    "lineCoverage",
    "codecov",
    "REQUIRED_APP_MODULES",
    "REQUIRED_CORE_PACKAGE_MODULES",
)
RE_WORKFLOW_XCCOV = re.compile(r"\bxcrun\s+xccov\b")
RE_PYTHON_INLINE_BLOCK = re.compile(
    r"""\bpython3\s+-c\s*(?:'([^']*)'|"((?:\\.|[^"\\])*)"|([^\n]+))""",
    re.DOTALL,
)
RE_ENABLE_CODE_COVERAGE = re.compile(r"-enableCodeCoverage\s+YES\b")
RE_CHECK_COVERAGE_SCRIPT = re.compile(r"\bscripts/check-coverage\.py\b")


def check_workflow_inline_coverage(workflow_name: str, content: str) -> list[str]:
    violations: list[str] = []
    active_content = "\n".join(line for line in content.splitlines() if not line.lstrip().startswith("#"))

    if RE_WORKFLOW_XCCOV.search(active_content):
        violations.append(
            f"[{workflow_name}] forbidden inline 'xcrun xccov' call; use scripts/check-coverage.py instead"
        )

    for match in RE_PYTHON_INLINE_BLOCK.finditer(active_content):
        snippet = match.group(1) or match.group(2) or match.group(3) or ""
        matched_tokens = [token for token in COVERAGE_INLINE_TOKENS if token in snippet]
        if matched_tokens:
            joined = ", ".join(matched_tokens)
            violations.append(
                f"[{workflow_name}] forbidden inline 'python3 -c' coverage logic ({joined}); "
                "use scripts/check-coverage.py instead"
            )

    if RE_ENABLE_CODE_COVERAGE.search(active_content) and not RE_CHECK_COVERAGE_SCRIPT.search(active_content):
        violations.append(
            f"[{workflow_name}] enables '-enableCodeCoverage YES' without invoking scripts/check-coverage.py"
        )

    return violations


def _extract_llvm_cov_lines(codecov: dict, path_predicate) -> dict[str, float]:
    datasets = codecov.get("data", [])
    raw_files = datasets[0].get("files", []) if datasets else []
    return {
        os.path.basename(entry["filename"]): float(entry["summary"]["lines"]["percent"])
        for entry in raw_files
        if path_predicate(entry.get("filename", ""))
    }


def _is_app_source_path(filename: str) -> bool:
    normalized = filename.replace("\\", "/")
    marker = "/Wisimi/"
    if marker not in normalized:
        return False
    relative = normalized.rsplit(marker, 1)[1]
    return not any(segment in ("Packages", "WisimiTests", ".build") for segment in relative.split("/"))


def evaluate_app_codecov(
    codecov: dict,
    min_coverage: float = 80.0,
    required_modules: tuple[str, ...] = REQUIRED_APP_MODULES,
) -> list[str]:
    files = _extract_llvm_cov_lines(codecov, _is_app_source_path)
    return _check_module_map(files, required_modules, min_coverage, "Wisimi.app")


def evaluate_spm_codecov(
    codecov: dict,
    min_coverage: float = 80.0,
    required_modules: tuple[str, ...] = REQUIRED_CORE_PACKAGE_MODULES,
) -> list[str]:
    files = _extract_llvm_cov_lines(
        codecov,
        lambda filename: "/Sources/WisimiCore/" in filename.replace("\\", "/"),
    )
    return _check_module_map(files, required_modules, min_coverage, "WisimiCore")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify core module line coverage in an xcresult bundle and/or llvm-cov JSON reports."
    )
    parser.add_argument(
        "xcresult",
        nargs="?",
        help="Path to TestResult.xcresult bundle (or '-' to read xccov JSON from stdin)",
    )
    parser.add_argument(
        "--app-codecov",
        help="Path to Wisimi.app llvm-cov JSON exported via scripts/run-app-tests.py",
    )
    parser.add_argument("--spm-codecov", help="Path to SwiftPM llvm-cov JSON exported via --show-codecov-path")
    parser.add_argument(
        "--spm-only",
        action="store_true",
        help="Skip Wisimi.app check and evaluate only --spm-codecov",
    )
    parser.add_argument(
        "--min-coverage",
        type=float,
        default=80.0,
        help="Minimum required line coverage percentage (default: 80)",
    )
    args = parser.parse_args(argv)

    if args.xcresult and args.app_codecov:
        parser.error("pass either xcresult or --app-codecov, not both")
    if args.spm_only and args.app_codecov:
        parser.error("--app-codecov cannot be combined with --spm-only")
    if not args.spm_only and not args.xcresult and not args.app_codecov:
        parser.error("xcresult path or --app-codecov is required unless --spm-only is set")
    if args.spm_only and not args.spm_codecov:
        parser.error("--spm-codecov is required when --spm-only is set")

    failures: list[str] = []
    checked_count = 0

    if not args.spm_only:
        if args.app_codecov:
            with open(args.app_codecov, encoding="utf-8") as fh:
                app_report = json.load(fh)
            failures.extend(evaluate_app_codecov(app_report, min_coverage=args.min_coverage))
        else:
            if args.xcresult == "-":
                report = json.load(sys.stdin)
            else:
                raw = subprocess.check_output(["xcrun", "xccov", "view", "--report", "--json", args.xcresult], text=True)
                report = json.loads(raw)
            failures.extend(evaluate_report(report, min_coverage=args.min_coverage))
        checked_count += len(REQUIRED_APP_MODULES)

    if args.spm_codecov:
        with open(args.spm_codecov, encoding="utf-8") as fh:
            spm_report = json.load(fh)
        failures.extend(evaluate_spm_codecov(spm_report, min_coverage=args.min_coverage))
        checked_count += len(REQUIRED_CORE_PACKAGE_MODULES)

    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1

    print(f"Coverage gate passed: all {checked_count} core modules have >={args.min_coverage:.0f}% line coverage")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
