import Foundation
import UIKit
import TelegramCore
import AccountContext
import SwiftSignalKit

extension Notification.Name {
    static let vpnTunnelStateChanged = Notification.Name("Blatomatica.VPNStateChanged")
}

/// Marks the loopback SOCKS5 proxy that the built-in VPN is currently advertising to Telegram.
enum VPNProxyMarker {
    static let host = "127.0.0.1"
    static let firstPort: Int32 = 10808
    static let lastPort: Int32 = 10820

    static func isOurs(_ server: ProxyServerSettings) -> Bool {
        guard server.host == self.host, server.port >= self.firstPort, server.port <= self.lastPort else {
            return false
        }
        if case let .socks5(username, password) = server.connection, username == nil, password == nil {
            return true
        }
        return false
    }
}

/// Owns the VPN subscriptions and the loopback tunnel. The tunnel speaks VLESS and answers SOCKS5 on 127.0.0.1; the
/// account's own proxy settings are pointed at it while connected and restored afterwards.
public final class VPNTunnelManager {
    public static let shared = VPNTunnelManager()

    public enum TunnelState: Equatable {
        case off
        case connecting
        case connected(port: UInt16)
        case failed(String)
    }

    private(set) var subscriptions: [VPNSubscription] = []
    private(set) var state: TunnelState = .off
    private(set) var activeSubscriptionId: String?
    private(set) var activeServerId: String?
    private(set) var pings: [String: VPNPingState] = [:]
    private(set) var lastImportMessage: String?
    private(set) var lastImportIsError: Bool = false


    private struct PersistedState: Codable {
        var subscriptions: [VPNSubscription] = []
        var activeSubscriptionId: String?
        var activeServerId: String?
        var enabled: Bool = false
    }

    private static let previousProxyKey = "blatomatica.vpn.previousProxy"
    private static let probeHost = "149.154.167.50"
    private static let probePort: UInt16 = 443

    private let stateURL: URL
    private var persisted = PersistedState()
    private var context: AccountContext?
    private var server: LocalSOCKS5Server?
    private var connectingToken = 0

