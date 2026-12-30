import difflib
import hashlib
import json
import argparse
from pathlib import Path

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description='Regenerate the pinned transport patch from a pristine upstream checkout.')
parser.add_argument('--reference', type=Path, required=True, help='Unmodified checkout at the revision in dependencies.json')
reference = parser.parse_args().reference.resolve()
prefix = 'Packages/DeviceHubKit/Sources/'
changes = {}

path = prefix + 'DeviceHubMedia/DeviceHubMedia.swift'
original = (reference / path).read_text()
addition = '''

/// Phone Probe's bounded diagnostics and explicit decoder-selection experiment.
/// Selection is captured when each decoder is created; authentication is unchanged.
public final class MediaFailureProbe: @unchecked Sendable {
    public static let shared = MediaFailureProbe()

    public enum DecoderMode: String, Codable, Sendable {
        case systemDefault, softwareOnly
    }

    public struct DecoderConfiguration: Codable, Equatable, Sendable {
        public let requestedMode: DecoderMode
        public let hardwareAccelerated: Bool?
        public let hardwareQueryStatus: Int32
    }

    public enum Source: String, Codable, Sendable {
        case videoToolbox, decoderSubmission, decoderOutput, missingConfiguration
        case nativeVideoFailure, nativeBufferSaturated, nativeInvalidAccessUnit, nativeInvalidConfiguration
        case nativeInvalidSequence, nativeMissingConfiguration, nativeMultipleConsumers
        case videoStreamEnded, frameStreamEnded
        case videoConsumerFailure, frameConsumerFailure
    }

    public struct Event: Codable, Equatable, Sendable {
        public let sequence: Int
        public let source: Source
        public let detail: String?
        public let status: Int32?
        public let nativeCode: String?
        public let nativeStage: String?
    }

    private let lock = NSLock()
    private var sequence = 0
    private var entries: [(UUID, Event)] = []
    private var selectedMode: DecoderMode = .systemDefault
    private var configurations: [(UUID, DecoderConfiguration)] = []
    public init() {}

    public var decoderMode: DecoderMode {
        get { lock.withLock { selectedMode } }
        set { lock.withLock { selectedMode = newValue } }
    }

    public func recordConfiguration(generation: SessionGeneration, mode: DecoderMode,
                                    hardwareAccelerated: Bool?, queryStatus: Int32) {
        lock.withLock {
            configurations.append((generation.rawValue, DecoderConfiguration(requestedMode: mode,
                hardwareAccelerated: hardwareAccelerated, hardwareQueryStatus: queryStatus)))
            if configurations.count > 16 { configurations.removeFirst(configurations.count - 16) }
        }
    }

    public func decoderConfigurations(generation: SessionGeneration) -> [DecoderConfiguration] {
        lock.withLock { configurations.filter { $0.0 == generation.rawValue }.map { $0.1 } }
    }

    public func record(generation: SessionGeneration, source: Source,
                       error: MediaDecoderError? = nil, status: Int32? = nil,
                       nativeCode: String? = nil, nativeStage: String? = nil) {
        lock.withLock {
            sequence += 1
            // MediaDecoderError is a closed vocabulary with no payload strings.
            let detail = error.map { String(describing: $0) }
            entries.append((generation.rawValue,
                Event(sequence: sequence, source: source, detail: detail, status: status,
                      nativeCode: nativeCode, nativeStage: nativeStage)))
            if entries.count > 32 { entries.removeFirst(entries.count - 32) }
        }
    }

    public func snapshot(generation: SessionGeneration) -> [Event] {
        lock.withLock { entries.filter { $0.0 == generation.rawValue }.map { $0.1 } }
    }
}
'''
changes[path] = (original, original.rstrip() + '\n' + addition)

path = prefix + 'DeviceHubTransport/RemoteSessionMediaOperation.swift'
original = (reference / path).read_text()
modified = original.replace('''                    else {
                        throw DeviceHubError.decoderFailed''', '''                    else {
                        MediaFailureProbe.shared.record(generation: generation, source: .missingConfiguration)
                        throw DeviceHubError.decoderFailed''')
modified = modified.replace('''                case .failed:
                    throw''', '''                case let .failed(failure):
                    switch failure.reason {
                    case .bufferSaturated:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeBufferSaturated)
                    case .invalidAccessUnit:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeInvalidAccessUnit)
                    case .invalidConfiguration:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeInvalidConfiguration)
                    case .invalidSequence:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeInvalidSequence)
                    case .missingConfiguration:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeMissingConfiguration)
                    case .multipleConsumers:
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeMultipleConsumers)
                    case let .native(native):
                        MediaFailureProbe.shared.record(generation: generation, source: .nativeVideoFailure,
                            nativeCode: native.code, nativeStage: native.stage)
                    }
                    throw''')
modified = modified.replace('''            throw DeviceHubError.decoderFailed
        } catch is CancellationError''', '''            MediaFailureProbe.shared.record(generation: generation, source: .videoStreamEnded)
            throw DeviceHubError.decoderFailed
        } catch is CancellationError''')
needle = '''        } catch let error as MediaDecoderError {
            await terminateForMediaFailure('''
assert modified.count(needle) == 2
modified = modified.replace(needle, '''        } catch let error as MediaDecoderError {
            MediaFailureProbe.shared.record(generation: generation, source: .decoderSubmission, error: error)
            await terminateForMediaFailure(''', 1)
modified = modified.replace(needle, '''        } catch let error as MediaDecoderError {
            MediaFailureProbe.shared.record(generation: generation, source: .decoderOutput, error: error)
            await terminateForMediaFailure(''', 1)
needle = '''        } catch {
            await terminateForMediaFailure(.decoderFailed)'''
assert modified.count(needle) == 2
modified = modified.replace(needle, '''        } catch {
            MediaFailureProbe.shared.record(generation: generation, source: .videoConsumerFailure)
            await terminateForMediaFailure(.decoderFailed)''', 1)
modified = modified.replace(needle, '''        } catch {
            MediaFailureProbe.shared.record(generation: generation, source: .frameConsumerFailure)
            await terminateForMediaFailure(.decoderFailed)''', 1)
modified = modified.replace('''            await terminateForMediaFailure(.decoderFailed)
        } catch is CancellationError''', '''            MediaFailureProbe.shared.record(generation: generation, source: .frameStreamEnded)
            await terminateForMediaFailure(.decoderFailed)
        } catch is CancellationError''')
changes[path] = (original, modified)

path = prefix + 'DeviceHubMedia/HEVCVideoDecoder.swift'
original = (reference / path).read_text()
modified = original.replace('''        guard status == noErr else {
            DeviceHubMediaTrace.emit(''', '''        guard status == noErr else {
            MediaFailureProbe.shared.record(generation: generation, source: .videoToolbox,
                error: mediaSystemError(operation: .submitFrame, status: status), status: status)
            DeviceHubMediaTrace.emit(''', 1)
modified = modified.replace('''        guard creationStatus == noErr, let session else {
            throw''', '''        guard creationStatus == noErr, let session else {
            MediaFailureProbe.shared.record(generation: generation, source: .videoToolbox,
                error: mediaSystemError(operation: .createDecompressionSession, status: creationStatus),
                status: creationStatus)
            throw''', 1)
modified = modified.replace('''        guard status == noErr else {
            fail(''', '''        guard status == noErr else {
            MediaFailureProbe.shared.record(generation: metadata.generation, source: .videoToolbox,
                error: mediaSystemError(operation: .completeFrame, status: status), status: status)
            fail(''', 1)
modified = modified.replace('''        guard conversionStatus == noErr, let image else {
            fail(''', '''        guard conversionStatus == noErr, let image else {
            MediaFailureProbe.shared.record(generation: metadata.generation, source: .videoToolbox,
                error: mediaSystemError(operation: .createImage, status: conversionStatus),
                status: conversionStatus)
            fail(''', 1)
assert modified.count('MediaFailureProbe.shared.record') == 4
modified = modified.replace('''    private let generation: SessionGeneration
''', '''    private let generation: SessionGeneration
    private let decoderMode: MediaFailureProbe.DecoderMode
''', 1)
modified = modified.replace('''        self.generation = generation
''', '''        self.generation = generation
        self.decoderMode = MediaFailureProbe.shared.decoderMode
''', 1)
modified = modified.replace('''        var session: VTDecompressionSession?
''', '''        let specification: CFDictionary? = decoderMode == .softwareOnly
            ? [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder:
                NSNumber(value: false)] as CFDictionary : nil
        var session: VTDecompressionSession?
''', 1)
modified = modified.replace('''            decoderSpecification: nil,
''', '''            decoderSpecification: specification,
''', 1)
modified = modified.replace('''        let propertyStatus = VTSessionSetProperty(
''', '''        var hardwareValue: CFTypeRef?
        let hardwareQueryStatus = VTSessionCopyProperty(session,
            key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
            allocator: kCFAllocatorDefault, valueOut: &hardwareValue)
        let hardwareAccelerated = hardwareQueryStatus == noErr
            ? (hardwareValue as? NSNumber)?.boolValue : nil
        MediaFailureProbe.shared.recordConfiguration(generation: generation, mode: decoderMode,
            hardwareAccelerated: hardwareAccelerated, queryStatus: hardwareQueryStatus)
        // A software experiment must never silently run on a confirmed hardware decoder.
        if decoderMode == .softwareOnly && hardwareAccelerated == true {
            VTDecompressionSessionInvalidate(session)
            throw MediaDecoderError.systemFailure(.createDecompressionSession, .unsupportedFormat)
        }

        let propertyStatus = VTSessionSetProperty(
''', 1)
changes[path] = (original, modified)

