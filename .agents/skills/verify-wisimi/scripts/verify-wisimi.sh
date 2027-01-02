#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || (cd "$SCRIPT_DIR/../../../.." && pwd))"
cd "$REPO_ROOT"

DERIVED_DATA="${WISIMI_DERIVED_DATA:-$REPO_ROOT/.build/DerivedDataSim}"
APP_PATH="$DERIVED_DATA/Build/Products/Debug-iphonesimulator/Wisimi.app"
VERIFY_ROOT="$REPO_ROOT/.build/verify"
SESSION_FILE="$VERIFY_ROOT/.active-session.json"

usage() {
  cat <<'EOF'
Usage: verify-wisimi.sh <command> [options]

Commands:
  resolve-sim                              Print <UDID>|<NAME> for target iOS Simulator
  build [--fresh]                          Build Debug Wisimi.app for resolved simulator
  launch [--screen <name>] [--wait-text <str>] [--env K=V ...] [--fresh-build] [--run-id <id>]
                                           Boot/build/install/launch Wisimi cleanly and wait until settled
  doctor                                   Read-only health check for active verification session
  tap [--label <exact> | --contains <subtext> | --id <axId>] [--role <role>] [--delivery-mode background|foreground]
                                           Resolve iOS element via AXe and click its mapped Device Hub point via cua-driver
  swipe --direction <up|down|left|right> [--distance <0.1..0.8>] [--delivery-mode background|foreground]
                                           Drag inside the Device Hub iPhone viewport via cua-driver
  evidence <feature-id> <step-name>        Capture .ui.txt, .png, and .meta.json under .build/verify/<run-id>/<feature-id>/
  container                                Print the active session app sandbox Data container path
  cleanup                                  Stop ONLY the active Wisimi bundle on the session simulator (preserves evidence)
EOF
}

extract_bundle_id() {
  local app_path="$1"
  local plist_path="$app_path/Info.plist"
  if [ ! -f "$plist_path" ] && [ -f "$app_path/Contents/Info.plist" ]; then
    plist_path="$app_path/Contents/Info.plist"
  fi
  [ -f "$plist_path" ] || return 1
  /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$plist_path" 2>/dev/null
}

resolve_sim() {
  SIM_UDID="${SIM_UDID:-}" SIM_DEVICE="${SIM_DEVICE:-}" /usr/bin/python3 - <<'PY'
import json
import os
import subprocess
import sys

raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "iPhone", "-j"], text=True)
data = json.loads(raw)
devs = [d for runtime_devs in data.get("devices", {}).values() for d in runtime_devs if d.get("isAvailable")]
if not devs:
    sys.exit("Error: No available iPhone simulator found.")

udid = os.environ.get("SIM_UDID", "").strip()
if udid:
    matches = [d for d in devs if d.get("udid") == udid]
    if not matches:
        sys.exit(f"Error: Simulator UDID '{udid}' is not an available iPhone simulator.")
    print(f"{matches[0]['udid']}|{matches[0]['name']}")
    sys.exit(0)

override_name = os.environ.get("SIM_DEVICE", "").strip()
prefs = [override_name] if override_name else ["iPhone 16 Pro", "iPhone 17 Pro"]
matches = [d for name in prefs for d in devs if d.get("name") == name]
if override_name and not matches:
    sys.exit(f"Error: Simulator device '{override_name}' not found among available iPhone simulators.")

booted = [d for d in matches if d.get("state") == "Booted"]
pick = (booted or matches or [d for d in devs if d.get("state") == "Booted"] or devs)[0]
print(f"{pick['udid']}|{pick['name']}")
PY
}

wait_for_ui_ready() {
  local sim_id="$1"
  local wait_text="${2:-}"
  local attempt out status
  for attempt in 1 2 3 4 5 6; do
    set +e
    out="$(mobilebuildmcp ui-automation snapshot-ui --simulator-id "$sim_id" 2>&1)"
    status=$?
    set -e
    if [ "$status" -eq 0 ] && [[ "$out" == *"Runtime UI snapshot captured"* ]]; then
      if [ -z "$wait_text" ] || [[ "$out" == *"$wait_text"* ]]; then
        return 0
      fi
    elif [ "$attempt" -eq 1 ] && [[ "$out" == *"Timed out creating the simulator remote automation session"* ]]; then
      sleep 1
      continue
    elif [ "$attempt" -ge 4 ]; then
      echo "$out" >&2
      return 1
    fi
    sleep 1
  done
  echo "Error: UI did not become ready (missing expected text '$wait_text')." >&2
  return 1
}

capture_snapshot_text() {
  local sim_id="$1"
  local attempt out status
  for attempt in 1 2; do
    set +e
    out="$(mobilebuildmcp ui-automation snapshot-ui --simulator-id "$sim_id" 2>&1)"
    status=$?
    set -e
    if [ "$status" -eq 0 ] && [[ "$out" == *"Runtime UI snapshot captured"* ]]; then
      printf '%s\n' "$out"
      return 0
    fi
    if [ "$attempt" -eq 1 ] && [[ "$out" == *"Timed out creating the simulator remote automation session"* ]]; then
      sleep 1
      continue
    fi
    echo "$out" >&2
    return 1
  done
}

is_bundle_running() {
  local sim_id="$1"
  local bundle_id="$2"
  local launchctl_out
  launchctl_out="$(xcrun simctl spawn "$sim_id" launchctl list 2>/dev/null || true)"
  if grep -F "$bundle_id" >/dev/null <<<"$launchctl_out"; then
    return 0
  fi
  local host_ps
  host_ps="$(ps aux 2>/dev/null || true)"
  grep -F "/$(basename "$APP_PATH")/" >/dev/null <<<"$host_ps"
}

