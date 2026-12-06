#!/usr/bin/env python3
"""Enforce minimum line coverage across Wisimi's core modules from an .xcresult bundle."""

from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys

REQUIRED_CORE_MODULES = (
    "TTSCoordinator.swift",
    "WorksBrowserState.swift",
    "WorksNavigation.swift",
    "SimilarWorksState.swift",
    "PlaylistCatalog.swift",
    "PlaylistMembershipState.swift",
    "WorkDetailPageState.swift",
    "KeychainItem.swift",
    "AINarrationSettings.swift",
    "OpenRouterTokenStore.swift",
)


def evaluate_report(report: dict, min_coverage: float = 80.0, required_modules=REQUIRED_CORE_MODULES) -> list[str]:
    files = {
        os.path.basename(f["path"]): f["lineCoverage"]
        for target in report.get("targets", [])
        if target.get("name") == "Wisimi.app"
        for f in target.get("files", [])
    }
    required = set(required_modules)
    missing = sorted(required - set(files))
    failures = [f"{name}: missing from coverage report" for name in missing]
    for name in sorted(required & set(files)):
        cov = files[name] * 100.0
        if cov < min_coverage:
            failures.append(f"{name}: line coverage {cov:.2f}% < {min_coverage:.0f}%")
    return failures


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify core module line coverage in an xcresult bundle.")
    parser.add_argument("xcresult", help="Path to TestResult.xcresult bundle (or '-' to read xccov JSON from stdin)")
    parser.add_argument("--min-coverage", type=float, default=80.0, help="Minimum required line coverage percentage (default: 80)")
    args = parser.parse_args(argv)

    if args.xcresult == "-":
        report = json.load(sys.stdin)
    else:
        raw = subprocess.check_output(["xcrun", "xccov", "view", "--report", "--json", args.xcresult], text=True)
        report = json.loads(raw)

    failures = evaluate_report(report, min_coverage=args.min_coverage)
    if failures:
        print("\n".join(failures), file=sys.stderr)
        return 1

    print(f"Coverage gate passed: all {len(REQUIRED_CORE_MODULES)} core modules have >={args.min_coverage:.0f}% line coverage")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
