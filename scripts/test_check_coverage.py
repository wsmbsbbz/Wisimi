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

    def test_evaluate_app_codecov_excludes_packages_and_tests(self) -> None:
        codecov = {
            "data": [
                {
                    "files": [
                        {
                            "filename": "/repo/Wisimi/Wisimi/Features/AI/AIProviderAccountStore.swift",
                            "summary": {"lines": {"percent": 88.75}},
                        },
                        {
                            "filename": "/repo/Wisimi/Packages/WisimiCore/Sources/WisimiCore/AIProviderModels.swift",
                            "summary": {"lines": {"percent": 10.0}},
                        },
                        {
                            "filename": "/repo/Wisimi/WisimiTests/AISubtitleTests.swift",
                            "summary": {"lines": {"percent": 5.0}},
                        },
                        {
                            "filename": "/repo/Wisimi/.build/DerivedDataTest/Generated.swift",
                            "summary": {"lines": {"percent": 0.0}},
                        },
                        {
                            "filename": "/repo/Wisimi/.worktrees/wsm-46/Packages/WisimiCore/Sources/WisimiCore/AIProviderModels.swift",
                            "summary": {"lines": {"percent": 12.0}},
                        },
                        {
                            "filename": "/repo/Wisimi/.worktrees/wsm-46/WisimiTests/AIProviderAccountStore.swift",
                            "summary": {"lines": {"percent": 1.0}},
                        },
                        {
                            "filename": "/repo/Wisimi/.worktrees/wsm-46/.build/DerivedDataTest/KeychainItem.swift",
                            "summary": {"lines": {"percent": 0.0}},
                        },
                    ]
                }
            ]
        }
        self.assertEqual(
            coverage.evaluate_app_codecov(
                codecov,
                min_coverage=80.0,
                required_modules=("AIProviderAccountStore.swift",),
            ),
            [],
        )
        self.assertEqual(
            coverage.evaluate_app_codecov(
                codecov,
                min_coverage=80.0,
                required_modules=("AIProviderAccountStore.swift", "AIProviderModels.swift"),
            ),
            ["[Wisimi.app] AIProviderModels.swift: missing from coverage report"],
        )

    def test_main_app_codecov_cli_exit_codes_and_flag_validation(self) -> None:
        app_codecov = {
            "data": [
                {
                    "files": [
                        {
                            "filename": f"/repo/Wisimi/Wisimi/Features/{name}",
                            "summary": {"lines": {"percent": 85.0}},
                        }
                        for name in coverage.REQUIRED_APP_MODULES
                    ]
                }
            ]
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            app_json = Path(tmpdir) / "WisimiApp.json"
            app_json.write_text(json.dumps(app_codecov), encoding="utf-8")
            self.assertEqual(coverage.main(["--app-codecov", str(app_json)]), 0)

            for entry in app_codecov["data"][0]["files"]:
                if entry["filename"].endswith("/AIProviderAccountStore.swift"):
                    entry["summary"]["lines"]["percent"] = 78.44
            app_json.write_text(json.dumps(app_codecov), encoding="utf-8")
            self.assertEqual(coverage.main(["--app-codecov", str(app_json)]), 1)

            with self.assertRaises(SystemExit):
                coverage.main(["dummy.xcresult", "--app-codecov", str(app_json)])
            with self.assertRaises(SystemExit):
                coverage.main(["--spm-only", "--app-codecov", str(app_json)])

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

    def test_repo_workflows_use_check_coverage_script_without_inline_coverage_logic(self) -> None:
        workflows_dir = Path(__file__).resolve().parent.parent / ".github" / "workflows"
        workflow_files = sorted(workflows_dir.glob("*.yml"))
        self.assertTrue(workflow_files, "Expected at least one workflow file under .github/workflows/")
        for workflow_path in workflow_files:
            content = workflow_path.read_text(encoding="utf-8")
            self.assertEqual(
                coverage.check_workflow_inline_coverage(workflow_path.name, content),
                [],
                msg=f"Workflow {workflow_path.name} violated inline coverage guardrail",
            )

    def test_check_workflow_inline_coverage_flags_pre_87cbe88_inline_xccov_fixture(self) -> None:
        # Real inline xccov coverage block extracted from pre-87cbe88 ios-ci.yml.
        legacy_workflow = """
        steps:
          - name: Run unit tests
            run: |
              SIM_ID=$(xcrun simctl list devices available iPhone --json | python3 -c 'import json,sys; devs=[d for r in json.load(sys.stdin)["devices"].values() for d in r if d.get("isAvailable")]; print(devs[0]["udid"])')
              xcodebuild test -enableCodeCoverage YES -resultBundlePath "$RUNNER_TEMP/TestResult.xcresult"
              xcrun xccov view --report --json "$RUNNER_TEMP/TestResult.xcresult" | python3 -c '
              import json, os, sys
              report = json.load(sys.stdin)
              files = {
                  os.path.basename(f["path"]): f["lineCoverage"]
                  for target in report.get("targets", [])
                  for f in target.get("files", [])
              }
              '
        """
        violations = coverage.check_workflow_inline_coverage("legacy-ci.yml", legacy_workflow)
        self.assertEqual(len(violations), 3)
        self.assertTrue(any("xcrun xccov" in item for item in violations))
        self.assertTrue(any("lineCoverage" in item for item in violations))
        self.assertTrue(any("-enableCodeCoverage YES" in item for item in violations))

    def test_check_workflow_inline_coverage_allows_simctl_python_and_flags_inline_codecov(self) -> None:
        valid_workflow = """
        steps:
          - name: Run tests
            run: |
              SIM_ID=$(xcrun simctl list devices available iPhone --json | python3 -c 'import json,sys; print(json.load(sys.stdin))')
              xcodebuild test -enableCodeCoverage YES
          - name: Coverage gate
            run: python3 scripts/check-coverage.py "$RUNNER_TEMP/TestResult.xcresult"
        """
        self.assertEqual(coverage.check_workflow_inline_coverage("valid.yml", valid_workflow), [])

        inline_codecov = """
        steps:
          - name: Inline codecov
            run: |
              python3 -c "import json; data = json.load(open('codecov.json')); print(REQUIRED_CORE_PACKAGE_MODULES)"
        """
        violations = coverage.check_workflow_inline_coverage("bad-codecov.yml", inline_codecov)
        self.assertEqual(len(violations), 1)
        self.assertIn("codecov", violations[0])
        self.assertIn("REQUIRED_CORE_PACKAGE_MODULES", violations[0])


if __name__ == "__main__":
    unittest.main()
