.PHONY: test test-app test-app-local build-release ci lint snap snap-suite smoke-device pull-crash release

PYTHON ?= python3
SCREEN ?= player
SIM_DEVICE ?=
SNAP_DELAY ?= 7
SNAP_DIR := .build/snap
DERIVED_SIM := .build/DerivedDataSim
DERIVED_TEST := .build/DerivedDataTest
DERIVED_RELEASE := .build/DerivedDataRelease
TEST_RESULT := .build/TestResult.xcresult
CRASH_DIR := .build/crashes
DEVICE_UDID ?=
IPS ?=
VERSION ?=
DRY_RUN ?= 0

test:
	swift test --package-path Packages/WisimiCore --enable-code-coverage
	SPM_CODECOV="$$(swift test --package-path Packages/WisimiCore --show-codecov-path)" && \
		$(PYTHON) scripts/check-coverage.py --spm-only --spm-codecov "$$SPM_CODECOV"

test-app:
	@set -euo pipefail; \
	rm -rf "$(TEST_RESULT)"; \
	SIM_ID=$$(SIM_DEVICE="$(SIM_DEVICE)" $(PYTHON) -c 'import json,os,subprocess,sys; data=json.loads(subprocess.check_output(["xcrun","simctl","list","devices","available","iPhone","-j"],text=True)); devs=[d for r in data.get("devices",{}).values() for d in r if d.get("isAvailable")]; override=os.environ.get("SIM_DEVICE","").strip(); prefs=[override] if override else ["iPhone 16 Pro","iPhone 17 Pro"]; matches=[d for name in prefs for d in devs if d.get("name")==name]; booted=[d for d in matches if d.get("state")=="Booted"]; pick=(booted or matches or devs)[0] if (booted or matches or devs) else None; sys.exit("No available iPhone simulator found") if not pick else print(pick["udid"])'); \
	swift test --package-path Packages/WisimiCore --enable-code-coverage; \
	SPM_CODECOV="$$(swift test --package-path Packages/WisimiCore --show-codecov-path)"; \
	xcodebuild test \
		-project Wisimi.xcodeproj \
		-scheme Wisimi \
		-destination "id=$$SIM_ID" \
		-derivedDataPath "$(DERIVED_TEST)" \
		-parallel-testing-enabled NO \
		-enableCodeCoverage YES \
		-resultBundlePath "$(TEST_RESULT)" \
		CODE_SIGNING_ALLOWED=NO \
		CODE_SIGNING_REQUIRED=NO \
		CODE_SIGN_IDENTITY=""; \
	$(PYTHON) scripts/check-coverage.py "$(TEST_RESULT)" --spm-codecov "$$SPM_CODECOV"

test-app-local:
	@set -euo pipefail; \
	APP_CODECOV=".build/coverage/WisimiApp.json"; \
	swift test --package-path Packages/WisimiCore --enable-code-coverage; \
	SPM_CODECOV="$$(swift test --package-path Packages/WisimiCore --show-codecov-path)"; \
	$(PYTHON) scripts/run-app-tests.py --derived-data "$(DERIVED_TEST)" --sim-device "$(SIM_DEVICE)" --output "$$APP_CODECOV"; \
	$(PYTHON) scripts/check-coverage.py --app-codecov "$$APP_CODECOV" --spm-codecov "$$SPM_CODECOV"

build-release:
	xcodebuild build \
		-project Wisimi.xcodeproj \
		-scheme Wisimi \
		-configuration Release \
		-sdk iphoneos \
		-destination 'generic/platform=iOS' \
		-derivedDataPath "$(DERIVED_RELEASE)" \
		CODE_SIGNING_ALLOWED=NO \
		CODE_SIGNING_REQUIRED=NO \
		CODE_SIGN_IDENTITY=""

ci: lint test-app build-release