# Build 9 adds a separate, bounded PNG observation operation. The existing
# one-shot screenshot and video/input operations retain their semantics.
def change(path, replacements):
    if path in changes:
        original, modified = changes[path]
    else:
        original = modified = (reference / path).read_text()
    for before, after in replacements:
        assert modified.count(before) == 1, (path, before[:100])
        modified = modified.replace(before, after, 1)
    changes[path] = (original, modified)

change('Rust/DeviceHubFFI/include/device_hub_ffi.h', [(
    '#define DH_REMOTE_OPERATION_PAIR_VERIFY ((DhRemoteOperation)3)',
    '#define DH_REMOTE_OPERATION_PAIR_VERIFY ((DhRemoteOperation)3)\n'
    '// Phone Probe: bounded PNG observation with authenticated tap input.\n'
    '#define DH_REMOTE_OPERATION_SCREENSHOT_PROBE ((DhRemoteOperation)4)')])
change('Rust/DeviceHubFFI/src/abi.rs', [(
    '    PairVerify = 3,',
    '    PairVerify = 3,\n    /// Phone Probe: bounded PNG observation with tap input, without video.\n    ScreenshotProbe = 4,')])
change('Rust/DeviceHubFFI/src/model.rs', [(
    'pub(crate) enum RemoteMode {\n    Screenshot,',
    'pub(crate) enum RemoteMode {\n    ScreenshotProbe,\n    Screenshot,'), (
    '            value if value == crate::abi::DhRemoteOperation::Screenshot as u32 => {',
    '''            value if value == crate::abi::DhRemoteOperation::ScreenshotProbe as u32 => {
                if !offer.is_empty() {
                    return Err(ValidationError::new(
                        "Screenshot probes must not include a video negotiator offer.",
                    ));
                }
                RemoteMode::ScreenshotProbe
            }
            value if value == crate::abi::DhRemoteOperation::Screenshot as u32 => {'''), (
    '    fn matching_auth_tag() -> [u8; 6] {',
    '''    #[test]
    fn screenshot_probe_preserves_authentication_and_rejects_media_offers() {
        let mode = crate::abi::DhRemoteOperation::ScreenshotProbe as u32;
        let tag = matching_auth_tag();
        assert!(matches!(copy_remote_operation(mode, &tag, &[]).unwrap().mode,
                         RemoteMode::ScreenshotProbe));
        assert!(copy_remote_operation(mode, &[3; 6], &[]).is_err());
        assert!(copy_remote_operation(mode, &tag, b"unexpected-media-offer").is_err());
    }

    fn matching_auth_tag() -> [u8; 6] {''')])
change('Rust/DeviceHubFFI/src/session.rs', [(
    'if matches!(&operation.mode, crate::model::RemoteMode::ControlStream)',
    'if matches!(&operation.mode, crate::model::RemoteMode::ControlStream | crate::model::RemoteMode::ScreenshotProbe)')])
change('Rust/DeviceHubFFI/src/protocol.rs', [(
    '        RemoteMode::Screenshot => {',
    '''        RemoteMode::ScreenshotProbe => {
            let cancellation = cancellation.ok_or_else(|| PublicFailure::new(
                "invalid_state", "png_input", false, "Missing owned cancellation channel."))?;
            run_png_input_probe(&readiness, &mut adapter, &mut handshake, &emitter,
                                controls, cancellation).await
        }
        RemoteMode::Screenshot => {'''), (
    'fn nonzero_video_ssrc(identifier: uuid::Uuid) -> u32 {',
    (root / 'Patches/png-input-loop.rs').read_text() + '\nfn nonzero_video_ssrc(identifier: uuid::Uuid) -> u32 {'), (
    '    emitter.screenshot(screenshot, dimensions)\n}',
    '    emitter.screenshot(screenshot, dimensions)?;\n    Ok(dimensions)\n}'), (
    '    emitter: &EventEmitter,\n) -> Result<(), PublicFailure> {\n    emitter.phase(\n        DhConnectionPhase::CapturingScreenshot,',
    '    emitter: &EventEmitter,\n) -> Result<crate::png::PngDimensions, PublicFailure> {\n    emitter.phase(\n        DhConnectionPhase::CapturingScreenshot,'), (
    '                        &video_udp,\n                        VIDEO_SENDER_PORT,',
    '                        Some(&video_udp),\n                        VIDEO_SENDER_PORT,'), (
    '    video_udp: &tcp::handle::UdpSocketHandle,\n    remote_video_port: u16,',
    '    video_udp: Option<&tcp::handle::UdpSocketHandle>,\n    remote_video_port: u16,'), (
    '        ControlCommand::VideoControlDatagram(datagram) => video_udp\n            .send_to',
    '        ControlCommand::VideoControlDatagram(datagram) => video_udp\n            .ok_or_else(video_control_delivery_failed)?\n            .send_to')])
change('Sources/DeviceHubLive/DeviceHubNativeInputMarshaller.swift', [(
    '    case controlStream\n    case pairVerify',
    '    case controlStream\n    case pairVerify\n    case screenshotProbe'), (
    '        case .pairVerify:\n            DH_REMOTE_OPERATION_PAIR_VERIFY',
    '        case .pairVerify:\n            DH_REMOTE_OPERATION_PAIR_VERIFY\n        case .screenshotProbe:\n            DH_REMOTE_OPERATION_SCREENSHOT_PROBE'), (
    '        case .pairVerify:\n            false',
    '        case .pairVerify, .screenshotProbe:\n            false')])
change('Sources/DeviceHubLive/DeviceHubNativeSessionClient.swift', [(
    'static func deviceHubLive() throws -> Self {\n        try DeviceHubNativeSessionFactory(environment: .live).client',
    'static func deviceHubLive(probeScreenshots: Bool = false) throws -> Self {\n        try DeviceHubNativeSessionFactory(environment: .live, probeScreenshots: probeScreenshots).client'), (
    '        case pairVerify(NativeRemoteSessionRequest)',
    '        case pairVerify(NativeRemoteSessionRequest)\n        case screenshotProbe(NativeRemoteSessionRequest)'), (
    '            case let .pairVerify(request):\n                request.generation',
    '            case let .pairVerify(request), let .screenshotProbe(request):\n                request.generation'), (
    '            case let .pairVerify(request):\n                try await executor.createRemote(',
    '            case let .screenshotProbe(request):\n                try await executor.createRemote(request, operation: .screenshotProbe)\n            case let .pairVerify(request):\n                try await executor.createRemote('), (
    '    private let environment: Environment',
    '    private let environment: Environment\n    private let probeScreenshots: Bool'), (
    '    init(environment: Environment) throws {',
    '    init(environment: Environment, probeScreenshots: Bool = false) throws {\n        self.probeScreenshots = probeScreenshots'), (
    '    ) async throws(NativeSessionFailure) -> NativeSession {\n        let relay = DeviceHubNativeSessionRelay()',
    '    ) async throws(NativeSessionFailure) -> NativeSession {\n        if probeScreenshots {\n            return try await makeControlOnlySession(.screenshotProbe(request))\n        }\n        let relay = DeviceHubNativeSessionRelay()')])

# Skydive uses the screenshot probe. Both DeviceHub session constructors
# already pass nil for the receiver. Keep the transport's rejection path for unexpected video events.
live = 'Sources/DeviceHubLive/'
client = live + 'DeviceHubNativeSessionClient.swift'
original, source = changes[client]
assert source.count('            avConference: nil,\n') == 2
source = source.replace('            avConference: nil,\n', '')
source = source.replace('        avConference: DeviceHubAVConferenceSession?,\n', '')
source = source.replace('            avConference: avConference,\n', '')
source = source.replace('bind(relay, context: context, executor: executor)', 'bind(relay, executor: executor)')
source = source.replace('        context: DeviceHubNativeCallbackContext,\n        executor:', '        executor:')
source = source[:source.index('            receiverEvent:')] + source[source.index('            videoControl:'):]
changes[client] = (original, source)

# The relay also lives in the receiver file. Retain only the transport callbacks.
relay = live + 'DeviceHubAVConferenceSession.swift'
original = (reference / relay).read_text()
source = 'import Foundation\n\n' + original[original.index('final class DeviceHubNativeSessionRelay:'):original.index('    typealias ReceiverEventHandler')]
source += original[original.index('    typealias VideoNegotiationHandler'):original.index('    func receive(')]
source += original[original.index('    func sendVideoControl('):original.index('/// Serial, single-use')].rstrip() + '\n'
source = ''.join(line for line in source.splitlines(keepends=True) if 'receiverEvent' not in line)
changes[relay] = (original, source)