stop_app() {
  local sim_id="$1"
  local bundle_id="$2"
  mobilebuildmcp simulator stop --simulator-id "$sim_id" --bundle-id "$bundle_id" >/dev/null 2>&1 || \
    xcrun simctl terminate "$sim_id" "$bundle_id" >/dev/null 2>&1 || true
}

resolve_axe() {
  if command -v mobilebuildmcp >/dev/null 2>&1; then
    local mb_bin mb_real candidate
    mb_bin="$(command -v mobilebuildmcp)"
    mb_real="$(/usr/bin/python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$mb_bin")"
    candidate="$(cd "$(dirname "$mb_real")/.." && pwd)/libexec/bundled/axe"
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi
  if command -v axe >/dev/null 2>&1; then
    command -v axe
    return 0
  fi
  echo "Error: Neither mobilebuildmcp bundled axe nor system axe was found." >&2
  return 1
}

read_session_field() {
  local field="$1"
  /usr/bin/python3 - "$SESSION_FILE" "$field" <<'PY'
import json
import sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
val = data.get(sys.argv[2])
print("" if val is None else val)
PY
}

find_simulator_frontend_window() {
  local allow_fallback=0
  if [ "${1:-}" = "--allow-fallback" ]; then
    allow_fallback=1
    shift
  fi
  local sim_name="${1:-}"
  command -v cua-driver >/dev/null 2>&1 || return 1

  /usr/bin/python3 - "$sim_name" "$allow_fallback" <<'PY'
import json
import re
import subprocess
import sys

sim_name = sys.argv[1].strip()
allow_fallback = sys.argv[2] == "1"

try:
    raw = subprocess.check_output(
        ["cua-driver", "call", "list_windows", "{}"],
        text=True,
        stderr=subprocess.DEVNULL,
    )
    data = json.loads(raw)
except Exception:
    sys.exit(1)

def title_matches(title: str, target: str) -> bool:
    t = (title or "").strip()
    if not t:
        return False
    if not target:
        return True
    if t == target:
        return True
    return bool(re.match(rf"^{re.escape(target)}\s*(?:[–—-]|\()", t))

candidates = []
for w in data.get("windows", []):
    app = w.get("app_name") or ""
    title = w.get("title") or ""
    bounds = w.get("bounds") or {}
    if app not in ("Device Hub", "Simulator"):
        continue
    if bounds.get("width", 0) < 100 or bounds.get("height", 0) < 100:
        continue
    if not title.strip():
        continue
    candidates.append(w)

# Prefer on-screen windows when multiple windows match.
candidates.sort(key=lambda w: 0 if w.get("is_on_screen") else 1)

picked = next((w for w in candidates if title_matches(w.get("title") or "", sim_name)), None)
if not picked and allow_fallback and candidates:
    picked = candidates[0]
if not picked:
    sys.exit(1)

print(f"{picked['pid']}|{picked['window_id']}|{picked.get('app_name') or ''}|{picked.get('title') or ''}")
PY
}

resolve_frontend_app() {
  local dev_dir xcode_contents candidate bundle_id
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  if [ -n "$dev_dir" ]; then
    xcode_contents="$(dirname "$dev_dir")"
    candidate="$xcode_contents/Applications/DeviceHub.app"
    if [ -d "$candidate" ]; then
      bundle_id="$(extract_bundle_id "$candidate" 2>/dev/null || true)"
      if [ -n "$bundle_id" ]; then
        printf 'device-hub|%s|%s\n' "$bundle_id" "$candidate"
        return 0
      fi
    fi
    candidate="$dev_dir/Applications/Simulator.app"
    if [ -d "$candidate" ]; then
      bundle_id="$(extract_bundle_id "$candidate" 2>/dev/null || true)"
      if [ -n "$bundle_id" ]; then
        printf 'simulator|%s|%s\n' "$bundle_id" "$candidate"
        return 0
      fi
    fi
  fi
  candidate="/Applications/Xcode.app/Contents/Applications/DeviceHub.app"
  if [ -d "$candidate" ]; then
    bundle_id="$(extract_bundle_id "$candidate" 2>/dev/null || true)"
    if [ -n "$bundle_id" ]; then
      printf 'device-hub|%s|%s\n' "$bundle_id" "$candidate"
      return 0
    fi
  fi
  return 1
}

wait_for_frontend_window() {
  local sim_name="$1"
  local max_attempts="${2:-10}"
  local attempt win_info
  for attempt in $(seq 1 "$max_attempts"); do
    if win_info="$(find_simulator_frontend_window "$sim_name" 2>/dev/null)"; then
      printf '%s\n' "$win_info"
      return 0
    fi
    sleep 0.5
  done
  return 1
}

