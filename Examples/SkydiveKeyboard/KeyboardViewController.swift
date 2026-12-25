import Foundation
import Network
import UIKit

/// Wire protocol messages exchanged over 127.0.0.1:47891 (newline-delimited JSON).
private struct KeyboardInboundCommand: Decodable, Sendable {
    let type: String
    let id: String?
    let text: String?
    let count: Int?
    let sessionActive: Bool?
}

/// Manages a single loopback TCP connection to the Skydive host app on a
/// dedicated serial queue so all Network.framework state stays race-free under
/// Swift 6 strict concurrency.
private final class KeyboardLoopbackClient: @unchecked Sendable {
    static let port: UInt16 = 47891
    private static let maxLineBytes = 128 * 1024

    private let queue = DispatchQueue(label: "skydive.keyboard.loopback")
    private let instanceID = UUID().uuidString
    private let fullAccess: Bool
    private let onStatus: @Sendable (Bool, Bool) -> Void
    private let onCommand: @Sendable (KeyboardInboundCommand) -> Void

    private var active = false
    private var connection: NWConnection?
    private var connectionID = UUID()
    private var receiveBuffer = Data()
    private var reconnectWork: DispatchWorkItem?
    private var keepaliveTimer: DispatchSourceTimer?

    init(
        fullAccess: Bool,
        onStatus: @escaping @Sendable (Bool, Bool) -> Void,
        onCommand: @escaping @Sendable (KeyboardInboundCommand) -> Void
    ) {
        self.fullAccess = fullAccess
        self.onStatus = onStatus
        self.onCommand = onCommand
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.active else { return }
            self.active = true
            self.connectNow()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            self.active = false
            self.reconnectWork?.cancel()
            self.reconnectWork = nil
            self.keepaliveTimer?.cancel()
            self.keepaliveTimer = nil
            if let conn = self.connection {
                let bye = self.encodeLine(["type": "bye", "id": self.instanceID])
                if let bye {
                    conn.send(content: bye, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                } else {
                    conn.cancel()
                }
                self.connection = nil
            }
            self.receiveBuffer.removeAll(keepingCapacity: false)
            self.onStatus(false, false)
        }
    }

