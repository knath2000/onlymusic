#!/usr/bin/env bash
# Unsigned compile check for the generic iOS device. No device, no signing needed.
set -euo pipefail
cd "$(dirname "$0")/.."

xcodebuild \
  -project Onlymusic.xcodeproj \
  -scheme Onlymusic \
  -destination 'generic/platform=iOS' \
  -configuration Debug \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=NO \
  build