ensure_simulator_frontend() {
  local udid="$1"
  local sim_name="$2"
  local win_info win_pid win_id win_app win_title

  if win_info="$(find_simulator_frontend_window "$sim_name" 2>/dev/null)"; then
    IFS='|' read -r win_pid win_id win_app win_title <<<"$win_info"
    echo "Reusing existing simulator frontend window: $win_app pid=$win_pid window_id=$win_id title=$win_title"
    return 0
  fi

  local cua_ready=0
  if command -v cua-driver >/dev/null 2>&1 && cua-driver status >/dev/null 2>&1; then
    cua_ready=1
  fi

  local frontend_info="" frontend_kind="" frontend_bundle="" frontend_path=""
  frontend_info="$(resolve_frontend_app 2>/dev/null || true)"
  if [ -n "$frontend_info" ]; then
    IFS='|' read -r frontend_kind frontend_bundle frontend_path <<<"$frontend_info"
  fi

  local fallback_reason="no non-activating launch method succeeded"
  if [ "$cua_ready" -eq 1 ] && [ -n "$frontend_bundle" ]; then
    local launch_payload
    launch_payload="$(/usr/bin/python3 - "$frontend_kind" "$frontend_bundle" "$udid" <<'PY'
import json
import sys

kind, bundle_id, udid = sys.argv[1:4]
payload = {"bundle_id": bundle_id}
if kind == "device-hub":
    payload["urls"] = [f"devices:///manage/select?id={udid}"]
else:
    payload["additional_arguments"] = ["-CurrentDeviceUDID", udid]
print(json.dumps(payload))
PY
)"
    if cua-driver call launch_app "$launch_payload" >/dev/null 2>&1; then
      if win_info="$(wait_for_frontend_window "$sim_name" 10)"; then
        IFS='|' read -r win_pid win_id win_app win_title <<<"$win_info"
        echo "Opened simulator frontend in background via cua-driver ($frontend_kind): $win_app pid=$win_pid window_id=$win_id title=$win_title"
        return 0
      fi
      fallback_reason="cua-driver launch_app did not expose a window matching '$sim_name' within 5s"
    else
      fallback_reason="cua-driver launch_app failed for $frontend_bundle"
    fi
  elif [ -z "$frontend_bundle" ]; then
    fallback_reason="could not resolve DeviceHub.app or Simulator.app bundle identifier"
  else
    fallback_reason="cua-driver daemon unavailable"
  fi

  if [ -n "$frontend_kind" ]; then
    local open_ok=0
    if [ "$frontend_kind" = "device-hub" ]; then
      if open -g "devices:///manage/select?id=$udid" >/dev/null 2>&1; then
        open_ok=1
      fi
    elif [ -n "$frontend_path" ]; then
      if open -g -a "$frontend_path" --args -CurrentDeviceUDID "$udid" >/dev/null 2>&1; then
        open_ok=1
      fi
    fi

    if [ "$open_ok" -eq 1 ]; then
      if [ "$cua_ready" -eq 1 ]; then
        if win_info="$(wait_for_frontend_window "$sim_name" 8)"; then
          IFS='|' read -r win_pid win_id win_app win_title <<<"$win_info"
          echo "Opened simulator frontend in background via open -g ($frontend_kind): $win_app pid=$win_pid window_id=$win_id title=$win_title"
          return 0
        fi
        fallback_reason="open -g ($frontend_kind) did not expose a window matching '$sim_name' within 4s"
      else
        echo "Opened simulator frontend via open -g ($frontend_kind); cua-driver unavailable for window polling."
        return 0
      fi
    else
      fallback_reason="$fallback_reason; open -g ($frontend_kind) also failed"
    fi
  fi

  if command -v mobilebuildmcp >/dev/null 2>&1; then
    echo "Warning: $fallback_reason; falling back to 'mobilebuildmcp simulator open' (may activate frontend)." >&2
    mobilebuildmcp simulator open >/dev/null 2>&1 || true
  fi
}

cmd_build() {
  local fresh=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --fresh) fresh=1; shift ;;
      *) echo "Unknown option for build: $1" >&2; exit 2 ;;
    esac
  done

  local picked udid name
  picked="$(resolve_sim)"
  udid="${picked%%|*}"
  name="${picked#*|}"

  if [ "$fresh" -eq 1 ] && [ -d "$DERIVED_DATA" ]; then
    rm -rf "$DERIVED_DATA"
  fi

  echo "Building Wisimi (Debug) for $name ($udid)..."
  xcodebuild build \
    -project "$REPO_ROOT/Wisimi.xcodeproj" \
    -scheme Wisimi \
    -configuration Debug \
    -destination "id=$udid" \
    -derivedDataPath "$DERIVED_DATA" \
    CODE_SIGNING_ALLOWED=NO \
    -quiet

  if [ ! -d "$APP_PATH" ]; then
    echo "Error: Expected app bundle not found at $APP_PATH" >&2
    exit 1
  fi

  local bundle_id
  bundle_id="$(extract_bundle_id "$APP_PATH")"
  mkdir -p "$DERIVED_DATA"
  git -C "$REPO_ROOT" rev-parse --short HEAD > "$DERIVED_DATA/.built-head" 2>/dev/null || date +%s > "$DERIVED_DATA/.built-head"
  echo "APP_PATH=$APP_PATH"
  echo "BUNDLE_ID=$bundle_id"
}

