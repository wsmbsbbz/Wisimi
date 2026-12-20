#!/usr/bin/env python3
"""Unit tests for scripts/check-diff-guardrails.py."""

from __future__ import annotations

import contextlib
import importlib.util
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

SCRIPT_PATH = Path(__file__).with_name("check-diff-guardrails.py")
SPEC = importlib.util.spec_from_file_location("check_diff_guardrails", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
guardrails = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = guardrails
SPEC.loader.exec_module(guardrails)


def make_diff(path: str, added_lines: list[str], start_line: int = 10) -> str:
    body = "\n".join(f"+{line}" for line in added_lines)
    return (
        f"diff --git a/{path} b/{path}\n"
        "index 1111111..2222222 100644\n"
        f"--- a/{path}\n"
        f"+++ b/{path}\n"
        f"@@ -1,0 +{start_line},{len(added_lines)} @@\n"
        f"{body}\n"
    )


class CheckDiffGuardrailsTests(unittest.TestCase):
    def test_blocks_view_singleton_and_timer_and_try(self) -> None:
        diff = make_diff(
            "Wisimi/Features/Works/Views/SampleView.swift",
            [
                "let store = DownloadStore.shared",
                "try? await Task.sleep(for: .seconds(1))",
            ],
            start_line=25,
        )
        violations = guardrails.evaluate_unified_diff(diff)
        rules = {v.rule for v in violations}
        self.assertEqual(rules, {"no-new-view-singleton", "no-new-view-sleep-or-timer", "no-new-silent-try"})
        self.assertEqual([v.line for v in violations], [25, 26, 26])

    def test_blocks_unchecked_sendable_and_swiftlint_disable_and_userdefaults(self) -> None:
        diff = make_diff(
            "Wisimi/Features/Works/Player/SampleHelper.swift",
            [
                "final class Box: @unchecked Sendable {}",
                "// swiftlint:disable:next force_try",
                'UserDefaults.standard.set(true, forKey: "flag")',
            ],
        )
        violations = guardrails.evaluate_unified_diff(diff)
        rules = {v.rule for v in violations}
        self.assertEqual(
            rules,
            {"no-new-unchecked-sendable", "no-new-swiftlint-disable", "no-new-raw-userdefaults"},
        )

    def test_allows_defer_cleanup_and_comments_and_preferences_store(self) -> None:
        diff = "\n".join(
            [
                make_diff(
                    "Wisimi/Features/Works/Download/SampleStore.swift",
                    [
                        "defer { try? files.removeItem(at: staging) }",
                        "// Explain why try? or @unchecked Sendable is avoided here.",
                    ],
                ),
                make_diff(
                    "Wisimi/Features/AI/AISubtitlePreferences.swift",
                    ['UserDefaults.standard.string(forKey: "key")'],
                ),
                make_diff(
                    "WisimiTests/SampleTests.swift",
                    [
                        "let value = try? decoder.decode(Item.self, from: data)",
                        "final class TestStub: @unchecked Sendable {}",
                    ],
                ),
            ]
        )
        violations = guardrails.evaluate_unified_diff(diff)
        self.assertEqual(violations, [])

    def test_blocks_swiftlint_disable_even_in_tests(self) -> None:
        diff = make_diff(
            "WisimiTests/SampleTests.swift",
            ["// swiftlint:disable force_cast"],
        )
        violations = guardrails.evaluate_unified_diff(diff)
        self.assertEqual([v.rule for v in violations], ["no-new-swiftlint-disable"])

    def test_ignores_deleted_lines(self) -> None:
        diff = (
            "diff --git a/Wisimi/Features/Works/Views/SampleView.swift b/Wisimi/Features/Works/Views/SampleView.swift\n"
            "--- a/Wisimi/Features/Works/Views/SampleView.swift\n"
            "+++ b/Wisimi/Features/Works/Views/SampleView.swift\n"
            "@@ -10,2 +10,1 @@\n"
            "-let old = DownloadStore.shared\n"
            "+let clean = true\n"
        )
        self.assertEqual(guardrails.evaluate_unified_diff(diff), [])

    def test_evaluate_paths_checks_untracked_file(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            target = root / "Wisimi/Features/Works/Views"
            target.mkdir(parents=True)
            file_path = target / "NewView.swift"
            file_path.write_text("let x = DownloadStore.shared\n", encoding="utf-8")
            old_cwd = Path.cwd()
            try:
                import os

                os.chdir(root)
                violations = guardrails.evaluate_paths(["Wisimi/Features/Works/Views/NewView.swift"])
            finally:
                os.chdir(old_cwd)
            self.assertEqual([v.rule for v in violations], ["no-new-view-singleton"])

    def test_blocks_observable_object_in_prod_but_allows_observable_and_comments_and_tests(self) -> None:
        diff = "\n".join(
            [
                make_diff(
                    "Wisimi/Features/Works/Player/SampleState.swift",
                    [
                        "final class SampleState: ObservableObject {",
                        "    @Published var value = 0",
                        "// Migrate away from ObservableObject and @Published",
                    ],
                ),
                make_diff(
                    "Wisimi/Features/Works/Views/SampleView.swift",
                    [
                        "@StateObject private var legacy = SampleState()",
                        "@ObservedObject var injected: SampleState",
                        "@State private var modern = ModernState()",
                    ],
                ),
                make_diff(
                    "WisimiTests/LegacyTestHelper.swift",
                    [
                        "final class TestObservableStub: ObservableObject { @Published var flag = false }",
                    ],
                ),
            ]
        )
        violations = guardrails.evaluate_unified_diff(diff)
        self.assertEqual(
            [(v.path, v.line, v.rule) for v in violations],
            [
                ("Wisimi/Features/Works/Player/SampleState.swift", 10, "no-new-observable-object"),
                ("Wisimi/Features/Works/Player/SampleState.swift", 11, "no-new-observable-object"),
                ("Wisimi/Features/Works/Views/SampleView.swift", 10, "no-new-observable-object"),
                ("Wisimi/Features/Works/Views/SampleView.swift", 11, "no-new-observable-object"),
            ],
        )

    def test_blocks_silent_try_in_player_narration_and_networking(self) -> None:
        diff = "\n".join(
            [
                make_diff("Wisimi/Features/Works/Player/PlayerHelper.swift", ["let x = try? load()"]),
                make_diff("Wisimi/Features/AI/Narration/TTSHelper.swift", ["let y = try? synth()"]),
                make_diff("Wisimi/Features/Works/Networking/NetHelper.swift", ["let z = try? fetch()"]),
            ]
        )
        violations = guardrails.evaluate_unified_diff(diff)
        self.assertEqual(
            [(v.path, v.rule) for v in violations],
            [
                ("Wisimi/Features/Works/Player/PlayerHelper.swift", "no-new-silent-try"),
                ("Wisimi/Features/AI/Narration/TTSHelper.swift", "no-new-silent-try"),
                ("Wisimi/Features/Works/Networking/NetHelper.swift", "no-new-silent-try"),
            ],
        )

    def test_ignores_block_comments_and_multiline_strings_but_flags_code_after(self) -> None:
        diff = make_diff(
            "Wisimi/Features/Works/Player/CommentAndString.swift",
            [
                "let ok = 1 /* try? ignored() */",
                "/*",
                " try? ignoredInBlockComment()",
                " /* nested @unchecked Sendable */",
                "*/ let real = try? caughtAfterBlock()",
                'let prompt = """',
                "Example: try? insideMultilineString() and ObservableObject",
                "// swiftlint:disable force_try inside string",
                '"""',
                "let realAfterString = try? caughtAfterMultiline()",
                "/* swiftlint:disable force_cast */",
            ],
            start_line=1,
        )
        violations = guardrails.evaluate_unified_diff(diff)
        self.assertEqual(
            [(v.line, v.rule) for v in violations],
            [
                (5, "no-new-silent-try"),
                (10, "no-new-silent-try"),
                (11, "no-new-swiftlint-disable"),
            ],
        )


    def test_evaluate_state_machine_cochange_flags_all_scopes_and_excludes_debug_files(self) -> None:
        violations = guardrails.evaluate_state_machine_test_cochange(
            [
                "Wisimi/Features/Works/State/WorksPageState.swift",
                "Wisimi/Features/Works/Player/WorkAudioPlayer+Queue.swift",
                "Wisimi/Features/Works/Player/WorkAudioPlayer+DebugChecks.swift",
                "Wisimi/Features/Works/Download/DownloadStore+Execution.swift",
                "Wisimi/Features/Works/Download/DownloadStore+DebugFixtures.swift",
                "Wisimi/Features/AI/Subtitle/AISubtitleStore+Execution.swift",
                "Wisimi/Features/AI/Subtitle/AISubtitleBackgroundCoordinator.swift",
                "Wisimi/Features/AI/Subtitle/BackgroundAIRequestTransport.swift",
                "Wisimi/Features/AI/Narration/TTSCoordinator.swift",
                "Wisimi/Features/AI/AIProviderAccountStore.swift",
                "Packages/WisimiCore/Sources/WisimiCore/DownloadQueueCore.swift",
            ]
        )
        self.assertEqual(
            {(v.path, v.rule, v.severity) for v in violations},
            {
                ("Wisimi/Features/AI/AIProviderAccountStore.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/AI/Narration/TTSCoordinator.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/AI/Subtitle/AISubtitleBackgroundCoordinator.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/AI/Subtitle/AISubtitleStore+Execution.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/AI/Subtitle/BackgroundAIRequestTransport.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/Works/Download/DownloadStore+Execution.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/Works/Player/WorkAudioPlayer+Queue.swift", "core-state-machine-tests", "error"),
                ("Wisimi/Features/Works/State/WorksPageState.swift", "core-state-machine-tests", "error"),
                ("Packages/WisimiCore/Sources/WisimiCore/DownloadQueueCore.swift", "core-state-machine-tests", "error"),
            },
        )

    def test_debug_checks_and_debug_fixtures_never_trigger_cochange(self) -> None:
        violations = guardrails.evaluate_state_machine_test_cochange(
            [
                "Wisimi/Features/Works/Player/WorkAudioPlayer+DebugChecks.swift",
                "Wisimi/Features/Works/Download/DownloadStore+DebugFixtures.swift",
            ]
        )
        self.assertEqual(violations, [])

    def test_package_aware_test_pairing(self) -> None:
        # Cross-package mismatch: app state machine with only WisimiCore test still fails.
        mismatch = guardrails.evaluate_state_machine_test_cochange(
            [
                "Wisimi/Features/Works/Player/WorkAudioPlayer.swift",
                "Packages/WisimiCore/Tests/WisimiCoreTests/DownloadQueueCoreTests.swift",
            ]
        )
        self.assertEqual([(v.path, v.rule) for v in mismatch], [("Wisimi/Features/Works/Player/WorkAudioPlayer.swift", "core-state-machine-tests")])

        # Non-Swift file in WisimiTests does not satisfy test co-change.
        non_swift_test = guardrails.evaluate_state_machine_test_cochange(
            [
                "Wisimi/Features/Works/Player/WorkAudioPlayer.swift",
                "WisimiTests/.swiftlint.yml",
            ]
        )
        self.assertEqual([v.path for v in non_swift_test], ["Wisimi/Features/Works/Player/WorkAudioPlayer.swift"])

        # App state machine paired with WisimiTests passes.
        self.assertEqual(
            guardrails.evaluate_state_machine_test_cochange(
                [
                    "Wisimi/Features/Works/Player/SubtitleTrackController.swift",
                    "WisimiTests/AudioPlayerIntegrationTests.swift",
                ]
            ),
            [],
        )

        # WisimiCore state machine passes with either Packages/WisimiCore/Tests or WisimiTests.
        self.assertEqual(
            guardrails.evaluate_state_machine_test_cochange(
                [
                    "Packages/WisimiCore/Sources/WisimiCore/AISubtitleQueueState.swift",
                    "Packages/WisimiCore/Tests/WisimiCoreTests/AISubtitleQueueStateTests.swift",
                ]
            ),
            [],
        )
        self.assertEqual(
            guardrails.evaluate_state_machine_test_cochange(
                [
                    "Packages/WisimiCore/Sources/WisimiCore/PlayerTimelineIndex.swift",
                    "WisimiTests/PlaybackQueueTests.swift",
                ]
            ),
            [],
        )

    def test_cli_cochange_fails_on_branch_or_diff_file_and_warns_on_staged(self) -> None:
        diff = make_diff("Wisimi/Features/Works/Player/WorkAudioPlayer.swift", ["let ok = 1"])

        with tempfile.TemporaryDirectory() as tmpdir:
            diff_path = Path(tmpdir) / "change.diff"
            diff_path.write_text(diff, encoding="utf-8")

            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                rc = guardrails.main(["--diff-file", str(diff_path)])
            self.assertEqual(rc, 1)
            self.assertIn("error: [core-state-machine-tests]", stderr.getvalue())

        with mock.patch.object(guardrails, "_run_git", return_value=diff):
            stderr_base = io.StringIO()
            with contextlib.redirect_stderr(stderr_base):
                rc_base = guardrails.main(["--base", "origin/main"])
            self.assertEqual(rc_base, 1)
            self.assertIn("error: [core-state-machine-tests]", stderr_base.getvalue())

            stderr_staged = io.StringIO()
            with contextlib.redirect_stderr(stderr_staged):
                rc_staged = guardrails.main(["--staged"])
            self.assertEqual(rc_staged, 0)
            self.assertIn("warning: [core-state-machine-tests]", stderr_staged.getvalue())

        # Added-line errors still fail on --staged even when co-change is warning-only.
        bad_diff = make_diff("Wisimi/Features/Works/Player/WorkAudioPlayer.swift", ["let bad = try? load()"])
        with mock.patch.object(guardrails, "_run_git", return_value=bad_diff):
            stderr_both = io.StringIO()
            with contextlib.redirect_stderr(stderr_both):
                rc_both = guardrails.main(["--staged"])
            self.assertEqual(rc_both, 1)
            self.assertIn("warning: [core-state-machine-tests]", stderr_both.getvalue())
            self.assertIn("error: [no-new-silent-try]", stderr_both.getvalue())


if __name__ == "__main__":
    unittest.main()
