import Foundation
import Postbox
import SwiftSignalKit

/// Blatomatica "ghost mode": what the account keeps from the server, with a global switch per kind and a
/// per-chat override (`default` follows the global switch, `always`/`never` ignore it).
///
/// Nothing here is server-backed: the settings live in the account's Postbox preferences, so every kind
/// works offline and per account.
public struct GhostSettings: Equatable, Codable {
    public enum ChatMode: Int32, Codable {
        case `default` = 0
        case always = 1
        case never = 2
    }

    public struct Global: Equatable, Codable {
        /// Don't push read receipts: the chat opens, the local unread mark still clears.
        public var read: Bool
        /// Still push the read receipt, but only once a reply is sent.
        public var readOnReply: Bool
        /// Don't send the typing action.
        public var typing: Bool
        /// Never report the account online.
        public var online: Bool
        /// Don't mark stories as seen (and don't count a view).
        public var stories: Bool

        public init(read: Bool = false, readOnReply: Bool = false, typing: Bool = false, online: Bool = false, stories: Bool = false) {
            self.read = read
            self.readOnReply = readOnReply
            self.typing = typing
            self.online = online
            self.stories = stories
        }
    }

    /// A chat's override as stored: Postbox's decoder reads no dictionaries, so `chats` is stored as a list.
    private struct Entry: Codable {
        var key: String
        var mode: ChatMode

        init(key: String, mode: ChatMode) {
            self.key = key
            self.mode = mode
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: StringCodingKey.self)
            self.key = try container.decode(String.self, forKey: "k")
            self.mode = try container.decodeIfPresent(ChatMode.self, forKey: "m") ?? .default
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: StringCodingKey.self)
            try container.encode(self.key, forKey: "k")
            try container.encode(self.mode.rawValue, forKey: "m")
        }
    }

    public var global: Global
    public var chats: [String: ChatMode]
    /// Chats whose read receipt is owed even though ghosting reads: a reply was sent and `readOnReply` is on.
    public var readOwed: Set<String>

    public static var defaultSettings: GhostSettings {
        return GhostSettings()
    }

    public init(global: Global = Global(), chats: [String: ChatMode] = [:], readOwed: Set<String> = []) {
        self.global = global
        self.chats = chats
        self.readOwed = readOwed
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: StringCodingKey.self)
        self.global = try container.decodeIfPresent(Global.self, forKey: "g") ?? Global()
        let entries = (try? container.decodeIfPresent([Entry].self, forKey: "c")) ?? []
        self.chats = Dictionary(entries.map { ($0.key, $0.mode) }, uniquingKeysWith: { _, last in last })
        self.readOwed = Set((try? container.decodeIfPresent([String].self, forKey: "r")) ?? [])
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: StringCodingKey.self)
        try container.encode(self.global, forKey: "g")
        try container.encode(self.chats.map { Entry(key: $0.key, mode: $0.value) }.sorted(by: { $0.key < $1.key }), forKey: "c")
        try container.encode(self.readOwed.sorted(), forKey: "r")
    }

    /// Preferences are per account already, so the peer id alone identifies a chat.
    public static func key(_ peerId: PeerId) -> String {
        return "\(peerId.toInt64())"
    }

    /// The chat's mode, or `default` when it carries no override.
    public func mode(for peerId: PeerId) -> ChatMode {
        return self.chats[GhostSettings.key(peerId)] ?? .default
    }

    public func withMode(_ mode: ChatMode, for peerId: PeerId) -> GhostSettings {
        var result = self
        let key = GhostSettings.key(peerId)
        if mode == .default {
            result.chats.removeValue(forKey: key)
        } else {
            result.chats[key] = mode
        }
        return result
    }

    /// Whether `flag` is on for the chat: its override wins, `default` answers from the global switch.
    public func isEnabled(_ flag: (Global) -> Bool, for peerId: PeerId) -> Bool {
        switch self.mode(for: peerId) {
        case .always:
            return true
        case .never:
            return false
        case .default:
            return flag(self.global)
        }
    }
}

public func ghostSettings(postbox: Postbox) -> Signal<GhostSettings, NoError> {
    return postbox.preferencesView(keys: [PreferencesKeys.ghostSettings])
    |> map { view -> GhostSettings in
        return view.values[PreferencesKeys.ghostSettings]?.get(GhostSettings.self) ?? GhostSettings.defaultSettings
    }
    |> distinctUntilChanged
}