cmd_launch() {
  local screen=""
  local wait_text=""
  local fresh_build=0
  local run_id="${VERIFY_RUN_ID:-}"
  local env_pairs=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --screen)
        screen="${2:-}"
        [ -n "$screen" ] || { echo "Error: --screen requires a value" >&2; exit 2; }
        shift 2
        ;;
      --wait-text)
        wait_text="${2:-}"
        [ -n "$wait_text" ] || { echo "Error: --wait-text requires a value" >&2; exit 2; }
        shift 2
        ;;
      --env)
        local pair="${2:-}"
        [[ "$pair" == *=* ]] || { echo "Error: --env expects KEY=VALUE" >&2; exit 2; }
        env_pairs+=("$pair")
        shift 2
        ;;
      --fresh-build)
        fresh_build=1
        shift
        ;;
      --run-id)
        run_id="${2:-}"
        [ -n "$run_id" ] || { echo "Error: --run-id requires a value" >&2; exit 2; }
        shift 2
        ;;
      *)
        echo "Unknown option for launch: $1" >&2
        exit 2
        ;;
    esac
  done

  if [ -z "$run_id" ]; then
    run_id="$(date +%Y%m%d-%H%M%S)"
  fi

  local picked udid name
  picked="$(resolve_sim)"
  udid="${picked%%|*}"
  name="${picked#*|}"

  if [ -f "$SESSION_FILE" ]; then
    local prev_run prev_sim prev_bundle
    prev_run="$(read_session_field runId 2>/dev/null || true)"
    prev_sim="$(read_session_field simulatorId 2>/dev/null || true)"
    prev_bundle="$(read_session_field bundleId 2>/dev/null || true)"
    if [ -n "$prev_run" ] && [ -n "$prev_sim" ] && [ -n "$prev_bundle" ] && \
       { [ "$prev_run" != "$run_id" ] || [ "$prev_sim" != "$udid" ]; }; then
      if is_bundle_running "$prev_sim" "$prev_bundle"; then
        echo "Error: Active session '$prev_run' is still running on simulator $prev_sim ($prev_bundle). Run cleanup first or pass a distinct SIM_UDID." >&2
        exit 1
      fi
    fi
  fi

  mkdir -p "$VERIFY_ROOT"
  xcrun simctl boot "$udid" >/dev/null 2>&1 || true
  xcrun simctl bootstatus "$udid" -b
  ensure_simulator_frontend "$udid" "$name"

  if [ "$fresh_build" -eq 1 ] || [ ! -d "$APP_PATH" ]; then
    if [ "$fresh_build" -eq 1 ]; then
      cmd_build --fresh >/dev/null
    else
      cmd_build >/dev/null
    fi
  fi

  local bundle_id
  bundle_id="$(extract_bundle_id "$APP_PATH")"

  xcrun simctl install "$udid" "$APP_PATH" >/dev/null
  stop_app "$udid" "$bundle_id"

  local launch_json
  launch_json="$(/usr/bin/python3 - "$udid" "$bundle_id" "$screen" "${env_pairs[@]+"${env_pairs[@]}"}" <<'PY'
import json
import sys

sim_id, bundle_id, screen = sys.argv[1], sys.argv[2], sys.argv[3]
env = {}
if screen:
    env["WISIMI_DEBUG_SCREEN"] = screen
for item in sys.argv[4:]:
    k, v = item.split("=", 1)
    env[k] = v
payload = {"simulatorId": sim_id, "bundleId": bundle_id}
if env:
    payload["env"] = env
print(json.dumps(payload))
PY
)"

  if ! mobilebuildmcp simulator launch-app --json "$launch_json" >/dev/null 2>&1; then
    local sim_env=()
    if [ -n "$screen" ]; then
      sim_env+=("SIMCTL_CHILD_WISIMI_DEBUG_SCREEN=$screen")
    fi
    for item in "${env_pairs[@]+"${env_pairs[@]}"}"; do
      sim_env+=("SIMCTL_CHILD_$item")
    done
    if [ "${#sim_env[@]}" -gt 0 ]; then
      env "${sim_env[@]}" xcrun simctl launch "$udid" "$bundle_id" >/dev/null
    else
      xcrun simctl launch "$udid" "$bundle_id" >/dev/null
    fi
  fi

  local git_head app_mtime started_at build_marker
  git_head="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
  build_marker="$DERIVED_DATA/.built-head"
  [ -f "$build_marker" ] || echo "$git_head" > "$build_marker"
  app_mtime="$(stat -f %m "$build_marker" 2>/dev/null || stat -f %m "$APP_PATH/Info.plist" 2>/dev/null || echo 0)"
  started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  /usr/bin/python3 - "$SESSION_FILE" "$run_id" "$udid" "$name" "$bundle_id" "$APP_PATH" "$screen" "$git_head" "$app_mtime" "$started_at" <<'PY'
import json
import sys

out_path, run_id, sim_id, sim_name, bundle_id, app_path, screen, git_head, app_mtime, started_at = sys.argv[1:]
with open(out_path, "w", encoding="utf-8") as fh:
    json.dump(
        {
            "runId": run_id,
            "simulatorId": sim_id,
            "simulatorName": sim_name,
            "bundleId": bundle_id,
            "appPath": app_path,
            "screen": screen,
            "gitHead": git_head,
            "appMtime": int(app_mtime),
            "startedAt": started_at,
        },
        fh,
        indent=2,
        ensure_ascii=False,
    )
PY

  sleep 2
  wait_for_ui_ready "$udid" "$wait_text"

  echo "Launched Wisimi verification session:"
  echo "  runId:        $run_id"
  echo "  simulatorId:  $udid ($name)"
  echo "  bundleId:     $bundle_id"
  echo "  screen:       ${screen:-<default>}"
  echo "  evidenceRoot: $VERIFY_ROOT/$run_id"
}

