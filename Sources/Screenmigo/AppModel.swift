import AppKit
import Combine
import Network

struct ApprovalRequest: Identifiable {
    let id: UUID
    let name: String
    let address: String
    let connection: ClientConnection
    let hello: ClientHello
}

/// Central state: servers, connected screens, approvals and permissions. Main queue only.
final class AppModel: ObservableObject {
    let settings = AppSettings()
    let adb = ADBManager()
    let computerName = NetworkInfo.computerName

    @Published private(set) var sessions: [SessionSnapshot] = []
    @Published private(set) var approvals: [ApprovalRequest] = []
    @Published private(set) var addresses: [NetworkInfo.Address] = []
    @Published private(set) var httpPort: UInt16?
    @Published private(set) var httpsPort: UInt16?
    @Published private(set) var serverError: String?
    @Published private(set) var screenRecordingGranted = Permissions.screenRecording
    @Published private(set) var accessibilityGranted = Permissions.accessibility
    @Published private(set) var requestedScreenRecording = false
    @Published private(set) var requestedAccessibility = false
    @Published private(set) var touchNeedsAccessibility = false

    /// Asks the app delegate to bring the window forward.
    var onAttentionNeeded: (() -> Void)?

    private let serverQueue = DispatchQueue(label: "screenmigo.server", qos: .userInteractive)
    private var httpServer: HTTPServer?
    private var httpsServer: HTTPServer?
    private var connections: [UUID: ClientConnection] = [:]
    private var liveSessions: [String: ScreenSession] = [:]
    private var sessionOrder: [String] = []
    private let sleepBlocker = DisplaySleepBlocker()
    private var pathMonitor: NWPathMonitor?
    private var permissionTimer: Timer?
    private var cancellables = Set<AnyCancellable>()
    private let portCandidates: [UInt16] = [7070, 7080, 7090, 8070, 8090, 9070]
    private let info = LockedValue<[String: Any]>([:])

    // MARK: Startup

    func start() {
        Log.info("Screenmigo \(NetworkInfo.appVersion) on \(computerName)")
        refreshAddresses()
        updateInfo()
        startServer(attempt: 0)
        startNetworkMonitor()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.pollPermissions() }