public func updateGhostSettingsInteractively(postbox: Postbox, _ f: @escaping (GhostSettings) -> GhostSettings) -> Signal<Void, NoError> {
    return postbox.transaction { transaction -> Void in
        transaction.updatePreferencesEntry(key: PreferencesKeys.ghostSettings, { entry in
            let previous = entry?.get(GhostSettings.self) ?? GhostSettings.defaultSettings
            return PreferencesEntry(f(previous))
        })
    }
}

func ghostSettings(transaction: Transaction) -> GhostSettings {
    return transaction.getPreferencesEntry(key: PreferencesKeys.ghostSettings)?.get(GhostSettings.self) ?? GhostSettings.defaultSettings
}

/// Read receipts for the chat are to be kept back.
func ghostSuppressesReads(transaction: Transaction, peerId: PeerId) -> Bool {
    if peerId.namespace == Namespaces.Peer.SecretChat {
        return false
    }
    let settings = ghostSettings(transaction: transaction)
    guard settings.isEnabled({ $0.read }, for: peerId) else {
        return false
    }
    if settings.isEnabled({ $0.readOnReply }, for: peerId), settings.readOwed.contains(GhostSettings.key(peerId)) {
        transaction.updatePreferencesEntry(key: PreferencesKeys.ghostSettings, { entry in
            var settings = entry?.get(GhostSettings.self) ?? GhostSettings.defaultSettings
            settings.readOwed.remove(GhostSettings.key(peerId))
            return PreferencesEntry(settings)
        })
        return false
    }
    return true
}

/// The typing action for the chat is to be kept back.
func ghostSuppressesTyping(transaction: Transaction, peerId: PeerId) -> Bool {
    return ghostSettings(transaction: transaction).isEnabled({ $0.typing }, for: peerId)
}

/// Stories of the chat are to be looked at without a trace.
func ghostSuppressesStories(transaction: Transaction, peerId: PeerId) -> Bool {
    return ghostSettings(transaction: transaction).isEnabled({ $0.stories }, for: peerId)
}

/// The account stays offline whatever the app's foreground state is.
func ghostKeepsOffline(transaction: Transaction) -> Bool {
    return ghostSettings(transaction: transaction).global.online
}

/// A reply must owe the chat its read receipt: reads are ghosted and `readOnReply` is on for it.
func ghostReadsOnReply(transaction: Transaction, peerId: PeerId) -> Bool {
    if peerId.namespace == Namespaces.Peer.SecretChat {
        return false
    }
    let settings = ghostSettings(transaction: transaction)
    return settings.isEnabled({ $0.read }, for: peerId) && settings.isEnabled({ $0.readOnReply }, for: peerId)
}

/// A reply to the chat is going out: owe its read receipt, and queue the push the ghost gate will let through.
///
/// The chat is open when replying, so its mark already moved locally with the push withheld; re-applying the
/// current mark moves nothing but asks for another push, which the owed marker then releases.
func ghostApplyReplyRead(transaction: Transaction, stateManager: AccountStateManager, peerId: PeerId, replyTo: MessageId?) {
    guard peerKeepsReadState(transaction.getPeer(peerId)) else {
        return
    }
    let index: MessageIndex?
    if let replyTo, let message = transaction.getMessage(replyTo) {
        index = message.index
    } else if let states = transaction.getPeerReadStates(peerId), case let .idBased(maxIncomingReadId, _, _, _, _)? = states.first(where: { $0.0 == Namespaces.Message.Cloud })?.1 {
        index = MessageIndex(id: MessageId(peerId: peerId, namespace: Namespaces.Message.Cloud, id: maxIncomingReadId), timestamp: 0)
    } else {
        index = nil
    }
    guard let index else {
        return
    }
    ghostNoteReadOwed(transaction: transaction, peerId: peerId)
    _internal_applyMaxReadIndexInteractively(transaction: transaction, stateManager: stateManager, index: index)
}

/// A reply is being sent to the chat: note that its read receipt is owed from now on.
func ghostNoteReadOwed(transaction: Transaction, peerId: PeerId) {
    if peerId.namespace == Namespaces.Peer.SecretChat {
        return
    }
    transaction.updatePreferencesEntry(key: PreferencesKeys.ghostSettings, { entry in
        var settings = entry?.get(GhostSettings.self) ?? GhostSettings.defaultSettings
        settings.readOwed.insert(GhostSettings.key(peerId))
        return PreferencesEntry(settings)
    })
}
