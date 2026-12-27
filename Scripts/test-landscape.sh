#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
core=.build/devicehub/Packages/DeviceHubKit/Sources/DeviceHubCore
if [ ! -d "$core" ]; then
    python3 Scripts/bootstrap.py
fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
source Scripts/test-localization-module.sh
compile_localization_module "$tmp"
swiftc -swift-version 6 -emit-module -emit-library -module-name DeviceHubCore "$core"/*.swift \
    -o "$tmp/libDeviceHubCore.dylib" -emit-module-path "$tmp/DeviceHubCore.swiftmodule"
swiftc -swift-version 6 "${localization_flags[@]}" -emit-module -emit-library -module-name CellUse Sources/CellUse/*.swift \
    -o "$tmp/libCellUse.dylib" -emit-module-path "$tmp/CellUse.swiftmodule"
cat > "$tmp/main.swift" <<'SWIFT'
import CellUse
import DeviceHubCore

let native = PixelSize(width: 1001, height: 2001)
let portrait = GlideScreenGeometry(nativePixels: native, orientation: .portrait)
let left = GlideScreenGeometry(nativePixels: native, orientation: .landscapeLeft)
let right = GlideScreenGeometry(nativePixels: native, orientation: .landscapeRight)
precondition(left != right && left.displayedPixels == right.displayedPixels)
precondition(left.matchesScreenshot(width: 2001, height: 1001))
precondition(!left.matchesScreenshot(width: 1001, height: 2001))

for (geometry, expected) in [
    (portrait, TargetPixelPoint(x: 250, y: 1500)),
    (left, TargetPixelPoint(x: 250, y: 500)),
    (right, TargetPixelPoint(x: 750, y: 1500))
] {
    let tap = try geometry.command(for: .tap(x: 0.25, y: 0.75))
    precondition(tap == .tap(expected))
}

@MainActor
func swipe(on geometry: GlideScreenGeometry, rotateAfterDown: Bool = false) async throws -> [DeviceCommand] {
    var visibleGeometry = geometry
    var sent = [DeviceCommand]()
    do {
        try await PhoneInputDelivery.deliver(
            .swipe(fromX: 0.25, fromY: 0.25, toX: 0.75, toY: 0.25, duration: 0.4),
            contextIsValid: { visibleGeometry == geometry },
            send: { sent.append(try geometry.command(for: $0)) },
            sleep: { _ in if rotateAfterDown { visibleGeometry = right } }
        )
        precondition(!rotateAfterDown)
    } catch PhoneInputDelivery.Failure.contextChanged {
        precondition(rotateAfterDown)
    }
    return sent
}

func touch(_ x: Double, _ y: Double, _ phase: TouchPhase) -> DeviceCommand {
    .touch(TouchCommand(contactID: 0, point: TargetPixelPoint(x: x, y: y), phase: phase))
}

let leftSwipe = try await swipe(on: left)
precondition(leftSwipe.count == 13)
precondition(leftSwipe.first == touch(750, 500, .began))
precondition(leftSwipe.last == touch(750, 1500, .ended))
let rightSwipe = try await swipe(on: right)
precondition(rightSwipe.count == 13)
precondition(rightSwipe.first == touch(250, 1500, .began))
precondition(rightSwipe.last == touch(250, 500, .ended))
let interrupted = try await swipe(on: left, rotateAfterDown: true)
precondition(interrupted == [touch(750, 500, .began), .releaseAllInput])
print("Portrait and landscape tap, swipe, and rotation cleanup checks passed")
SWIFT
swiftc -swift-version 6 "${localization_flags[@]}" -lCellUse -lDeviceHubCore \
    Examples/CellUseDemo/GlideScreenGeometry.swift "$tmp/main.swift" -o "$tmp/landscape"
"$tmp/landscape"