cmd_doctor() {
  local failed=0

  if command -v mobilebuildmcp >/dev/null 2>&1; then
    echo "PASS mobilebuildmcp: $(mobilebuildmcp --version)"
  else
    echo "FAIL mobilebuildmcp missing from PATH"
    failed=1
  fi

  if command -v cua-driver >/dev/null 2>&1; then
    echo "PASS cua-driver: $(cua-driver --version)"
  else
    echo "FAIL cua-driver missing from PATH"
    failed=1
  fi

  local dev_dir xcode_ver
  dev_dir="$(xcode-select -p 2>/dev/null || true)"
  xcode_ver="$(xcodebuild -version 2>/dev/null | paste -sd ' ' - || true)"
  if [ -n "$dev_dir" ] && [ -n "$xcode_ver" ]; then
    echo "PASS xcode: $xcode_ver ($dev_dir)"
  else
    echo "FAIL xcode toolchain unavailable"
    failed=1
  fi

  if [ ! -f "$SESSION_FILE" ]; then
    echo "FAIL active session missing at $SESSION_FILE (run launch first)"
    return 1
  fi

  local sim_id sim_name bundle_id app_path session_head
  sim_id="$(read_session_field simulatorId)"
  sim_name="$(read_session_field simulatorName)"
  bundle_id="$(read_session_field bundleId)"
  app_path="$(read_session_field appPath)"
  session_head="$(read_session_field gitHead)"
  echo "PASS session: runId=$(read_session_field runId) sim=$sim_id ($sim_name)"

  local sim_state
  sim_state="$(/usr/bin/python3 - "$sim_id" <<'PY'
import json
import subprocess
import sys

sim_id = sys.argv[1]
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"], text=True))
for devs in data.get("devices", {}).values():
    for d in devs:
        if d.get("udid") == sim_id:
            print(d.get("state", "Unknown"))
            sys.exit(0)
print("Missing")
PY
)"
  if [ "$sim_state" = "Booted" ]; then
    echo "PASS simulator state: Booted ($sim_id)"
  else
    echo "FAIL simulator $sim_id state is '$sim_state' (expected Booted)"
    failed=1
  fi

  if [ -d "$app_path" ]; then
    local actual_bundle
    actual_bundle="$(extract_bundle_id "$app_path")"
    if [ "$actual_bundle" = "$bundle_id" ]; then
      echo "PASS bundleId: $bundle_id"
    else
      echo "FAIL bundleId mismatch: session='$bundle_id' app='$actual_bundle'"
      failed=1
    fi
  else
    echo "FAIL built app missing at $app_path"
    failed=1
  fi

  local current_head build_marker
  current_head="$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
  build_marker="$DERIVED_DATA/.built-head"
  if [ "$current_head" != "$session_head" ]; then
    echo "WARN git HEAD changed ($session_head -> $current_head); consider launch --fresh-build"
  elif [ -f "$build_marker" ] && [ -n "$(find "$REPO_ROOT/Wisimi" "$REPO_ROOT/Packages/WisimiCore/Sources" -name '*.swift' -newer "$build_marker" 2>/dev/null | head -n 1)" ]; then
    echo "WARN Swift sources modified after last build ($app_path); consider launch --fresh-build"
  else
    echo "PASS build freshness: matches HEAD $current_head"
  fi

  local container_path=""
  if container_path="$(xcrun simctl get_app_container "$sim_id" "$bundle_id" data 2>/dev/null)"; then
    echo "PASS sandbox container: $container_path"
  else
    echo "FAIL app sandbox container missing for $bundle_id on $sim_id"
    failed=1
  fi

  if is_bundle_running "$sim_id" "$bundle_id"; then
    echo "PASS app process running: $bundle_id"
  else
    echo "FAIL app process not running for $bundle_id on $sim_id"
    failed=1
  fi

  local snap_out snap_summary
  if snap_out="$(capture_snapshot_text "$sim_id")"; then
    snap_summary="$(printf '%s\n' "$snap_out" | grep 'Runtime UI snapshot captured' | tail -n 1)"
    echo "PASS ui-automation: $snap_summary"
  else
    echo "FAIL ui-automation snapshot-ui failed on $sim_id"
    failed=1
  fi

  if command -v cua-driver >/dev/null 2>&1; then
    local win_info win_pid win_id win_app win_title
    win_info="$(find_simulator_frontend_window "$sim_name" || true)"
    if [ -n "$win_info" ]; then
      IFS='|' read -r win_pid win_id win_app win_title <<<"$win_info"
      echo "PASS device-hub window: $win_app pid=$win_pid window_id=$win_id title=$win_title"
    else
      echo "FAIL device-hub/simulator window not found for '$sim_name' (re-run: verify-wisimi.sh launch)"
      failed=1
    fi
  fi

  return "$failed"
}

cmd_tap() {
  local label="" contains="" ax_id="" role="" delivery_mode="background"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --label) label="${2:-}"; shift 2 ;;
      --contains) contains="${2:-}"; shift 2 ;;
      --id) ax_id="${2:-}"; shift 2 ;;
      --role) role="${2:-}"; shift 2 ;;
      --delivery-mode) delivery_mode="${2:-}"; shift 2 ;;
      *) echo "Unknown option for tap: $1" >&2; exit 2 ;;
    esac
  done
  if [ -z "$label" ] && [ -z "$contains" ] && [ -z "$ax_id" ]; then
    echo "Usage: verify-wisimi.sh tap [--label <exact> | --contains <subtext> | --id <axId>] [--role <role>] [--delivery-mode background|foreground]" >&2
    exit 2
  fi
  [ -f "$SESSION_FILE" ] || { echo "Error: No active session ($SESSION_FILE). Run launch first." >&2; exit 1; }
  local sim_id sim_name run_id axe_bin win_info win_pid win_id win_app win_title
  sim_id="$(read_session_field simulatorId)"
  sim_name="$(read_session_field simulatorName)"
  run_id="$(read_session_field runId)"
  axe_bin="$(resolve_axe)"
  win_info="$(find_simulator_frontend_window --allow-fallback "$sim_name" || true)"
  if [ -z "$win_info" ]; then
    echo "Error: No Device Hub or Simulator window found for $sim_name" >&2
    exit 1
  fi
  IFS='|' read -r win_pid win_id win_app win_title <<<"$win_info"

  /usr/bin/python3 - "$axe_bin" "$sim_id" "$win_pid" "$win_id" "$run_id" "$label" "$contains" "$ax_id" "$role" "$delivery_mode" <<'PY'
