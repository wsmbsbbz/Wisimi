#!/usr/bin/env python3
"""Enforce minimum line coverage across Wisimi's app and WisimiCore package modules."""

from __future__ import annotations

import argparse
import json
import os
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
    "PlaybackState.swift",
    "SleepTimer.swift",
    "TrackBrowserSupport.swift",
    "WorksPageState.swift",
    "LocalWorkModels.swift",
    "DLsiteMetadataClient.swift",
    "MultimodalAudioWireAdapter.swift",
    "OpenAIResponsesWireAdapter.swift",
)

REQUIRED_CORE_PACKAGE_MODULES = (
    "AIModelCatalog.swift",
    "AIModelCatalogService.swift",
    "AIProviderModels.swift",
    "AISubtitleError.swift",
    "AISubtitleModels.swift",
    "AISubtitleQueueState.swift",
    "AcousticChunker.swift",
    "DownloadQueueCore.swift",
    "HybridSubtitleAligner.swift",
    "HybridSubtitleAligner+Alignment.swift",
    "JapanesePhoneticTokenizer.swift",
    "PlaybackQueueModels.swift",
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


def evaluate_spm_codecov(
    codecov: dict,
    min_coverage: float = 80.0,
    required_modules: tuple[str, ...] = REQUIRED_CORE_PACKAGE_MODULES,
) -> list[str]:
    datasets = codecov.get("data", [])
    raw_files = datasets[0].get("files", []) if datasets else []
    files = {
        os.path.basename(entry["filename"]): float(entry["summary"]["lines"]["percent"])
        for entry in raw_files
        if "/Sources/WisimiCore/" in entry.get("filename", "")
    }
    return _check_module_map(files, required_modules, min_coverage, "WisimiCore")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify core module line coverage in an xcresult bundle and/or SwiftPM codecov JSON."
    )
    parser.add_argument(
        "xcresult",
        nargs="?",
        help="Path to TestResult.xcresult bundle (or '-' to read xccov JSON from stdin)",
    )
    parser.add_argument("--spm-codecov", help="Path to SwiftPM llvm-cov JSON exported via --show-codecov-path")
    parser.add_argument(
        "--spm-only",
        action="store_true",
        help="Skip xcresult check and evaluate only --spm-codecov",
    )
    parser.add_argument(
        "--min-coverage",
        type=float,
        default=80.0,
        help="Minimum required line coverage percentage (default: 80)",
    )
    args = parser.parse_args(argv)

    if not args.spm_only and not args.xcresult:
        parser.error("xcresult path is required unless --spm-only is set")
    if args.spm_only and not args.spm_codecov:
        parser.error("--spm-codecov is required when --spm-only is set")

    failures: list[str] = []
    checked_count = 0

    if not args.spm_only:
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
