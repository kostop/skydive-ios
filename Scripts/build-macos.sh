#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo "The iOS app build requires macOS and Xcode 27. Use WSL for protocol tests." >&2
  exit 1
fi
RUST_CACHE_DIR=".cache/DeviceHubFFI.xcframework"
RUST_ARTIFACT_DIR=".build/devicehub/Rust/Artifacts/DeviceHubFFI.xcframework"

check_rust_xcframework_cache() {
  [[ -s "$RUST_CACHE_DIR/Info.plist" ]] || return 1
  local slice
  for slice in ios-arm64 ios-arm64-simulator; do
    [[ -s "$RUST_CACHE_DIR/$slice/libdevice_hub_ffi.a" &&
       -s "$RUST_CACHE_DIR/$slice/Headers/device_hub_ffi.h" &&
       -s "$RUST_CACHE_DIR/$slice/Headers/module.modulemap" ]] || return 1
  done
  /usr/bin/plutil -lint "$RUST_CACHE_DIR/Info.plist" >/dev/null
}

if [[ "${1:-}" == --check-rust-xcframework-cache ]]; then
  check_rust_xcframework_cache
  exit
fi

reuse_cached_rust=0
build_tools=(python3 git rg xcodegen xcodebuild)
if [[ "${SKYDIVE_REUSE_CACHED_RUST_XCFRAMEWORK:-}" == 1 ]] && check_rust_xcframework_cache; then
  reuse_cached_rust=1
else
  build_tools+=(rustup cargo)
fi
for tool in "${build_tools[@]}"; do
  command -v "$tool" >/dev/null || { echo "Missing build tool: $tool" >&2; exit 1; }
done
# Drain all output: grep -q can close the pipe before xcodebuild writes its
# build-number line, which makes xcodebuild crash under pipefail.
xcodebuild -version | grep -E '^Xcode 27(\.|$)' >/dev/null || { echo 'Select Xcode 27 with xcode-select.' >&2; exit 1; }
python3 Scripts/test-bootstrap.py
python3 Scripts/bootstrap.py
if (( reuse_cached_rust )); then
  echo 'Reusing cached Rust XCFramework.'
  mkdir -p "$RUST_ARTIFACT_DIR"
  rsync -a --delete "$RUST_CACHE_DIR/" "$RUST_ARTIFACT_DIR/"
  if ! bash .build/devicehub/Scripts/verify-protocol-xcframework.sh "$RUST_ARTIFACT_DIR"; then
    echo 'Cached Rust XCFramework failed verification. Clear the XCFramework cache and retry.' >&2
    exit 1
  fi
else
  export RUSTUP_TOOLCHAIN=1.95.0
  rustup toolchain install "$RUSTUP_TOOLCHAIN" --profile minimal
  rustup target add --toolchain "$RUSTUP_TOOLCHAIN" aarch64-apple-ios aarch64-apple-ios-sim
  bash Scripts/build-glide-pairing.sh
  if [[ "${SKYDIVE_REUSE_CACHED_RUST_XCFRAMEWORK:-}" == 1 ]]; then
    mkdir -p "$RUST_CACHE_DIR"
    rsync -a --delete "$RUST_ARTIFACT_DIR/" "$RUST_CACHE_DIR/"
  fi
fi
xcodegen generate --spec project.yml
xcodebuild -resolvePackageDependencies -project CellUseDemo.xcodeproj -scheme CellUseDemo \
  -clonedSourcePackagesDirPath .build/SourcePackages
# This compiles the actual device target without importing any signing credentials.
xcodebuild -project CellUseDemo.xcodeproj -scheme CellUseDemo \
  -clonedSourcePackagesDirPath .build/SourcePackages \
  -skipMacroValidation \
  -configuration Debug -destination 'generic/platform=iOS' \
  -derivedDataPath .build/DerivedData CODE_SIGNING_ALLOWED=NO build
echo 'Unsigned device app: .build/DerivedData/Build/Products/Debug-iphoneos/CellUseDemo.app'
python3 Scripts/package-unsigned.py
echo 'For installation, open CellUseDemo.xcodeproj and select your signing team and connected iPhone.'
# Run integration tests after packaging so a failed host-only diagnostic can be
# investigated on the phone. Failure still fails this script and the CI job.
swift test
swift test --package-path Runtime