lint:
	swiftlint lint --strict --quiet
	swiftformat Wisimi WisimiTests Packages/WisimiCore/Sources Packages/WisimiCore/Tests --lint
	$(PYTHON) -m unittest discover -s scripts -p "test_*.py"
	$(PYTHON) scripts/check-diff-guardrails.py --auto
	$(PYTHON) scripts/check-pr-risk.py --auto

snap:
	@set -euo pipefail; \
	mkdir -p "$(SNAP_DIR)"; \
	PICKED=$$(SIM_DEVICE="$(SIM_DEVICE)" /usr/bin/python3 -c 'import json,os,subprocess,sys; data=json.loads(subprocess.check_output(["xcrun","simctl","list","devices","available","-j"],text=True)); devs=[d for r in data.get("devices",{}).values() for d in r if d.get("isAvailable")]; override=os.environ.get("SIM_DEVICE","").strip(); prefs=[override] if override else ["iPhone 16 Pro","iPhone 17 Pro"]; matches=[d for name in prefs for d in devs if d.get("name")==name]; booted=[d for d in matches if d.get("state")=="Booted"]; pick=(booted or matches)[0] if (booted or matches) else None; sys.exit("No 6.3-inch Pro simulator found") if not pick else print(pick["udid"]+"|"+pick["name"])'); \
	UDID="$${PICKED%%|*}"; \
	NAME="$${PICKED#*|}"; \
	echo "Target Simulator: $$NAME ($$UDID)"; \
	xcrun simctl boot "$$UDID" >/dev/null 2>&1 || true; \
	xcrun simctl bootstatus "$$UDID" -b; \
	xcodebuild build -project Wisimi.xcodeproj -scheme Wisimi -configuration Debug -destination "id=$$UDID" -derivedDataPath "$(DERIVED_SIM)" CODE_SIGNING_ALLOWED=NO >/dev/null; \
	APP_PATH="$(DERIVED_SIM)/Build/Products/Debug-iphonesimulator/Wisimi.app"; \
	BUNDLE_ID=$$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$$APP_PATH/Info.plist"); \
	xcrun simctl install "$$UDID" "$$APP_PATH"; \
	xcrun simctl terminate "$$UDID" "$$BUNDLE_ID" >/dev/null 2>&1 || true; \
	SIMCTL_CHILD_WISIMI_DEBUG_SCREEN="$(SCREEN)" xcrun simctl launch "$$UDID" "$$BUNDLE_ID" >/dev/null; \
	sleep "$(SNAP_DELAY)"; \
	xcrun simctl io "$$UDID" screenshot "$(SNAP_DIR)/$(SCREEN).png"; \
	echo "Saved screenshot: $(SNAP_DIR)/$(SCREEN).png"

snap-suite:
	@set -euo pipefail; \
	mkdir -p "$(SNAP_DIR)"; \
	PICKED=$$(SIM_DEVICE="$(SIM_DEVICE)" $(PYTHON) -c 'import json,os,subprocess,sys; data=json.loads(subprocess.check_output(["xcrun","simctl","list","devices","available","-j"],text=True)); devs=[d for r in data.get("devices",{}).values() for d in r if d.get("isAvailable")]; override=os.environ.get("SIM_DEVICE","").strip(); prefs=[override] if override else ["iPhone 16 Pro","iPhone 17 Pro"]; matches=[d for name in prefs for d in devs if d.get("name")==name]; booted=[d for d in matches if d.get("state")=="Booted"]; pick=(booted or matches)[0] if (booted or matches) else None; sys.exit("No 6.3-inch Pro simulator found") if not pick else print(pick["udid"]+"|"+pick["name"])'); \
	UDID="$${PICKED%%|*}"; \
	NAME="$${PICKED#*|}"; \
	echo "Target Simulator: $$NAME ($$UDID)"; \
	xcrun simctl boot "$$UDID" >/dev/null 2>&1 || true; \
	xcrun simctl bootstatus "$$UDID" -b; \
	xcodebuild build -project Wisimi.xcodeproj -scheme Wisimi -configuration Debug -destination "id=$$UDID" -derivedDataPath "$(DERIVED_SIM)" CODE_SIGNING_ALLOWED=NO >/dev/null; \
	APP_PATH="$(DERIVED_SIM)/Build/Products/Debug-iphonesimulator/Wisimi.app"; \
	BUNDLE_ID=$$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$$APP_PATH/Info.plist"); \
	xcrun simctl install "$$UDID" "$$APP_PATH"; \
	for screen in player mini-player narration ai-subtitle; do \
		xcrun simctl terminate "$$UDID" "$$BUNDLE_ID" >/dev/null 2>&1 || true; \
		SIMCTL_CHILD_WISIMI_DEBUG_SCREEN="$$screen" xcrun simctl launch "$$UDID" "$$BUNDLE_ID" >/dev/null; \
		sleep "$(SNAP_DELAY)"; \
		xcrun simctl io "$$UDID" screenshot "$(SNAP_DIR)/$$screen.png"; \
		echo "Saved screenshot: $(SNAP_DIR)/$$screen.png"; \
	done

