#!/usr/bin/env python3
"""Run WisimiTests hosted in Wisimi.app via simctl launch and export llvm-cov JSON.

Bypasses `xcodebuild test`'s DTServiceHubClient stall on Xcode 27 beta / iOS 27.0
while running the real WisimiTests.xctest bundle inside the simulator app host.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
import tempfile
import time

DEFAULT_PREFERRED_SIMS = ("iPhone 16 Pro", "iPhone 17 Pro")
RE_ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
RE_PASS_SUMMARY = re.compile(r"✔ Test run with (\d+) tests? in (\d+) suites? passed after ([0-9.]+) seconds\.")
RE_FAIL_SUMMARY = re.compile(r"✘ Test run with (\d+) tests? in (\d+) suites? failed after ([0-9.]+) seconds")


def select_simulator(simctl_payload: dict, override: str = "") -> tuple[str, str]:
    devices = [
        device
        for runtime_devices in simctl_payload.get("devices", {}).values()
        for device in runtime_devices
        if device.get("isAvailable")
    ]
    if not devices:
        raise RuntimeError("No available iPhone simulator found")

    cleaned_override = override.strip()
    if cleaned_override:
        prefs = (cleaned_override,)
        matches = [
            device
            for name in prefs
            for device in devices
            if device.get("name") == name or device.get("udid") == name
        ]
        if not matches:
            raise RuntimeError(f"Requested simulator '{cleaned_override}' not found")
    else:
        matches = [device for name in DEFAULT_PREFERRED_SIMS for device in devices if device.get("name") == name]
        if not matches:
            matches = devices

    booted = [device for device in matches if device.get("state") == "Booted"]
    picked = (booted or matches)[0]
    return str(picked["udid"]), str(picked["name"])


def build_launch_env(
    base_env: dict[str, str],
    developer_dir: str,
    products_dir: Path,
    app_path: Path,
    test_bundle_path: Path,
    profraw_path: Path,
) -> dict[str, str]:
    sim_dev = Path(developer_dir) / "Platforms" / "iPhoneSimulator.platform" / "Developer"
    env = dict(base_env)
    env["SIMCTL_CHILD_DYLD_INSERT_LIBRARIES"] = str(sim_dev / "usr" / "lib" / "libXCTestBundleInject.dylib")
    env["SIMCTL_CHILD_DYLD_FRAMEWORK_PATH"] = ":".join(
        [
            str(sim_dev / "Library" / "Frameworks"),
            str(sim_dev / "Library" / "PrivateFrameworks"),
            str(products_dir / "PackageFrameworks"),
            str(app_path / "Frameworks"),
        ]
    )
    env["SIMCTL_CHILD_DYLD_LIBRARY_PATH"] = ":".join(
        [
            str(sim_dev / "usr" / "lib"),
            str(app_path),
        ]
    )
    env["SIMCTL_CHILD_XCInjectBundleInto"] = str(app_path / "Wisimi")
    env["SIMCTL_CHILD_XCInjectBundle"] = str(test_bundle_path)
    env["SIMCTL_CHILD_XCTestBundlePath"] = str(test_bundle_path)
    env["SIMCTL_CHILD_LLVM_PROFILE_FILE"] = str(profraw_path)
    return env


def parse_test_run_output(raw_output: str) -> tuple[bool, str, list[str]]:
    clean = RE_ANSI.sub("", raw_output).replace("\r\n", "\n").replace("\r", "\n")
    lines = clean.splitlines()
    failure_lines = [
        line.strip()
        for line in lines
        if "✘" in line or "recorded an issue" in line or "Expectation failed" in line
    ]
    fail_match = None
    pass_match = None
    for line in lines:
        if matched := RE_FAIL_SUMMARY.search(line):
            fail_match = matched
        elif matched := RE_PASS_SUMMARY.search(line):
            pass_match = matched

    if fail_match is not None:
        return False, fail_match.group(0), failure_lines
    if pass_match is not None and int(pass_match.group(1)) == 0:
        return False, f"Zero tests executed ({pass_match.group(0)})", failure_lines
    if pass_match is not None and not failure_lines:
        return True, pass_match.group(0), []
    if pass_match is not None:
        return False, pass_match.group(0), failure_lines
    return False, "Missing Swift Testing completion summary (app may have crashed before finishing).", failure_lines


def _resolve_instrumented_binary(app_path: Path) -> Path:
    debug_dylib = app_path / "Wisimi.debug.dylib"
    if debug_dylib.is_file():
        return debug_dylib
    return app_path / "Wisimi"


def _ensure_booted(sim_id: str) -> None:
    subprocess.run(["xcrun", "simctl", "boot", sim_id], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
    subprocess.run(["xcrun", "simctl", "bootstatus", sim_id, "-b"], check=True)


def run_app_tests(
    *,
    derived_data: Path,
    output_json: Path,
    sim_device: str = "",
    skip_build: bool = False,
    timeout_seconds: int = 120,
    arch: str = "",
) -> int:
    sim_payload = json.loads(
        subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "iPhone", "-j"], text=True)
    )
    sim_id, sim_name = select_simulator(sim_payload, override=sim_device)
    print(f"Target Simulator: {sim_name} ({sim_id})")

    t0 = time.monotonic()
    if not skip_build:
        build_cmd = [
            "xcodebuild",
            "build-for-testing",
            "-project",
            "Wisimi.xcodeproj",
            "-scheme",
            "Wisimi",
            "-destination",
            f"id={sim_id}",
            "-derivedDataPath",
            str(derived_data),
            "-enableCodeCoverage",
            "YES",
            "CODE_SIGNING_ALLOWED=NO",
            "CODE_SIGNING_REQUIRED=NO",
            "CODE_SIGN_IDENTITY=",
        ]
        subprocess.run(build_cmd, check=True)
        print(f"Build-for-testing finished in {time.monotonic() - t0:.1f}s")

    products_dir = derived_data / "Build" / "Products" / "Debug-iphonesimulator"
    app_path = products_dir / "Wisimi.app"
    test_bundle_path = app_path / "PlugIns" / "WisimiTests.xctest"
    if not app_path.is_dir() or not test_bundle_path.is_dir():
        print(f"Missing built app or test bundle under {products_dir}", file=sys.stderr)
        return 1

    with open(app_path / "Info.plist", "rb") as fh:
        bundle_id = str(plistlib.load(fh)["CFBundleIdentifier"])

    _ensure_booted(sim_id)
    subprocess.run(["xcrun", "simctl", "install", sim_id, str(app_path)], check=True)

    developer_dir = subprocess.check_output(["xcode-select", "-p"], text=True).strip()
    target_arch = arch.strip() or ("arm64" if platform.machine() == "arm64" else "x86_64")

    with tempfile.TemporaryDirectory(prefix="wisimi-app-cov-") as tmpdir:
        profraw_path = Path(tmpdir) / "wisimi.profraw"
        profdata_path = Path(tmpdir) / "wisimi.profdata"
        env = build_launch_env(
            dict(os.environ),
            developer_dir,
            products_dir.resolve(),
            app_path.resolve(),
            test_bundle_path.resolve(),
            profraw_path.resolve(),
        )
        launch_start = time.monotonic()
        try:
            proc = subprocess.run(
                [
                    "xcrun",
                    "simctl",
                    "launch",
                    "--console-pty",
                    "--terminate-running-process",
                    sim_id,
                    bundle_id,
                    "-XCTest",
                    "All",
                ],
                env=env,
                capture_output=True,
                text=True,
                errors="replace",
                timeout=timeout_seconds,
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            subprocess.run(
                ["xcrun", "simctl", "terminate", sim_id, bundle_id],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            print(f"Hosted WisimiTests timed out after {timeout_seconds}s", file=sys.stderr)
            out_chunk = exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            err_chunk = exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
            tail = "\n".join(f"{out_chunk}\n{err_chunk}".splitlines()[-40:]).strip()
            if tail:
                print(tail, file=sys.stderr)
            return 124

        elapsed = time.monotonic() - launch_start
        combined_output = f"{proc.stdout}\n{proc.stderr}"
        if proc.returncode != 0:
            print(f"simctl launch exited with status {proc.returncode} after {elapsed:.1f}s", file=sys.stderr)
            tail = "\n".join(combined_output.splitlines()[-40:])
            if tail:
                print(tail, file=sys.stderr)
            return proc.returncode

        passed, summary, failure_lines = parse_test_run_output(combined_output)
        print(f"{summary} (host elapsed {elapsed:.1f}s)")
        if not passed:
            for line in failure_lines:
                print(line, file=sys.stderr)
            if not failure_lines:
                tail = "\n".join(combined_output.splitlines()[-40:])
                if tail:
                    print(tail, file=sys.stderr)
            return 1

        if not profraw_path.is_file() or profraw_path.stat().st_size == 0:
            print(f"Coverage profile was not generated at {profraw_path}", file=sys.stderr)
            return 1

        subprocess.run(
            ["xcrun", "llvm-profdata", "merge", "-sparse", str(profraw_path), "-o", str(profdata_path)],
            check=True,
        )
        binary_path = _resolve_instrumented_binary(app_path.resolve())
        exported = subprocess.check_output(
            [
                "xcrun",
                "llvm-cov",
                "export",
                f"-arch={target_arch}",
                str(binary_path),
                f"-instr-profile={profdata_path}",
            ],
            text=True,
        )
        output_json.parent.mkdir(parents=True, exist_ok=True)
        output_json.write_text(exported, encoding="utf-8")
        print(f"Exported Wisimi.app coverage JSON: {output_json}")
        return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Build and run WisimiTests inside the iOS Simulator via simctl launch with llvm-cov export."
    )
    parser.add_argument(
        "--derived-data",
        default=".build/DerivedDataTest",
        help="DerivedData path for xcodebuild build-for-testing (default: .build/DerivedDataTest)",
    )
    parser.add_argument(
        "--output",
        default=".build/coverage/WisimiApp.json",
        help="Output path for exported llvm-cov JSON (default: .build/coverage/WisimiApp.json)",
    )
    parser.add_argument(
        "--sim-device",
        default=os.environ.get("SIM_DEVICE", ""),
        help="Optional simulator name or UDID override (defaults to SIM_DEVICE or 6.3-inch Pro)",
    )
    parser.add_argument(
        "--skip-build",
        action="store_true",
        help="Reuse existing build artifacts in --derived-data instead of running build-for-testing",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=120,
        help="Timeout in seconds for simctl launch test execution (default: 120)",
    )
    parser.add_argument(
        "--arch",
        default="",
        help="Architecture slice for llvm-cov export (defaults to host machine arch)",
    )
    args = parser.parse_args(argv)
    return run_app_tests(
        derived_data=Path(args.derived_data),
        output_json=Path(args.output),
        sim_device=args.sim_device,
        skip_build=args.skip_build,
        timeout_seconds=args.timeout,
        arch=args.arch,
    )


if __name__ == "__main__":
    raise SystemExit(main())