import base64
import json
import struct
import subprocess
import sys
import time
import zlib

axe_bin, sim_id, win_pid_s, win_id_s, run_id, label, contains, ax_id, role, delivery_mode = sys.argv[1:]

def decode_png_rgb(png_bytes):
    if png_bytes[:8] != b"\x89PNG\r\n\x1a\n":
        raise RuntimeError("Invalid PNG stream from cua-driver")
    pos = 8
    idat = bytearray()
    w = h = ct = 0
    while pos < len(png_bytes):
        length = struct.unpack(">I", png_bytes[pos:pos + 4])[0]
        ctype = png_bytes[pos + 4:pos + 8]
        chunk = png_bytes[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, _bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    bpp = {2: 3, 6: 4}[ct]
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    prev = bytearray(stride)
    rows = []
    idx = 0
    for _ in range(h):
        ftype = raw[idx]; idx += 1
        row = bytearray(raw[idx:idx + stride]); idx += stride
        if ftype == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        rows.append(row)
        prev = row
    return w, h, bpp, rows

def find_device_viewport(png_bytes):
    w, h, bpp, rows = decode_png_rgb(png_bytes)
    x_start = int(w * 0.22) if w > h * 1.15 else int(w * 0.03)
    y_start = int(h * 0.08)
    y_end = int(h * 0.92)
    bg_r, bg_g, bg_b = rows[y_start][x_start * bpp:x_start * bpp + 3]
    min_x, max_x, min_y, max_y = w, 0, h, 0
    for y in range(y_start, y_end, 2):
        row = rows[y]
        for x in range(x_start, w - 8, 2):
            o = x * bpp
            if abs(row[o] - bg_r) + abs(row[o + 1] - bg_g) + abs(row[o + 2] - bg_b) > 25:
                if x < min_x: min_x = x
                if x > max_x: max_x = x
                if y < min_y: min_y = y
                if y > max_y: max_y = y
    bw = max_x - min_x
    bh = max_y - min_y
    if bw < 60 or bh < 120:
        raise RuntimeError(f"Could not detect simulator bezel in Device Hub PNG ({w}x{h})")
    inset_x = bw * (13.0 / 264.0)
    inset_y = bh * (11.0 / 540.0)
    return min_x + inset_x, min_y + inset_y, bw - 2 * inset_x, bh - 2 * inset_y

# 1. Read iOS accessibility tree via AXe
tree = None
for attempt in range(2):
    proc = subprocess.run([axe_bin, "describe-ui", "--udid", sim_id], capture_output=True, text=True)
    if proc.returncode == 0 and proc.stdout.strip():
        try:
            tree = json.loads(proc.stdout)
            break
        except json.JSONDecodeError:
            pass
    if attempt == 0:
        time.sleep(1)
if tree is None:
    sys.exit("Error: Failed to read iOS accessibility tree via axe describe-ui")

sim_w, sim_h = 402.0, 874.0
root_nodes = tree if isinstance(tree, list) else [tree]
for rn in root_nodes:
    rf = rn.get("frame") or {}
    if rf.get("width", 0) > 100 and rf.get("height", 0) > 100:
        sim_w, sim_h = float(rf["width"]), float(rf["height"])
        break

def role_matches(node_type, wanted):
    if not wanted:
        return True
    nt = (node_type or "").lower()
    w = wanted.lower()
    if w in ("switch", "checkbox"):
        return nt in ("switch", "checkbox", "axcheckbox")
    return nt == w or nt == f"ax{w}"

matches = []
def walk(node):
    if isinstance(node, list):
        for x in node:
            walk(x)
        return
    if not isinstance(node, dict):
        return
    frame = node.get("frame") or {}
    lbl = node.get("AXLabel") or ""
    uid = node.get("AXUniqueId") or ""
    ntype = node.get("type") or ""
    ok = True
    if not (frame.get("width", 0) > 0 and frame.get("height", 0) > 0):
        ok = False
    if ok and role and not role_matches(ntype, role):
        ok = False
    if ok and ax_id and uid != ax_id:
        ok = False
    if ok and label and lbl != label:
        ok = False
    if ok and contains and contains not in lbl:
        ok = False
    if ok:
        matches.append(node)
    for child in node.get("children") or []:
        walk(child)

walk(tree)
if not matches:
    sys.exit(f"Error: No iOS element matched selector (role={role!r}, id={ax_id!r}, label={label!r}, contains={contains!r})")
if len(matches) > 1:
    lines = [f"  - type={m.get('type')} id={m.get('AXUniqueId')!r} label={m.get('AXLabel')!r}" for m in matches[:10]]
    sys.exit("Error: Selector matched multiple elements (add --role or exact --label/--id):\n" + "\n".join(lines))

target = matches[0]
f = target["frame"]
ix = float(f["x"]) + float(f["width"]) / 2.0
iy = float(f["y"]) + float(f["height"]) / 2.0

# 2. Snapshot Device Hub capture_id for resolved window
pid, wid = int(win_pid_s), int(win_id_s)
sess = f"verify-wisimi-{run_id}"
state = json.loads(subprocess.check_output(
    ["cua-driver", "call", "get_window_state", json.dumps({"pid": pid, "window_id": wid, "max_elements": 1, "session": sess})],
    text=True
))
vx, vy, vw, vh = find_device_viewport(base64.b64decode(state["screenshot_png_b64"]))
wx = round(vx + (ix / sim_w) * vw, 1)
wy = round(vy + (iy / sim_h) * vh, 1)

click_res = subprocess.check_output(
    ["cua-driver", "call", "click", json.dumps({
        "pid": pid,
        "window_id": wid,
        "capture_id": state["capture_id"],
        "x": wx,
        "y": wy,
        "delivery_mode": delivery_mode,
        "session": sess,
    })],
    text=True
)
info = json.loads(click_res)
print(f"Tapped {target.get('type')} label={target.get('AXLabel')!r} id={target.get('AXUniqueId')!r}")
print(f"  iOS ({ix:.1f}, {iy:.1f}) -> Device Hub ({wx:.1f}, {wy:.1f}) [{delivery_mode}] ({info.get('route')})")
PY
}