smoke-device:
	@set -euo pipefail; \
	UDID="$(DEVICE_UDID)"; \
	if [ -z "$$UDID" ]; then \
		TMP_JSON=$$(mktemp); \
		trap 'rm -f "$$TMP_JSON"' EXIT; \
		xcrun devicectl list devices --json-output "$$TMP_JSON" >/dev/null; \
		UDID=$$(/usr/bin/python3 -c 'import json,sys; data=json.load(open(sys.argv[1])); devs=[d for d in data.get("result",{}).get("devices",[]) if d.get("hardwareProperties",{}).get("reality")=="physical" and d.get("hardwareProperties",{}).get("platform")=="iOS" and d.get("connectionProperties",{}).get("tunnelState")=="connected"]; sys.exit("No connected physical iOS device found") if not devs else print(devs[0]["hardwareProperties"]["udid"])' "$$TMP_JSON"); \
	fi; \
	echo "Running WisimiDeviceSmoke on physical device $$UDID"; \
	xcodebuild test -project Wisimi.xcodeproj -scheme Wisimi -testPlan WisimiDeviceSmoke -destination "id=$$UDID" -collect-test-diagnostics never

pull-crash:
	@set -euo pipefail; \
	if [ -n "$(IPS)" ]; then \
		/usr/bin/python3 scripts/summarize-crash.py "$(IPS)"; \
		exit 0; \
	fi; \
	mkdir -p "$(CRASH_DIR)"; \
	TMP_JSON=$$(mktemp); \
	TMP_FILES=$$(mktemp); \
	trap 'rm -f "$$TMP_JSON" "$$TMP_FILES"' EXIT; \
	xcrun devicectl list devices --json-output "$$TMP_JSON" >/dev/null; \
	COREDEV_ID=$$(DEVICE_UDID="$(DEVICE_UDID)" /usr/bin/python3 -c 'import json,os,sys; data=json.load(open(sys.argv[1])); target=os.environ.get("DEVICE_UDID","").strip(); devs=[d for d in data.get("result",{}).get("devices",[]) if d.get("hardwareProperties",{}).get("reality")=="physical" and d.get("hardwareProperties",{}).get("platform")=="iOS" and d.get("connectionProperties",{}).get("tunnelState")=="connected" and (not target or d.get("hardwareProperties",{}).get("udid")==target)]; sys.exit("No connected physical iOS device found") if not devs else print(devs[0]["identifier"])' "$$TMP_JSON"); \
	xcrun devicectl device info files --device "$$COREDEV_ID" --domain-type systemCrashLogs --json-output "$$TMP_FILES" >/dev/null; \
	LATEST=$$(/usr/bin/python3 -c 'import json,os,sys; data=json.load(open(sys.argv[1])); files=[f.get("relativePath") or f.get("name","") for f in data.get("result",{}).get("files",[]) if "Wisimi" in os.path.basename(f.get("relativePath") or f.get("name","")) and (f.get("relativePath") or f.get("name","")).endswith(".ips")]; files.sort(key=os.path.basename); sys.exit("No Wisimi-*.ips found on device") if not files else print(files[-1])' "$$TMP_FILES"); \
	OUT_PATH="$(CRASH_DIR)/$$(basename "$$LATEST")"; \
	xcrun devicectl device copy from --device "$$COREDEV_ID" --domain-type systemCrashLogs --source "$$LATEST" --destination "$$OUT_PATH"; \
	echo "Pulled crash report: $$OUT_PATH"; \
	/usr/bin/python3 scripts/summarize-crash.py "$$OUT_PATH"

