import Foundation
import Network

/// A loopback SOCKS5 listener that tunnels every CONNECT request through a VLESS server. Telegram's own proxy
/// settings point at it, so no NetworkExtension (and no paid Apple ID entitlement) is needed.
final class LocalSOCKS5Server {
    private let queue: DispatchQueue
    private let config: VLESSServerConfig
    private let ports: [UInt16]
    private var portIndex = 0
    private var listener: NWListener?
    private var sessions: [ObjectIdentifier: SOCKS5Session] = [:]
    private var started = false

    init(config: VLESSServerConfig, queue: DispatchQueue) {
        self.config = config
        self.queue = queue
        self.ports = Array(10808...10820)
    }

    func start(completion: @escaping (UInt16?, Error?) -> Void) {
        self.attempt(completion: completion)
    }

    private func attempt(completion: @escaping (UInt16?, Error?) -> Void) {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        if self.portIndex < self.ports.count {
            if let endpointPort = NWEndpoint.Port(rawValue: self.ports[self.portIndex]) {
                parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: endpointPort)
            }
        } else if self.portIndex == self.ports.count {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port.any)
        } else {
            completion(nil, VPNTunnelError.failed("нет свободного локального порта"))
            return
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            self.retry(completion: completion, error: error)
            return
        }
        self.listener = listener
        var finished = false
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, !finished else {
                return
            }
            switch state {
            case .ready:
                finished = true
                self.started = true
                if let port = listener?.port?.rawValue {
                    completion(port, nil)
                } else {
                    completion(nil, VPNTunnelError.failed("не удалось определить локальный порт"))
                }
            case let .failed(error):
                finished = true
                listener?.stateUpdateHandler = nil
                listener?.newConnectionHandler = nil
                listener?.cancel()
                self.listener = nil
                self.retry(completion: completion, error: error)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: self.queue)
    }

    private func retry(completion: @escaping (UInt16?, Error?) -> Void, error: Error) {
        if self.portIndex < self.ports.count + 1 {
            self.portIndex += 1
            self.attempt(completion: completion)
        } else {
            completion(nil, error)
        }
    }

    private func accept(_ connection: NWConnection) {
        guard self.started else {
            connection.cancel()
            return
        }
        let session = SOCKS5Session(connection: connection, config: self.config, queue: self.queue)
        let key = ObjectIdentifier(session)
        session.onClose = { [weak self] in
            self?.sessions.removeValue(forKey: key)
        }
        self.sessions[key] = session
        session.start()
    }

    func stop() {
        self.started = false
        self.listener?.stateUpdateHandler = nil
        self.listener?.newConnectionHandler = nil
        self.listener?.cancel()
        self.listener = nil
        let open = Array(self.sessions.values)
        self.sessions.removeAll()
        for session in open {
            session.close()
        }
    }
}

private final class SOCKS5Session {
    private enum State {
        case greeting
        case request
        case connecting
        case relaying
        case closed
    }

    private let connection: NWConnection
    private let config: VLESSServerConfig
    private let queue: DispatchQueue
    private var state: State = .greeting
    private var buffer = Data()
    private var leftover = Data()
    private var tunnel: VLESSConnection?
    var onClose: (() -> Void)?

    init(connection: NWConnection, config: VLESSServerConfig, queue: DispatchQueue) {
        self.connection = connection
        self.config = config
        self.queue = queue
    }

    func start() {
        self.connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        self.connection.start(queue: self.queue)
        self.readHandshake()
    }

    private func reply(_ bytes: [UInt8], completion: @escaping (Error?) -> Void) {
        self.connection.send(content: Data(bytes), completion: .contentProcessed({ error in
            completion(error)
        }))
    }