cmd_swipe() {
  local direction="" distance="0.5" delivery_mode="background"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --direction) direction="${2:-}"; shift 2 ;;
      --distance) distance="${2:-}"; shift 2 ;;
      --delivery-mode) delivery_mode="${2:-}"; shift 2 ;;
      *) echo "Unknown option for swipe: $1" >&2; exit 2 ;;
    esac
  done
  case "$direction" in
    up|down|left|right) ;;
    *) echo "Usage: verify-wisimi.sh swipe --direction <up|down|left|right> [--distance <0.1..0.8>] [--delivery-mode background|foreground]" >&2; exit 2 ;;
  esac
  [ -f "$SESSION_FILE" ] || { echo "Error: No active session ($SESSION_FILE). Run launch first." >&2; exit 1; }
  local sim_name run_id win_info win_pid win_id win_app win_title
  sim_name="$(read_session_field simulatorName)"
  run_id="$(read_session_field runId)"
  win_info="$(find_simulator_frontend_window --allow-fallback "$sim_name" || true)"
  if [ -z "$win_info" ]; then
    echo "Error: No Device Hub or Simulator window found for $sim_name" >&2
    exit 1
  fi
  IFS='|' read -r win_pid win_id win_app win_title <<<"$win_info"

  /usr/bin/python3 - "$win_pid" "$win_id" "$run_id" "$direction" "$distance" "$delivery_mode" <<'PY'
import base64
import json
import struct
import subprocess
import sys
import zlib

win_pid_s, win_id_s, run_id, direction, dist_s, delivery_mode = sys.argv[1:]
dist = max(0.1, min(0.8, float(dist_s)))

def decode_png_rgb(png_bytes):
    pos = 8
    idat = bytearray()
    w = h = ct = 0
    while pos < len(png_bytes):
        length = struct.unpack(">I", png_bytes[pos:pos + 4])[0]
        ctype = png_bytes[pos + 4:pos + 8]
        chunk = png_bytes[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            w, h, _bd, ct = struct.unpack(">IIBB", chunk[:10])
        elif ctype == b"IDAT":
            idat.extend(chunk)
        elif ctype == b"IEND":
            break
    bpp = {2: 3, 6: 4}[ct]
    stride = w * bpp
    raw = zlib.decompress(bytes(idat))
    prev = bytearray(stride)
    rows = []
    idx = 0
    for _ in range(h):
        ftype = raw[idx]; idx += 1
        row = bytearray(raw[idx:idx + stride]); idx += stride
        if ftype == 1:
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        rows.append(row)
        prev = row
    return w, h, bpp, rows

def find_device_viewport(png_bytes):
    w, h, bpp, rows = decode_png_rgb(png_bytes)
    x_start = int(w * 0.22) if w > h * 1.15 else int(w * 0.03)
    y_start = int(h * 0.08)
    y_end = int(h * 0.92)
    bg_r, bg_g, bg_b = rows[y_start][x_start * bpp:x_start * bpp + 3]
    min_x, max_x, min_y, max_y = w, 0, h, 0
    for y in range(y_start, y_end, 2):
        row = rows[y]
        for x in range(x_start, w - 8, 2):
            o = x * bpp
            if abs(row[o] - bg_r) + abs(row[o + 1] - bg_g) + abs(row[o + 2] - bg_b) > 25:
                if x < min_x: min_x = x
                if x > max_x: max_x = x
                if y < min_y: min_y = y
                if y > max_y: max_y = y
    bw = max_x - min_x
    bh = max_y - min_y
    inset_x = bw * (13.0 / 264.0)
    inset_y = bh * (11.0 / 540.0)
    return min_x + inset_x, min_y + inset_y, bw - 2 * inset_x, bh - 2 * inset_y

pid, wid = int(win_pid_s), int(win_id_s)
sess = f"verify-wisimi-{run_id}"
state = json.loads(subprocess.check_output(
    ["cua-driver", "call", "get_window_state", json.dumps({"pid": pid, "window_id": wid, "max_elements": 1, "session": sess})],
    text=True
))
vx, vy, vw, vh = find_device_viewport(base64.b64decode(state["screenshot_png_b64"]))
cx, cy = vx + vw * 0.5, vy + vh * 0.52
dx = (vw * 0.72) * dist * 0.5
dy = (vh * 0.68) * dist * 0.5
if direction == "up":
    fx, fy, tx, ty = cx, cy + dy, cx, cy - dy
elif direction == "down":
    fx, fy, tx, ty = cx, cy - dy, cx, cy + dy
elif direction == "left":
    fx, fy, tx, ty = cx + dx, cy, cx - dx, cy
else:
    fx, fy, tx, ty = cx - dx, cy, cx + dx, cy

res = json.loads(subprocess.check_output(
    ["cua-driver", "call", "drag", json.dumps({
        "pid": pid,
        "window_id": wid,
        "from_x": round(fx, 1),
        "from_y": round(fy, 1),
        "to_x": round(tx, 1),
        "to_y": round(ty, 1),
        "duration_ms": 350,
        "steps": 16,
        "delivery_mode": delivery_mode,
        "session": sess,
    })],
    text=True
))
print(f"Swiped {direction} (dist={dist}): ({fx:.1f},{fy:.1f}) -> ({tx:.1f},{ty:.1f}) [{delivery_mode}] ({res.get('route')})")
PY
}

