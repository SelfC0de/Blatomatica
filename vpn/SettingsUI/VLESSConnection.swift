import Foundation
import Network
import Security

enum VPNTunnelError: LocalizedError {
    case failed(String)
    case closed

    var errorDescription: String? {
        switch self {
        case let .failed(message):
            return message
        case .closed:
            return "соединение закрыто"
        }
    }
}

enum VPNQueue {
    static let queue = DispatchQueue(label: "com.selfc0de.blatomatica.vpn", qos: .userInitiated)
}

/// A single VLESS (v0, TCP command) client connection over TCP, WebSocket or HTTPUpgrade, on top of TLS or plain TCP.
/// All methods must be called on the queue passed to `init`; callbacks are delivered on that queue too.
final class VLESSConnection {
    private enum Phase {
        case idle
        case sendingUpgrade
        case waitingUpgrade
        case sendingHeader
        case open
        case closed
    }

    private let config: VLESSServerConfig
    private let queue: DispatchQueue
    private let useWebSocket: Bool
    private let useHTTPUpgrade: Bool

    private var connection: NWConnection?
    private var phase: Phase = .idle
    private var timeoutItem: DispatchWorkItem?
    private var openCompletion: ((Error?) -> Void)?

    private var upgradeBuffer = Data()
    private var pendingHeader = Data()

    // WebSocket frame decoding
    private var wsBuffer: [UInt8] = []
    private var wsPartial: [UInt8] = []

    // Serialized outbound sends
    private var sendQueue: [(data: Data, completion: (Error?) -> Void)] = []
    private var sending = false

    // VLESS response header + inbound flow control towards the SOCKS session
    private var headerBuffer = Data()
    private var vlessHeaderDone = false
    private var outbox = Data()
    private var consumerReady = false
    private var receiveInFlight = false

    var onData: ((Data) -> Void)?
    var onClose: ((String?) -> Void)?

    init(config: VLESSServerConfig, queue: DispatchQueue) {
        self.config = config
        self.queue = queue
        let network = config.network.lowercased()
        self.useWebSocket = network == "ws"
        self.useHTTPUpgrade = network == "httpupgrade"
    }

    /// Returns a user-facing reason when this client cannot speak the server's settings, or nil when it can.
    static func unsupportedReason(for config: VLESSServerConfig) -> String? {
        let security = config.security.lowercased()
        if security == "reality" {
            return "REALITY не поддерживается"
        }
        if security != "none" && security != "tls" {
            return "security=\(config.security) не поддерживается"
        }
        if !config.flow.isEmpty {
            return "flow=\(config.flow) не поддерживается"
        }
        let network = config.network.lowercased()
        if network != "tcp" && network != "ws" && network != "httpupgrade" {
            return "транспорт \(config.network) не поддерживается"
        }
        if network == "tcp" && !config.headerType.isEmpty && config.headerType.lowercased() != "none" {
            return "tcp headerType=\(config.headerType) не поддерживается"
        }
        if uuidBytes(config.uuid) == nil {
            return "некорректный UUID"
        }
        if config.address.isEmpty || config.port == 0 {
            return "не указан адрес сервера"
        }
        return nil
    }

