import Foundation
import Network

/// Minimal RFC 6455 WebSocket (server side) on top of an upgraded NWConnection.
/// Callbacks are delivered on `queue`. Sending is thread-safe.
final class WebSocket {
    let connection: NWConnection
    let queue: DispatchQueue

    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: (() -> Void)?

    private let maxMessageSize = 1 << 20
    private var buffer: Data
    private var fragmentOpcode: UInt8?
    private var fragmentData = Data()

    private let lock = NSLock()
    private var _pendingBytes = 0
    private var _isOpen = true

    init(connection: NWConnection, queue: DispatchQueue, initialData: Data) {
        self.connection = connection
        self.queue = queue
        self.buffer = initialData
    }

    /// Bytes handed to the network stack that haven't been sent yet.
    var pendingBytes: Int {
        lock.lock(); defer { lock.unlock() }
        return _pendingBytes
    }

    var isOpen: Bool {
        lock.lock(); defer { lock.unlock() }
        return _isOpen
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.handleClosed()
            default:
                break
            }
        }
        queue.async {
            self.processBuffer()
            self.receiveLoop()
        }
    }

    // MARK: Sending

    func send(text: String) {
        send(opcode: 0x1, parts: [Data(text.utf8)])
    }

    func send(binaryParts parts: [Data]) {
        send(opcode: 0x2, parts: parts)
    }

    func close(code: UInt16 = 1000) {
        queue.async {
            guard self.isOpen else { return }
            let frame = WebSocket.makeFrame(opcode: 0x8, parts: [Data([UInt8(code >> 8), UInt8(code & 0xFF)])])
            self.connection.send(content: frame, contentContext: .finalMessage, isComplete: true,
                                 completion: .contentProcessed { [connection = self.connection] _ in connection.cancel() })
            self.handleClosed()
        }
    }

    private func send(opcode: UInt8, parts: [Data]) {
        guard isOpen else { return }
        let frame = WebSocket.makeFrame(opcode: opcode, parts: parts)
        let size = frame.count
        lock.lock(); _pendingBytes += size; lock.unlock()
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self = self else { return }
            self.lock.lock(); self._pendingBytes -= size; self.lock.unlock()
            if error != nil { self.connection.cancel() }
        })
    }

    static func makeFrame(opcode: UInt8, parts: [Data]) -> Data {
        let length = parts.reduce(0) { $0 + $1.count }
        var frame = Data(capacity: length + 10)
        frame.append(0x80 | opcode)
        if length < 126 {
            frame.append(UInt8(length))
        } else if length <= 0xFFFF {
            frame.append(126)
            frame.append(UInt8(length >> 8))
            frame.append(UInt8(length & 0xFF))
        } else {
            frame.append(127)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((UInt64(length) >> UInt64(shift)) & 0xFF))
            }
        }
        for part in parts { frame.append(part) }
        return frame
    }

    // MARK: Receiving (on `queue`)

    private func receiveLoop() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
                self.processBuffer()
            }
            if isComplete || error != nil {
                self.handleClosed()
            } else if self.isOpen {
                self.receiveLoop()
            }
        }
    }

    private func processBuffer() {
        var offset = buffer.startIndex
        defer {
            if offset > buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<offset) }
        }
        while isOpen {
            let available = buffer.endIndex - offset
            guard available >= 2 else { return }
            let b0 = buffer[offset], b1 = buffer[offset + 1]
            let fin = (b0 & 0x80) != 0
            let opcode = b0 & 0x0F
            let masked = (b1 & 0x80) != 0
            var length = Int(b1 & 0x7F)
            var headerLength = 2
            if length == 126 {
                guard available >= 4 else { return }
                length = Int(buffer[offset + 2]) << 8 | Int(buffer[offset + 3])
                headerLength = 4
            } else if length == 127 {
                guard available >= 10 else { return }
                var value: UInt64 = 0
                for i in 0..<8 { value = value << 8 | UInt64(buffer[offset + 2 + i]) }
                guard value <= UInt64(maxMessageSize) else { close(code: 1009); return }
                length = Int(value)
                headerLength = 10
            }
            guard length <= maxMessageSize else { close(code: 1009); return }
            let maskLength = masked ? 4 : 0
            guard available >= headerLength + maskLength + length else { return }

            let payloadStart = offset + headerLength + maskLength
            var payload = Data(buffer[payloadStart..<(payloadStart + length)])
            if masked {
                let m = offset + headerLength
                let mask = [buffer[m], buffer[m + 1], buffer[m + 2], buffer[m + 3]]
                payload.withUnsafeMutableBytes { raw in
                    let bytes = raw.bindMemory(to: UInt8.self)
                    for i in 0..<bytes.count { bytes[i] ^= mask[i & 3] }
                }
            }
            offset = payloadStart + length
            handleFrame(fin: fin, opcode: opcode, payload: payload)
        }
    }

    private func handleFrame(fin: Bool, opcode: UInt8, payload: Data) {
        switch opcode {
        case 0x0: // continuation
            guard let first = fragmentOpcode else { close(code: 1002); return }
            fragmentData.append(payload)
            guard fragmentData.count <= maxMessageSize else { close(code: 1009); return }
            if fin {
                let message = fragmentData
                fragmentOpcode = nil
                fragmentData = Data()
                deliver(opcode: first, payload: message)
            }
        case 0x1, 0x2:
            if fin {
                deliver(opcode: opcode, payload: payload)
            } else {
                fragmentOpcode = opcode
                fragmentData = payload
            }
        case 0x8: // close
            close(code: 1000)
        case 0x9: // ping
            send(opcode: 0xA, parts: [payload])
        case 0xA: // pong
            break
        default:
            close(code: 1002)
        }
    }

    private func deliver(opcode: UInt8, payload: Data) {
        if opcode == 0x1 {
            onText?(String(decoding: payload, as: UTF8.self))
        } else {
            onBinary?(payload)
        }
    }

    private func handleClosed() {
        lock.lock()
        let wasOpen = _isOpen
        _isOpen = false
        lock.unlock()
        guard wasOpen else { return }
        connection.cancel()
        let callback = onClose
        onText = nil
        onBinary = nil
        onClose = nil
        callback?()
    }
}