context = live + 'DeviceHubNativeCallbackContext.swift'
original = (reference / context).read_text()
source = original[:original.index('/// Reduces an AVConference')].rstrip() + '\n'
source = source[:source.index('    func handleReceiverEvent(')] + source[source.index('    func beginClosing('):]
source = source[:source.index('    private func handleDatagram(')] + source[source.index('    private func handleConfiguration('):]
source = source.replace('case let .datagram(datagram):\n            handleDatagram(datagram)',
                        'case .datagram:\n            fail(videoDatagramFailure)')
source = source[:source.index('        case let .videoNegotiationAnswer')] + '''        case .videoNegotiationAnswer:
            relay.completeVideoNegotiation(succeeded: false)
            fail(NativeSessionFailure(
                code: "video_receiver_rejected",
                stage: "video_negotiation",
                retryable: false
            ))
        }
    }

''' + source[source.index('    func handleMedia('):]
changes[context] = (original, source)
for path in (context, live + 'DeviceHubNativeSessionExecutor.swift'):
    original = (reference / path).read_text()
    source = changes.get(path, (original, original))[1]
    source = source.replace('avConference != nil || videoBridge != nil', 'videoBridge != nil')
    source = source.replace('AVConference callback queue', 'callback queue')
    for line in (
        'import DeviceHubPrivateMedia',
        '    private let avConference: DeviceHubAVConferenceSession?',
        '        avConference: DeviceHubAVConferenceSession? = nil,',
        '        avConference: DeviceHubAVConferenceSession?,',
        '        self.avConference = avConference',
        '        avConference?.invalidate()',
    ):
        source = source.replace(line + '\n', '')
    assert 'avConference' not in source
    changes[path] = (original, source)

# Keep screenshot geometry and native input readiness in sync with the PNG loop.
# The generated patch is the build artifact; this code and png-input-loop.rs
# are the source used to recreate it.
change('Rust/DeviceHubFFI/include/device_hub_ffi.h', [
    ('''#define DH_EVENT_INPUT_READY ((DhEventKind)18)
#define DH_EVENT_DISPLAY_GEOMETRY ((DhEventKind)19)

typedef uint32_t DhRemoteOperation;
''',
     '''#define DH_EVENT_INPUT_READY ((DhEventKind)18)
#define DH_EVENT_DISPLAY_GEOMETRY ((DhEventKind)19)
#define DH_EVENT_INPUT_SUSPENDED ((DhEventKind)20)

typedef uint32_t DhRemoteOperation;
'''),
])

change('Rust/DeviceHubFFI/src/abi.rs', [
    ('''    /// `display_geometry` contains device-reported orientation and pixel geometry.
    DisplayGeometry = 19,
}

''',
     '''    /// `display_geometry` contains device-reported orientation and pixel geometry.
    DisplayGeometry = 19,
    /// Screenshot geometry is temporarily untrusted. Native input is suspended.
    InputSuspended = 20,
}

'''),
])

change('Rust/DeviceHubFFI/src/session.rs', [
    ('''    },
    InputReady,
    DisplayGeometry(DhDisplayGeometry),
    Completed,
''',
     '''    },
    InputReady,
    InputSuspended,
    DisplayGeometry(DhDisplayGeometry),
    Completed,
'''),
    ('''pub(crate) struct ControlGate {
    receiver: mpsc::Receiver<ControlCommand>,
    input_ready: Arc<AtomicBool>,
    video_control_ready: Arc<AtomicBool>,
    video_negotiation_pending: Arc<AtomicBool>,
''',
     '''pub(crate) struct ControlGate {
    receiver: mpsc::Receiver<ControlCommand>,
    input_ready: Arc<StdMutex<bool>>,
    video_control_ready: Arc<AtomicBool>,
    video_negotiation_pending: Arc<AtomicBool>,
'''),
    ('''impl ControlGate {
    pub(crate) fn enable_input(&self) {
        self.input_ready.store(true, Ordering::Release);
    }

''',
     '''impl ControlGate {
    pub(crate) fn enable_input(&self) {
        *self.input_ready.lock().unwrap() = true;
    }

    pub(crate) fn suspend_input(&mut self) -> bool {
        // Admission holds the same lock through enqueue, so after this point no
        // old input can slip back into the queue while we discard it.
        let mut ready = self.input_ready.lock().unwrap();
        if !std::mem::replace(&mut *ready, false) {
            return false;
        }
        while self.receiver.try_recv().is_ok() {}
        true
    }

'''),
    ('''}

impl Drop for ControlGate {
    fn drop(&mut self) {
        self.input_ready.store(false, Ordering::Release);
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
''',
     '''}

#[cfg(test)]
mod input_suspension_tests {
    use super::*;

    #[test]
    fn suspension_discards_pre_rotation_commands_and_reopens_for_stable_input() {
        let (send, receiver) = mpsc::channel(4);
        let mut gate = ControlGate {
            receiver,
            input_ready: Arc::new(StdMutex::new(false)),
            video_control_ready: Arc::new(AtomicBool::new(false)),
            video_negotiation_pending: Arc::new(AtomicBool::new(false)),
        };
        assert!(!gate.suspend_input());
        gate.enable_input();
        assert!(send.try_send(ControlCommand::Touch(TouchIntent::Tap { x: 1, y: 2 })).is_ok());
        assert!(gate.suspend_input());
        assert!(!*gate.input_ready.lock().unwrap());
        assert!(matches!(gate.receiver.try_recv(), Err(mpsc::error::TryRecvError::Empty)));
        assert!(!gate.suspend_input());
        gate.enable_input();
        assert!(*gate.input_ready.lock().unwrap());
        assert!(send.try_send(ControlCommand::Touch(TouchIntent::Tap { x: 3, y: 4 })).is_ok());
        assert!(matches!(gate.receiver.try_recv(), Ok(ControlCommand::Touch(TouchIntent::Tap { x: 3, y: 4 }))));
    }
}

impl Drop for ControlGate {
    fn drop(&mut self) {
        *self.input_ready.lock().unwrap() = false;
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
'''),
    ('''    pub(crate) fn input_ready(&self) -> Result<(), PublicFailure> {
        self.send(EventMessage::InputReady)
    }

''',
     '''    pub(crate) fn input_ready(&self) -> Result<(), PublicFailure> {
        self.send(EventMessage::InputReady)
    }

    pub(crate) fn input_suspended(&self) -> Result<(), PublicFailure> {
        self.send(EventMessage::InputSuspended)
    }

'''),
    ('''    emitter: EventEmitter,
    generation: DhGeneration,
    input_ready: Arc<AtomicBool>,
    lifecycle: Arc<AtomicU8>,
    media: MediaEmitter,
''',
     '''    emitter: EventEmitter,
    generation: DhGeneration,
    input_ready: Arc<StdMutex<bool>>,
    lifecycle: Arc<AtomicU8>,
    media: MediaEmitter,
'''),
    ('''        let (acknowledgements, acknowledgement_receiver) = mpsc::channel(ACK_QUEUE_CAPACITY);
        let (controls, control_receiver) = mpsc::channel(CONTROL_QUEUE_CAPACITY);
        let input_ready = Arc::new(AtomicBool::new(false));
        let video_control_ready = Arc::new(AtomicBool::new(false));
        let video_negotiation_pending = Arc::new(AtomicBool::new(false));
''',
     '''        let (acknowledgements, acknowledgement_receiver) = mpsc::channel(ACK_QUEUE_CAPACITY);
        let (controls, control_receiver) = mpsc::channel(CONTROL_QUEUE_CAPACITY);
        let input_ready = Arc::new(StdMutex::new(false));
        let video_control_ready = Arc::new(AtomicBool::new(false));
        let video_negotiation_pending = Arc::new(AtomicBool::new(false));
'''),
    ('''                        let _ = self.start.send(StartCommand::Shutdown);
                        let _ = self.cancel.send(true);
                        self.input_ready.store(false, Ordering::Release);
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
''',
     '''                        let _ = self.start.send(StartCommand::Shutdown);
                        let _ = self.cancel.send(true);
                        *self.input_ready.lock().unwrap() = false;
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
'''),
    ('''                        self.media.disable();
                        self.pending_request_id.store(0, Ordering::Release);
                        self.input_ready.store(false, Ordering::Release);
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
''',
     '''                        self.media.disable();
                        self.pending_request_id.store(0, Ordering::Release);
                        *self.input_ready.lock().unwrap() = false;
                        self.video_control_ready.store(false, Ordering::Release);
                        self.video_negotiation_pending
'''),
    ('''        intent: TouchIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::Touch(intent), "touch_input")
    }

''',
     '''        intent: TouchIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::Touch(intent), "touch_input")
    }

'''),
    ('''        intent: KeyboardIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::Keyboard(intent), "keyboard_input")
    }

''',
     '''        intent: KeyboardIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::Keyboard(intent), "keyboard_input")
    }

'''),
    ('''        intent: HardwareButtonIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(
            ControlCommand::HardwareButton(intent),
            "hardware_button_input",
''',
     '''        intent: HardwareButtonIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(
            generation,
            ControlCommand::HardwareButton(intent),
            "hardware_button_input",
'''),
    ('''        intent: RotationIntent,
    ) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::Rotate(intent), "rotation")
    }

    pub(crate) fn release_all_input(&self, generation: DhGeneration) -> Result<(), PublicFailure> {
        self.require_input_ready(generation)?;
        self.enqueue_control(ControlCommand::ReleaseAllInput, "input_cleanup")
    }

    fn require_input_ready(&self, generation: DhGeneration) -> Result<(), PublicFailure> {
        self.require_generation(generation, "input")?;
        self.require_ready_flag(
            &self.input_ready,
            "input",
            "Input requires authenticated HID services in the active generation.",
        )
    }

''',
     '''        intent: RotationIntent,
    ) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::Rotate(intent), "rotation")
    }

    pub(crate) fn release_all_input(&self, generation: DhGeneration) -> Result<(), PublicFailure> {
        self.enqueue_input(generation, ControlCommand::ReleaseAllInput, "input_cleanup")
    }

    fn enqueue_input(
        &self,
        generation: DhGeneration,
        command: ControlCommand,
        stage: &'static str,
    ) -> Result<(), PublicFailure> {
        self.require_generation(generation, "input")?;
        let ready = self.input_ready.lock().unwrap();
        if self.lifecycle.load(Ordering::Acquire) != STATE_RUNNING || !*ready {
            return Err(invalid_control_state(
                stage,
                "Input requires authenticated HID services and trusted display geometry.",
            ));
        }
        self.enqueue_control(command, stage)
    }

'''),
    ('''        let previous = self.lifecycle.swap(STATE_STOPPED, Ordering::AcqRel);
        self.pending_request_id.store(0, Ordering::Release);
        self.input_ready.store(false, Ordering::Release);
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
''',
     '''        let previous = self.lifecycle.swap(STATE_STOPPED, Ordering::AcqRel);
        self.pending_request_id.store(0, Ordering::Release);
        *self.input_ready.lock().unwrap() = false;
        self.video_control_ready.store(false, Ordering::Release);
        self.video_negotiation_pending
'''),
    ('''        EventMessage::InputReady => (
            DhEventKind::InputReady,
            DhSessionState::Connected,
            DhConnectionPhase::Streaming,
''',
     '''        EventMessage::InputReady => (
            DhEventKind::InputReady,
            DhSessionState::Connected,
            DhConnectionPhase::Streaming,
            0,
            0,
            DhBytes::empty(),
            None,
        ),
        EventMessage::InputSuspended => (
            DhEventKind::InputSuspended,
            DhSessionState::Connected,
            DhConnectionPhase::Streaming,
'''),
])

