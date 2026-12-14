#!/bin/sh
# Builds the app for the Mac and for an iPhone simulator, without signing either.
#   Tools/build.sh [mac|ios]
set -e
cd "$(dirname "$0")/.."
DD="${DERIVED_DATA:-build}"
case "${1:-all}" in
  mac) DEST="platform=macOS" ;;
  ios) DEST="generic/platform=iOS Simulator" ;;
  all) "$0" mac && "$0" ios; exit ;;
esac
xcodebuild -project Bindery.xcodeproj -scheme Bindery -destination "$DEST" -derivedDataPath "$DD" -quiet build
