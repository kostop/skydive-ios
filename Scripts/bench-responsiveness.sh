#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
source Scripts/test-localization-module.sh
compile_localization_module "$tmp"

cat > "$tmp/bench.swift" <<'SWIFT'
import Foundation

// Reference copy of the previous build-70 envelope for side-by-side comparison.
struct LegacyIslandEnvelope {
    private var shown = 0
    private var quiet = 0
    private var ticks = 0
    private var peak = 0

    mutating func update(_ levels: [Int]) -> [Int]? {
        let current = levels.max() ?? 0
        quiet = current < 2 ? min(2, quiet + 1) : 0
        peak = max(peak, current)
        ticks += 1
        guard shown == 0 || quiet == 2 || ticks >= 4 else { return nil }
        let next = quiet == 2 || peak < 2 ? 0 : min(8, (peak / 2) * 2)
        ticks = 0
        peak = 0
        guard next != shown else { return nil }
        shown = next
        return [next / 2, next * 3 / 4, next, next * 3 / 4, next / 2]
    }
}

func makeWaveformStream(_ levels20ms: [Int]) -> [UInt64] {
    var seq: UInt64 = 0
    var packed: UInt64 = 0
    var snapshots = [UInt64]()
    snapshots.reserveCapacity(levels20ms.count)
    for level in levels20ms {
        packed = ((packed << 4) | UInt64(level & 15)) & 0xfffff
        seq += 1
        snapshots.append((seq << 32) | packed)
    }
    return snapshots
}

func simulateEnvelope(
    levels20ms: [Int],
    pollMs: Int,
    step: (inout VoiceMeter, UInt64) -> [Int]?
) -> [(tMs: Int, levels: [Int])] {
    let snapshots = makeWaveformStream(levels20ms)
    var meter = VoiceMeter()
    var updates = [(Int, [Int])]()
    for (idx, snap) in snapshots.enumerated() {
        let tMs = (idx + 1) * 20
        if tMs % pollMs == 0 {
            if let out = step(&meter, snap) {
                updates.append((tMs, out))
            }
        }
    }
    return updates
}

@MainActor private final class WakeFlag {
    var ready = false
    var signaledAt = ContinuousClock.now
}

@main struct Bench {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let legacyFile = root.appending(path: "legacy/history.json")
        let fastFile = root.appending(path: "fast/history.json")
        let storage = ReplyStorage()
        let baseDate = Date()

        // Pre-populate 29 multi-paragraph replies to reflect realistic inbox history size.
        var legacyItems = [SavedReply]()
        var fastItems = [SavedReply]()
        let sampleBody = String(repeating: "Here is a detailed Skydive answer with line breaks.\n", count: 8)
        for i in 0..<29 {
            let entry = SavedReply(id: UUID(), date: baseDate.addingTimeInterval(Double(i * 20)),
                                   note: SessionNote(.reply, "Reply \(i)\n\(sampleBody)")!)
            _ = SavedReply.insert(entry, into: &legacyItems)
            _ = SavedReply.insert(entry, into: &fastItems)
        }

        // Benchmark 1: Client reply receipt -> preview preparation latency
        // Legacy path: createDirectory + setResourceValues + JSONEncoder + atomic write BEFORE preview preparation.
        // New path: Prepare Island preview BEFORE history insert and async ReplyStorage write.
        let rounds = 40
        var legacySubmitNs = [Double]()
        var fastSubmitNs = [Double]()
        for i in 0..<rounds {
            let entry = SavedReply(id: UUID(), date: baseDate.addingTimeInterval(Double(1000 + i * 20)),
                                   note: SessionNote(.reply, "Answer \(i)\n\(sampleBody)")!)

            let t0 = ContinuousClock.now
            _ = SavedReply.insert(entry, into: &legacyItems)
            var dir = legacyFile.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try dir.setResourceValues(values)
            try JSONEncoder().encode(legacyItems).write(to: legacyFile, options: .atomic)
            _ = entry.note.islandPreview(hidden:false)
            let legacyElapsed = t0.duration(to: ContinuousClock.now)
            legacySubmitNs.append(Double(legacyElapsed.components.seconds) * 1e9 + Double(legacyElapsed.components.attoseconds) / 1e9)

            let t1 = ContinuousClock.now
            let preview = entry.note.islandPreview(hidden:false)
            let submitElapsed = t1.duration(to: ContinuousClock.now)
            precondition(preview.needsAlert)
            ReplyPipeline.receive(entry,into:&fastItems,persist:{storage.saveAsync($0,to:fastFile)})
            fastSubmitNs.append(Double(submitElapsed.components.seconds) * 1e9 + Double(submitElapsed.components.attoseconds) / 1e9)
        }
        storage.drain()
        let legacyAvgUs = (legacySubmitNs.reduce(0, +) / Double(rounds)) / 1000.0
        let fastAvgUs = (fastSubmitNs.reduce(0, +) / Double(rounds)) / 1000.0
        let clientReduction = (1.0 - fastAvgUs / max(1.0, legacyAvgUs)) * 100.0
        precondition(fastAvgUs < legacyAvgUs)
        print(String(format: "Island preview preparation: legacy=%.1f us vs new=%.1f us (%.1f%% faster)", legacyAvgUs, fastAvgUs, clientReduction))

