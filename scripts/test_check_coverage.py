#!/usr/bin/env python3
"""Unit tests for scripts/check-coverage.py."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import unittest

SCRIPT_PATH = Path(__file__).with_name("check-coverage.py")
SPEC = importlib.util.spec_from_file_location("check_coverage", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
coverage = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = coverage
SPEC.loader.exec_module(coverage)


class CheckCoverageTests(unittest.TestCase):
    def test_required_core_package_modules_matches_all_wisimicore_sources(self) -> None:
        core_dir = Path(__file__).resolve().parent.parent / "Packages" / "WisimiCore" / "Sources" / "WisimiCore"
        actual_sources = sorted(path.name for path in core_dir.glob("*.swift"))
        self.assertEqual(sorted(coverage.REQUIRED_CORE_PACKAGE_MODULES), actual_sources)

    def test_evaluate_report_detects_missing_and_low_coverage(self) -> None:
        report = {
            "targets": [
                {
                    "name": "OtherTarget.app",
                    "files": [{"path": "/src/PlaybackState.swift", "lineCoverage": 1.0}],
                },
                {
                    "name": "Wisimi.app",
                    "files": [
                        {"path": "/src/PlaybackState.swift", "lineCoverage": 0.90},
                        {"path": "/src/SleepTimer.swift", "lineCoverage": 0.72},
                    ],
                },
            ]
        }
        failures = coverage.evaluate_report(
            report,
            min_coverage=80.0,
            required_modules=("PlaybackState.swift", "SleepTimer.swift", "Missing.swift"),
        )
        self.assertEqual(
            failures,
            [
                "[Wisimi.app] Missing.swift: missing from coverage report",
                "[Wisimi.app] SleepTimer.swift: line coverage 72.00% < 80%",
            ],
        )

    def test_evaluate_spm_codecov_filters_wisimicore_sources(self) -> None:
        codecov = {
            "data": [
                {
                    "files": [
                        {
                            "filename": "/repo/Packages/WisimiCore/Sources/WisimiCore/AIModelCatalog.swift",
                            "summary": {"lines": {"percent": 85.5}},
                        },
                        {
                            "filename": "/repo/Packages/WisimiCore/Tests/WisimiCoreTests/SomeTests.swift",
                            "summary": {"lines": {"percent": 10.0}},
                        },
                    ]
                }
            ]
        }
        self.assertEqual(
            coverage.evaluate_spm_codecov(codecov, min_coverage=80.0, required_modules=("AIModelCatalog.swift",)),
            [],
        )
        self.assertEqual(
            coverage.evaluate_spm_codecov(codecov, min_coverage=90.0, required_modules=("AIModelCatalog.swift",)),
            ["[WisimiCore] AIModelCatalog.swift: line coverage 85.50% < 90%"],
        )

    def test_main_spm_only_cli_exit_codes(self) -> None:
        codecov = {
            "data": [
                {
                    "files": [
                        {
                            "filename": f"/repo/Packages/WisimiCore/Sources/WisimiCore/{name}",
                            "summary": {"lines": {"percent": 88.0}},
                        }
                        for name in coverage.REQUIRED_CORE_PACKAGE_MODULES
                    ]
                }
            ]
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            json_path = Path(tmpdir) / "WisimiCore.json"
            json_path.write_text(json.dumps(codecov), encoding="utf-8")
            self.assertEqual(coverage.main(["--spm-only", "--spm-codecov", str(json_path)]), 0)

            codecov["data"][0]["files"][0]["summary"]["lines"]["percent"] = 75.0
            json_path.write_text(json.dumps(codecov), encoding="utf-8")
            self.assertEqual(coverage.main(["--spm-only", "--spm-codecov", str(json_path)]), 1)


if __name__ == "__main__":
    unittest.main()
