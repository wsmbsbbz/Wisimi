#!/usr/bin/env python3
"""Unit tests for scripts/run-app-tests.py."""

from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import unittest

SCRIPT_PATH = Path(__file__).with_name("run-app-tests.py")
SPEC = importlib.util.spec_from_file_location("run_app_tests", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
runner = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = runner
SPEC.loader.exec_module(runner)


class RunAppTestsTests(unittest.TestCase):
    def test_select_simulator_prefers_booted_baseline_and_supports_override(self) -> None:
        payload = {
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.iOS-27-0": [
                    {"name": "iPhone 17", "udid": "U-17", "state": "Booted", "isAvailable": True},
                    {"name": "iPhone 17 Pro", "udid": "U-17P", "state": "Booted", "isAvailable": True},
                    {"name": "iPhone 16 Pro", "udid": "U-16P", "state": "Shutdown", "isAvailable": True},
                ]
            }
        }
        self.assertEqual(runner.select_simulator(payload), ("U-17P", "iPhone 17 Pro"))
        payload["devices"]["com.apple.CoreSimulator.SimRuntime.iOS-27-0"][1]["state"] = "Shutdown"
        self.assertEqual(runner.select_simulator(payload), ("U-16P", "iPhone 16 Pro"))
        self.assertEqual(runner.select_simulator(payload, override="U-17P"), ("U-17P", "iPhone 17 Pro"))
        with self.assertRaises(RuntimeError):
            runner.select_simulator(payload, override="iPhone 99")

    def test_parse_test_run_output_handles_pass_fail_and_crash(self) -> None:
        passed_out = "◇ Test run started.\n✔ Test run with 105 tests in 10 suites passed after 10.2 seconds.\n"
        ok, summary, failures = runner.parse_test_run_output(passed_out)
        self.assertTrue(ok)
        self.assertIn("105 tests", summary)
        self.assertEqual(failures, [])

        failed_out = (
            "\x1b[31m✘ Test foo() recorded an issue at AISubtitleTests.swift:1097:13: "
            "Expectation failed: msg.contains(\"API Key\")\x1b[0m\r\n"
            "✘ Test run with 105 tests in 10 suites failed after 10.736 seconds with 1 issue.\r\n"
        )
        ok, summary, failures = runner.parse_test_run_output(failed_out)
        self.assertFalse(ok)
        self.assertIn("failed", summary)
        self.assertTrue(any("AISubtitleTests.swift:1097:13" in line for line in failures))

        zero_out = "✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.\n"
        ok, summary, _ = runner.parse_test_run_output(zero_out)
        self.assertFalse(ok)
        self.assertIn("Zero tests", summary)

        crash_out = "dyld: Library not loaded\n"
        ok, summary, _ = runner.parse_test_run_output(crash_out)
        self.assertFalse(ok)
        self.assertIn("Missing", summary)

    def test_build_launch_env_sets_injection_and_profile_paths(self) -> None:
        env = runner.build_launch_env(
            {"PATH": "/usr/bin"},
            "/Applications/Xcode-beta.app/Contents/Developer",
            Path("/repo/.build/DerivedDataTest/Build/Products/Debug-iphonesimulator"),
            Path("/repo/.build/DerivedDataTest/Build/Products/Debug-iphonesimulator/Wisimi.app"),
            Path("/repo/.build/DerivedDataTest/Build/Products/Debug-iphonesimulator/Wisimi.app/PlugIns/WisimiTests.xctest"),
            Path("/tmp/wisimi.profraw"),
        )
        self.assertTrue(env["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"].endswith("libXCTestBundleInject.dylib"))
        self.assertIn("PackageFrameworks", env["SIMCTL_CHILD_DYLD_FRAMEWORK_PATH"])
        self.assertEqual(env["SIMCTL_CHILD_LLVM_PROFILE_FILE"], "/tmp/wisimi.profraw")
        self.assertEqual(env["PATH"], "/usr/bin")


if __name__ == "__main__":
    unittest.main()
