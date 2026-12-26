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
    let testMode: Bool?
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
    private let onStatus: @Sendable (Bool, Bool, Bool, Bool) -> Void
    private let onCommand: @Sendable (KeyboardInboundCommand) -> Void

    private var active = false
    private var connection: NWConnection?
    private var connectionID = UUID()
    private var receiveBuffer = Data()
    private var reconnectWork: DispatchWorkItem?
    private var keepaliveTimer: DispatchSourceTimer?

    init(
        fullAccess: Bool,
        onStatus: @escaping @Sendable (Bool, Bool, Bool, Bool) -> Void,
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
            self.onStatus(false, false, false, false)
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
                self.onStatus(true, false, false, false)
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
        onStatus(false, false, false, false)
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
                    onStatus(true, true, cmd.sessionActive ?? false, cmd.testMode ?? false)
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
    private let switchButton = UIButton(type: .system)
    private let pasteButton = UIButton(type: .system)
    private let clearButton = UIButton(type: .system)
    private let deleteButton = UIButton(type: .system)
    private let returnButton = UIButton(type: .system)
    private let keyFeedback = UISelectionFeedbackGenerator()
    private var showsGlobe: Bool?
    private var displayedReturnKeyType: UIReturnKeyType?
    private var loadedAt = ProcessInfo.processInfo.systemUptime
    private var isAppeared = false
    private var connected = false
    private var welcomeReceived = false
    private var sessionActive = false
    private var testMode = false
    private var pinnedOpen = false
    private var autoBounceTask: Task<Void, Never>?
    private var extendedHandshakeWaitThisAppearance = false
    private var didAutoBounceThisAppearance = false
    private var isAutoBouncing = false
    private var bounceRecoveryTask: Task<Void, Never>?
    private var deleteRepeatTask: Task<Void, Never>?
    private var didRepeatDelete = false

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
        isAppeared = false
        pinnedOpen = false
        extendedHandshakeWaitThisAppearance = false
        didAutoBounceThisAppearance = false
        isAutoBouncing = false
        cancelBounceRecovery()
        refreshStatusUI()
        refreshSwitchButton()
        refreshReturnButton()
        ensureClientStarted()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        isAppeared = true
        ensureClientStarted()
        evaluateAutoBounce()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        refreshSwitchButton()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        endAppearance()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        endAppearance()
    }

    override func textWillChange(_ textInput: (any UITextInput)?) {
        super.textWillChange(textInput)
        refreshReturnButton()
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        refreshReturnButton()
        ensureClientStarted()
    }

    private func endAppearance() {
        // Ignore switch requests queued for an appearance that is already ending.
        isAppeared = false
        didAutoBounceThisAppearance = true
        isAutoBouncing = false
        cancelAutoBounce()
        cancelBounceRecovery()
        cancelDeleteRepeat()
        client?.stop()
    }

    private func evaluateAutoBounce() {
        guard isAppeared, !pinnedOpen, hasFullAccess, !didAutoBounceThisAppearance else { return }
        if connected && welcomeReceived {
            if sessionActive || testMode {
                cancelAutoBounce()
            } else {
                switchBack()
            }
        } else if connected {
            if autoBounceTask == nil || !extendedHandshakeWaitThisAppearance {
                extendedHandshakeWaitThisAppearance = true
                scheduleAutoBounce(delayMs: 1500)
            }
        } else if autoBounceTask == nil {
            scheduleAutoBounce(delayMs: 750)
        }
    }

    private func scheduleAutoBounce(delayMs: Int = 750) {
        cancelAutoBounce()
        guard isAppeared, !pinnedOpen, hasFullAccess, !didAutoBounceThisAppearance else { return }
        autoBounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            self.autoBounceTask = nil
            guard self.isAppeared,
                  !self.pinnedOpen,
                  self.hasFullAccess,
                  !self.didAutoBounceThisAppearance,
                  !(self.connected && self.welcomeReceived && (self.sessionActive || self.testMode)) else { return }
            self.switchBack()
        }
    }

    private func cancelAutoBounce() {
        autoBounceTask?.cancel()
        autoBounceTask = nil
    }

    private func scheduleBounceRecovery() {
        cancelBounceRecovery()
        bounceRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            self.bounceRecoveryTask = nil
            self.isAutoBouncing = false
            self.refreshStatusUI()
        }
    }

    private func cancelBounceRecovery() {
        bounceRecoveryTask?.cancel()
        bounceRecoveryTask = nil
    }

    private func switchBack(automatically: Bool = true) {
        guard !automatically || !didAutoBounceThisAppearance else { return }
        if automatically {
            didAutoBounceThisAppearance = true
        }
        isAutoBouncing = true
        cancelAutoBounce()
        refreshStatusUI()
        advanceToNextInputMode()
        scheduleBounceRecovery()
    }

    private func ensureClientStarted() {
        guard hasFullAccess else {
            refreshStatusUI()
            return
        }
        if client == nil {
            client = KeyboardLoopbackClient(
                fullAccess: true,
                onStatus: { [weak self] isConnected, hasWelcome, isSessionActive, isTestMode in
                    DispatchQueue.main.async { [weak self] in
                        self?.updateStatus(
                            connected: isConnected,
                            welcomeReceived: hasWelcome,
                            sessionActive: isSessionActive,
                            testMode: isTestMode
                        )
                    }
                },
                onCommand: { [weak self] cmd in
                    if cmd.type == "nextKeyboard" {
                        // Deliver before the following welcome update, in wire order.
                        DispatchQueue.main.async { [weak self] in
                            self?.handleNextKeyboard(id: cmd.id ?? "")
                        }
                    } else {
                        Task { @MainActor [weak self] in
                            await self?.execute(cmd)
                        }
                    }
                }
            )
        }
        client?.start()
    }

    private func updateStatus(connected: Bool, welcomeReceived: Bool, sessionActive: Bool, testMode: Bool) {
        let wasConnected = self.connected
        let sessionStarted = !self.sessionActive && sessionActive
        self.connected = connected
        self.welcomeReceived = welcomeReceived
        self.sessionActive = sessionActive
        self.testMode = testMode

        if sessionStarted {
            didAutoBounceThisAppearance = false
        }

        if connected && welcomeReceived && (sessionActive || testMode) {
            extendedHandshakeWaitThisAppearance = false
            cancelAutoBounce()
            cancelBounceRecovery()
            isAutoBouncing = false
            refreshStatusUI()
            return
        }

        guard isAppeared else {
            refreshStatusUI()
            return
        }

        if connected && welcomeReceived {
            if !pinnedOpen && hasFullAccess && !didAutoBounceThisAppearance {
                switchBack()
                return
            }
        } else if connected {
            // TCP just became ready; extend once for the hello/welcome handshake so
            // an active session or Local Test isn't bounced before welcome arrives.
            if autoBounceTask == nil || !extendedHandshakeWaitThisAppearance {
                extendedHandshakeWaitThisAppearance = true
                scheduleAutoBounce(delayMs: 1500)
            }
        } else if autoBounceTask == nil {
            // Host disconnected or not running; rearm bounded auto-bounce so the bar
            // never remains stranded open.
            scheduleAutoBounce(delayMs: wasConnected ? 1200 : 750)
        }
        refreshStatusUI()
    }

    private func handleNextKeyboard(id: String) {
        guard !pinnedOpen else {
            client?.sendAck(id: id, ok: false, error: "pinnedOpen")
            return
        }
        client?.sendAck(id: id, ok: true)
        switchBack()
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

        default:
            if !jobID.isEmpty {
                client?.sendAck(id: jobID, ok: false, error: "unknownCommand")
            }
        }
    }

    private func buildCompactBar() {
        view.backgroundColor = .secondarySystemBackground

        let heightConstraint = view.heightAnchor.constraint(equalToConstant: 52)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true

        refreshSwitchButton()
        configureButton(pasteButton, title: "粘贴")
        pasteButton.addTarget(self, action: #selector(pinOpenForManualInput), for: .touchDown)
        pasteButton.addTarget(self, action: #selector(tapPaste), for: .touchUpInside)
        configureButton(clearButton, title: "清空")
        clearButton.addTarget(self, action: #selector(pinOpenForManualInput), for: .touchDown)
        clearButton.addTarget(self, action: #selector(tapClear), for: .touchUpInside)

        configureButton(deleteButton, symbol: "delete.left")
        deleteButton.accessibilityLabel = "退格"
        deleteButton.addTarget(self, action: #selector(startDeletePress), for: .touchDown)
        deleteButton.addTarget(self, action: #selector(finishDeletePress), for: .touchUpInside)
        deleteButton.addTarget(self, action: #selector(pauseDeleteRepeat), for: .touchDragExit)
        deleteButton.addTarget(self, action: #selector(cancelDeleteRepeat), for: [.touchUpOutside, .touchCancel])

        refreshReturnButton()
        returnButton.addTarget(self, action: #selector(pinOpenForManualInput), for: .touchDown)
        returnButton.addTarget(self, action: #selector(tapReturn), for: .touchUpInside)

        statusDot.layer.cornerRadius = 4
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 8),
            statusDot.heightAnchor.constraint(equalToConstant: 8),
        ])

        statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
        statusLabel.textColor = .label
        statusLabel.numberOfLines = 1
        statusLabel.adjustsFontSizeToFitWidth = true
        statusLabel.minimumScaleFactor = 0.8
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let statusStack = UIStackView(arrangedSubviews: [statusDot, statusLabel])
        statusStack.alignment = .center
        statusStack.spacing = 5

        let bar = UIStackView(arrangedSubviews: [switchButton, statusStack, pasteButton, clearButton, deleteButton, returnButton])
        bar.alignment = .center
        bar.spacing = 4
        bar.translatesAutoresizingMaskIntoConstraints = false

        for button in [switchButton, pasteButton, clearButton, deleteButton, returnButton] {
            button.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: button === returnButton ? 66 : 44),
                button.heightAnchor.constraint(equalToConstant: 44),
            ])
        }

        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            bar.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8),
            bar.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }

    private func configureButton(_ button: UIButton, title: String? = nil, symbol: String? = nil, pill: Bool = false) {
        var configuration = UIButton.Configuration.filled()
        configuration.baseForegroundColor = .label
        configuration.baseBackgroundColor = .tertiarySystemBackground
        configuration.cornerStyle = pill ? .capsule : .medium
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 3, bottom: 0, trailing: 3)
        configuration.imagePadding = 3
        if let title {
            var attributes = AttributeContainer()
            attributes.font = .systemFont(ofSize: 13, weight: .semibold)
            configuration.attributedTitle = AttributedString(title, attributes: attributes)
        }
        if let symbol {
            configuration.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        }
        button.configuration = configuration
    }

    private func refreshSwitchButton() {
        let needsGlobe = needsInputModeSwitchKey
        guard showsGlobe != needsGlobe else { return }
        showsGlobe = needsGlobe
        let inputModeList = #selector(handleInputModeList(from:with:))
        let switchBack = #selector(tapSwitchBack)
        if needsGlobe {
            switchButton.removeTarget(self, action: switchBack, for: .touchUpInside)
            switchButton.addTarget(self, action: inputModeList, for: .allTouchEvents)
            configureButton(switchButton, symbol: "globe")
            switchButton.accessibilityLabel = "切换键盘"
        } else {
            switchButton.removeTarget(self, action: inputModeList, for: .allTouchEvents)
            switchButton.addTarget(self, action: switchBack, for: .touchUpInside)
            configureButton(switchButton, title: "切回", pill: true)
            switchButton.accessibilityLabel = "切回其他输入法"
        }
    }

    private func refreshReturnButton() {
        let keyType = textDocumentProxy.returnKeyType ?? .default
        guard displayedReturnKeyType != keyType else { return }
        displayedReturnKeyType = keyType
        let (title, symbol): (String, String) = switch keyType {
        case .send: ("发送", "paperplane")
        case .search: ("搜索", "magnifyingglass")
        case .go: ("前往", "arrow.right")
        case .done: ("完成", "checkmark")
        case .next: ("下一项", "arrow.right.to.line")
        default: ("换行", "return")
        }
        configureButton(returnButton, title: title, symbol: symbol)
        returnButton.accessibilityLabel = title
    }

    private func refreshStatusUI() {
        let fullAccess = hasFullAccess
        pasteButton.isEnabled = fullAccess
        if isAutoBouncing {
            statusDot.backgroundColor = .systemGray
            statusLabel.text = "正在切回输入法…"
        } else if !fullAccess {
            statusDot.backgroundColor = .systemOrange
            statusLabel.text = "需开完全访问"
        } else if sessionActive {
            statusDot.backgroundColor = .systemGreen
            statusLabel.text = "AI 输入中"
        } else if connected && testMode {
            statusDot.backgroundColor = .systemBlue
            statusLabel.text = "已就绪"
        } else {
            statusDot.backgroundColor = .systemGray
            statusLabel.text = "待命"
        }
    }

    @objc private func pinOpenForManualInput() {
        pinnedOpen = true
        isAutoBouncing = false
        cancelAutoBounce()
        cancelBounceRecovery()
        refreshStatusUI()
    }

    @objc private func tapSwitchBack() {
        keyFeedback.selectionChanged()
        switchBack(automatically: false)
    }

    @objc private func tapPaste() {
        guard hasFullAccess else { return }
        pinOpenForManualInput()
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        keyFeedback.selectionChanged()
        textDocumentProxy.insertText(text)
    }

    @objc private func tapClear() {
        pinOpenForManualInput()
        let proxy = textDocumentProxy
        guard let context = proxy.documentContextBeforeInput, !context.isEmpty else { return }
        keyFeedback.selectionChanged()
        for _ in context.suffix(120) {
            proxy.deleteBackward()
        }
    }

    @objc private func startDeletePress() {
        cancelDeleteRepeat()
        pinOpenForManualInput()
        deleteRepeatTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            while !Task.isCancelled {
                if let self {
                    if !self.didRepeatDelete { self.keyFeedback.selectionChanged() }
                    self.didRepeatDelete = true
                    self.textDocumentProxy.deleteBackward()
                } else {
                    return
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
    }

    @objc private func finishDeletePress() {
        let shouldDelete = !didRepeatDelete
        cancelDeleteRepeat()
        if shouldDelete {
            pinOpenForManualInput()
            keyFeedback.selectionChanged()
            textDocumentProxy.deleteBackward()
        }
    }

    @objc private func pauseDeleteRepeat() {
        deleteRepeatTask?.cancel()
        deleteRepeatTask = nil
    }

    @objc private func cancelDeleteRepeat() {
        pauseDeleteRepeat()
        didRepeatDelete = false
    }

    @objc private func tapReturn() {
        pinOpenForManualInput()
        keyFeedback.selectionChanged()
        textDocumentProxy.insertText("\n")
    }
}