change('Rust/DeviceHubFFI/src/protocol.rs', [
    ('''    )?;
    let mut screenshot_client = open_screenshot_service(readiness, provider, handshake).await?;
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,
''',
     '''    )?;
    let mut screenshot_client = open_screenshot_service(readiness, provider, handshake).await?;
    let (screenshot, dimensions) = read_screenshot(&mut screenshot_client).await?;
    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}

async fn read_screenshot(
    screenshot_client: &mut ScreenCaptureServiceClient<Box<dyn idevice::ReadWrite>>,
) -> Result<(Vec<u8>, crate::png::PngDimensions), PublicFailure> {
    let screenshot = stage(
        SCREENSHOT_TIMEOUT,
'''),
    ('''        )
    })?;
    emitter.screenshot(screenshot, dimensions)?;
    Ok(dimensions)
}

''',
     '''        )
    })?;
    Ok((screenshot, dimensions))
}

'''),
])

change('Sources/DeviceHubLive/DeviceHubNativeSessionClient.swift', [
    ('''                     .displayGeometry,
                     .inputReady,
                     .pairingCode,
                     .pairingListenerReady,
''',
     '''                     .displayGeometry,
                     .inputReady,
                     .inputSuspended,
                     .pairingCode,
                     .pairingListenerReady,
'''),
])

