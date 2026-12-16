#!/usr/bin/env bash
set -euo pipefail

# Builds native GGWave binaries for Apple architectures on macOS + Xcode:
#   1) Universal macOS libggwave.dylib (arm64 + x86_64)
#   2) iOS static/framework XCFramework (iphoneos arm64 + iphonesimulator arm64/x86_64)
# Note: Both Xcode Runner targets also compile src/ggwave.cpp directly with
# ChirpDropGgwaveExport.c so Dart DynamicLibrary.process() resolves all symbols
# without external build steps.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${ROOT_DIR}/build/apple"
mkdir -p "${OUT_DIR}"

echo "Building universal macOS libggwave.dylib (arm64 + x86_64)..."
cmake -S "${ROOT_DIR}" -B "${OUT_DIR}/macos" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="12.0"
cmake --build "${OUT_DIR}/macos" --config Release

echo "Building iOS device + simulator libraries..."
cmake -S "${ROOT_DIR}" -B "${OUT_DIR}/ios-device" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphoneos \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="13.0" \
  -DGGWAVE_APPLE_STATIC=ON
cmake --build "${OUT_DIR}/ios-device" --config Release

cmake -S "${ROOT_DIR}" -B "${OUT_DIR}/ios-sim" \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT=iphonesimulator \
  -DCMAKE_OSX_ARCHITECTURES="arm64;x86_64" \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="13.0" \
  -DGGWAVE_APPLE_STATIC=ON
cmake --build "${OUT_DIR}/ios-sim" --config Release

rm -rf "${OUT_DIR}/ggwave.xcframework"
xcodebuild -create-xcframework \
  -library "${OUT_DIR}/ios-device/libggwave.a" -headers "${ROOT_DIR}/include" \
  -library "${OUT_DIR}/ios-sim/libggwave.a" -headers "${ROOT_DIR}/include" \
  -output "${OUT_DIR}/ggwave.xcframework"

echo "Done:"
echo "  macOS dylib: ${OUT_DIR}/macos/libggwave.dylib"
echo "  iOS XCFramework: ${OUT_DIR}/ggwave.xcframework"