    private func readHandshake() {
        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 8192, completion: { [weak self] data, _, isComplete, error in
            guard let self, self.state != .closed else {
                return
            }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.process()
            }
            guard self.state == .greeting || self.state == .request else {
                if error != nil || isComplete {
                    if self.state == .relaying {
                        self.close()
                    }
                }
                return
            }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.readHandshake()
        })
    }

    private func process() {
        while true {
            switch self.state {
            case .greeting:
                guard self.buffer.count >= 2 else {
                    return
                }
                let bytes = [UInt8](self.buffer)
                guard bytes[0] == 5 else {
                    self.close()
                    return
                }
                let count = Int(bytes[1])
                guard bytes.count >= 2 + count else {
                    return
                }
                self.buffer.removeFirst(2 + count)
                var offersNoAuth = false
                if count > 0 {
                    for index in 0..<count where bytes[2 + index] == 0 {
                        offersNoAuth = true
                    }
                }
                guard offersNoAuth else {
                    self.reply([5, 0xff], completion: { [weak self] _ in
                        self?.close()
                    })
                    return
                }
                self.state = .request
                self.reply([5, 0], completion: { [weak self] error in
                    guard let self else {
                        return
                    }
                    if error != nil {
                        self.close()
                        return
                    }
                    self.process()
                })
                return
            case .request:
                guard self.buffer.count >= 4 else {
                    return
                }
                let bytes = [UInt8](self.buffer)
                guard bytes[0] == 5 else {
                    self.close()
                    return
                }
                let command = bytes[1]
                let addressType = bytes[3]
                var host: String?
                var port: UInt16 = 0
                var consumed = 0
                switch addressType {
                case 1:
                    guard bytes.count >= 10 else {
                        return
                    }
                    host = "\(bytes[4]).\(bytes[5]).\(bytes[6]).\(bytes[7])"
                    port = UInt16(bytes[8]) << 8 | UInt16(bytes[9])
                    consumed = 10
                case 3:
                    guard bytes.count >= 5 else {
                        return
                    }
                    let length = Int(bytes[4])
                    guard bytes.count >= 5 + length + 2 else {
                        return
                    }
                    host = String(decoding: bytes[5..<(5 + length)], as: UTF8.self)
                    port = UInt16(bytes[5 + length]) << 8 | UInt16(bytes[6 + length])
                    consumed = 5 + length + 2
                case 4:
                    guard bytes.count >= 22 else {
                        return
                    }
                    var groups: [String] = []
                    var offset = 0
                    while offset < 16 {
                        let value = UInt16(bytes[4 + offset]) << 8 | UInt16(bytes[4 + offset + 1])
                        groups.append(String(value, radix: 16))
                        offset += 2
                    }
                    host = groups.joined(separator: ":")
                    port = UInt16(bytes[20]) << 8 | UInt16(bytes[21])
                    consumed = 22
                default:
                    self.reply([5, 8, 0, 1, 0, 0, 0, 0, 0, 0], completion: { [weak self] _ in
                        self?.close()
                    })
                    return
                }
                self.buffer.removeFirst(consumed)
                guard command == 1, let destination = host, !destination.isEmpty, port != 0 else {
                    self.reply([5, 7, 0, 1, 0, 0, 0, 0, 0, 0], completion: { [weak self] _ in
                        self?.close()
                    })
                    return
                }
                self.state = .connecting
                self.leftover = self.buffer
                self.buffer = Data()
                self.connectTunnel(host: destination, port: port)
                return
            default:
                return
            }
        }
    }

    private func connectTunnel(host: String, port: UInt16) {
        let tunnel = VLESSConnection(config: self.config, queue: self.queue)
        self.tunnel = tunnel
        tunnel.onData = { [weak self] data in
            guard let self, self.state == .relaying else {
                return
            }
            self.connection.send(content: data, completion: .contentProcessed({ [weak self] error in
                guard let self else {
                    return
                }
                if error != nil {
                    self.close()
                    return
                }
                self.tunnel?.resumeReceive()
            }))
        }
        tunnel.onClose = { [weak self] _ in
            self?.close()
        }
        tunnel.open(destinationHost: host, destinationPort: port, completion: { [weak self] error in
            guard let self, self.state == .connecting else {
                return
            }
            if error != nil {
                self.reply([5, 1, 0, 1, 0, 0, 0, 0, 0, 0], completion: { [weak self] _ in
                    self?.close()
                })
                return
            }
            self.reply([5, 0, 0, 1, 0, 0, 0, 0, 0, 0], completion: { [weak self] error in
                guard let self else {
                    return
                }
                if error != nil {
                    self.close()
                    return
                }
                self.state = .relaying
                let leftover = self.leftover
                self.leftover = Data()
                if !leftover.isEmpty {
                    self.tunnel?.send(leftover, completion: { [weak self] error in
                        guard let self else {
                            return
                        }
                        if error != nil {
                            self.close()
                            return
                        }
                        self.startRelay()
                    })
                } else {
                    self.startRelay()
                }
            })
        })
    }

    private func startRelay() {
        self.tunnel?.resumeReceive()
        self.readClient()
    }

    private func readClient() {
        self.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536, completion: { [weak self] data, _, isComplete, error in
            guard let self, self.state == .relaying else {
                return
            }
            if let data, !data.isEmpty {
                self.tunnel?.send(data, completion: { [weak self] sendError in
                    guard let self else {
                        return
                    }
                    if sendError != nil {
                        self.close()
                        return
                    }
                    if error != nil || isComplete {
                        self.close()
                    } else {
                        self.readClient()
                    }
                })
            } else if error != nil || isComplete {
                self.close()
            } else {
                self.readClient()
            }
        })
    }

    func close() {
        guard self.state != .closed else {
            return
        }
        self.state = .closed
        self.connection.stateUpdateHandler = nil
        self.connection.cancel()
        self.tunnel?.cancelOnQueue()
        self.tunnel = nil
        let handler = self.onClose
        self.onClose = nil
        handler?()
    }
}
