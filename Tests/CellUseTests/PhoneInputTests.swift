import Foundation
import Testing
@testable import CellUse

@Test @MainActor func swipeHasOrderedEdgesAndNoRetryAfterPartialFailure() async throws {
    let action = PhoneAction.swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, duration: 0.6)
    var events: [PhoneInputEvent] = []
    var delays: [Double] = []
    try await PhoneInputDelivery.deliver(action, contextIsValid: { true }, send: { events.append($0) }, sleep: { delays.append($0) })
    #expect(events.count == 13 && delays.count == 12)
    #expect(events.first == .touch(x: 0.5, y: 0.8, phase: .began))
    guard case let .touch(x, y, phase) = events.last else { Issue.record("Missing release"); return }
    #expect(x == 0.5 && abs(y - 0.2) < 0.0001 && phase == .ended)
    #expect(abs(delays.reduce(0, +) - 0.6) < 0.0001)
    events = []
    enum Interrupted: Error { case disconnected }
    do {
        try await PhoneInputDelivery.deliver(action, contextIsValid: { true }, send: {
            events.append($0)
            if events.count == 3 { throw Interrupted.disconnected }
        }, sleep: { _ in })
        Issue.record("Partial delivery must fail")
    } catch {}
    #expect(events.count == 4 && events.last == .releaseAll)
    #expect(events.filter { $0 == .touch(x: 0.5, y: 0.8, phase: .began) }.count == 1)
}

@Test @MainActor func textPreflightRejectsEmptyAndOversizedStrings() async throws {
    var events: [PhoneInputEvent] = []
    for text in ["", String(repeating: "a", count: 32769)] {
        do {
            try await PhoneInputDelivery.deliver(.typeText(text), contextIsValid: { true }, send: { events.append($0) }, sleep: { _ in })
            Issue.record("Unsupported text accepted")
        } catch {}
    }
    #expect(events.isEmpty)
    try await PhoneInputDelivery.deliver(.typeText("Hello 20!"), contextIsValid: { true }, send: { events.append($0) }, sleep: { _ in })
    #expect(events == [.insertText("Hello 20!")])
}

@Test @MainActor func multilineAsciiAndUnicodeInsertAndShortcutsDeliver() async throws {
    for text in ["hi\n\t", "helloé", "你好，帮我发微信"] {
        var events: [PhoneInputEvent] = []
        try await PhoneInputDelivery.deliver(.typeText(text), contextIsValid: { true }, send: { events.append($0) }, sleep: { _ in })
        #expect(events == [.insertText(text)])
    }

    var multiEvents: [PhoneInputEvent] = []
    try await PhoneInputDelivery.deliver(.multiTap(x: 0.5, y: 0.5, count: 2), contextIsValid: { true }, send: { multiEvents.append($0) }, sleep: { _ in })
    #expect(multiEvents == [.tap(x: 0.5, y: 0.5), .tap(x: 0.5, y: 0.5)])

    var keyEvents: [PhoneInputEvent] = []
    try await PhoneInputDelivery.deliver(.shortcut("a", modifiers: .command), contextIsValid: { true }, send: { keyEvents.append($0) }, sleep: { _ in })
    #expect(keyEvents == [.modifiedCharacter("a", .command)])
}

@Test @MainActor func systemScreenshotCommitsOnceWithoutHIDOrPostCommitRetry() async throws {
    let action = PhoneAction.button(.screenshot)
    let decoded = try JSONDecoder().decode(PhoneAction.self, from: JSONEncoder().encode(action))
    var saves = 0
    try await PhoneInputDelivery.deliver(decoded, contextIsValid: { saves == 0 },
        send: { _ in Issue.record("Saving must not inject input") }, saveScreenshot: { saves += 1 })
    #expect(saves == 1)
}

@Test @MainActor func screenshotDenialAndStaleSessionDoNotReportSuccessOrInjectInput() async {
    enum Denied: Error { case photos }
    var saves = 0
    for valid in [false, true] {
        do {
            try await PhoneInputDelivery.deliver(.button(.screenshot), contextIsValid: { valid },
                send: { _ in Issue.record("Unexpected input") }, saveScreenshot: {
                    saves += 1
                    throw Denied.photos
                })
            Issue.record("Save must fail")
        } catch Denied.photos {
            #expect(valid)
        } catch PhoneInputDelivery.Failure.contextChanged {
            #expect(!valid)
        } catch { Issue.record("Unexpected save error") }
    }
    #expect(saves == 1)
}