    func sendAck(id: String, ok: Bool, error: String? = nil) {
        queue.async { [weak self] in
            guard let self, let conn = self.connection else { return }
            var payload: [String: Any] = ["type": "ack", "id": id, "ok": ok]
            if let error { payload["error"] = error }
            guard let data = self.encodeLine(payload) else { return }
            conn.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    private func connectNow() {
        guard active else { return }
        reconnectWork?.cancel()
        reconnectWork = nil
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        connection?.cancel()
        receiveBuffer.removeAll(keepingCapacity: true)

        guard let nwPort = NWEndpoint.Port(rawValue: Self.port) else { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: params)
        let cid = UUID()
        self.connection = conn
        self.connectionID = cid

        conn.stateUpdateHandler = { [weak self] state in
            guard let self, self.connectionID == cid, let current = self.connection else { return }
            switch state {
            case .ready:
                self.onStatus(true, false)
                self.sendHello(on: current)
                self.startKeepalive(cid: cid)
                self.readLoop(cid: cid)
            case .failed, .cancelled:
                self.handleDisconnect(cid: cid)
            case .waiting:
                // Loopback host isn't listening yet; retry shortly instead of hanging in waiting.
                current.cancel()
                self.handleDisconnect(cid: cid)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func handleDisconnect(cid: UUID) {
        guard connectionID == cid else { return }
        connection = nil
        keepaliveTimer?.cancel()
        keepaliveTimer = nil
        receiveBuffer.removeAll(keepingCapacity: true)
        onStatus(false, false)
        guard active else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.connectNow()
        }
        reconnectWork = work
        queue.asyncAfter(deadline: .now() + .milliseconds(300), execute: work)
    }

    private func sendHello(on conn: NWConnection) {
        let payload: [String: Any] = [
            "type": "hello",
            "id": instanceID,
            "fullAccess": fullAccess,
        ]
        guard let data = encodeLine(payload) else { return }
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func startKeepalive(cid: UUID) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            guard let self, self.connectionID == cid, let current = self.connection, self.active else { return }
            guard let data = self.encodeLine(["type": "ping", "id": self.instanceID]) else { return }
            current.send(content: data, completion: .contentProcessed { [weak self] error in
                if error != nil, let self, self.connectionID == cid {
                    self.connection?.cancel()
                    self.handleDisconnect(cid: cid)
                }
            })
        }
        keepaliveTimer = timer
        timer.resume()
    }

    private func readLoop(cid: UUID) {
        guard connectionID == cid, let current = connection else { return }
        current.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.connectionID == cid else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainLines()
            }
            if isComplete || error != nil {
                self.connection?.cancel()
                self.handleDisconnect(cid: cid)
                return
            }
            self.readLoop(cid: cid)
        }
    }

    private func drainLines() {
        while let newlineIndex = receiveBuffer.firstIndex(of: 0x0A) {
            let lineData = receiveBuffer.subdata(in: receiveBuffer.startIndex..<newlineIndex)
            receiveBuffer.removeSubrange(receiveBuffer.startIndex...newlineIndex)
            guard !lineData.isEmpty, lineData.count <= Self.maxLineBytes else { continue }
            if let cmd = try? JSONDecoder().decode(KeyboardInboundCommand.self, from: lineData) {
                if cmd.type == "welcome" {
                    onStatus(true, cmd.sessionActive ?? false)
                } else {
                    onCommand(cmd)
                }
            }
        }
        if receiveBuffer.count > Self.maxLineBytes {
            receiveBuffer.removeAll(keepingCapacity: false)
        }
    }

    private func encodeLine(_ object: [String: Any]) -> Data? {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        data.append(0x0A)
        return data
    }
}

/// Minimal, low-memory custom keyboard extension that receives Unicode text
/// from the Skydive host app over 127.0.0.1 and inserts it directly via
/// `textDocumentProxy.insertText(_:)`, bypassing all third-party/Chinese IMEs.
@objc(KeyboardViewController)
final class KeyboardViewController: UIInputViewController {
    private var client: KeyboardLoopbackClient?
    private let statusDot = UIView()
    private let statusLabel = UILabel()
    private let globeButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)
    private var loadedAt = ProcessInfo.processInfo.systemUptime
    private var connected = false
    private var sessionActive = false

    override func viewDidLoad() {
        super.viewDidLoad()
        loadedAt = ProcessInfo.processInfo.systemUptime
        buildCompactBar()
        refreshStatusUI()
        // Start immediately in viewDidLoad so even when iOS collapses the soft
        // keyboard behind an external/virtual hardware keyboard, the host still
        // sees SkydiveKeyboard come online and can inject Unicode text.
        ensureClientStarted()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshStatusUI()
        ensureClientStarted()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ensureClientStarted()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        client?.stop()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        client?.stop()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        ensureClientStarted()
    }

