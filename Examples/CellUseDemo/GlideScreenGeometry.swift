import CellUse
import DeviceHubCore

/// The displayed screenshot and the digitizer use different coordinate spaces.
struct GlideScreenGeometry: Equatable {
    let nativePixels: PixelSize
    let orientation: ScreenOrientation

    var displayedPixels: PixelSize { orientation.orientedSize(for: nativePixels) }

    func matchesScreenshot(width: Int, height: Int) -> Bool {
        width > 0 && height > 0 && width == displayedPixels.width && height == displayedPixels.height
    }

    func command(for event: PhoneInputEvent) throws -> DeviceCommand {
        switch event {
        case let .tap(x, y):
            return .tap(try targetPoint(x: x, y: y))
        case let .touch(x, y, phase):
            let nativePhase: TouchPhase = switch phase {
            case .began: .began
            case .moved: .moved
            case .ended: .ended
            }
            return .touch(TouchCommand(contactID: 0, point: try targetPoint(x: x, y: y), phase: nativePhase))
        case let .character(character):
            return .keyTap(.character(character), modifiers: [])
        case .releaseAll:
            return .releaseAllInput
        default:
            // Text, modified keys and buttons carry no coordinates; GlideLive sends them through CellUseRuntime.
            throw PhoneInputDelivery.Failure.invalidAction
        }
    }

    private func targetPoint(x: Double, y: Double) throws -> TargetPixelPoint {
        let width = Double(displayedPixels.width)
        let height = Double(displayedPixels.height)
        let viewport = Viewport(origin: Point2D(x: 0, y: 0), size: Size2D(width: width, height: height))
        guard let point = RemoteCoordinateMapper.mapInitialTouch(
            Point2D(x: x * width, y: y * height), in: viewport,
            targetPixels: nativePixels, orientation: orientation
        ) else {
            throw PhoneInputDelivery.Failure.invalidAction
        }
        return point
    }
}
