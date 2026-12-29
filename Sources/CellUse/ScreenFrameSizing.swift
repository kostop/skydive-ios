import Foundation

/// Orientation-aware canvas and screenshot sizing shared by WebRTC live streaming
/// and MCP JPEG snapshots so landscape screens keep the same clarity as portrait.
public enum ScreenFrameSizing {
    public struct Dimensions: Equatable, Sendable {
        public let width: Int
        public let height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    /// Computes even-aligned WebRTC canvas dimensions for the given displayed frame size.
    /// Keeps the shorter edge at `shortEdge` (default 720 px) while capping the longer edge
    /// at `maxLongEdge` (default 1920 px), so 1206x2622 -> 720x1566 and 2622x1206 -> 1566x720.
    public static func streamCanvas(
        pixelWidth: Int,
        pixelHeight: Int,
        shortEdge: Int = 720,
        maxLongEdge: Int = 1920
    ) -> Dimensions {
        let evenShort = shortEdge - (shortEdge % 2)
        let evenCapLong = maxLongEdge - (maxLongEdge % 2)
        guard pixelWidth > 0, pixelHeight > 0, evenShort >= 2, evenCapLong >= evenShort else {
            return Dimensions(width: 720, height: 1560)
        }
        func even(_ value: Double, cap: Int) -> Int {
            min(cap, max(2, 2 * Int((value / 2.0).rounded())))
        }
        let targetShort = Double(evenShort)
        let capLong = Double(evenCapLong)
        if pixelWidth <= pixelHeight {
            let rawLong = targetShort * Double(pixelHeight) / Double(pixelWidth)
            if rawLong > capLong {
                return Dimensions(
                    width: even(capLong * Double(pixelWidth) / Double(pixelHeight), cap: evenShort),
                    height: evenCapLong
                )
            }
            return Dimensions(width: evenShort, height: even(rawLong, cap: evenCapLong))
        } else {
            let rawLong = targetShort * Double(pixelWidth) / Double(pixelHeight)
            if rawLong > capLong {
                return Dimensions(
                    width: evenCapLong,
                    height: even(capLong * Double(pixelHeight) / Double(pixelWidth), cap: evenShort)
                )
            }
            return Dimensions(width: even(rawLong, cap: evenCapLong), height: evenShort)
        }
    }

    /// Computes JPEG screenshot dimensions without upscaling.
    /// When `explicitMaxWidth` is provided, caps width to `explicitMaxWidth`.
    /// When omitted, caps the shorter edge to `defaultShortEdge` (720 px) and the longer
    /// edge to `maxLongEdge` (1920 px) so landscape captures stay crisp instead of 720x331.
    public static func screenshot(
        pixelWidth: Int,
        pixelHeight: Int,
        explicitMaxWidth: Int?,
        defaultShortEdge: Int = 720,
        maxLongEdge: Int = 1920
    ) -> Dimensions? {
        guard pixelWidth > 0, pixelHeight > 0 else { return nil }
        if let maxWidth = explicitMaxWidth {
            guard maxWidth > 0 else { return nil }
            if pixelWidth > maxWidth {
                let scale = Double(maxWidth) / Double(pixelWidth)
                return Dimensions(
                    width: maxWidth,
                    height: max(1, Int((Double(pixelHeight) * scale).rounded()))
                )
            }
            return Dimensions(width: pixelWidth, height: pixelHeight)
        }
        guard defaultShortEdge > 0, maxLongEdge > 0 else { return nil }
        let shortSrc = Double(min(pixelWidth, pixelHeight))
        let longSrc = Double(max(pixelWidth, pixelHeight))
        let scale = min(1.0, min(Double(defaultShortEdge) / shortSrc, Double(maxLongEdge) / longSrc))
        if scale < 1.0 {
            return Dimensions(
                width: max(1, Int((Double(pixelWidth) * scale).rounded())),
                height: max(1, Int((Double(pixelHeight) * scale).rounded()))
            )
        }
        return Dimensions(width: pixelWidth, height: pixelHeight)
    }
}