release:
	@set -euo pipefail; \
	if [ -z "$(VERSION)" ]; then \
		echo "Usage: make release VERSION=x.y.z [DRY_RUN=1]" >&2; \
		exit 2; \
	fi; \
	/usr/bin/python3 -c 'import re,sys; ver=sys.argv[1]; sys.exit("Release blocked: invalid version format "+ver) if not re.match(r"^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$$", ver) else None' "$(VERSION)"; \
	if [ -n "$$(git status --porcelain)" ]; then \
		echo "Working tree is not clean. Commit or stash changes first." >&2; \
		exit 1; \
	fi; \
	BRANCH=$$(git rev-parse --abbrev-ref HEAD); \
	if [ "$$BRANCH" != "main" ]; then \
		echo "Release blocked: current branch is '$$BRANCH', expected 'main'." >&2; \
		exit 1; \
	fi; \
	if git rev-parse -q --verify "refs/tags/v$(VERSION)" >/dev/null; then \
		echo "Release blocked: tag v$(VERSION) already exists." >&2; \
		exit 1; \
	fi; \
	git fetch origin main --quiet; \
	LOCAL_SHA=$$(git rev-parse HEAD); \
	REMOTE_SHA=$$(git rev-parse origin/main); \
	if [ "$$LOCAL_SHA" != "$$REMOTE_SHA" ]; then \
		echo "Release blocked: HEAD ($$LOCAL_SHA) differs from origin/main ($$REMOTE_SHA)." >&2; \
		exit 1; \
	fi; \
	if ! grep -Fq "MARKETING_VERSION = $(VERSION);" Wisimi.xcodeproj/project.pbxproj; then \
		echo "Release blocked: MARKETING_VERSION in project.pbxproj does not match $(VERSION)." >&2; \
		exit 1; \
	fi; \
	/usr/bin/python3 -c 'import sys; ver=sys.argv[1]; lines=[l.strip() for l in open("CHANGELOG.md", encoding="utf-8")]; ok=any(l in (f"## {ver}", f"## [{ver}]") or l.startswith((f"## {ver} ", f"## [{ver}] ")) for l in lines); sys.exit(f"Release blocked: CHANGELOG.md is missing section for {ver}.") if not ok else None' "$(VERSION)"; \
	CI_OK=$$(gh run list --workflow ios-ci.yml --commit "$$LOCAL_SHA" --json status,conclusion | /usr/bin/python3 -c 'import json,sys; runs=json.load(sys.stdin); print("1" if any(r.get("status")=="completed" and r.get("conclusion")=="success" for r in runs) else "0")'); \
	if [ "$$CI_OK" != "1" ]; then \
		echo "Release blocked: no green iOS CI run found for commit $$LOCAL_SHA." >&2; \
		exit 1; \
	fi; \
	if [ "$(DRY_RUN)" = "1" ]; then \
		echo "Release preflight PASSED for v$(VERSION) at $$LOCAL_SHA (DRY_RUN=1)"; \
		exit 0; \
	fi; \
	git tag -a "v$(VERSION)" -m "Release v$(VERSION)"; \
	git push origin "v$(VERSION)"
