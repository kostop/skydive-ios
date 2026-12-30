import CoreGraphics
import CoreVideo
import Foundation

// Pace only the outgoing stream. A pending action or a new sharing
// boundary always takes priority over idle throttling.
struct ScreenPacing {
    private var lastAttempt = Date.distantPast
    private var unchanged = 0

    mutating func shouldRender(_ stamp: Date, urgent: Bool) -> Bool {
        let interval = urgent ? 0.05 : (unchanged >= 3 ? 0.55 : 0.125)
        guard stamp.timeIntervalSince(lastAttempt) >= interval else { return false }
        lastAttempt = stamp
        return true
    }

    mutating func rendered(duplicate: Bool) {
        unchanged = duplicate ? min(3,unchanged+1) : 0
    }
}

// The worker writes a pooled buffer once. From then on the app only reads it.
struct PreparedScreen: @unchecked Sendable {
    let buffer: CVPixelBuffer
    let duplicate: Bool
    var moving = false
    var settleLimitReached = false
    var switchChanged = false
}

actor SkydiveRenderer {
    private var pool: CVPixelBufferPool?
    private var previous: CVPixelBuffer?
    private var previousTime = Date.distantPast
    private let width: Int
    private let height: Int

    init(width:Int,height:Int) {
        self.width = width
        self.height = height
    }

    // Only use the early frame for a localized green switch transition.
    // Other taps, scrolling lists and unrelated animations use the normal gate.
    private func changedSwitch(at point: CGPoint, base: UnsafeRawPointer, stride: Int) -> Bool {
        guard point.x > 0.73, let previous, CVPixelBufferGetBytesPerRow(previous) == stride,
              CVPixelBufferLockBaseAddress(previous,.readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(previous,.readOnly) }
        guard let old = CVPixelBufferGetBaseAddress(previous) else { return false }
        let cx = Int(point.x * Double(width)), cy = Int(point.y * Double(height))
        var gained = 0, lost = 0, outside = 0, samples = 0
        for y in Swift.stride(from:height/12,to:height-height/12,by:max(1,width/160)) {
            for x in Swift.stride(from:0,to:width,by:max(1,width/160)) {
                let offset = y*stride + x*4
                let a = old.load(fromByteOffset:offset,as:UInt32.self)
                let b = base.load(fromByteOffset:offset,as:UInt32.self)
                if abs(x-cx) < width/8 && abs(y-cy) < width/18 {
                    func green(_ pixel: UInt32) -> Bool {
                        let g = Int((pixel >> 8) & 255)
                        return g > 120 && g > Int((pixel >> 16) & 255)+48 && g > Int(pixel & 255)+36
                    }
                    if green(a) && !green(b) { lost += 1 }
                    if !green(a) && green(b) { gained += 1 }
                    samples += 1
                } else if a != b {
                    outside += 1
                    if outside > 24 { return false }
                }
            }
        }
        return samples > 0 && abs(gained-lost)*10 > samples
    }

    func prepare(_ image:CGImage, time:Date, compareWith:Date?, scrollEnded:Date? = nil,
                 tapTarget: CGPoint? = nil, reference: Date? = nil) -> PreparedScreen? {
        guard !Task.isCancelled else { return nil }
        if pool == nil {
            let format: [CFString:Any] = [
                kCVPixelBufferIOSurfacePropertiesKey:[:] as CFDictionary,
                kCVPixelBufferWidthKey:width, kCVPixelBufferHeightKey:height,
                kCVPixelBufferPixelFormatTypeKey:kCVPixelFormatType_32BGRA,
                kCVPixelBufferCGImageCompatibilityKey:true,
                kCVPixelBufferCGBitmapContextCompatibilityKey:true
            ]
            guard CVPixelBufferPoolCreate(nil,nil,format as CFDictionary,&pool) == kCVReturnSuccess else { return nil }
        }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil,pool,&output) == kCVReturnSuccess,
              let pixel = output, CVPixelBufferLockBaseAddress(pixel,[]) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixel,[]) }
        let stride = CVPixelBufferGetBytesPerRow(pixel)
        guard let base = CVPixelBufferGetBaseAddress(pixel),
              let context = CGContext(data:base,width:width,height:height,bitsPerComponent:8,bytesPerRow:stride,
                space:CGColorSpaceCreateDeviceRGB(),
                bitmapInfo:CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.setBlendMode(.copy)
        context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
        context.flush()
        // Compare two distinct post-action captures. A short minimum gap
        // avoids treating a burst of identical decoder output as settled.
        if let lift = scrollEnded, time.timeIntervalSince(lift) < 2 {
            let spacing = 0.12
            if previousTime > lift, time.timeIntervalSince(previousTime) < spacing {
                return PreparedScreen(buffer:pixel,duplicate:false,moving:true)
            }
            var moving = true
            if previousTime > lift, let previous, CVPixelBufferGetBytesPerRow(previous) == stride,
               CVPixelBufferLockBaseAddress(previous,.readOnly) == kCVReturnSuccess {
                defer { CVPixelBufferUnlockBaseAddress(previous,.readOnly) }
                if let last = CVPixelBufferGetBaseAddress(previous) {
                    var changed = 0
                    var samples = 0
                    var firstChanged = height
                    var lastChanged = -1
                    let inset = height/6
                    for y in Swift.stride(from:inset,to:height-inset/2,by:max(1,height/160)) {
                        let before = changed
                        for x in Swift.stride(from:width/32,to:width-width/32,by:max(1,width/96)) {
                            let offset = y * stride + x * 4
                            for channel in 0..<3 {
                                let a = Int(base.load(fromByteOffset:offset+channel,as:UInt8.self))
                                let b = Int(last.load(fromByteOffset:offset+channel,as:UInt8.self))
                                if abs(a-b) > 24 { changed += 1; break }
                            }
                            samples += 1
                        }
                        // Ignore isolated pixels when measuring how far changes span.
                        if changed - before >= 2 {
                            firstChanged = min(firstChanged,y)
                            lastChanged = y
                        }
                    }
                    // A fading control can keep changing after list rows stop.
                    // Give it an extra capture, then tolerate only a small patch
                    // confined to one short strip. Hold distributed row shifts.
                    let localized = time.timeIntervalSince(lift) >= 0.4 &&
                        lastChanged - firstChanged < height/9 && changed * 100 <= samples * 4
                    moving = changed * 100 > samples && !localized
                }
            }
            previous = pixel
            previousTime = time
            return PreparedScreen(buffer:pixel,duplicate:false,moving:moving)
        }
        if compareWith == previousTime, let previous, CVPixelBufferGetBytesPerRow(previous) == stride,
           CVPixelBufferLockBaseAddress(previous,.readOnly) == kCVReturnSuccess {
            defer { CVPixelBufferUnlockBaseAddress(previous,.readOnly) }
            // Ignore clock / Dynamic Island animation only for duplicate
            // suppression. Every submitted frame still includes the full UI.
            let offset = (height / 20) * stride
            if let last = CVPixelBufferGetBaseAddress(previous),
               memcmp(base.advanced(by:offset),last.advanced(by:offset),stride*height-offset) == 0 {
                return PreparedScreen(buffer:pixel,duplicate:true)
            }
        }
        let changed = tapTarget.map { reference == previousTime && changedSwitch(at:$0,base:base,stride:stride) } ?? false
        previous = pixel
        previousTime = time
        return PreparedScreen(buffer:pixel,duplicate:false,settleLimitReached:scrollEnded != nil,switchChanged:changed)
    }
}
