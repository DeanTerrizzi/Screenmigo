import Foundation
import Network
import CryptoKit

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String] // lower-cased names
    let remoteHost: String
    let isLoopback: Bool
    let isTLS: Bool

    var host: String { headers["host"] ?? "" }
}

/// A tiny HTTP/1.1 server: serves the web client, a JSON info endpoint and WebSocket upgrades on /ws.
final class HTTPServer {
    enum State {
        case ready
        case failed(String)
    }

    let port: UInt16
    let webRoot: URL
    let queue: DispatchQueue
    private let tls: NWProtocolTLS.Options?
    private var listener: NWListener?

    /// Called on `queue` with a fresh, not-yet-started WebSocket.
    var onWebSocket: ((WebSocket, HTTPRequest) -> Void)?
    /// Called on `queue`; must be thread-safe.
    var infoProvider: (() -> [String: Any])?
    var onStateChange: ((State) -> Void)?

    init(port: UInt16, tls: NWProtocolTLS.Options?, webRoot: URL, queue: DispatchQueue) {
        self.port = port
        self.tls = tls
        self.webRoot = webRoot
        self.queue = queue
    }

    var isTLS: Bool { tls != nil }

    func start() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.allowLocalEndpointReuse = true
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw NWError.posix(.EINVAL) }
            let listener = try NWListener(using: parameters, on: nwPort)
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    self?.onStateChange?(.ready)
                case .failed(let error):
                    self?.onStateChange?(.failed("\(error)"))
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self = self else { connection.cancel(); return }
                HTTPConnection(connection: connection, server: self).start()
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            onStateChange?(.failed("\(error)"))
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}

/// Handles one TCP connection until it is either answered or upgraded to a WebSocket.
private final class HTTPConnection {
    private let connection: NWConnection
    private let server: HTTPServer
    private var buffer = Data()
    private var handedOff = false

    init(connection: NWConnection, server: HTTPServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled:
                connection.stateUpdateHandler = nil
            default:
                break
            }
        }
        connection.start(queue: server.queue)
        readHead()
        server.queue.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self = self, !self.handedOff else { return }
            self.connection.cancel()
        }
    }

    private func readHead() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            if let data = data { buffer.append(data) }
            if let range = buffer.range(of: Data([13, 10, 13, 10])) {
                let head = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
                let rest = buffer.subdata(in: range.upperBound..<buffer.endIndex)
                handle(head: head, rest: rest)
            } else if isComplete || error != nil || buffer.count > 32 * 1024 {
                connection.cancel()
            } else {
                readHead()
            }
        }
    }

    private func handle(head: Data, rest: Data) {
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1) else {
            return respond(400, "Bad Request")
        }
        let lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 3 else { return respond(400, "Bad Request") }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let target = String(requestLine[1])
        let path = URLComponents(string: target)?.path ?? "/"
        let remote = HTTPConnection.remoteHost(of: connection)
        let request = HTTPRequest(
            method: String(requestLine[0]).uppercased(),
            path: path.isEmpty ? "/" : path,
            headers: headers,
            remoteHost: remote,
            isLoopback: remote == "127.0.0.1" || remote == "::1" || remote.hasPrefix("127."),
            isTLS: server.isTLS)

        if request.path == "/ws", headers["upgrade"]?.lowercased() == "websocket" {
            upgrade(request, rest: rest)
        } else {
            serve(request)
        }
    }

    // MARK: WebSocket upgrade

    private func upgrade(_ request: HTTPRequest, rest: Data) {
        guard request.method == "GET", let key = request.headers["sec-websocket-key"] else {
            return respond(400, "Bad Request")
        }
        // Only accept sockets opened by our own page (blocks other websites from connecting).
        if let origin = request.headers["origin"] {
            guard HTTPConnection.authority(ofOrigin: origin) == request.host.lowercased() else {
                Log.error("Rejected WebSocket from foreign origin \(origin)")
                return respond(403, "Forbidden")
            }
        }
        let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
        let accept = Data(digest).base64EncodedString()
        let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        handedOff = true
        let socket = WebSocket(connection: connection, queue: server.queue, initialData: rest)
        if let handler = server.onWebSocket {
            handler(socket, request)
        } else {
            connection.cancel()
        }
    }

    // MARK: Static files

    private func serve(_ request: HTTPRequest) {
        guard request.method == "GET" || request.method == "HEAD" else {
            return respond(405, "Method Not Allowed")
        }
        let headOnly = request.method == "HEAD"

        if request.path == "/api/info" {
            let info = server.infoProvider?() ?? [:]
            let body = (try? JSONSerialization.data(withJSONObject: info)) ?? Data("{}".utf8)
            return respond(200, "OK", contentType: "application/json", body: body, headOnly: headOnly)
        }

        var path = request.path
        if path.hasSuffix("/") { path += "index.html" }
        let components = path.split(separator: "/").map(String.init).filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        let root = server.webRoot.standardizedFileURL
        var fileURL = root
        for component in components { fileURL.appendPathComponent(component) }
        fileURL = fileURL.standardizedFileURL

        guard fileURL.path.hasPrefix(root.path), let data = try? Data(contentsOf: fileURL) else {
            return respond(404, "Not Found", body: Data("Not found".utf8), headOnly: headOnly)
        }
        respond(200, "OK", contentType: HTTPConnection.mimeType(for: fileURL.pathExtension), body: data, headOnly: headOnly)
    }

    private func respond(_ status: Int, _ reason: String, contentType: String = "text/plain; charset=utf-8",
                         body: Data = Data(), headOnly: Bool = false) {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-cache\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        head += "Connection: close\r\n\r\n"
        var output = Data(head.utf8)
        if !headOnly { output.append(body) }
        connection.send(content: output, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [connection] _ in connection.cancel() })
    }

    // MARK: Helpers

    static func remoteHost(of connection: NWConnection) -> String {
        guard case let .hostPort(host, _) = connection.endpoint else { return "?" }
        var text: String
        switch host {
        case .ipv4(let address): text = "\(address)"
        case .ipv6(let address): text = "\(address)"
        case .name(let name, _): text = name
        @unknown default: text = "\(host)"
        }
        if let percent = text.firstIndex(of: "%") { text = String(text[..<percent]) }
        if text.hasPrefix("::ffff:") { text = String(text.dropFirst(7)) }
        return text
    }

    /// "http://192.168.1.4:7070" -> "192.168.1.4:7070"
    static func authority(ofOrigin origin: String) -> String? {
        guard let url = URL(string: origin), let host = url.host else { return nil }
        let bracketed = host.contains(":") ? "[\(host)]" : host
        if let port = url.port { return "\(bracketed):\(port)".lowercased() }
        return bracketed.lowercased()
    }

    static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js": return "text/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json": return "application/json"
        case "webmanifest": return "application/manifest+json"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        case "ico": return "image/x-icon"
        default: return "application/octet-stream"
        }
    }
}