    private init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let directory = documents.appendingPathComponent("Blatomatica", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        self.stateURL = directory.appendingPathComponent("vpn.json")
        if let data = try? Data(contentsOf: self.stateURL), let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            self.persisted = decoded
            self.subscriptions = decoded.subscriptions
            self.activeSubscriptionId = decoded.activeSubscriptionId
            self.activeServerId = decoded.activeServerId
        }
    }

    // MARK: - Lifecycle

    /// Called once the authorized root controller exists. Resumes the tunnel if it was on and repairs a stale proxy.
    public func configure(context: AccountContext) {
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            self.context = context
            if self.persisted.enabled, let subscriptionId = self.activeSubscriptionId, let serverId = self.activeServerId, self.serverConfig(subscriptionId: subscriptionId, serverId: serverId) != nil {
                self.connect(subscriptionId: subscriptionId, serverId: serverId)
            } else {
                self.persisted.enabled = false
                self.persisted.activeSubscriptionId = nil
                self.persisted.activeServerId = nil
                self.restoreProxyIfNeeded()
            }
        }
    }

    /// Deep links from the other apps: returns true when the URL was a VPN subscription link and is being added.
    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), VPNLinkParser.appSchemes.contains(scheme) else {
            return false
        }
        DispatchQueue.main.async { [weak self] in
            self?.addSubscription(input: url.absoluteString, completion: { _ in })
        }
        return true
    }

    // MARK: - Subscriptions

    func addSubscription(input: String, completion: @escaping (Result<VPNSubscription, String>) -> Void) {
        guard let parsed = VPNLinkParser.parseInput(input) else {
            self.setImportMessage("Не удалось распознать ссылку. Поддерживаются https://, happ://, v2raytun://, signbox:// и vless://", error: true)
            DispatchQueue.main.async {
                completion(.failure("Не удалось распознать ссылку. Поддерживаются https://, happ://, v2raytun://, signbox:// и vless://"))
            }
            return
        }
        switch parsed {
        case let .servers(configs):
            let key = configs.map({ $0.id }).sorted().joined(separator: ",")
            let id = "manual-" + VPNLinkParser.stableHash(key)
            let title = configs.count == 1 ? configs[0].displayName : "Ручные серверы (\(configs.count))"
            let subscription = VPNSubscription(id: id, url: nil, title: title, servers: configs, updatedAt: Date(), userInfo: nil, lastError: nil)
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                self.upsert(subscription)
                self.setImportMessage("Добавлено: «\(title)», серверов \(configs.count)", error: false)
                completion(.success(subscription))
            }
        case let .subscription(url):
            VPNSubscriptionFetcher.fetch(urlString: url, completion: { [weak self] result in
                guard let self else {
                    return
                }
                switch result {
                case let .success(subscription):
                    self.upsert(subscription)
                    self.setImportMessage("Обновлено: «\(subscription.title)», серверов \(subscription.servers.count)", error: false)
                    completion(.success(subscription))
                case let .failure(message):
                    self.setImportMessage(message, error: true)
                    completion(.failure(message))
                }
            })
        }
    }

    func refresh(subscriptionId: String, completion: @escaping (Bool) -> Void) {
        guard let index = self.subscriptions.firstIndex(where: { $0.id == subscriptionId }), let url = self.subscriptions[index].url else {
            completion(false)
            return
        }
        VPNSubscriptionFetcher.fetch(urlString: url, completion: { [weak self] result in
            guard let self, let currentIndex = self.subscriptions.firstIndex(where: { $0.id == subscriptionId }) else {
                completion(false)
                return
            }
            switch result {
            case var .success(subscription):
                subscription.id = self.subscriptions[currentIndex].id
                if subscription.title.isEmpty {
                    subscription.title = self.subscriptions[currentIndex].title
                }
                self.subscriptions[currentIndex] = subscription
                self.saveState()
                if let activeServerId = self.activeServerId, self.activeSubscriptionId == subscriptionId, !subscription.servers.contains(where: { $0.id == activeServerId }) {
                    self.disconnect()
                }
                self.notify()
                completion(true)
            case let .failure(message):
                self.subscriptions[currentIndex].lastError = message
                self.saveState()
                self.notify()
                completion(false)
            }
        })
    }

    func refreshAll(completion: @escaping () -> Void) {
        let ids = self.subscriptions.filter { $0.url != nil }.map { $0.id }
        guard !ids.isEmpty else {
            completion()
            return
        }
        var remaining = ids.count
        for id in ids {
            self.refresh(subscriptionId: id, completion: { _ in
                remaining -= 1
                if remaining == 0 {
                    completion()
                }
            })
        }
    }

    func removeSubscription(id: String) {
        if self.activeSubscriptionId == id {
            self.disconnect()
        }
        self.subscriptions.removeAll(where: { $0.id == id })
        self.saveState()
        self.notify()
    }

    private func upsert(_ subscription: VPNSubscription) {
        if let index = self.subscriptions.firstIndex(where: { $0.id == subscription.id }) {
            self.subscriptions[index] = subscription
        } else {
            self.subscriptions.append(subscription)
        }
        self.saveState()
        self.notify()
    }

    func serverConfig(subscriptionId: String, serverId: String) -> VLESSServerConfig? {
        guard let subscription = self.subscriptions.first(where: { $0.id == subscriptionId }) else {
            return nil
        }
        return subscription.servers.first(where: { $0.id == serverId })
    }

    func setImportMessage(_ text: String?, error: Bool) {
        self.lastImportMessage = text
        self.lastImportIsError = error
        self.notify()
    }

    // MARK: - Tunnel

    func connect(subscriptionId: String, serverId: String) {
        guard let config = self.serverConfig(subscriptionId: subscriptionId, serverId: serverId) else {
            self.state = .failed("Сервер не найден")
            self.notify()
            return
        }
        if let reason = VLESSConnection.unsupportedReason(for: config) {
            self.state = .failed("Сервер не поддерживается: \(reason)")
            self.notify()
            return
        }
        self.connectingToken += 1
        let token = self.connectingToken
        self.server?.stop()
        self.server = nil
        self.state = .connecting
        self.notify()

        let server = LocalSOCKS5Server(config: config, queue: VPNQueue.queue)
        self.server = server
        server.start(completion: { [weak self] port, error in
            DispatchQueue.main.async {
                guard let self, token == self.connectingToken else {
                    server.stop()
                    return
                }
                guard let port else {
                    self.server = nil
                    self.state = .failed(error?.localizedDescription ?? "Не удалось запустить локальный прокси")
                    self.persisted.enabled = false
                    self.saveState()
                    self.notify()
                    return
                }
                self.probe(config: config, completion: { probeError in
                    guard let self, token == self.connectingToken else {
                        return
                    }
                    if let probeError {
                        server.stop()
                        self.server = nil
                        self.state = .failed("Не удалось подключиться: \(probeError.localizedDescription)")
                        self.persisted.enabled = false
                        self.restoreProxyIfNeeded()
                        self.saveState()
                        self.notify()
                        return
                    }
                    self.activeSubscriptionId = subscriptionId
                    self.activeServerId = serverId
                    self.persisted.enabled = true
                    self.applyLocalProxy(port: port)
                    self.state = .connected(port: port)
                    self.saveState()
                    self.notify()
                })
            }
        })
    }

    func disconnect() {
        self.connectingToken += 1
        self.server?.stop()
        self.server = nil
        self.restoreProxyIfNeeded()
        self.persisted.enabled = false
        self.state = .off
        self.saveState()
        self.notify()
    }

    /// Opens a throwaway VLESS connection to a Telegram datacenter: proves the server accepts us before traffic is moved.
    private func probe(config: VLESSServerConfig, completion: @escaping (Error?) -> Void) {
        VPNQueue.queue.async {
            let connection = VLESSConnection(config: config, queue: VPNQueue.queue)
            connection.open(destinationHost: VPNTunnelManager.probeHost, destinationPort: VPNTunnelManager.probePort, timeout: 10.0, completion: { error in
                connection.cancelOnQueue()
                DispatchQueue.main.async {
                    completion(error)
                }
            })
        }
    }

    private func applyLocalProxy(port: UInt16) {
        guard let context = self.context else {
            return
        }
        let local = ProxyServerSettings(host: VPNProxyMarker.host, port: Int32(port), connection: .socks5(username: nil, password: nil))
        let _ = updateProxySettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
            var current = current
            let activeIsOurs = current.activeServer.map({ VPNProxyMarker.isOurs($0) }) ?? false
            if !activeIsOurs {
                // Remember the user's own proxy so turning the VPN off puts it back.
                if let data = try? JSONEncoder().encode(current) {
                    UserDefaults.standard.set(data, forKey: VPNTunnelManager.previousProxyKey)
                }
            }
            current.servers.removeAll(where: { VPNProxyMarker.isOurs($0) && $0 != local })
            if !current.servers.contains(local) {
                current.servers.append(local)
            }
            current.activeServer = local
            current.enabled = true
            return current
        }).start()
    }

    private func restoreProxyIfNeeded() {
        guard let context = self.context else {
            return
        }
        let _ = updateProxySettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
            var current = current
            let activeIsOurs = current.activeServer.map({ VPNProxyMarker.isOurs($0) }) ?? false
            let hasOurs = current.servers.contains(where: { VPNProxyMarker.isOurs($0) })
            let hasSaved = UserDefaults.standard.data(forKey: VPNTunnelManager.previousProxyKey) != nil
            guard activeIsOurs || hasOurs || hasSaved else {
                return current
            }
            current.servers.removeAll(where: { VPNProxyMarker.isOurs($0) })
            if activeIsOurs {
                if let data = UserDefaults.standard.data(forKey: VPNTunnelManager.previousProxyKey), let saved = try? JSONDecoder().decode(ProxySettings.self, from: data), saved.enabled, let savedActive = saved.activeServer, current.servers.contains(savedActive) {
                    current.enabled = true
                    current.activeServer = savedActive
                } else {
                    current.enabled = false
                    current.activeServer = nil
                }
            }
            UserDefaults.standard.removeObject(forKey: VPNTunnelManager.previousProxyKey)
            return current
        }).start()
    }

    // MARK: - Ping

    func ping(config: VLESSServerConfig) {
        let id = config.id
        if case .checking = self.pings[id] {
            return
        }
        if VLESSConnection.unsupportedReason(for: config) != nil {
            self.pings[id] = .failed
            self.notify()
            return
        }
        self.pings[id] = .checking
        self.notify()
        let started = Date()
        self.probe(config: config, completion: { [weak self] error in
            guard let self else {
                return
            }
            if error == nil {
                let milliseconds = Int(Date().timeIntervalSince(started) * 1000.0)
                self.pings[id] = .value(milliseconds)
            } else {
                self.pings[id] = .failed
            }
            self.notify()
        })
    }

    func pingAll() {
        for subscription in self.subscriptions {
            for config in subscription.servers {
                self.ping(config: config)
            }
        }
    }

    // MARK: - Storage

    private func saveState() {
        self.persisted.subscriptions = self.subscriptions
        self.persisted.activeSubscriptionId = self.activeSubscriptionId
        self.persisted.activeServerId = self.activeServerId
        if let data = try? JSONEncoder().encode(self.persisted) {
            try? data.write(to: self.stateURL, options: [.atomic])
        }
    }

    private func notify() {
        NotificationCenter.default.post(name: .vpnTunnelStateChanged, object: nil)
    }
}