    private func ensureClientStarted() {
        guard hasFullAccess else {
            refreshStatusUI()
            return
        }
        if client == nil {
            client = KeyboardLoopbackClient(
                fullAccess: true,
                onStatus: { [weak self] isConnected, isSessionActive in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.connected = isConnected
                        self.sessionActive = isSessionActive
                        self.refreshStatusUI()
                    }
                },
                onCommand: { [weak self] cmd in
                    Task { @MainActor [weak self] in
                        await self?.execute(cmd)
                    }
                }
            )
        }
        client?.start()
    }

    private func execute(_ cmd: KeyboardInboundCommand) async {
        // Give UIKit a brief moment right after cold load before touching textDocumentProxy.
        let sinceLoad = ProcessInfo.processInfo.systemUptime - loadedAt
        if sinceLoad < 0.04 {
            try? await Task.sleep(for: .milliseconds(35))
        }
        let jobID = cmd.id ?? ""
        switch cmd.type {
        case "insert":
            guard let text = cmd.text, !text.isEmpty else {
                client?.sendAck(id: jobID, ok: false, error: "emptyText")
                return
            }
            // Insert in bounded chunks so long pastes never stall the target text view.
            let chunkSize = 512
            if text.count <= chunkSize {
                textDocumentProxy.insertText(text)
            } else {
                var idx = text.startIndex
                while idx < text.endIndex {
                    let end = text.index(idx, offsetBy: chunkSize, limitedBy: text.endIndex) ?? text.endIndex
                    textDocumentProxy.insertText(String(text[idx..<end]))
                    idx = end
                    if idx < text.endIndex {
                        try? await Task.sleep(for: .milliseconds(10))
                    }
                }
            }
            client?.sendAck(id: jobID, ok: true)

        case "delete":
            let count = max(1, min(cmd.count ?? 1, 200))
            for _ in 0..<count {
                textDocumentProxy.deleteBackward()
            }
            client?.sendAck(id: jobID, ok: true)

        case "nextKeyboard":
            advanceToNextInputMode()
            client?.sendAck(id: jobID, ok: true)

        default:
            if !jobID.isEmpty {
                client?.sendAck(id: jobID, ok: false, error: "unknownCommand")
            }
        }
    }

    private func buildCompactBar() {
        view.backgroundColor = .secondarySystemBackground

        let heightConstraint = view.heightAnchor.constraint(equalToConstant: 56)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true

        globeButton.setImage(UIImage(systemName: "globe"), for: .normal)
        globeButton.accessibilityLabel = "Next keyboard"
        globeButton.tintColor = .label
        globeButton.backgroundColor = .tertiarySystemBackground
        globeButton.layer.cornerRadius = 8
        globeButton.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)

        deleteButton.setImage(UIImage(systemName: "delete.left"), for: .normal)
        deleteButton.accessibilityLabel = "Delete"
        deleteButton.tintColor = .label
        deleteButton.backgroundColor = .tertiarySystemBackground
        deleteButton.layer.cornerRadius = 8
        deleteButton.addTarget(self, action: #selector(tapDelete), for: .touchUpInside)

        returnButton.setImage(UIImage(systemName: "return"), for: .normal)
        returnButton.accessibilityLabel = "Return"
        returnButton.tintColor = .label
        returnButton.backgroundColor = .tertiarySystemBackground
        returnButton.layer.cornerRadius = 8
        returnButton.addTarget(self, action: #selector(tapReturn), for: .touchUpInside)

        statusDot.layer.cornerRadius = 4.5
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9),
        ])

        statusLabel.font = .systemFont(ofSize: 13, weight: .medium)
        statusLabel.textColor = .label
        statusLabel.numberOfLines = 1
        statusLabel.lineBreakMode = .byTruncatingTail

        let centerStack = UIStackView(arrangedSubviews: [statusDot, statusLabel])
        centerStack.axis = .horizontal
        centerStack.alignment = .center
        centerStack.spacing = 7

        let bar = UIStackView(arrangedSubviews: [globeButton, centerStack, deleteButton, returnButton])
        bar.axis = .horizontal
        bar.alignment = .center
        bar.spacing = 8
        bar.translatesAutoresizingMaskIntoConstraints = false

        for btn in [globeButton, deleteButton, returnButton] {
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 42),
                btn.heightAnchor.constraint(equalToConstant: 38),
            ])
        }

        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 10),
            bar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -10),
            bar.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func refreshStatusUI() {
        if !hasFullAccess {
            statusDot.backgroundColor = .systemOrange
            statusLabel.text = "Skydive · 请在设置中开启「允许完全访问」"
        } else if connected && sessionActive {
            statusDot.backgroundColor = .systemGreen
            statusLabel.text = "Skydive 键盘 · 已连接（直写模式）"
        } else if connected {
            statusDot.backgroundColor = .systemBlue
            statusLabel.text = "Skydive 键盘 · 已就绪"
        } else {
            statusDot.backgroundColor = .systemGray
            statusLabel.text = "Skydive 键盘 · 待机中"
        }
    }

    @objc private func tapDelete() {
        textDocumentProxy.deleteBackward()
    }

    @objc private func tapReturn() {
        textDocumentProxy.insertText("\n")
    }
}
