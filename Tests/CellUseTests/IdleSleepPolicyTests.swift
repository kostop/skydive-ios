import Testing
@testable import CellUse

@Test func idleSleepTriggersAfterTimeoutAcrossAllChannels() {
    var policy = IdleSleepPolicy(timeoutSeconds: 300, startedAt: 100, source: "start")
    #expect(!policy.shouldSleep(at: 399.9))
    #expect(policy.remainingSeconds(at: 250) == 150)

    // Voice activity resets countdown
    policy.recordActivity(at: 350, source: "voice")
    #expect(policy.lastActivitySource == "voice")
    #expect(!policy.shouldSleep(at: 649))

    // MCP input resets countdown
    policy.recordActivity(at: 600, source: "mcp")
    #expect(policy.lastActivitySource == "mcp")
    #expect(!policy.shouldSleep(at: 899))

    // Keyboard input resets countdown
    policy.recordActivity(at: 850, source: "keyboard")
    #expect(policy.lastActivitySource == "keyboard")
    #expect(!policy.shouldSleep(at: 1149))
    #expect(policy.shouldSleep(at: 1150))
    #expect(policy.remainingSeconds(at: 1200) == 0)
}

@Test func idleSleepDisabledNeverTriggers() {
    let policy = IdleSleepPolicy(timeoutSeconds: 0, startedAt: 10)
    #expect(policy.timeoutSeconds == 0)
    #expect(policy.remainingSeconds(at: 100_000) == nil)
    #expect(!policy.shouldSleep(at: 100_000))
}

@Test func idleSleepSanitizesBoundsAndFormats() {
    #expect(IdleSleepPolicy.sanitizeTimeout(-5) == 0)
    #expect(IdleSleepPolicy.sanitizeTimeout(10) == IdleSleepPolicy.minimumTimeoutSeconds)
    #expect(IdleSleepPolicy.sanitizeTimeout(99_999) == IdleSleepPolicy.maximumTimeoutSeconds)
    #expect(IdleSleepPolicy.formatDuration(0) == "Off")
    #expect(IdleSleepPolicy.formatDuration(300) == "5 min")
}

@Test func voiceActivityFiltersNoiseAndDetectsSpeech() {
    // Low ambient noise (levels 1, 2, 1, 2, 1) -> false
    let ambient: UInt64 = (1 << 32) | 0x12121
    #expect(!IdleSleepPolicy.hasVoiceActivity(waveformSnapshot: ambient))

    // Single brief spike (level 6 once, others 1) -> false
    let click: UInt64 = (2 << 32) | 0x11611
    #expect(!IdleSleepPolicy.hasVoiceActivity(waveformSnapshot: click))

    // Sustained speech (levels 4 and 5 across two 20ms windows) -> true
    let speech: UInt64 = (3 << 32) | 0x11452
    #expect(IdleSleepPolicy.hasVoiceActivity(waveformSnapshot: speech))
}
