import Foundation

/// Pure-Swift idle auto-sleep policy shared across voice, MCP, and keyboard input channels.
///
/// When `timeoutSeconds > 0`, any active session that receives no user input
/// (voice speech above noise floor, MCP prompt/control, in-app keyboard typing,
/// custom keyboard extension writes, or executed agent actions/replies) for at
/// least `timeoutSeconds` should automatically stop and release device resources.
public struct IdleSleepPolicy: Sendable, Equatable {
    public static let defaultTimeoutSeconds: Double = 300
    public static let minimumTimeoutSeconds: Double = 60
    public static let maximumTimeoutSeconds: Double = 3600
    public static let presetTimeoutsSeconds: [Double] = [0, 180, 300, 600, 900, 1800]

    public var timeoutSeconds: Double
    public private(set) var lastActivityAt: Double
    public private(set) var lastActivitySource: String

    public init(
        timeoutSeconds: Double = defaultTimeoutSeconds,
        startedAt: Double = 0,
        source: String = "start"
    ) {
        self.timeoutSeconds = Self.sanitizeTimeout(timeoutSeconds)
        self.lastActivityAt = startedAt
        self.lastActivitySource = source
    }

    public static func sanitizeTimeout(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 0 }
        return min(max(raw, minimumTimeoutSeconds), maximumTimeoutSeconds)
    }

    public mutating func setTimeout(_ raw: Double) {
        timeoutSeconds = Self.sanitizeTimeout(raw)
    }

    public mutating func recordActivity(at now: Double, source: String) {
        guard now.isFinite else { return }
        if now >= lastActivityAt {
            lastActivityAt = now
            lastActivitySource = source
        }
    }

    public func idleSeconds(at now: Double) -> Double {
        guard now.isFinite else { return 0 }
        return max(0, now - lastActivityAt)
    }

    public func remainingSeconds(at now: Double) -> Double? {
        guard timeoutSeconds > 0 else { return nil }
        return max(0, timeoutSeconds - idleSeconds(at: now))
    }

    public func shouldSleep(at now: Double) -> Bool {
        guard timeoutSeconds > 0 else { return false }
        return idleSeconds(at: now) >= timeoutSeconds
    }

    /// Detects real spoken voice activity from `SkydiveAudio.waveformSnapshot`.
    ///
    /// `Waveform.h` packs the newest 5 x 20 ms RMS levels (each 4 bits, range 0..8,
    /// ~-55 to -20 dBFS in 5 dB steps) into the lowest 20 bits. Requiring at least
    /// `minActiveWindows` windows at or above `minLevel` (default level 4, ~-35 dBFS)
    /// filters out quiet room hum and isolated clicks while responding immediately to speech.
    public static func hasVoiceActivity(
        waveformSnapshot: UInt64,
        minLevel: UInt64 = 4,
        minActiveWindows: Int = 2
    ) -> Bool {
        guard waveformSnapshot != 0, minActiveWindows > 0 else { return false }
        var active = 0
        for shift in stride(from: 0, through: 16, by: 4) {
            let level = (waveformSnapshot >> shift) & 0xF
            if level >= minLevel {
                active += 1
                if active >= minActiveWindows { return true }
            }
        }
        return false
    }

    public static func formatDuration(_ seconds: Double) -> String {
        let clamped = Int(sanitizeTimeout(seconds).rounded())
        guard clamped > 0 else { return "Off" }
        if clamped % 60 == 0 {
            let minutes = clamped / 60
            return minutes == 1 ? "1 min" : "\(minutes) min"
        }
        return "\(clamped)s"
    }
}
