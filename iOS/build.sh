#!/bin/sh
# Builds the app for the simulator into iOS/.build/dd.
set -e
cd "$(dirname "$0")"
xcodegen generate >/dev/null
xcodebuild -project HermesBot.xcodeproj -scheme HermesBot -destination 'generic/platform=iOS Simulator' -derivedDataPath .build/dd build 2>&1 | grep -E "error|BUILD" || true
