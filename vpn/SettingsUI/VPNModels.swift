import Foundation

/// One VLESS endpoint decoded from a `vless://` link or a subscription (plain, base64, sing-box or Xray JSON).
struct VLESSServerConfig: Codable, Equatable, Hashable {
    var name: String
    var address: String
    var port: UInt16
    var uuid: String
    var flow: String
    var encryption: String
    var network: String
    var headerType: String
    var security: String
    var sni: String
    var alpn: [String]
    var fingerprint: String
    var publicKey: String
    var shortId: String
    var spiderX: String
    var path: String
    var host: String
    var serviceName: String
    var allowInsecure: Bool
    var link: String

    /// Stable across launches: `Hasher` is seeded per process, so the id is an FNV-1a of the connection fields.
    var id: String {
        let key = [self.address, String(self.port), self.uuid.lowercased(), self.network.lowercased(), self.security.lowercased(), self.sni, self.path, self.host, self.serviceName, self.flow].joined(separator: "|")
        return VPNLinkParser.stableHash(key)
    }

    init(name: String, address: String, port: UInt16, uuid: String, flow: String = "", encryption: String = "none", network: String = "tcp", headerType: String = "", security: String = "none", sni: String = "", alpn: [String] = [], fingerprint: String = "", publicKey: String = "", shortId: String = "", spiderX: String = "", path: String = "", host: String = "", serviceName: String = "", allowInsecure: Bool = false, link: String = "") {
        self.name = name
        self.address = address
        self.port = port
        self.uuid = uuid
        self.flow = flow
        self.encryption = encryption
        self.network = network
        self.headerType = headerType
        self.security = security
        self.sni = sni
        self.alpn = alpn
        self.fingerprint = fingerprint
        self.publicKey = publicKey
        self.shortId = shortId
        self.spiderX = spiderX
        self.path = path
        self.host = host
        self.serviceName = serviceName
        self.allowInsecure = allowInsecure
        self.link = link
    }

    enum CodingKeys: String, CodingKey {
        case name, address, port, uuid, flow, encryption, network, headerType, security, sni, alpn, fingerprint, publicKey, shortId, spiderX, path, host, serviceName, allowInsecure, link
    }

    /// Every field is optional on read, so a subscription file written by an older build still loads.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.address = try container.decodeIfPresent(String.self, forKey: .address) ?? ""
        self.port = try container.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        self.uuid = try container.decodeIfPresent(String.self, forKey: .uuid) ?? ""
        self.flow = try container.decodeIfPresent(String.self, forKey: .flow) ?? ""
        self.encryption = try container.decodeIfPresent(String.self, forKey: .encryption) ?? "none"
        self.network = try container.decodeIfPresent(String.self, forKey: .network) ?? "tcp"
        self.headerType = try container.decodeIfPresent(String.self, forKey: .headerType) ?? ""
        self.security = try container.decodeIfPresent(String.self, forKey: .security) ?? "none"
        self.sni = try container.decodeIfPresent(String.self, forKey: .sni) ?? ""
        self.alpn = try container.decodeIfPresent([String].self, forKey: .alpn) ?? []
        self.fingerprint = try container.decodeIfPresent(String.self, forKey: .fingerprint) ?? ""
        self.publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey) ?? ""
        self.shortId = try container.decodeIfPresent(String.self, forKey: .shortId) ?? ""
        self.spiderX = try container.decodeIfPresent(String.self, forKey: .spiderX) ?? ""
        self.path = try container.decodeIfPresent(String.self, forKey: .path) ?? ""
        self.host = try container.decodeIfPresent(String.self, forKey: .host) ?? ""
        self.serviceName = try container.decodeIfPresent(String.self, forKey: .serviceName) ?? ""
        self.allowInsecure = try container.decodeIfPresent(Bool.self, forKey: .allowInsecure) ?? false
        self.link = try container.decodeIfPresent(String.self, forKey: .link) ?? ""
    }

    var displayName: String {
        if !self.name.isEmpty {
            return self.name
        }
        return "\(self.address):\(self.port)"
    }
}

struct VPNUserInfo: Codable, Equatable {
    var upload: Int64
    var download: Int64
    var total: Int64
    var expire: Int64

    init(upload: Int64 = 0, download: Int64 = 0, total: Int64 = 0, expire: Int64 = 0) {
        self.upload = upload
        self.download = download
        self.total = total
        self.expire = expire
    }

    var used: Int64 {
        return self.upload + self.download
    }
}

struct VPNSubscription: Codable, Equatable {
    var id: String
    var url: String?
    var title: String
    var servers: [VLESSServerConfig]
    var updatedAt: Date
    var userInfo: VPNUserInfo?
    var lastError: String?

    enum CodingKeys: String, CodingKey {
        case id, url, title, servers, updatedAt, userInfo, lastError
    }

    init(id: String, url: String?, title: String, servers: [VLESSServerConfig], updatedAt: Date, userInfo: VPNUserInfo?, lastError: String?) {
        self.id = id
        self.url = url
        self.title = title
        self.servers = servers
        self.updatedAt = updatedAt
        self.userInfo = userInfo
        self.lastError = lastError
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        self.url = try container.decodeIfPresent(String.self, forKey: .url)
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.servers = try container.decodeIfPresent([VLESSServerConfig].self, forKey: .servers) ?? []
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.userInfo = try container.decodeIfPresent(VPNUserInfo.self, forKey: .userInfo)
        self.lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
    }
}

enum VPNPingState: Equatable {
    case checking
    case value(Int)
    case failed
}

enum VPNFormat {
    private static let updatedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "dd.MM.yyyy, HH:mm"
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM yyyy 'г.'"
        return formatter
    }()

    static func bytes(_ value: Int64) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
        var size = Double(max(0, value))
        var index = 0
        while size >= 1024.0 && index < units.count - 1 {
            size /= 1024.0
            index += 1
        }
        if index == 0 {
            return "\(Int(size)) \(units[index])"
        }
        let number = String(format: "%.2f", size).replacingOccurrences(of: ".", with: ",")
        return "\(number) \(units[index])"
    }

    static func updated(_ date: Date) -> String {
        return self.updatedFormatter.string(from: date)
    }

    static func expiry(_ timestamp: Int64) -> String? {
        guard timestamp > 0 else {
            return nil
        }
        return self.dayFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    static func ping(_ state: VPNPingState?) -> String? {
        guard let state else {
            return nil
        }
        switch state {
        case .checking:
            return "проверка…"
        case let .value(milliseconds):
            return "\(milliseconds) мс"
        case .failed:
            return "недоступен"
        }
    }
}