change('Sources/DeviceHubLive/DeviceHubNativeCallbackContext.swift', [
    ('''                lock.withLock {
                    currentGeometry = geometry
                }
            }
''',
     '''                lock.withLock {
                    currentGeometry = geometry
                }
            } else if case .inputSuspended = event {
                lock.withLock {
                    currentGeometry = nil
                }
            }
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/RemoteSessionOperation.swift', [
    ('''            }

        case let .displayGeometry(geometry):
            displayGeometry = geometry
''',
     '''            }

        case .inputSuspended:
            didEmitHIDReadiness = false
            displayGeometry = nil
            try emit(.hidReadinessChanged(.unavailable))

        case let .displayGeometry(geometry):
            displayGeometry = geometry
'''),
    ('''        case let .screenshot(screenshot):
            let image = try decode(screenshot)
            let orientation: ScreenOrientation =
                screenshot.pixelSize.height >= screenshot.pixelSize.width
                    ? .portrait
                    : .landscapeLeft
            let metadata = ScreenshotMetadata(
                generation: generation,
                receivedAt: now(),
                pixelSize: screenshot.pixelSize,
                orientation: orientation
            )
''',
     '''        case let .screenshot(screenshot):
            let image = try decode(screenshot)
            let orientation: ScreenOrientation
            let nativePixels: PixelSize
            if let displayGeometry {
                orientation = displayGeometry.orientation
                nativePixels = displayGeometry.pixelSize
                guard screenshot.pixelSize == orientation.orientedSize(for: nativePixels) else {
                    return
                }
            } else if screenshot.pixelSize.width > screenshot.pixelSize.height {
                // Standalone screenshots have no input geometry.
                orientation = .landscapeLeft
                nativePixels = PixelSize(width: screenshot.pixelSize.height, height: screenshot.pixelSize.width)
            } else {
                orientation = .portrait
                nativePixels = screenshot.pixelSize
            }
            let metadata = ScreenshotMetadata(
                generation: generation,
                receivedAt: now(),
                pixelSize: nativePixels,
                orientation: orientation
            )
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/NativeSessionLifecycle.swift', [
    ('''    /// The authenticated remote HID service is ready for ordered input.
    case inputReady
    case pairingCode(PairingCode)
    case pairingListenerReady(port: UInt16)
''',
     '''    /// The authenticated remote HID service is ready for ordered input.
    case inputReady
    /// PNG capture temporarily lost trusted touch geometry.
    case inputSuspended
    case pairingCode(PairingCode)
    case pairingListenerReady(port: UInt16)
'''),
    ('''        case .inputReady:
            "input-ready"
        case .pairingCode:
            "pairing-code"
''',
     '''        case .inputReady:
            "input-ready"
        case .inputSuspended:
            "input-suspended"
        case .pairingCode:
            "pairing-code"
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/PairingOperation.swift', [
    ('''             .displayGeometry,
             .inputReady,
             .rsdReady,
             .screenshot:
''',
     '''             .displayGeometry,
             .inputReady,
             .inputSuspended,
             .rsdReady,
             .screenshot:
'''),
])

change('Sources/DeviceHubLive/DeviceHubNativeEventDecoder.swift', [
    ('''        case DH_EVENT_INPUT_READY:
            return .event(.inputReady)

        case DH_EVENT_DISPLAY_GEOMETRY:
''',
     '''        case DH_EVENT_INPUT_READY:
            return .event(.inputReady)

        case DH_EVENT_INPUT_SUSPENDED:
            return .event(.inputSuspended)

        case DH_EVENT_DISPLAY_GEOMETRY:
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/DeviceHubClientLive.swift', [
    ('''    @MainActor
    public static func live(
        nativeSessions: NativeSessionClient,
        configuration: DeviceHubTransportConfiguration,
        diagnostics: DiagnosticRecorder,
        requestDiagnosticsUpload:
        @escaping @Sendable () async -> Void = {},
        pairingPersistence: PairingPersistenceClient = .liveValue
    ) -> Self {
        let diagnosticsPipeline = DeviceHubTransportDiagnosticsPipeline(
            recorder: diagnostics,
            requestUpload: requestDiagnosticsUpload
        )
        let bonjour = RemotePairingBonjourTransport.live(
            pairingPersistence: pairingPersistence,
            diagnostics: diagnostics,
            verifyCandidate: { deviceID, service in
                await verifyRemotePairingCandidate(
                    deviceID: deviceID,
                    service: service,
                    nativeSessions: nativeSessions,
                    pairingPersistence: pairingPersistence
                )
            }
        )
''',
     '''    @MainActor
    public static func live(
        nativeSessions: NativeSessionClient,
        configuration: DeviceHubTransportConfiguration,
        diagnostics: DiagnosticRecorder,
        requestDiagnosticsUpload:
        @escaping @Sendable () async -> Void = {},
        pairingPersistence: PairingPersistenceClient = .liveValue,
        directLoopbackEndpoint: NativeResolvedEndpoint? = nil
    ) -> Self {
        let diagnosticsPipeline = DeviceHubTransportDiagnosticsPipeline(
            recorder: diagnostics,
            requestUpload: requestDiagnosticsUpload
        )
        let bonjour = RemotePairingBonjourTransport.live(
            pairingPersistence: pairingPersistence,
            diagnostics: diagnostics,
            verifyCandidate: { deviceID, service in
                await verifyRemotePairingCandidate(
                    deviceID: deviceID,
                    service: service,
                    nativeSessions: nativeSessions,
                    pairingPersistence: pairingPersistence
                )
            },
            verifyCandidateOutcome: { deviceID, service in
                await verifyRemotePairingCandidateOutcome(
                    deviceID: deviceID,
                    service: service,
                    nativeSessions: nativeSessions,
                    pairingPersistence: pairingPersistence
                )
            },
            directLoopbackEndpoint: directLoopbackEndpoint
        )
'''),
    ('''func verifyRemotePairingCandidate(
    deviceID: DeviceID,
    service: ValidatedRemotePairingService,
    nativeSessions: NativeSessionClient,
    pairingPersistence: PairingPersistenceClient
) async -> Bool {
    guard !Task.isCancelled else {
        return false
    }

    var hintMatched = false
    do {
        let records = try await pairingPersistence.pairingRecords()
        guard let record = records.first(where: {
            $0.deviceID == deviceID
        }) else {
            return false
        }
        let expectedTag = RemotePairingAuthTag.compute(
            alternateIRK: record.peerAlternateIRK.withUnsafeBytes { Data($0) },
            serviceIdentifier: service.identifier
        )
        hintMatched = service.authTags.contains(expectedTag)
        guard hintMatched else {
            return false
        }
        let request = try await NativeRemoteSessionRequest(
            generation: SessionGeneration(rawValue: UUID()),
            controller: nativeController(
                pairingPersistence.loadOrCreateControllerIdentity()
            ),
            target: nativeTarget(record),
            service: nativeService(service)
        )
        try await nativeSessions.verifyRemotePairing(request)
        guard !Task.isCancelled else {
            return false
        }
        if case .provisionalAfterVerifiedM5 = record.completion {
            _ = try await pairingPersistence.commitM6(deviceID, Date())
        }
        return !Task.isCancelled
    } catch {
        if let failure = error as? NativeSessionFailure {
            candidateVerificationLogger.error(
                """
                Pair Verify candidate failed \\
                code=\\(failure.code, privacy: .public) \\
                stage=\\(failure.stage, privacy: .public) \\
                authTagHintMatched=\\(hintMatched, privacy: .public)
                """
            )
        }
        return false
    }
}
''',
     '''func verifyRemotePairingCandidate(
    deviceID: DeviceID,
    service: ValidatedRemotePairingService,
    nativeSessions: NativeSessionClient,
    pairingPersistence: PairingPersistenceClient
) async -> Bool {
    await verifyRemotePairingCandidateOutcome(
        deviceID: deviceID,
        service: service,
        nativeSessions: nativeSessions,
        pairingPersistence: pairingPersistence
    ) == .verified
}

func verifyRemotePairingCandidateOutcome(
    deviceID: DeviceID,
    service: ValidatedRemotePairingService,
    nativeSessions: NativeSessionClient,
    pairingPersistence: PairingPersistenceClient
) async -> RemotePairingBonjourTransport.CandidateVerificationOutcome {
    guard !Task.isCancelled else {
        return .terminalFailure
    }

    var hintMatched = false
    do {
        let records = try await pairingPersistence.pairingRecords()
        guard let record = records.first(where: {
            $0.deviceID == deviceID
        }) else {
            return .terminalFailure
        }
        let expectedTag = RemotePairingAuthTag.compute(
            alternateIRK: record.peerAlternateIRK.withUnsafeBytes { Data($0) },
            serviceIdentifier: service.identifier
        )
        hintMatched = service.authTags.contains(expectedTag)
        guard hintMatched else {
            return .terminalFailure
        }
        let request = try await NativeRemoteSessionRequest(
            generation: SessionGeneration(rawValue: UUID()),
            controller: nativeController(
                pairingPersistence.loadOrCreateControllerIdentity()
            ),
            target: nativeTarget(record),
            service: nativeService(service)
        )
        try await nativeSessions.verifyRemotePairing(request)
        guard !Task.isCancelled else {
            return .terminalFailure
        }
        if case .provisionalAfterVerifiedM5 = record.completion {
            _ = try await pairingPersistence.commitM6(deviceID, Date())
        }
        return Task.isCancelled ? .terminalFailure : .verified
    } catch {
        if let failure = error as? NativeSessionFailure {
            candidateVerificationLogger.error(
                """
                Pair Verify candidate failed \\
                code=\\(failure.code, privacy: .public) \\
                stage=\\(failure.stage, privacy: .public) \\
                authTagHintMatched=\\(hintMatched, privacy: .public)
                """
            )
            return failure.retryable ? .retryableFailure : .terminalFailure
        }
        return .terminalFailure
    }
}
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/BonjourBoundary.swift', [
    ('''enum BonjourTransportObservation: Equatable, Sendable {
    case ambiguousAnnouncement
    case malformedAnnouncement
    case resolutionFailed
    case unknownAnnouncement
}
''',
     '''enum BonjourTransportObservation: Equatable, Sendable {
    case ambiguousAnnouncement
    case localNetworkDenied
    case malformedAnnouncement
    case resolutionFailed
    case unknownAnnouncement
}
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/RemotePairingBonjourTransport.swift', [
    ('''    typealias CandidateVerifier =
        @Sendable (
            DeviceID,
            ValidatedRemotePairingService
        ) async -> Bool

    struct BrowsingState {
        let continuation:
            AsyncThrowingStream<
                [RemotePairingAvailability],
                Error
            >.Continuation
        var didStart = false
        var knownDevices: [KnownRemotePairingDevice]
''',
     '''    enum CandidateVerificationOutcome: Equatable, Sendable {
        case verified
        case retryableFailure
        case terminalFailure
    }

    typealias CandidateVerifier =
        @Sendable (
            DeviceID,
            ValidatedRemotePairingService
        ) async -> Bool
    typealias CandidateOutcomeVerifier =
        @Sendable (
            DeviceID,
            ValidatedRemotePairingService
        ) async -> CandidateVerificationOutcome

    struct BrowsingState {
        let continuation:
            AsyncThrowingStream<
                [RemotePairingAvailability],
                Error
            >.Continuation
        var browserFailed = false
        var didStart = false
        var directLoopbackRetryCount = 0
        var directLoopbackServiceKeys: Set<String> = []
        var retryableDirectLoopbackServiceKeys: Set<String> = []
        var knownDevices: [KnownRemotePairingDevice]
'''),
    ('''    private let browser: BonjourBrowserClient
    var activeCandidateDeviceID: DeviceID?
''',
     '''    private static let maxDirectLoopbackRetries = 8
    private static let directLoopbackRetryDelay: Duration = .milliseconds(2500)
    private let browser: BonjourBrowserClient
    let directLoopbackEndpoint: NativeResolvedEndpoint?
    var directLoopbackRetryTask: Task<Void, Never>?
    var directLoopbackRetryToken: UUID?
    var activeCandidateDeviceID: DeviceID?
'''),
    ('''    let verifyCandidate: CandidateVerifier

    init(
        loadKnownDevices:
        @escaping @Sendable () async throws
            -> [KnownRemotePairingDevice],
        loadPairableHostIdentity:
        @escaping @Sendable () async throws -> PairableHostIdentity,
        browser: BonjourBrowserClient,
        publisher: BonjourPublisherClient,
        verifyCandidate: @escaping CandidateVerifier,
        observe: @escaping DiagnosticSink,
        reportDiagnosticsFailure: @escaping @Sendable () -> Void = {}
    ) {
        self.browser = browser
        self.loadKnownDevices = loadKnownDevices
        self.loadPairableHostIdentity = loadPairableHostIdentity
        self.observe = { observation in
            do {
                try await observe(observation)
            } catch {
                reportDiagnosticsFailure()
            }
        }
        self.publisher = publisher
        self.verifyCandidate = verifyCandidate
    }
''',
     '''    let verifyCandidate: CandidateVerifier
    let verifyCandidateOutcome: CandidateOutcomeVerifier

    init(
        loadKnownDevices:
        @escaping @Sendable () async throws
            -> [KnownRemotePairingDevice],
        loadPairableHostIdentity:
        @escaping @Sendable () async throws -> PairableHostIdentity,
        browser: BonjourBrowserClient,
        publisher: BonjourPublisherClient,
        verifyCandidate: @escaping CandidateVerifier,
        observe: @escaping DiagnosticSink,
        reportDiagnosticsFailure: @escaping @Sendable () -> Void = {},
        verifyCandidateOutcome: CandidateOutcomeVerifier? = nil,
        directLoopbackEndpoint: NativeResolvedEndpoint? = nil
    ) {
        self.browser = browser
        self.directLoopbackEndpoint = directLoopbackEndpoint
        self.loadKnownDevices = loadKnownDevices
        self.loadPairableHostIdentity = loadPairableHostIdentity
        self.observe = { observation in
            do {
                try await observe(observation)
            } catch {
                reportDiagnosticsFailure()
            }
        }
        self.publisher = publisher
        self.verifyCandidate = verifyCandidate
        self.verifyCandidateOutcome = verifyCandidateOutcome ?? { deviceID, service in
            await verifyCandidate(deviceID, service) ? .verified : .terminalFailure
        }
    }
'''),
    ('''    @MainActor
    static func live(
        pairingPersistence: PairingPersistenceClient,
        diagnostics: DiagnosticRecorder,
        verifyCandidate: @escaping CandidateVerifier
    ) -> RemotePairingBonjourTransport {
''',
     '''    @MainActor
    static func live(
        pairingPersistence: PairingPersistenceClient,
        diagnostics: DiagnosticRecorder,
        verifyCandidate: @escaping CandidateVerifier,
        verifyCandidateOutcome: CandidateOutcomeVerifier? = nil,
        directLoopbackEndpoint: NativeResolvedEndpoint? = nil
    ) -> RemotePairingBonjourTransport {
'''),
    ('''            reportDiagnosticsFailure: {
                reportTransportDiagnosticsFailure(.locating)
            }
        )
    }
''',
     '''            reportDiagnosticsFailure: {
                reportTransportDiagnosticsFailure(.locating)
            },
            verifyCandidateOutcome: verifyCandidateOutcome,
            directLoopbackEndpoint: directLoopbackEndpoint
        )
    }
'''),
    ('''    func claimDevice(_ deviceID: DeviceID) async {
        guard claimedDeviceIDs.insert(deviceID).inserted else {
            return
        }
        if activeCandidateDeviceID == deviceID {
            await stopCandidateVerification()
        }
        guard var state = browsingState else {
            return
        }
        removePendingVerification(
            for: deviceID,
            state: &state
        )
        browsingState = state
        yieldAvailability(state)
        startCandidateVerificationIfNeeded(token: state.token)
    }

    /// Releases live-session ownership and reauthenticates any retained
    /// announcement that changed while the target was claimed.
    func releaseDevice(_ deviceID: DeviceID) {
        guard claimedDeviceIDs.remove(deviceID) != nil,
              var state = browsingState
        else {
            return
        }
        for serviceKey in state.servicesByName.keys.sorted()
            where state.matchesByServiceName[serviceKey] != deviceID
            && resolvedDeviceID(
                for: serviceKey,
                state: state
            ) == deviceID
        {
            state.rejectedServiceNames.remove(serviceKey)
            enqueueCandidateVerification(
                serviceKey,
                state: &state
            )
        }
        browsingState = state
        yieldAvailability(state)
        startCandidateVerificationIfNeeded(token: state.token)
    }
''',
     '''    func claimDevice(_ deviceID: DeviceID) async {
        guard claimedDeviceIDs.insert(deviceID).inserted else {
            return
        }
        cancelDirectLoopbackRetry()
        if activeCandidateDeviceID == deviceID
            || (directLoopbackEndpoint != nil && activeCandidateServiceKey != nil)
        {
            await stopCandidateVerification()
        }
        guard var state = browsingState else {
            return
        }
        if directLoopbackEndpoint != nil {
            state.pendingVerificationServiceNames.removeAll()
            state.queuedVerificationServiceNames.removeAll()
        } else {
            removePendingVerification(
                for: deviceID,
                state: &state
            )
        }
        browsingState = state
        yieldAvailability(state)
        startCandidateVerificationIfNeeded(token: state.token)
    }

    /// Releases live-session ownership and reauthenticates any retained
    /// announcement that changed while the target was claimed.
    func releaseDevice(_ deviceID: DeviceID) {
        guard claimedDeviceIDs.remove(deviceID) != nil,
              var state = browsingState
        else {
            return
        }
        cancelDirectLoopbackRetry()
        state.directLoopbackRetryCount = 0
        for key in state.directLoopbackServiceKeys {
            let wasMatched = state.matchesByServiceName[key] == deviceID
            if wasMatched {
                state.matchesByServiceName.removeValue(forKey: key)
            }
            if wasMatched || resolvedDeviceID(for: key, state: state) == deviceID {
                state.rejectedServiceNames.remove(key)
                state.retryableDirectLoopbackServiceKeys.remove(key)
            }
        }
        if directLoopbackEndpoint != nil {
            if claimedDeviceIDs.isEmpty {
                let retryableKeys = state.retryableDirectLoopbackServiceKeys
                state.retryableDirectLoopbackServiceKeys.removeAll()
                for key in retryableKeys {
                    state.rejectedServiceNames.remove(key)
                }
                for serviceKey in state.servicesByName.keys.sorted()
                    where state.matchesByServiceName[serviceKey] == nil
                {
                    if !state.directLoopbackServiceKeys.contains(serviceKey)
                        && resolvedDeviceID(
                            for: serviceKey,
                            state: state
                        ) == deviceID
                    {
                        state.rejectedServiceNames.remove(serviceKey)
                    }
                    enqueueCandidateVerification(
                        serviceKey,
                        state: &state
                    )
                }
            }
        } else {
            for serviceKey in state.servicesByName.keys.sorted()
                where state.matchesByServiceName[serviceKey] != deviceID
                && resolvedDeviceID(
                    for: serviceKey,
                    state: state
                ) == deviceID
            {
                state.rejectedServiceNames.remove(serviceKey)
                enqueueCandidateVerification(
                    serviceKey,
                    state: &state
                )
            }
        }
        browsingState = state
        yieldAvailability(state)
        startCandidateVerificationIfNeeded(token: state.token)
    }
'''),
    ('''        await stopCandidateVerification()
        guard
            var state = browsingState,
            state.token == browsingToken
        else {
            return
        }
        state.knownDevices = knownDevices
        state.matchesByServiceName.removeAll()
        state.pendingVerificationServiceNames.removeAll()
        state.queuedVerificationServiceNames.removeAll()
        state.rejectedServiceNames.removeAll()
        var observations: [BonjourTransportObservation] = []
        for serviceName in state.servicesByName.keys.sorted() {
''',
     '''        cancelDirectLoopbackRetry()
        await stopCandidateVerification()
        guard
            var state = browsingState,
            state.token == browsingToken
        else {
            return
        }
        guard state.didStart else {
            state.knownDevices = knownDevices
            browsingState = state
            return
        }
        state.knownDevices = knownDevices
        state.directLoopbackRetryCount = 0
        state.matchesByServiceName.removeAll()
        state.pendingVerificationServiceNames.removeAll()
        state.queuedVerificationServiceNames.removeAll()
        state.rejectedServiceNames.removeAll()
        state.retryableDirectLoopbackServiceKeys.removeAll()
        for key in state.directLoopbackServiceKeys {
            state.servicesByName.removeValue(forKey: key)
            state.revisionsByServiceName.removeValue(forKey: key)
        }
        state.directLoopbackServiceKeys.removeAll()
        var observations: [BonjourTransportObservation] = []
        for serviceName in state.servicesByName.keys.sorted() {
'''),
    ('''        browsingState = state
        yieldAvailability(state)
        startCandidateVerificationIfNeeded(token: state.token)

        for observation in observations {
''',
     '''        enqueueDirectLoopbackCandidates(in: &state)
        browsingState = state
        yieldAvailability(state)
        startCandidateVerificationIfNeeded(token: state.token)

        for observation in observations {
'''),
    ('''        do {
            try await browser.start { [weak self] event in
                Task {
                    await self?.receiveBrowserEvent(event, token: token)
                }
            }
        } catch {
            await finishAvailability(
                token: token,
                error: .browserStartFailed(code: error.code)
            )
            return
        }

        guard var state = browsingState, state.token == token else {
            return
        }
        state.didStart = true
        let pendingEvents = state.pendingEvents
        state.pendingEvents.removeAll()
        browsingState = state
        state.continuation.yield(
            availabilitySnapshot(
                knownDevices: state.knownDevices,
                reachableDeviceIDs: claimedDeviceIDs
            )
        )
        for event in pendingEvents {
            await receiveBrowserEvent(event, token: token)
        }
    }
''',
     '''        var browserStartFailed = false
        do {
            try await browser.start { [weak self] event in
                Task {
                    await self?.receiveBrowserEvent(event, token: token)
                }
            }
        } catch {
            if directLoopbackEndpoint == nil {
                await finishAvailability(
                    token: token,
                    error: .browserStartFailed(code: error.code)
                )
                return
            }
            browserStartFailed = true
            await browser.stop()
            await record(
                error.code == -65570 ? .localNetworkDenied : .resolutionFailed
            )
        }

        guard var state = browsingState, state.token == token else {
            return
        }
        state.browserFailed = browserStartFailed
        state.didStart = true
        let pendingEvents = browserStartFailed ? [] : state.pendingEvents
        state.pendingEvents.removeAll()
        if directLoopbackEndpoint != nil {
            enqueueDirectLoopbackCandidates(in: &state)
        }
        browsingState = state
        state.continuation.yield(
            availabilitySnapshot(
                knownDevices: state.knownDevices,
                reachableDeviceIDs: claimedDeviceIDs
            )
        )
        for event in pendingEvents {
            await receiveBrowserEvent(event, token: token)
        }
        if browsingState?.token == token {
            startCandidateVerificationIfNeeded(token: token)
        }
    }

    func cancelDirectLoopbackRetry() {
        directLoopbackRetryToken = nil
        directLoopbackRetryTask?.cancel()
        directLoopbackRetryTask = nil
    }

    func scheduleDirectLoopbackRetryIfNeeded(browsingToken: UUID) {
        guard
            directLoopbackEndpoint != nil,
            claimedDeviceIDs.isEmpty,
            directLoopbackRetryTask == nil,
            var state = browsingState,
            state.token == browsingToken,
            state.directLoopbackRetryCount < Self.maxDirectLoopbackRetries
        else {
            return
        }
        state.directLoopbackRetryCount += 1
        browsingState = state
        let retryToken = UUID()
        directLoopbackRetryToken = retryToken
        directLoopbackRetryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.directLoopbackRetryDelay)
            } catch {
                return
            }
            await self?.retryRejectedDirectLoopbackCandidates(
                browsingToken: browsingToken,
                retryToken: retryToken
            )
        }
    }

    private func retryRejectedDirectLoopbackCandidates(
        browsingToken: UUID,
        retryToken: UUID
    ) {
        guard directLoopbackRetryToken == retryToken else {
            return
        }
        directLoopbackRetryToken = nil
        directLoopbackRetryTask = nil
        guard
            !Task.isCancelled,
            directLoopbackEndpoint != nil,
            claimedDeviceIDs.isEmpty,
            var state = browsingState,
            state.token == browsingToken
        else {
            return
        }
        for key in state.retryableDirectLoopbackServiceKeys.sorted()
            where state.directLoopbackServiceKeys.contains(key)
            && state.servicesByName[key] != nil
            && state.matchesByServiceName[key] == nil
            && state.rejectedServiceNames.contains(key)
            && activeCandidateServiceKey != key
        {
            state.retryableDirectLoopbackServiceKeys.remove(key)
            state.rejectedServiceNames.remove(key)
            enqueueCandidateVerification(key, state: &state)
        }
        browsingState = state
        startCandidateVerificationIfNeeded(token: browsingToken)
    }

    /// Seeds direct local-VPN candidates for saved paired devices so discovery
    /// does not require Wi-Fi Bonjour advertisements. Pair Verify remains the
    /// full cryptographic authentication boundary before reachability is emitted.
    private func enqueueDirectLoopbackCandidates(in state: inout BrowsingState) {
        guard let endpoint = directLoopbackEndpoint else {
            return
        }
        for key in state.directLoopbackServiceKeys {
            state.servicesByName.removeValue(forKey: key)
            state.matchesByServiceName.removeValue(forKey: key)
            state.pendingVerificationServiceNames.removeAll { $0 == key }
            state.queuedVerificationServiceNames.remove(key)
            state.rejectedServiceNames.remove(key)
            state.retryableDirectLoopbackServiceKeys.remove(key)
            state.revisionsByServiceName.removeValue(forKey: key)
        }
        state.directLoopbackServiceKeys.removeAll()
        state.retryableDirectLoopbackServiceKeys.removeAll()
        for device in state.knownDevices {
            let identifier = UUID().uuidString
            let authTag = device.authTag(for: identifier)
            guard
                let txtRecord = try? RemotePairingTXTCodec.encode([
                    RemotePairingTXTEntry(key: .identifier, value: identifier),
                    RemotePairingTXTEntry(
                        key: .authTag,
                        value: authTag.base64EncodedString()
                    ),
                    RemotePairingTXTEntry(key: .flags, value: "0"),
                    RemotePairingTXTEntry(key: .version, value: "26"),
                    RemotePairingTXTEntry(key: .minimumVersion, value: "8")
                ]),
                let service = try? ValidatedRemotePairingService(
                    serviceName: identifier,
                    hostName: "local-loopback.local.",
                    port: Int(endpoint.port),
                    resolvedEndpoints: [endpoint],
                    txtRecord: txtRecord
                )
            else {
                continue
            }
            let serviceKey = identifier.lowercased()
            state.nextCandidateRevision &+= 1
            state.revisionsByServiceName[serviceKey] = state.nextCandidateRevision
            state.servicesByName[serviceKey] = service
            state.directLoopbackServiceKeys.insert(serviceKey)
            enqueueCandidateVerification(serviceKey, state: &state)
        }
    }
'''),
    ('''        switch event {
        case let .failed(failure):
            await finishAvailability(
                token: token,
                error: .browserFailed(code: failure.code)
            )
''',
     '''        guard !state.browserFailed else {
            return
        }

        switch event {
        case let .failed(failure):
            if directLoopbackEndpoint != nil {
                state.browserFailed = true
                let bonjourKeys = Set(
                    state.servicesByName.keys.filter {
                        !state.directLoopbackServiceKeys.contains($0)
                    }
                )
                var removedAnyMatch = false
                for key in bonjourKeys {
                    if state.matchesByServiceName.removeValue(forKey: key) != nil {
                        removedAnyMatch = true
                    }
                    state.servicesByName.removeValue(forKey: key)
                    state.revisionsByServiceName.removeValue(forKey: key)
                    state.rejectedServiceNames.remove(key)
                }
                state.pendingVerificationServiceNames.removeAll {
                    bonjourKeys.contains($0)
                }
                state.queuedVerificationServiceNames.subtract(bonjourKeys)
                browsingState = state
                await browser.stop()
                if browsingState?.token == token,
                   let activeKey = activeCandidateServiceKey,
                   bonjourKeys.contains(activeKey)
                {
                    await stopCandidateVerification()
                }
                if let latestState = browsingState,
                   latestState.token == token
                {
                    if removedAnyMatch {
                        yieldAvailability(latestState)
                    }
                    startCandidateVerificationIfNeeded(token: token)
                }
                await record(
                    failure.code == -65570
                        ? .localNetworkDenied
                        : .resolutionFailed
                )
                return
            }
            await finishAvailability(
                token: token,
                error: .browserFailed(code: failure.code)
            )
'''),
    ('''            let serviceKey = serviceName.lowercased()
            let removedMatch = state.matchesByServiceName.removeValue(
                forKey: serviceKey
            )
            state.servicesByName.removeValue(forKey: serviceKey)
''',
     '''            let serviceKey = serviceName.lowercased()
            state.directLoopbackServiceKeys.remove(serviceKey)
            state.retryableDirectLoopbackServiceKeys.remove(serviceKey)
            let removedMatch = state.matchesByServiceName.removeValue(
                forKey: serviceKey
            )
            state.servicesByName.removeValue(forKey: serviceKey)
'''),
    ('''        guard
            state.servicesByName[serviceKey] != nil
            || state.servicesByName.count < 64
        else {
            await record(.unknownAnnouncement)
            return
        }
''',
     '''        let bonjourServiceCount = state.servicesByName.keys.filter {
            !state.directLoopbackServiceKeys.contains($0)
        }.count
        guard
            state.servicesByName[serviceKey] != nil
            || bonjourServiceCount < 64
        else {
            await record(.unknownAnnouncement)
            return
        }
'''),
    ('''        if needsActiveCancellation {
            await stopCandidateVerification()
            guard
                let currentState = browsingState,
                currentState.token == token,
                currentState.servicesByName[serviceKey] == service
            else {
                return
            }
            state = currentState
        }
''',
     '''        if needsActiveCancellation {
            await stopCandidateVerification()
            guard
                let currentState = browsingState,
                currentState.token == token
            else {
                return
            }
            guard currentState.servicesByName[serviceKey] == service else {
                startCandidateVerificationIfNeeded(token: token)
                return
            }
            state = currentState
        }
'''),
    ('''        browsingState = nil
        await stopCandidateVerification()
        await browser.stop()
    }

    private func finishAvailability(
        token: UUID,
        error: RemotePairingBonjourError?
    ) async {
        guard let state = browsingState, state.token == token else {
            return
        }
        browsingState = nil
        await stopCandidateVerification()
''',
     '''        browsingState = nil
        cancelDirectLoopbackRetry()
        await stopCandidateVerification()
        await browser.stop()
    }

    private func finishAvailability(
        token: UUID,
        error: RemotePairingBonjourError?
    ) async {
        guard let state = browsingState, state.token == token else {
            return
        }
        browsingState = nil
        cancelDirectLoopbackRetry()
        await stopCandidateVerification()
'''),
    ('''        case .ambiguousAnnouncement:
            .peerAuthenticationFailed
        case .malformedAnnouncement:
''',
     '''        case .ambiguousAnnouncement:
            .peerAuthenticationFailed
        case .localNetworkDenied:
            .localNetworkDenied
        case .malformedAnnouncement:
'''),
])

change('Packages/DeviceHubKit/Sources/DeviceHubTransport/RemotePairingBonjourTransport+CandidateVerification.swift', [
    ('''            let deviceID = resolvedDeviceID(
                for: serviceKey,
                state: state
            ),
            !claimedDeviceIDs.contains(deviceID)
        else {
            return
        }
''',
     '''            let deviceID = resolvedDeviceID(
                for: serviceKey,
                state: state
            ),
            !claimedDeviceIDs.contains(deviceID),
            !(directLoopbackEndpoint != nil && !claimedDeviceIDs.isEmpty)
        else {
            return
        }
'''),
    ('''            case let .job(job):
                let didVerify = await verifyCandidate(
                    job.deviceID,
                    job.service
                )
                guard !Task.isCancelled else {
                    break
                }
                await completeCandidateVerification(
                    job,
                    verifiedDeviceID: didVerify ? job.deviceID : nil,
                    browsingToken: browsingToken,
                    taskToken: taskToken
                )
''',
     '''            case let .job(job):
                let outcome = await verifyCandidateOutcome(
                    job.deviceID,
                    job.service
                )
                guard !Task.isCancelled else {
                    break
                }
                await completeCandidateVerification(
                    job,
                    outcome: outcome,
                    browsingToken: browsingToken,
                    taskToken: taskToken
                )
'''),
    ('''            guard
                let service = state.servicesByName[serviceKey],
                let revision = state.revisionsByServiceName[serviceKey]
            else {
                continue
            }
''',
     '''            guard
                let service = state.servicesByName[serviceKey],
                let revision = state.revisionsByServiceName[serviceKey],
                state.matchesByServiceName[serviceKey] == nil,
                !(directLoopbackEndpoint != nil && !claimedDeviceIDs.isEmpty)
            else {
                continue
            }
'''),
    ('''    private func completeCandidateVerification(
        _ job: CandidateVerificationJob,
        verifiedDeviceID: DeviceID?,
        browsingToken: UUID,
        taskToken: UUID
    ) async {
        guard
            candidateVerificationToken == taskToken,
            var state = browsingState,
            state.token == browsingToken,
            state.revisionsByServiceName[job.serviceKey] == job.revision,
            state.servicesByName[job.serviceKey] == job.service,
            !claimedDeviceIDs.contains(job.deviceID)
        else {
            return
        }

        activeCandidateDeviceID = nil
        activeCandidateServiceKey = nil
        if let verifiedDeviceID {
            state.rejectedServiceNames.remove(job.serviceKey)
            state.matchesByServiceName[job.serviceKey] = verifiedDeviceID
            browsingState = state
            yieldAvailability(state)
        } else {
            state.rejectedServiceNames.insert(job.serviceKey)
            browsingState = state
            await record(.unknownAnnouncement)
        }
    }
''',
     '''    private func completeCandidateVerification(
        _ job: CandidateVerificationJob,
        outcome: CandidateVerificationOutcome,
        browsingToken: UUID,
        taskToken: UUID
    ) async {
        guard
            candidateVerificationToken == taskToken,
            var state = browsingState,
            state.token == browsingToken,
            state.revisionsByServiceName[job.serviceKey] == job.revision,
            state.servicesByName[job.serviceKey] == job.service,
            !claimedDeviceIDs.contains(job.deviceID),
            !(directLoopbackEndpoint != nil && !claimedDeviceIDs.isEmpty)
        else {
            return
        }

        activeCandidateDeviceID = nil
        activeCandidateServiceKey = nil
        let isDirectLoopback = state.directLoopbackServiceKeys.contains(
            job.serviceKey
        )
        switch outcome {
        case .verified:
            state.rejectedServiceNames.remove(job.serviceKey)
            state.retryableDirectLoopbackServiceKeys.remove(job.serviceKey)
            state.matchesByServiceName[job.serviceKey] = job.deviceID
            if isDirectLoopback {
                state.directLoopbackRetryCount = 0
                if state.retryableDirectLoopbackServiceKeys.isEmpty {
                    cancelDirectLoopbackRetry()
                }
            }
            browsingState = state
            yieldAvailability(state)
        case .retryableFailure:
            state.rejectedServiceNames.insert(job.serviceKey)
            if isDirectLoopback {
                state.retryableDirectLoopbackServiceKeys.insert(job.serviceKey)
                browsingState = state
                scheduleDirectLoopbackRetryIfNeeded(
                    browsingToken: browsingToken
                )
            } else {
                browsingState = state
                await record(.unknownAnnouncement)
            }
        case .terminalFailure:
            state.rejectedServiceNames.insert(job.serviceKey)
            state.retryableDirectLoopbackServiceKeys.remove(job.serviceKey)
            browsingState = state
            if !isDirectLoopback {
                await record(.unknownAnnouncement)
            }
        }
    }
'''),
])

# Carry the route-checked utun index through the existing endpoint scope field.
# Only private IPv4 VPN peers are eligible; unscoped and IPv6 paths are unchanged.
change(prefix + 'DeviceHubTransport/NativeSessionBoundary.swift', [(
    '                address.count == 4,\n                scopeID == 0,',
    '''                address.count == 4,
                scopeID == 0 || address[0] == 10
                    || (address[0] == 172 && (16 ... 31).contains(address[1]))
                    || (address[0] == 192 && address[1] == 168),''')])
change('Rust/DeviceHubFFI/include/device_hub_ffi.h', [(
    'Required for link-local IPv6; zero for IPv4 and global IPv6.',
    'Interface index for link-local IPv6 or scoped private IPv4; otherwise zero.')])
change('Rust/DeviceHubFFI/src/abi.rs', [(
    'IPv6 interface scope, or zero for IPv4/global IPv6.',
    'Interface index for link-local IPv6 or scoped private IPv4; otherwise zero.')])
change('Rust/DeviceHubFFI/src/model.rs', [(
    '    pub(crate) endpoint: SocketAddr,',
    '    pub(crate) endpoint: SocketAddr,\n    pub(crate) ipv4_interface: u32,'), (
    '            endpoint,\n            identifier,\n            auth_tags,',
    '''            endpoint,
            ipv4_interface: if endpoint.is_ipv4() { raw.endpoint.scope_id } else { 0 },
            identifier,
            auth_tags,'''), (
    'if raw.scope_id != 0 || raw.address[4..].iter().any(|byte| *byte != 0) {',
    'if raw.address[4..].iter().any(|byte| *byte != 0) {'), (
    '            if address.is_unspecified() || address.is_multicast() {',
    '''            if address.is_unspecified() || address.is_multicast()
                || (raw.scope_id != 0 && !address.is_private())
            {'''), (
    '            endpoint: "[fe80::1234%7]:1234".parse().unwrap(),',
    '            endpoint: "[fe80::1234%7]:1234".parse().unwrap(),\n            ipv4_interface: 0,'), (
    '    fn endpoint_preserves_ipv6_scope_and_changes_only_the_port() {',
    '''    fn scoped_ipv4_requires_a_private_peer() {
        let mut raw = DhResolvedEndpoint {
            struct_size: size_of::<DhResolvedEndpoint>() as u32,
            family: DhIpFamily::Ipv4 as u32,
            address: [0; 16],
            scope_id: 7,
            port: 49152,
            reserved: 0,
        };
        raw.address[..4].copy_from_slice(&[192, 0, 2, 1]);
        assert!(copy_endpoint(&raw).is_err());
        raw.address[0] = 10;
        assert_eq!(copy_endpoint(&raw).unwrap().port(), 49152);
    }

    #[test]
    fn endpoint_preserves_ipv6_scope_and_changes_only_the_port() {''')])
change('Rust/DeviceHubFFI/Cargo.toml', [(
    'socket2 = "0.6"', 'socket2 = { version = "0.6", features = ["all"] }')])
change('Rust/DeviceHubFFI/src/protocol.rs', [(
    'async fn run_remote(',
    '''// Keep Pair Verify and the negotiated tunnel on the same verified VPN.
async fn connect_remote(endpoint: SocketAddr, interface: u32) -> std::io::Result<TcpStream> {
    let Some(index) = std::num::NonZeroU32::new(interface) else {
        return TcpStream::connect(endpoint).await;
    };
    #[cfg(any(target_os = "ios", target_os = "macos"))]
    {
        let socket = tokio::net::TcpSocket::new_v4()?;
        socket2::SockRef::from(&socket).bind_device_by_index_v4(Some(index))?;
        socket.connect(endpoint).await
    }
    #[cfg(not(any(target_os = "ios", target_os = "macos")))]
    {
        let _ = index;
        Err(std::io::ErrorKind::Unsupported.into())
    }
}

async fn run_remote('''), (
    '        TcpStream::connect(operation.service.endpoint),',
    '        connect_remote(operation.service.endpoint, operation.service.ipv4_interface),'), (
    '        TcpStream::connect(tunnel_endpoint),',
    '        connect_remote(tunnel_endpoint, operation.service.ipv4_interface),')])

patch = ''.join(''.join(difflib.unified_diff(old.splitlines(keepends=True), new.splitlines(keepends=True),
    fromfile='a/' + path, tofile='b/' + path)) for path, (old, new) in changes.items())
destination = root / 'Patches/devicehub-media-diagnostics.patch'
destination.parent.mkdir(exist_ok=True)
destination.write_bytes(patch.encode())
manifest = json.loads((root / 'dependencies.json').read_text())
manifest['deviceHub']['probePatch'] = {
    'path': 'Patches/devicehub-media-diagnostics.patch',
    'sha256': hashlib.sha256(patch.encode()).hexdigest(),
    'files': {path: {'before': hashlib.sha256(old.encode()).hexdigest(),
                     'after': hashlib.sha256(new.encode()).hexdigest()}
              for path, (old, new) in changes.items()}
}
(root / 'dependencies.json').write_bytes((json.dumps(manifest, indent=2) + '\n').encode('utf-8'))
print('Generated probe patch for', len(changes), 'pinned source files')
