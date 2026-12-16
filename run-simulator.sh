#!/bin/bash
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$PROJECT_DIR/Tools/Shell/log.sh"
DERIVED_DATA="$PROJECT_DIR/build/SimulatorDerivedData"
BUNDLE_ID="ghotriw.Koro"

DEVICE_JSON=$(xcrun simctl list devices available --json)
DEVICE_ID=$(python3 -c '
import json
import sys

devices = [
    device
    for runtime, runtime_devices in json.loads(sys.argv[1])["devices"].items()
    if ".iOS-" in runtime
    for device in runtime_devices
]

if not devices:
    sys.exit("No available iOS simulators found.")

if len(sys.argv) > 2 and sys.argv[2]:
    requested = sys.argv[2]
    matches = [device for device in devices if device["udid"] == requested]
    if not matches:
        sys.exit(f"Simulator UUID not found: {requested}")
    print(matches[0]["udid"])
    sys.exit(0)

for index, device in enumerate(devices, start=1):
    print("{}. {} ({})".format(index, device["name"], device["udid"]), file=sys.stderr)

try:
    with open("/dev/tty") as terminal_in, open("/dev/tty", "w") as terminal_out:
        print("Choose a simulator by number: ", end="", file=terminal_out, flush=True)
        choice = terminal_in.readline().strip()
except OSError:
    sys.exit("Interactive selection requires a terminal. Pass a simulator UUID as the first argument.")

if not choice.isdigit() or not 1 <= int(choice) <= len(devices):
    sys.exit("Invalid simulator selection.")

print(devices[int(choice) - 1]["udid"])
' "$DEVICE_JSON" "${1:-}")

printf 'Build configuration:\n1. Debug (default)\n2. Release\n' >&2
read -r -p "Choose a configuration [1]: " BUILD_CHOICE </dev/tty
case "${BUILD_CHOICE:-1}" in
  1) BUILD_CONFIGURATION=Debug ;;
  2) BUILD_CONFIGURATION=Release ;;
  *) echo "Invalid build configuration selection." >&2; exit 1 ;;
esac

APP_PATH="$DERIVED_DATA/Build/Products/${BUILD_CONFIGURATION}-iphonesimulator/Koro.app"

log_header "iOS Simulator" "$BUILD_CONFIGURATION"
log_step spin "Building Koro.app" xcodebuild -quiet -project "$PROJECT_DIR/Koro.xcodeproj" \
  -scheme Koro \
  -configuration "$BUILD_CONFIGURATION" \
  -destination "platform=iOS Simulator,id=$DEVICE_ID" \
  -derivedDataPath "$DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO build

xcrun simctl boot "$DEVICE_ID" 2>/dev/null || true
log_step live "Starting simulator" xcrun simctl bootstatus "$DEVICE_ID" -b
log_step spin "Installing Koro.app" xcrun simctl install "$DEVICE_ID" "$APP_PATH"
log_step live "Launching Koro" xcrun simctl launch "$DEVICE_ID" "$BUNDLE_ID"
