.PHONY: test lint snap

SCREEN ?= player
SIM_DEVICE ?=
SNAP_DELAY ?= 7
SNAP_DIR := .build/snap
DERIVED_SIM := .build/DerivedDataSim

test:
	swift test --package-path Packages/WisimiCore --enable-code-coverage
	SPM_CODECOV="$$(swift test --package-path Packages/WisimiCore --show-codecov-path)" && \
		/usr/bin/python3 scripts/check-coverage.py --spm-only --spm-codecov "$$SPM_CODECOV"

lint:
	swiftlint lint --quiet
	swiftformat Wisimi WisimiTests Packages/WisimiCore/Sources Packages/WisimiCore/Tests --lint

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