cmd_evidence() {
  local feature_id="${1:-}"
  local step_name="${2:-}"
  if [ -z "$feature_id" ] || [ -z "$step_name" ]; then
    echo "Usage: verify-wisimi.sh evidence <feature-id> <step-name>" >&2
    exit 2
  fi
  [ -f "$SESSION_FILE" ] || { echo "Error: No active session ($SESSION_FILE). Run launch first." >&2; exit 1; }

  local run_id sim_id bundle_id screen git_head out_dir ui_file png_file meta_file
  run_id="$(read_session_field runId)"
  sim_id="$(read_session_field simulatorId)"
  bundle_id="$(read_session_field bundleId)"
  screen="$(read_session_field screen)"
  git_head="$(read_session_field gitHead)"

  out_dir="$VERIFY_ROOT/$run_id/$feature_id"
  mkdir -p "$out_dir"
  ui_file="$out_dir/$step_name.ui.txt"
  png_file="$out_dir/$step_name.png"
  meta_file="$out_dir/$step_name.meta.json"

  capture_snapshot_text "$sim_id" > "$ui_file"
  xcrun simctl io "$sim_id" screenshot "$png_file" >/dev/null

  /usr/bin/python3 - "$meta_file" "$run_id" "$feature_id" "$step_name" "$screen" "$sim_id" "$bundle_id" "$git_head" "$ui_file" "$png_file" <<'PY'
import datetime
import json
import sys

meta_path, run_id, feature_id, step_name, screen, sim_id, bundle_id, git_head, ui_file, png_file = sys.argv[1:]
with open(meta_path, "w", encoding="utf-8") as fh:
    json.dump(
        {
            "runId": run_id,
            "featureId": feature_id,
            "step": step_name,
            "screen": screen,
            "simulatorId": sim_id,
            "bundleId": bundle_id,
            "gitHead": git_head,
            "capturedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "uiSnapshot": ui_file,
            "screenshot": png_file,
        },
        fh,
        indent=2,
        ensure_ascii=False,
    )
PY

  echo "Captured evidence for $feature_id / $step_name:"
  echo "  $ui_file"
  echo "  $png_file"
  echo "  $meta_file"
}

cmd_container() {
  [ -f "$SESSION_FILE" ] || { echo "Error: No active session ($SESSION_FILE). Run launch first." >&2; exit 1; }
  local sim_id bundle_id
  sim_id="$(read_session_field simulatorId)"
  bundle_id="$(read_session_field bundleId)"
  xcrun simctl get_app_container "$sim_id" "$bundle_id" data
}

cmd_cleanup() {
  if [ ! -f "$SESSION_FILE" ]; then
    echo "No active verification session to clean up."
    return 0
  fi

  local run_id sim_id bundle_id
  run_id="$(read_session_field runId)"
  sim_id="$(read_session_field simulatorId)"
  bundle_id="$(read_session_field bundleId)"

  stop_app "$sim_id" "$bundle_id"
  rm -f "$SESSION_FILE"

  echo "Cleaned up verification session '$run_id' ($bundle_id on $sim_id)."
  if [ -d "$VERIFY_ROOT/$run_id" ]; then
    local count
    count="$(find "$VERIFY_ROOT/$run_id" -type f | wc -l | tr -d ' ')"
    echo "Preserved $count evidence file(s) under $VERIFY_ROOT/$run_id"
  fi
}

main() {
  local subcmd="${1:-}"
  if [ -z "$subcmd" ] || [ "$subcmd" = "-h" ] || [ "$subcmd" = "--help" ]; then
    usage
    exit 0
  fi
  shift
  case "$subcmd" in
    resolve-sim) resolve_sim ;;
    build) cmd_build "$@" ;;
    launch) cmd_launch "$@" ;;
    doctor) cmd_doctor "$@" ;;
    tap) cmd_tap "$@" ;;
    swipe) cmd_swipe "$@" ;;
    evidence) cmd_evidence "$@" ;;
    container) cmd_container "$@" ;;
    cleanup) cmd_cleanup "$@" ;;
    *)
      echo "Unknown command: $subcmd" >&2
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