@Test @MainActor func changedContextStopsRepeatedInputWithoutReplayingPrefix() async {
    var events: [PhoneInputEvent] = []
    do {
        try await PhoneInputDelivery.deliver(.key(.delete, modifiers: [], count: 4), contextIsValid: { events.count < 2 }, send: { events.append($0) }, sleep: { _ in })
        Issue.record("Should stop after context changed")
    } catch {}
    #expect(events == [.key(.delete, []), .key(.delete, []), .releaseAll])
}

@Test @MainActor func cancellationReleasesAnActiveTouch() async {
    var events: [PhoneInputEvent] = []
    do {
        try await PhoneInputDelivery.deliver(.swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, duration: 0.6),
            contextIsValid: { true }, send: { events.append($0) }, sleep: { _ in throw CancellationError() })
        Issue.record("Cancelled swipe completed")
    } catch {}
    #expect(events == [.touch(x: 0.5, y: 0.8, phase: .began), .releaseAll])
}

private func inputReadyRunner() -> (PhoneActionRunner, PhoneFrame) {
    var runner = PhoneActionRunner()
    runner.start(at: 0)
    _ = runner.offer(PhoneFrame(runID: runner.snapshot.runID, width: 1206, height: 2622, capturedAt: 3), inputReady: true, now: 3)
    let frame = PhoneFrame(runID: runner.snapshot.runID, width: 1206, height: 2622, capturedAt: 4.7)
    _ = runner.offer(frame, inputReady: true, now: 4.7)
    return (runner, frame)
}

@Test func newInputsRespectBindingsValidationAndRedactDiagnostics() throws {
    let actions: [PhoneAction] = [.typeText("private-example"), .swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, duration: 0.6)]
    for action in actions {
        var (runner, frame) = inputReadyRunner()
        let decision = PhoneDecision(runID: frame.runID, observationID: frame.id, action: action)
        let result = runner.resolve(decision, now: 4.8)
        let command = try #require(result)
        #expect(command.action == action && runner.snapshot.inputs.count == 1)
        let duplicate = runner.resolve(decision, now: 4.9)
        #expect(duplicate == nil)
        runner.acknowledge(command: command.id, accepted: false, now: 5)
        runner.acknowledge(command: command.id, accepted: true, now: 5.1)
        #expect(runner.snapshot.stopReason == "deliveryUncertainNoRetry")
        #expect(runner.snapshot.acceptedInputCount == 0)
        let report = String(decoding: try JSONEncoder().encode(runner.snapshot), as: UTF8.self)
        #expect(!report.contains("private-example") && !report.contains("fromX"))
    }
    for action: PhoneAction in [.typeText(""), .swipe(fromX: -1, fromY: 0.8, toX: 0.5, toY: 0.2, duration: 0.6),
        .swipe(fromX: 0.5, fromY: 0.8, toX: 0.5, toY: 0.2, duration: .nan)] {
        var (runner, frame) = inputReadyRunner()
        let command = runner.resolve(PhoneDecision(runID: frame.runID, observationID: frame.id, action: action), now: 4.8)
        #expect(command == nil && runner.snapshot.inputs.isEmpty && runner.snapshot.status == .stopped)
    }
}

@Test @MainActor func controlledVerticalSwipeStopsBeforeLifting() async throws {
    for vertical in [true, false] {
        let action = PhoneAction.swipe(fromX: 0.25, fromY: 0.25, toX: vertical ? 0.25 : 0.75,
                                       toY: vertical ? 0.75 : 0.25, duration: 0.35)
        var events: [PhoneInputEvent] = []
        var delays: [Double] = []
        try await PhoneInputDelivery.deliver(action, settleVertical: true, contextIsValid: { true },
                                             send: { events.append($0) }, sleep: { delays.append($0) })
        #expect(events.count == (vertical ? 14 : 13))
        if vertical {
            #expect(events.suffix(2).elementsEqual([.touch(x: 0.25, y: 0.75, phase: .moved),
                                                    .touch(x: 0.25, y: 0.75, phase: .ended)]))
            #expect(delays.last == 0.12)
        }
    }
}
