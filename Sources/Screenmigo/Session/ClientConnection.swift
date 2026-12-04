import Foundation

/// The tablet's screen as reported by its browser (CSS pixels in the current orientation).
struct ClientScreen: Equatable {
    var w: Double
    var h: Double
    var dpr: Double

    init?(json: Any?) {
        guard let dict = json as? [String: Any],
              let w = dict["w"] as? Double, let h = dict["h"] as? Double else { return nil }
        let dpr = dict["dpr"] as? Double ?? 1
        guard (120...16384).contains(w), (120...16384).contains(h), (0.5...6).contains(dpr) else { return nil }
        self.w = w
        self.h = h
        self.dpr = dpr
    }

    var physicalWidth: Int { max(2, Int((w * dpr).rounded())) }
    var physicalHeight: Int { max(2, Int((h * dpr).rounded())) }
    var physicalSize: CGSize { CGSize(width: physicalWidth, height: physicalHeight) }
}

/// First message a client sends after the WebSocket opens.
struct ClientHello {
    let clientId: String
    let device: String
    let browser: String
    let screen: ClientScreen
    let codecs: [String]
    let key: String?
    let wantsTestPattern: Bool
    let requestedSize: DisplaySizePreset?

    init?(json: [String: Any]) {
        guard json["type"] as? String == "hello",
              let rawId = json["clientId"] as? String,
              let screen = ClientScreen(json: json["screen"]) else { return nil }
        let id = String(rawId.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }.prefix(64))
        guard id.count >= 8 else { return nil }
        clientId = id
        device = ClientHello.clean(json["name"] as? String, fallback: "Screen")
        browser = ClientHello.clean(json["browser"] as? String, fallback: "")
        self.screen = screen
        codecs = (json["codecs"] as? [String]) ?? ["jpeg"]
        key = json["key"] as? String
        wantsTestPattern = json["test"] as? Bool ?? false
        requestedSize = (json["size"] as? String).flatMap(DisplaySizePreset.init(rawValue:))
    }

    var displayName: String { browser.isEmpty ? device : "\(device) · \(browser)" }

    private static func clean(_ value: String?, fallback: String) -> String {
        let text = (value ?? "").filter { !$0.isNewline && $0 != "\t" }.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? fallback : String(text.prefix(40))
    }
}

/// One browser tab connected over WebSocket. Routes messages to its ScreenSession once it has one.
final class ClientConnection {
    let id = UUID()
    let socket: WebSocket
    let request: HTTPRequest

    /// Called on the main queue.
    var onHello: ((ClientConnection, ClientHello) -> Void)?
    /// Called on the main queue.
    var onClose: ((ClientConnection) -> Void)?

    private let lock = NSLock()
    private weak var _session: ScreenSession?

    init(socket: WebSocket, request: HTTPRequest) {
        self.socket = socket
        self.request = request
    }

    var session: ScreenSession? {
        get { lock.lock(); defer { lock.unlock() }; return _session }
        set { lock.lock(); _session = newValue; lock.unlock() }
    }

    var remoteHost: String { request.remoteHost }

    /// Browsers on this Mac, and tablets tunnelled over USB with `adb reverse`, arrive on loopback.
    /// The Host check stops DNS-rebinding pages from posing as local.
    var isTrustedLocal: Bool {
        guard request.isLoopback else { return false }
        let host = request.host.lowercased()
        return host == "localhost" || host.hasPrefix("localhost:") || host.hasPrefix("127.0.0.1") || host.hasPrefix("[::1]")
    }

    var transport: String {
        if isTrustedLocal { return "USB / local" }
        return request.isTLS ? "Wi-Fi (HD)" : "Wi-Fi"
    }

    func start() {
        socket.onText = { [weak self] text in self?.received(text) }
        socket.onClose = { [weak self] in
            guard let self = self else { return }
            self.session?.connectionClosed(self)
            DispatchQueue.main.async { self.onClose?(self) }
        }
        socket.start()
    }

    func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { return }
        socket.send(text: text)
    }

    func close() {
        socket.close()
    }

    private func received(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        if let session = session {
            session.handleMessage(json, from: self)
        } else if let hello = ClientHello(json: json) {
            DispatchQueue.main.async { self.onHello?(self, hello) }
        }
    }
}