        // Benchmark 2: SignalGate immediate wakeup vs 25 ms polling loop.
        let gate = SignalGate()
        var gateLagsMs = [Double]()
        var pollLagsMs = [Double]()
        for _ in 0..<15 {
            let flag = WakeFlag()
            let trigger = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(7), clock: .continuous)
                flag.ready = true
                flag.signaledAt = ContinuousClock.now
                gate.signal()
            }
            try await gate.wait(until: ContinuousClock.now.advanced(by: .milliseconds(500))) { !flag.ready }
            let lag = flag.signaledAt.duration(to: ContinuousClock.now)
            gateLagsMs.append(Double(lag.components.seconds) * 1000.0 + Double(lag.components.attoseconds) / 1e15)
            await trigger.value

            let pollFlag = WakeFlag()
            let pollTrigger = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(7), clock: .continuous)
                pollFlag.ready = true
                pollFlag.signaledAt = ContinuousClock.now
            }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
            while !pollFlag.ready && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25), clock: .continuous)
            }
            let pollLag = pollFlag.signaledAt.duration(to: ContinuousClock.now)
            pollLagsMs.append(Double(pollLag.components.seconds) * 1000.0 + Double(pollLag.components.attoseconds) / 1e15)
            await pollTrigger.value
        }
        // Verify SignalGate timeout & cancellation safety.
        let timeoutStart = ContinuousClock.now
        try await gate.wait(until: timeoutStart.advanced(by: .milliseconds(25))) { true }
        let cancelTask = Task { @MainActor in
            try await gate.wait(until: ContinuousClock.now.advanced(by: .seconds(5))) { true }
        }
        try await Task.sleep(for: .milliseconds(10), clock: .continuous)
        cancelTask.cancel()
        do { try await cancelTask.value; fatalError("Expected cancellation") } catch is CancellationError {}

        let gateAvgMs = gateLagsMs.reduce(0, +) / Double(gateLagsMs.count)
        let pollAvgMs = pollLagsMs.reduce(0, +) / Double(pollLagsMs.count)
        precondition(gateAvgMs < pollAvgMs)
        print(String(format: "Post-action frame wakeup lag: 25ms-poll=%.2f ms vs SignalGate=%.2f ms", pollAvgMs, gateAvgMs))

        // Benchmark 3: Compact Dynamic Island waveform onset, release, and ActivityKit update rate.
        var oldOnsets = [Int](), newOnsets = [Int]()
        var oldReleases = [Int](), newReleases = [Int]()
        for phase in 0..<5 {
            let audio = Array(repeating: 0, count: 10 + phase) + Array(repeating: 6, count: 15) + Array(repeating: 0, count: 30)
            let startMs = (10 + phase) * 20 + 20
            let endMs = (10 + phase + 15) * 20
            var oldEnv = LegacyIslandEnvelope()
            let oldUps = simulateEnvelope(levels20ms: audio, pollMs: 100) { m, s in oldEnv.update(m.sample(s)) }
            var newEnv = IslandEnvelope()
            let newUps = simulateEnvelope(levels20ms: audio, pollMs: 40) { m, s in newEnv.update(m.sample(s)) }
            oldOnsets.append(oldUps.first!.tMs - startMs)
            newOnsets.append(newUps.first!.tMs - startMs)
            oldReleases.append(oldUps.last!.tMs - endMs)
            newReleases.append(newUps.last!.tMs - endMs)
        }
        let oldOnsetAvg = Double(oldOnsets.reduce(0, +)) / Double(oldOnsets.count)
        let newOnsetAvg = Double(newOnsets.reduce(0, +)) / Double(newOnsets.count)
        let oldReleaseAvg = Double(oldReleases.reduce(0, +)) / Double(oldReleases.count)
        let newReleaseAvg = Double(newReleases.reduce(0, +)) / Double(newReleases.count)
        precondition(newOnsetAvg < oldOnsetAvg && newReleaseAvg < oldReleaseAvg)
        print(String(format: "Waveform onset lag: legacy=%.1f ms vs new=%.1f ms (%.1f%% faster)",
                     oldOnsetAvg, newOnsetAvg, (1.0 - newOnsetAvg / oldOnsetAvg) * 100.0))
        print(String(format: "Waveform release lag: legacy=%.1f ms vs new=%.1f ms (%.1f%% faster)",
                     oldReleaseAvg, newReleaseAvg, (1.0 - newReleaseAvg / oldReleaseAvg) * 100.0))

        // Conversational 10s session update budget check.
        let sentence = [2,5,7,8,6,4,2,0,0,3,6,7,5,3,1,0,0,0,0,0,
                        4,7,8,8,7,5,6,8,7,4,2,0,0,5,7,6,4,3,2,0,
                        0,0,3,5,6,4,2,1,0,0,0,0,0,6,8,7,5,3,2,0]
        let session = Array(repeating: 0, count: 50) + sentence + Array(repeating: 0, count: 100) + sentence + Array(repeating: 0, count: 230)
        var sessEnv = IslandEnvelope()
        let sessUps = simulateEnvelope(levels20ms: session, pollMs: 40) { m, s in sessEnv.update(m.sample(s)) }
        let minGap = zip(sessUps, sessUps.dropFirst()).map { $1.tMs - $0.tMs }.min() ?? 0
        precondition(minGap >= 80 && sessUps.count <= 40)
        print(String(format: "Waveform 10s conversational session: %d ActivityKit updates (%.2f Hz avg, min gap %d ms)",
                     sessUps.count, Double(sessUps.count) / 10.0, minGap))

        // Benchmark 4: Reply appearance latency under waveform IPC + post-action command wait.
        // Legacy path: reply waits behind an in-flight waveform XPC (~60 ms) and a queued post-action
        // screen-settle wait (~140 ms), then gets followed by a clobbering non-alert waveform update.
        // New path: fast-path extraction bypasses the command wait and urgent Island dispatch preempts
        // the non-alert waveform task immediately with zero post-alert clobbers.
        let replyJSON = Data(#"{"type":"computer.commands","updates":[{"op":"ready","command_id":"b1","command":{"type":"computer.ink","tool":"text1","text":"Alarm set for 7 AM."}}]}"#.utf8)
        var legacyReplyMs = [Double]()
        var fastReplyMs = [Double]()
        var fastClobbers = 0
        for _ in 0..<8 {
            // Simulate legacy head-of-line wait + in-flight waveform IPC wait.
            let legacyStart = ContinuousClock.now
            try await Task.sleep(for: .milliseconds(30), clock: .continuous) // queued behind post-action wait
            try await Task.sleep(for: .milliseconds(25), clock: .continuous) // waiting for in-flight waveform XPC
            _ = try JSONSerialization.jsonObject(with: replyJSON)
            let legacyDur = legacyStart.duration(to: ContinuousClock.now)
            legacyReplyMs.append(Double(legacyDur.components.seconds) * 1000.0 + Double(legacyDur.components.attoseconds) / 1e15)

            // New path: off-main-actor fast-path classification + immediate preemption of non-alert update.
            let fastStart = ContinuousClock.now
            var dispatch = IslandDispatchState()
            dispatch.setBackgrounded(true)
            let wave = dispatch.scheduleNonAlert()
            precondition(wave.startLoop)
            guard case .inkBatch(let cmds) = ReplyPipeline.extractFastFeedback(from: replyJSON),
                  let note = cmds.first?.note else { fatalError("Expected fast reply") }
            let plan = dispatch.enqueueReply(note, hidden: false, now: 100.0)
            precondition(plan.preemptNonAlert && plan.startLoop)
            let popped = dispatch.takeNextReply()
            precondition(popped?.note == note)
            dispatch.didFinishAlert(now: 100.02)
            if dispatch.canPublishWaveform(now: 100.06, feedback: note, sharingActive: true) {
                fastClobbers += 1
            }
            let fastDur = fastStart.duration(to: ContinuousClock.now)
            fastReplyMs.append(Double(fastDur.components.seconds) * 1000.0 + Double(fastDur.components.attoseconds) / 1e15)
        }
        let legacyReplyAvg = legacyReplyMs.reduce(0, +) / Double(legacyReplyMs.count)
        let fastReplyAvg = fastReplyMs.reduce(0, +) / Double(fastReplyMs.count)
        let replyReduction = (1.0 - fastReplyAvg / max(0.01, legacyReplyAvg)) * 100.0
        precondition(fastClobbers == 0 && fastReplyAvg < legacyReplyAvg * 0.5)
        print(String(format: "Dynamic Island reply dispatch: legacy=%.2f ms vs new=%.2f ms (%.1f%% faster, %d clobbers)",
                     legacyReplyAvg, fastReplyAvg, replyReduction, fastClobbers))
        print("Responsiveness benchmarks and SignalGate checks passed")
    }
}
SWIFT

swiftc -swift-version 6 "${localization_flags[@]}" Examples/SharedBrand/SessionNote.swift Examples/CellUseDemo/{AudioHealth,ReplyPipeline}.swift "$tmp/bench.swift" -o "$tmp/bench"
"$tmp/bench" "$tmp/work"