    func open(destinationHost: String, destinationPort: UInt16, timeout: TimeInterval = 15.0, completion: @escaping (Error?) -> Void) {
        self.openCompletion = completion
        self.phase = .idle
        guard let port = NWEndpoint.Port(rawValue: self.config.port) else {
            self.openCompletion = nil
            completion(VPNTunnelError.failed("некорректный порт сервера"))
            return
        }
        let connection = NWConnection(host: NWEndpoint.Host(self.config.address), port: port, using: VLESSConnection.parameters(for: self.config, queue: self.queue))
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.phase != .closed else {
                return
            }
            switch state {
            case .ready:
                self.cancelTimeout()
                self.beginTransportHandshake(destinationHost: destinationHost, destinationPort: destinationPort)
            case let .failed(error):
                self.fail(error.localizedDescription)
            default:
                break
            }
        }
        let item = DispatchWorkItem { [weak self] in
            self?.fail("таймаут подключения")
        }
        self.timeoutItem = item
        self.queue.asyncAfter(deadline: .now() + timeout, execute: item)
        connection.start(queue: self.queue)
    }

    func send(_ data: Data, completion: @escaping (Error?) -> Void) {
        guard self.phase == .open else {
            completion(VPNTunnelError.closed)
            return
        }
        let payload = self.useWebSocket ? VLESSConnection.encodeWebSocketFrame(data) : data
        self.sendRaw(payload, completion: completion)
    }

    /// The consumer finished writing the last chunk; more data may be delivered and the socket may be read again.
    func resumeReceive() {
        self.queue.async { [weak self] in
            guard let self, self.phase == .open else {
                return
            }
            self.consumerReady = true
            if !self.outbox.isEmpty {
                self.flushOutbox()
            }
            if self.outbox.isEmpty {
                self.pumpReceive()
            }
        }
    }

    func cancel() {
        self.queue.async { [weak self] in
            self.cancelOnQueue()
        }
    }

    /// Must be called on `queue`.
    func cancelOnQueue() {
        if self.phase == .closed {
            self.openCompletion = nil
            self.onData = nil
            self.onClose = nil
            return
        }
        self.phase = .closed
        self.onClose = nil
        self.onData = nil
        self.cancelTimeout()
        self.connection?.stateUpdateHandler = nil
        self.connection?.cancel()
        self.connection = nil
        self.sendQueue.removeAll()
        let completion = self.openCompletion
        self.openCompletion = nil
        completion?(VPNTunnelError.closed)
    }

    // MARK: - Setup

    private static func isIPAddress(_ value: String) -> Bool {
        return IPv4Address(value) != nil || IPv6Address(value) != nil
    }

    private static func parameters(for config: VLESSServerConfig, queue: DispatchQueue) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectTimeout = 12
        if config.security.lowercased() == "tls" {
            let tls = NWProtocolTLS.Options()
            let options = tls.securityProtocolOptions
            var serverName = config.sni
            if serverName.isEmpty {
                serverName = config.address
            }
            if !serverName.isEmpty && !self.isIPAddress(serverName) {
                sec_protocol_options_set_tls_server_name(options, serverName)
            }
            sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
            for item in config.alpn where !item.isEmpty {
                sec_protocol_options_add_tls_application_protocol(options, item)
            }
            if config.allowInsecure {
                sec_protocol_options_set_verify_block(options, { _, _, complete in
                    complete(true)
                }, queue)
            }
            return NWParameters(tls: tls, tcp: tcp)
        }
        return NWParameters(tcp: tcp)
    }

    private func requestHost() -> String {
        if !self.config.host.isEmpty {
            return self.config.host
        }
        if !self.config.sni.isEmpty {
            return self.config.sni
        }
        return self.config.address
    }

    private func requestPath() -> String {
        var path = self.config.path
        if path.isEmpty {
            path = "/"
        }
        if !path.hasPrefix("/") && !path.hasPrefix("?") {
            path = "/" + path
        }
        return path
    }

    private func makeRequestHeader(destinationHost: String, destinationPort: UInt16) -> Data {
        var data = Data()
        data.append(0)
        if let bytes = VLESSConnection.uuidBytes(self.config.uuid) {
            data.append(contentsOf: bytes)
        } else {
            data.append(contentsOf: [UInt8](repeating: 0, count: 16))
        }
        data.append(0)
        data.append(1)
        data.append(UInt8(truncatingIfNeeded: destinationPort >> 8))
        data.append(UInt8(truncatingIfNeeded: destinationPort & 0xff))
        var host = destinationHost
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let ipv4 = VLESSConnection.ipv4Bytes(host) {
            data.append(1)
            data.append(contentsOf: ipv4)
        } else if let ipv6 = VLESSConnection.ipv6Bytes(host) {
            data.append(3)
            data.append(contentsOf: ipv6)
        } else {
            let bytes = Array(host.utf8.prefix(255))
            data.append(2)
            data.append(UInt8(bytes.count))
            data.append(contentsOf: bytes)
        }
        return data
    }

    private func makeWebSocketUpgradeRequest() -> Data {
        var keyBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyBytes.count, &keyBytes)
        let key = Data(keyBytes).base64EncodedString()
        var text = "GET \(self.requestPath()) HTTP/1.1\r\n"
        text += "Host: \(self.requestHost())\r\n"
        text += "User-Agent: Mozilla/5.0\r\n"
        text += "Upgrade: websocket\r\n"
        text += "Connection: Upgrade\r\n"
        text += "Sec-WebSocket-Key: \(key)\r\n"
        text += "Sec-WebSocket-Version: 13\r\n"
        text += "\r\n"
        return Data(text.utf8)
    }

    private func makeHTTPUpgradeRequest() -> Data {
        var text = "GET \(self.requestPath()) HTTP/1.1\r\n"
        text += "Host: \(self.requestHost())\r\n"
        text += "Upgrade: websocket\r\n"
        text += "Connection: Upgrade\r\n"
        text += "\r\n"
        return Data(text.utf8)
    }

    // MARK: - Handshake

    private func beginTransportHandshake(destinationHost: String, destinationPort: UInt16) {
        let header = self.makeRequestHeader(destinationHost: destinationHost, destinationPort: destinationPort)
        if self.useWebSocket || self.useHTTPUpgrade {
            self.phase = .sendingUpgrade
            let request = self.useWebSocket ? self.makeWebSocketUpgradeRequest() : self.makeHTTPUpgradeRequest()
            self.sendRaw(request, completion: { [weak self] error in
                guard let self, self.phase != .closed else {
                    return
                }
                if let error {
                    self.fail(error.localizedDescription)
                    return
                }
                self.pendingHeader = header
                self.upgradeBuffer = Data()
                self.phase = .waitingUpgrade
                self.pumpReceive()
            })
        } else {
            self.phase = .sendingHeader
            self.sendRaw(header, completion: { [weak self] error in
                guard let self, self.phase != .closed else {
                    return
                }
                if let error {
                    self.fail(error.localizedDescription)
                    return
                }
                self.finishOpen()
            })
        }
    }

    private func finishOpen() {
        guard self.phase != .open && self.phase != .closed else {
            return
        }
        self.phase = .open
        let completion = self.openCompletion
        self.openCompletion = nil
        completion?(nil)
    }

    private func handleIncoming(_ data: Data) {
        switch self.phase {
        case .waitingUpgrade:
            self.upgradeBuffer.append(data)
            if self.upgradeBuffer.count > 32768 {
                self.fail("слишком длинный ответ обновления протокола")
                return
            }
            guard let (head, rest) = VLESSConnection.splitHTTPHeader(self.upgradeBuffer) else {
                return
            }
            let statusLine = head.components(separatedBy: "\r\n").first ?? ""
            let parts = statusLine.split(separator: " ")
            let code = parts.count >= 2 ? Int(parts[1]) : nil
            guard code == 101 else {
                self.fail("сервер отклонил обновление протокола (HTTP \(code ?? 0))")
                return
            }
            self.phase = .sendingHeader
            let header = self.pendingHeader
            self.pendingHeader = Data()
            self.upgradeBuffer = Data()
            let payload = self.useWebSocket ? VLESSConnection.encodeWebSocketFrame(header) : header
            self.sendRaw(payload, completion: { [weak self] error in
                guard let self, self.phase != .closed else {
                    return
                }
                if let error {
                    self.fail(error.localizedDescription)
                    return
                }
                self.finishOpen()
                if !rest.isEmpty {
                    self.handlePayloadRaw(rest)
                }
                self.pumpReceive()
            })
        case .open:
            self.handlePayloadRaw(data)
        default:
            break
        }
    }

    private func handlePayloadRaw(_ data: Data) {
        if self.useWebSocket {
            self.wsBuffer.append(contentsOf: data)
            if self.wsBuffer.count > 4 * 1024 * 1024 {
                self.fail("слишком большой кадр WebSocket")
                return
            }
            while self.phase == .open, let frame = VLESSConnection.nextWebSocketFrame(&self.wsBuffer) {
                switch frame.opcode {
                case 0x0, 0x1, 0x2:
                    var payload = frame.payload
                    if !self.wsPartial.isEmpty {
                        payload = Data(self.wsPartial) + payload
                        self.wsPartial.removeAll(keepingCapacity: true)
                    }
                    if frame.fin {
                        self.deliver(payload)
                    } else {
                        self.wsPartial.append(contentsOf: payload)
                    }
                case 0x8:
                    self.finish()
                    return
                case 0x9:
                    self.sendRaw(VLESSConnection.encodeWebSocketFrame(frame.payload, opcode: 0xA), completion: { _ in })
                default:
                    break
                }
                if self.phase != .open {
                    return
                }
            }
        } else {
            self.deliver(data)
        }
    }

    // MARK: - VLESS response and delivery

    private func deliver(_ payload: Data) {
        guard self.phase == .open else {
            return
        }
        if !self.vlessHeaderDone {
            self.headerBuffer.append(payload)
            guard self.headerBuffer.count >= 2 else {
                return
            }
            let prefix = [UInt8](self.headerBuffer.prefix(2))
            let addonsLength = Int(prefix[1])
            let total = 2 + addonsLength
            guard self.headerBuffer.count >= total else {
                return
            }
            let rest = self.headerBuffer.subdata(in: total..<self.headerBuffer.count)
            self.headerBuffer = Data()
            if prefix[0] != 0 {
                self.fail("некорректный ответ VLESS-сервера")
                return
            }
            self.vlessHeaderDone = true
            if !rest.isEmpty {
                self.outbox.append(rest)
            }
        } else {
            self.outbox.append(payload)
        }
        self.flushOutbox()
    }

    private func flushOutbox() {
        guard self.consumerReady, self.phase == .open, !self.outbox.isEmpty, let onData = self.onData else {
            return
        }
        let chunk = self.outbox
        self.outbox = Data()
        self.consumerReady = false
        onData(chunk)
    }

    private func pumpReceive() {
        guard self.phase == .waitingUpgrade || self.phase == .open else {
            return
        }
        guard !self.receiveInFlight, self.phase == .waitingUpgrade || self.consumerReady else {
            return
        }
        guard let connection = self.connection else {
            return
        }
        self.receiveInFlight = true
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536, completion: { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }
            self.receiveInFlight = false
            if self.phase == .closed {
                return
            }
            if let data, !data.isEmpty {
                self.handleIncoming(data)
            }
            if self.phase == .closed {
                return
            }
            if let error {
                self.fail(error.localizedDescription)
                return
            }
            if isComplete {
                self.finish()
                return
            }
            self.pumpReceive()
        })
    }

    // MARK: - Outbound

    private func sendRaw(_ data: Data, completion: @escaping (Error?) -> Void) {
        guard self.phase != .closed, self.connection != nil else {
            completion(VPNTunnelError.closed)
            return
        }
        self.sendQueue.append((data, completion))
        self.pumpSend()
    }

    private func pumpSend() {
        guard !self.sending, self.phase != .closed, let connection = self.connection else {
            return
        }
        guard !self.sendQueue.isEmpty else {
            return
        }
        let item = self.sendQueue.removeFirst()
        self.sending = true
        connection.send(content: item.data, completion: .contentProcessed({ [weak self] error in
            guard let self else {
                item.completion(error)
                return
            }
            self.sending = false
            item.completion(error)
            if self.phase != .closed {
                self.pumpSend()
            }
        }))
    }

    // MARK: - Termination

    private func cancelTimeout() {
        self.timeoutItem?.cancel()
        self.timeoutItem = nil
    }

    private func fail(_ message: String) {
        self.terminate(message: message)
    }

    private func finish() {
        self.terminate(message: nil)
    }

    private func terminate(message: String?) {
        guard self.phase != .closed else {
            return
        }
        self.phase = .closed
        self.cancelTimeout()
        self.connection?.stateUpdateHandler = nil
        self.connection?.cancel()
        self.connection = nil
        let pendingSends = self.sendQueue
        self.sendQueue.removeAll()
        let completion = self.openCompletion
        self.openCompletion = nil
        let closeHandler = self.onClose
        self.onClose = nil
        self.onData = nil
        for item in pendingSends {
            item.completion(VPNTunnelError.closed)
        }
        if let completion {
            completion(VPNTunnelError.failed(message ?? "соединение закрыто сервером"))
        } else {
            closeHandler?(message)
        }
    }

    // MARK: - Wire format helpers

    private static func uuidBytes(_ value: String) -> [UInt8]? {
        let hex = value.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32 else {
            return nil
        }
        var result: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            guard let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex), let byte = UInt8(hex[index..<next], radix: 16) else {
                return nil
            }
            result.append(byte)
            index = next
        }
        return result.count == 16 ? result : nil
    }

    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var address = in_addr()
        guard inet_pton(AF_INET, host, &address) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else {
            return nil
        }
        return withUnsafeBytes(of: address) { Array($0) }
    }

    private static func splitHTTPHeader(_ data: Data) -> (head: String, rest: Data)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 4 else {
            return nil
        }
        var index = 0
        while index + 3 < bytes.count {
            if bytes[index] == 13 && bytes[index + 1] == 10 && bytes[index + 2] == 13 && bytes[index + 3] == 10 {
                let head = String(decoding: bytes[0..<index], as: UTF8.self)
                let rest = Data(bytes[(index + 4)...])
                return (head, rest)
            }
            index += 1
        }
        return nil
    }

    private static func encodeWebSocketFrame(_ payload: Data, opcode: UInt8 = 0x2) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0f))
        let count = payload.count
        if count < 126 {
            frame.append(0x80 | UInt8(count))
        } else if count <= 0xffff {
            frame.append(0x80 | 126)
            frame.append(UInt8((count >> 8) & 0xff))
            frame.append(UInt8(count & 0xff))
        } else {
            frame.append(0x80 | 127)
            let value = UInt64(count)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((value >> UInt64(shift)) & 0xff))
            }
        }
        var mask = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, mask.count, &mask)
        frame.append(contentsOf: mask)
        var masked = [UInt8](repeating: 0, count: count)
        var index = 0
        for byte in payload {
            masked[index] = byte ^ mask[index & 3]
            index += 1
        }
        frame.append(contentsOf: masked)
        return frame
    }

    private static func nextWebSocketFrame(_ buffer: inout [UInt8]) -> (fin: Bool, opcode: UInt8, payload: Data)? {
        guard buffer.count >= 2 else {
            return nil
        }
        let first = buffer[0]
        let second = buffer[1]
        let fin = (first & 0x80) != 0
        let opcode = first & 0x0f
        let masked = (second & 0x80) != 0
        var length = Int(second & 0x7f)
        var offset = 2
        if length == 126 {
            guard buffer.count >= offset + 2 else {
                return nil
            }
            length = Int(buffer[offset]) << 8 | Int(buffer[offset + 1])
            offset += 2
        } else if length == 127 {
            guard buffer.count >= offset + 8 else {
                return nil
            }
            var value: UInt64 = 0
            for index in 0..<8 {
                value = (value << 8) | UInt64(buffer[offset + index])
            }
            offset += 8
            guard value <= 1_048_576 else {
                buffer.removeAll()
                return (true, 0x8, Data())
            }
            length = Int(value)
        }
        var mask = [UInt8]()
        if masked {
            guard buffer.count >= offset + 4 else {
                return nil
            }
            mask = Array(buffer[offset..<(offset + 4)])
            offset += 4
        }
        guard buffer.count >= offset + length else {
            return nil
        }
        var payload = Array(buffer[offset..<(offset + length)])
        if masked {
            var index = 0
            while index < payload.count {
                payload[index] ^= mask[index & 3]
                index += 1
            }
        }
        buffer.removeFirst(offset + length)
        return (fin, opcode, Data(payload))
    }
}
