#!/usr/bin/env python3
"""Unit tests for scripts/check-pr-risk.py."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT_PATH = Path(__file__).with_name("check-pr-risk.py")
SPEC = importlib.util.spec_from_file_location("check_pr_risk", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
pr_risk = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = pr_risk
SPEC.loader.exec_module(pr_risk)


class CheckPRRiskTests(unittest.TestCase):
    def test_empty_diff_returns_low_with_no_triggers(self) -> None:
        report = pr_risk.classify_paths([])
        self.assertEqual(report.level, pr_risk.RiskLevel.LOW)
        self.assertEqual(report.triggered_paths, ())
        self.assertFalse(report.requires_ui_screenshot)
        self.assertEqual(report.total_paths, 0)

    def test_low_risk_paths_cover_tests_docs_changelog_and_markdown(self) -> None:
        report = pr_risk.classify_paths(
            [
                "WisimiTests/StateAndTimerTests.swift",
                "Packages/WisimiCore/Tests/WisimiCoreTests/HybridSubtitleAlignerTests.swift",
                "scripts/test_check_pr_risk.py",
                "docs/guide.md",
                "CHANGELOG.md",
                "README.md",
            ]
        )
        self.assertEqual(report.level, pr_risk.RiskLevel.LOW)
        self.assertEqual(report.total_paths, 6)
        self.assertFalse(report.requires_ui_screenshot)

    def test_agents_and_review_md_are_medium_while_other_md_is_low(self) -> None:
        for path in ("AGENTS.md", "REVIEW.md"):
            report = pr_risk.classify_paths([path])
            self.assertEqual(report.level, pr_risk.RiskLevel.MEDIUM, msg=path)
            self.assertEqual([entry.path for entry in report.triggered_paths], [path])

        readme_report = pr_risk.classify_paths(["README.md", "CONTRIBUTING.md"])
        self.assertEqual(readme_report.level, pr_risk.RiskLevel.LOW)

    def test_unmatched_paths_default_to_medium(self) -> None:
        report = pr_risk.classify_paths(["Makefile", "Wisimi/Features/Works/Networking/ASMRClient.swift"])
        self.assertEqual(report.level, pr_risk.RiskLevel.MEDIUM)
        self.assertEqual(
            [entry.path for entry in report.triggered_paths],
            ["Makefile", "Wisimi/Features/Works/Networking/ASMRClient.swift"],
        )

    def test_high_risk_paths_cover_build_ci_storage_credentials_player_subtitle_and_core_alignment(self) -> None:
        high_paths = [
            "Wisimi.xcodeproj/project.pbxproj",
            ".github/workflows/ios-ci.yml",
            "Packages/WisimiCore/Package.swift",
            "Wisimi/Shared/Storage/KeychainItem.swift",
            "Wisimi/Features/Works/LocalStorageHelper.swift",
            "Wisimi/Features/Works/Download/DownloadStore+Persistence.swift",
            "Wisimi/Features/AI/AICredentialStore.swift",
            "Wisimi/Features/Works/Player/PlaybackSnapshotStore.swift",
            "Wisimi/Features/Works/PlaybackSnapshotStoreHelper.swift",
            "Wisimi/Features/Works/Player/WorkAudioPlayer.swift",
            "Wisimi/Features/AI/Subtitle/AISubtitleStore.swift",
            "Packages/WisimiCore/Sources/WisimiCore/AcousticChunker.swift",
            "Packages/WisimiCore/Sources/WisimiCore/SileroVADEngine.swift",
            "Packages/WisimiCore/Sources/WisimiCore/HybridSubtitleAligner.swift",
            "Packages/WisimiCore/Sources/WisimiCore/HybridSubtitleAligner+Alignment.swift",
        ]
        for path in high_paths:
            report = pr_risk.classify_paths([path])
            self.assertEqual(report.level, pr_risk.RiskLevel.HIGH, msg=f"Expected High for {path}")
            self.assertEqual([entry.path for entry in report.triggered_paths], [path])

    def test_precedence_highest_risk_wins(self) -> None:
        medium_over_low = pr_risk.classify_paths(["README.md", "WisimiTests/TTSTests.swift", "Makefile"])
        self.assertEqual(medium_over_low.level, pr_risk.RiskLevel.MEDIUM)
        self.assertEqual([entry.path for entry in medium_over_low.triggered_paths], ["Makefile"])

        high_over_medium_and_low = pr_risk.classify_paths(
            [
                "README.md",
                "AGENTS.md",
                "Wisimi/Features/Works/Views/PlayerView.swift",
                "Wisimi/Features/AI/AICredentialStore.swift",
            ]
        )
        self.assertEqual(high_over_medium_and_low.level, pr_risk.RiskLevel.HIGH)
        self.assertEqual(
            [entry.path for entry in high_over_medium_and_low.triggered_paths],
            ["Wisimi/Features/AI/AICredentialStore.swift"],
        )
        self.assertTrue(high_over_medium_and_low.requires_ui_screenshot)
        self.assertEqual(
            high_over_medium_and_low.ui_view_paths,
            ("Wisimi/Features/Works/Views/PlayerView.swift",),
        )

    def test_ui_screenshot_flag_matches_both_ui_view_roots(self) -> None:
        report = pr_risk.classify_paths(
            [
                "Wisimi/Features/Works/Views/WorksGrid.swift",
                "Wisimi/Shared/UI/InfoCard.swift",
            ]
        )
        self.assertEqual(report.level, pr_risk.RiskLevel.MEDIUM)
        self.assertTrue(report.requires_ui_screenshot)
        self.assertEqual(
            report.ui_view_paths,
            ("Wisimi/Features/Works/Views/WorksGrid.swift", "Wisimi/Shared/UI/InfoCard.swift"),
        )
        self.assertIn(pr_risk.UI_SCREENSHOT_REQUIREMENT, report.requirements)

    def test_cli_outputs_stdout_and_appends_github_step_summary_with_exit_zero(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            summary_file = Path(tmpdir) / "summary.md"
            stdout = io.StringIO()
            with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": str(summary_file)}, clear=False):
                with contextlib.redirect_stdout(stdout):
                    rc = pr_risk.main(
                        [
                            "--paths",
                            "Wisimi/Features/Works/Views/PlayerView.swift",
                            ".github/workflows/ios-ci.yml",
                        ]
                    )

            self.assertEqual(rc, 0)
            out_text = stdout.getvalue()
            self.assertIn("PR Risk Level: High", out_text)
            self.assertIn("UI Screenshot Required (iPhone 16 Pro): Yes", out_text)
            self.assertIn(".github/workflows/ios-ci.yml", out_text)

            summary_text = summary_file.read_text(encoding="utf-8")
            self.assertIn("## PR Path Risk Classification", summary_text)
            self.assertIn("**Risk Level**: `High`", summary_text)
            self.assertIn("`.github/workflows/ios-ci.yml`", summary_text)
            self.assertIn("`Wisimi/Features/Works/Views/PlayerView.swift`", summary_text)


if __name__ == "__main__":
    unittest.main()
