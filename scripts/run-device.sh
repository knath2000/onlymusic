#!/usr/bin/env bash
# Build (automatic signing with the personal team), install and launch Onlymusic on the paired
# iPhone. See docs/SETUP.md. Re-run this after the 7-day free-provisioning profile expires.
set -euo pipefail
cd "$(dirname "$0")/.."

DEVICE_ID="${ONLYMUSIC_DEVICE_ID:-00008120-000A75340AC0201E}"
BUNDLE_ID="${ONLYMUSIC_BUNDLE_ID:-com.knath88.onlymusic}"
CONFIGURATION="${ONLYMUSIC_CONFIGURATION:-Debug}"
# Onlymusic can be started from the home screen. `devicectl ... launch` starts a Debug build
# stopped at a debugger entry point ("waiting for the debugger") when no debugger attaches, so
# launching is opt-out: pass ONLYMUSIC_LAUNCH=0 to install only.
LAUNCH="${ONLYMUSIC_LAUNCH:-1}"

if ! xcrun devicectl list devices 2>/dev/null | grep -q "$DEVICE_ID"; then
  echo "error: iPhone $DEVICE_ID is not listed by devicectl. Unlock it, connect USB or the same Wi-Fi, and retry." >&2
  echo "       xcrun devicectl list devices" >&2
  exit 1
fi

echo "==> Building $CONFIGURATION for $DEVICE_ID"
xcodebuild \
  -project Onlymusic.xcodeproj \
  -scheme Onlymusic \
  -destination "platform=iOS,id=${DEVICE_ID}" \
  -configuration "$CONFIGURATION" \
  -derivedDataPath build \
  -allowProvisioningUpdates \
  build

APP_PATH="build/Build/Products/${CONFIGURATION}-iphoneos/Onlymusic.app"
if [[ ! -d "$APP_PATH" ]]; then
  echo "error: built app not found at $APP_PATH" >&2
  exit 1
fi

echo "==> Installing $APP_PATH"
xcrun devicectl device install app --device "$DEVICE_ID" "$APP_PATH"

if [[ "$LAUNCH" == "1" ]]; then
  echo "==> Launching $BUNDLE_ID"
  xcrun devicectl device process launch --device "$DEVICE_ID" "$BUNDLE_ID"
else
  echo "==> Installed. Open Onlymusic from the iPhone home screen."
fi