        DisplayWatcher.shared.observe { [weak self] in self?.displaysChanged() }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            self?.displaysChanged()
        }

        Publishers.CombineLatest3(settings.$quality, settings.$maxFPS, settings.$allowInput)
            .dropFirst()
            .sink { [weak self] quality, fps, allowInput in
                let stream = StreamSettings(quality: quality, maxFPS: fps, allowInput: allowInput)
                self?.liveSessions.values.forEach { $0.updateSettings(stream) }
            }
            .store(in: &cancellables)
        settings.$preventSleep.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.updateSleepBlocker() } }
            .store(in: &cancellables)
        settings.$autoUSB
            .sink { [weak self] value in self?.adb.autoSetup = value }
            .store(in: &cancellables)

        adb.start()
    }

    func shutdown() {
        for session in Array(liveSessions.values) { session.destroy() }
        httpServer?.stop()
        httpsServer?.stop()
        sleepBlocker.set(active: false)
    }

    // MARK: Server

    private var webRoot: URL {
        if let override = ProcessInfo.processInfo.environment["SCREENMIGO_WEB_ROOT"] {
            return URL(fileURLWithPath: override)
        }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("index.html").path) {
            return bundled
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Web")
    }

    private func startServer(attempt: Int) {
        guard attempt < portCandidates.count else {
            serverError = "Couldn't open a network port — another app may be using them."
            return
        }
        let port = portCandidates[attempt]
        let server = HTTPServer(port: port, tls: nil, webRoot: webRoot, queue: serverQueue)
        configure(server)
        server.onStateChange = { [weak self] state in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch state {
                case .ready:
                    guard self.httpPort == nil else { return }
                    self.httpPort = port
                    self.serverError = nil
                    self.adb.port = port
                    self.updateInfo()
                    Log.info("Ready at http://\(self.addresses.first?.ip ?? "localhost"):\(port)")
                    self.startSecureServer(port: port + 1)
                case .failed(let message):
                    guard self.httpPort == nil else {
                        self.serverError = "The server stopped: \(message)"
                        return
                    }
                    Log.error("Port \(port) unavailable (\(message))")
                    server.stop()
                    self.startServer(attempt: attempt + 1)
                }
            }
        }
        httpServer = server
        server.start()
    }

    private func startSecureServer(port: UInt16) {
        let root = webRoot
        serverQueue.async {
            guard let tls = TLSIdentityProvider.makeTLSOptions() else {
                Log.error("HTTPS is unavailable; Wi-Fi screens will use compatibility mode")
                return
            }
            DispatchQueue.main.async {
                let server = HTTPServer(port: port, tls: tls, webRoot: root, queue: self.serverQueue)
                self.configure(server)
                server.onStateChange = { [weak self] state in
                    DispatchQueue.main.async {
                        switch state {
                        case .ready:
                            self?.httpsPort = port
                            self?.updateInfo()
                        case .failed(let message):
                            Log.error("HTTPS port \(port) unavailable (\(message))")
                        }
                    }
                }
                self.httpsServer = server
                server.start()
            }
        }
    }

    private func configure(_ server: HTTPServer) {
        server.infoProvider = { [info] in info.value }
        server.onWebSocket = { [weak self] socket, request in
            guard let self = self else { socket.close(); return }
            let connection = ClientConnection(socket: socket, request: request)
            connection.onHello = { [weak self] connection, hello in self?.handleHello(connection, hello) }
            connection.onClose = { [weak self] connection in self?.connectionClosed(connection) }
            DispatchQueue.main.async { self.connections[connection.id] = connection }
            connection.start()
        }
    }

    private func updateInfo() {
        info.value = [
            "name": computerName,
            "version": NetworkInfo.appVersion,
            "httpPort": Int(httpPort ?? 0),
            "httpsPort": Int(httpsPort ?? 0),
        ]
    }

    // MARK: Connections

    private func handleHello(_ connection: ClientConnection, _ hello: ClientHello) {
        guard connections[connection.id] != nil else { return }
        if connection.isTrustedLocal || hello.key == settings.pairingKey {
            accept(connection, hello)
            return
        }
        approvals.removeAll { $0.id == connection.id }
        approvals.append(ApprovalRequest(id: connection.id, name: hello.displayName, address: connection.remoteHost,
                                         connection: connection, hello: hello))
        connection.send(["type": "status", "state": "approval",
                         "message": "Click “Allow” in Screenmigo on \(computerName) to connect."])
        Log.info("\(hello.displayName) at \(connection.remoteHost) is asking to connect")
        onAttentionNeeded?()
        NSApp.requestUserAttention(.criticalRequest)
        let id = connection.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            self?.resolveApproval(id, allow: false, timedOut: true)
        }
    }

    func resolveApproval(_ id: UUID, allow: Bool, timedOut: Bool = false) {
        guard let index = approvals.firstIndex(where: { $0.id == id }) else { return }
        let request = approvals.remove(at: index)
        if allow {
            Log.info("Allowed \(request.name)")
            accept(request.connection, request.hello)
        } else {
            request.connection.send(["type": "bye", "reason": "denied",
                                     "message": timedOut ? "Nobody answered on the Mac." : "The Mac declined the connection."])
            request.connection.close()
        }
    }

    private func accept(_ connection: ClientConnection, _ hello: ClientHello) {
        connection.send([
            "type": "welcome", "server": computerName, "version": NetworkInfo.appVersion,
            "key": settings.pairingKey, "httpsPort": Int(httpsPort ?? 0),
            "size": (liveSessions[hello.clientId]?.sizePreset ?? hello.requestedSize ?? settings.sizePreset).rawValue,
        ])
        if let existing = liveSessions[hello.clientId] {
            existing.attach(connection, hello: hello)
            return
        }
        guard liveSessions.count < 4 else {
            connection.send(["type": "bye", "reason": "full", "message": "Screenmigo supports up to 4 screens at once."])
            connection.close()
            return
        }
        Log.info("\(hello.displayName) connected (\(connection.transport), \(Int(hello.screen.w))×\(Int(hello.screen.h)) @\(hello.screen.dpr)x)")
        let session = ScreenSession(hello: hello, connection: connection, mode: settings.mode,
                                    preset: hello.requestedSize ?? settings.sizePreset, placement: settings.placement,
                                    settings: settings.streamSettings, model: self)
        liveSessions[hello.clientId] = session
        sessionOrder.append(hello.clientId)
        session.begin()
        refreshSessions()
        updateSleepBlocker()
    }

    private func connectionClosed(_ connection: ClientConnection) {
        connections[connection.id] = nil
        approvals.removeAll { $0.id == connection.id }
    }

    // MARK: Session callbacks

    func sessionUpdated(_ session: ScreenSession) {
        guard let index = sessions.firstIndex(where: { $0.id == session.clientId }) else {
            refreshSessions()
            return
        }
        let snapshot = session.snapshot()
        if sessions[index] != snapshot { sessions[index] = snapshot }
    }

    func sessionEnded(_ session: ScreenSession) {
        guard liveSessions[session.clientId] === session else { return }
        liveSessions[session.clientId] = nil
        sessionOrder.removeAll { $0 == session.clientId }
        refreshSessions()
        updateSleepBlocker()
    }

    func sessionNeedsScreenRecording() {
        onAttentionNeeded?()
    }

    func touchInputNeedsAccessibility() {
        if !touchNeedsAccessibility {
            touchNeedsAccessibility = true
            Log.error("Touch control needs Accessibility permission")
        }
    }

    private func refreshSessions() {
        sessions = sessionOrder.compactMap { liveSessions[$0]?.snapshot() }
    }

    // MARK: Actions from the UI

    func disconnect(_ id: String) {
        liveSessions[id]?.destroy(message: "Disconnected from the Mac.")
    }

    func setSize(_ preset: DisplaySizePreset, for id: String) {
        liveSessions[id]?.setSizePreset(preset)
    }

    func setPlacement(_ placement: Placement, for id: String) {
        liveSessions[id]?.setPlacement(placement)
    }

    func forgetPairedDevices() {
        settings.regeneratePairingKey()
        Log.info("Forgot all paired devices; they'll need to scan the QR code again")
    }

    // The first click shows macOS's own prompt: it adds Screenmigo to the list in System Preferences
    // and has a button that opens the right pane. Opening the pane ourselves at the same moment
    // raced that: the list could load before Screenmigo was in it. Later clicks open the pane.
    func requestScreenRecording() {
        if requestedScreenRecording {
            Permissions.openScreenRecordingSettings()
        } else {
            requestedScreenRecording = true
            Permissions.requestScreenRecording()
        }
    }

    func requestAccessibility() {
        if requestedAccessibility {
            Permissions.openAccessibilitySettings()
        } else {
            requestedAccessibility = true
            Permissions.requestAccessibility()
        }
    }

    // MARK: Addresses for the UI

    var wifiURL: String? {
        guard let port = httpPort, let ip = addresses.first?.ip else { return nil }
        return "http://\(ip):\(port)"
    }

    /// The QR code carries the pairing key so scanning it needs no approval.
    var pairingURL: String? {
        wifiURL.map { "\($0)/#k=\(settings.pairingKey)" }
    }

    private func refreshAddresses() {
        let fresh = NetworkInfo.ipv4Addresses()
        if fresh != addresses { addresses = fresh }
    }

    private func startNetworkMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            DispatchQueue.main.async { self?.refreshAddresses() }
        }
        monitor.start(queue: DispatchQueue(label: "screenmigo.path"))
        pathMonitor = monitor
    }

    // MARK: System state

    private func pollPermissions() {
        let screen = Permissions.screenRecording
        if screen != screenRecordingGranted {
            screenRecordingGranted = screen
            if screen { liveSessions.values.forEach { $0.screenRecordingGranted() } }
        }
        let accessibility = Permissions.accessibility
        if accessibility != accessibilityGranted {
            accessibilityGranted = accessibility
            if accessibility { touchNeedsAccessibility = false }
        }
    }

    private func displaysChanged() {
        liveSessions.values.forEach { $0.displaysReconfigured() }
    }

    private func updateSleepBlocker() {
        sleepBlocker.set(active: settings.preventSleep && !liveSessions.isEmpty)
    }
}

/// A value shared with other queues behind a lock.
final class LockedValue<T> {
    private var stored: T
    private let lock = NSLock()

    init(_ value: T) { stored = value }

    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
