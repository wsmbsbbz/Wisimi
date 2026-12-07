#!/usr/bin/env python3
"""Unit tests for scripts/check-diff-guardrails.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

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


if __name__ == "__main__":
    unittest.main()
