import Foundation

/// What an accepted input resolves to: a subscription URL to download or a list of ready servers.
enum VPNParsedInput {
    case subscription(String)
    case servers([VLESSServerConfig])
}

/// Decodes every input the add-subscription field accepts: `https://` subscription links, the deep links of the
/// popular clients (`happ://`, `v2raytun://`, `signbox://`) and bare `vless://` links.
enum VPNLinkParser {
    static let appSchemes: Set<String> = ["happ", "v2raytun", "signbox"]

    private static let verbs: Set<String> = ["add", "addsub", "add-subscription", "addsubscription", "import", "install", "subscribe", "sub", "onadd", "import-vless", "add-vless", "vless", "url", "link", "add-url", "import-url", "add-sub", "import-sub"]

    // MARK: - Input

    static func parseInput(_ raw: String) -> VPNParsedInput? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return self.unwrap(text, depth: 0)
    }

    private static func unwrap(_ raw: String, depth: Int) -> VPNParsedInput? {
        guard depth < 6 else {
            return nil
        }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return nil
        }
        let lower = text.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
            let first = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? text
            guard let url = URL(string: first), let host = url.host, !host.isEmpty else {
                return nil
            }
            return .subscription(first)
        }
        if lower.hasPrefix("vless://") {
            var configs: [VLESSServerConfig] = []
            for piece in text.split(whereSeparator: { $0.isNewline || $0 == " " }) {
                if let config = parseVLESSLink(String(piece)) {
                    configs.append(config)
                }
            }
            return configs.isEmpty ? nil : .servers(dedupe(configs))
        }
        guard let schemeEnd = text.range(of: "://") else {
            return nil
        }
        let scheme = text[..<schemeEnd.lowerBound].lowercased()
        guard !scheme.isEmpty else {
            return nil
        }
        var rest = String(text[schemeEnd.upperBound...])
        while rest.hasPrefix("/") {
            rest.removeFirst()
        }
        var candidates: [String] = []
        // "happ://add/<payload>" — drop the command segment, then try the whole remainder first because
        // standard base64 may contain "/" and must not be split by path separators.
        var stripped = rest
        if let slash = stripped.firstIndex(of: "/") {
            let verb = String(stripped[..<slash]).lowercased()
            let verbName = verb.split(separator: "?").first.map(String.init) ?? verb
            if self.verbs.contains(verbName) {
                stripped = String(stripped[stripped.index(after: slash)...])
                while stripped.hasPrefix("/") {
                    stripped.removeFirst()
                }
            }
        }
        candidates.append(stripped)
        candidates.append(rest)
        if let questionMark = rest.firstIndex(of: "?") {
            let query = String(rest[rest.index(after: questionMark)...])
            let beforeQuery = String(rest[..<questionMark])
            let strippedBeforeQuery = stripped.split(separator: "?").first.map(String.init) ?? stripped
            candidates.append(strippedBeforeQuery)
            candidates.append(beforeQuery)
            for pair in query.split(separator: "&") {
                if let equals = pair.firstIndex(of: "=") {
                    candidates.append(String(pair[pair.index(after: equals)...]))
                }
            }
        }
        for segment in rest.split(separator: "/") {
            candidates.append(String(segment))
        }
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                continue
            }
            let decoded = trimmed.removingPercentEncoding ?? trimmed
            let decodedLower = decoded.lowercased()
            if decodedLower.hasPrefix("https://") || decodedLower.hasPrefix("http://") || decodedLower.hasPrefix("vless://") {
                if let result = unwrap(decoded, depth: depth + 1) {
                    return result
                }
            }
            if let data = base64DecodeFlexible(decoded), let string = String(data: data, encoding: .utf8) {
                let inner = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty, inner != decoded, let result = unwrap(inner, depth: depth + 1) {
                    return result
                }
            }
        }
        return nil
    }

    // MARK: - Helpers

    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(hash, radix: 16)
    }

    static func base64DecodeFlexible(_ value: String) -> Data? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard !text.isEmpty else {
            return nil
        }
        text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = text.count % 4
        if remainder == 1 {
            return nil
        }
        if remainder > 0 {
            text += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: text)
    }

    private static func dedupe(_ servers: [VLESSServerConfig]) -> [VLESSServerConfig] {
        var seen = Set<String>()
        var result: [VLESSServerConfig] = []
        for server in servers where seen.insert(server.id).inserted {
            result.append(server)
        }
        return result
    }

    private static func splitHostPort(_ value: String) -> (host: String, port: UInt16)? {
        var host = value
        var portText: String
        if host.hasPrefix("[") {
            guard let closing = host.firstIndex(of: "]") else {
                return nil
            }
            let after = host[host.index(after: closing)...]
            guard after.hasPrefix(":") else {
                return nil
            }
            portText = String(after.dropFirst())
            host = String(host[host.index(after: host.startIndex)..<closing])
        } else {
            guard let colon = host.lastIndex(of: ":") else {
                return nil
            }
            portText = String(host[host.index(after: colon)...])
            host = String(host[..<colon])
        }
        // A port may be followed by "/" in sloppy links.
        if let slash = portText.firstIndex(of: "/") {
            portText = String(portText[..<slash])
        }
        guard let portValue = UInt16(portText), portValue > 0 else {
            return nil
        }
        return (host, portValue)
    }

    // MARK: - vless:// URI

    static func parseVLESSLink(_ link: String) -> VLESSServerConfig? {
        let text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("vless://") else {
            return nil
        }
        var body = text
        var name = ""
        if let hash = body.firstIndex(of: "#") {
            let fragment = String(body[body.index(after: hash)...])
            name = fragment.removingPercentEncoding ?? fragment
            body = String(body[..<hash])
        }
        guard let schemeRange = body.range(of: "://") else {
            return nil
        }
        body = String(body[schemeRange.upperBound...])
        var query = ""
        if let question = body.firstIndex(of: "?") {
            query = String(body[body.index(after: question)...])
            body = String(body[..<question])
        }
        while body.hasSuffix("/") {
            body.removeLast()
        }
        guard let at = body.lastIndex(of: "@") else {
            return nil
        }
        let uuidText = String(body[..<at])
        guard let uuid = UUID(uuidString: uuidText)?.uuidString else {
            return nil
        }
        let hostPort = String(body[body.index(after: at)...])
        guard let (address, port) = splitHostPort(hostPort), !address.isEmpty else {
            return nil
        }

        var params: [String: String] = [:]
        for pair in query.split(separator: "&") {
            guard let equals = pair.firstIndex(of: "=") else {
                continue
            }
            let key = String(pair[..<equals]).lowercased()
            let rawValue = String(pair[pair.index(after: equals)...])
            let value = rawValue.removingPercentEncoding ?? rawValue
            params[key] = value
        }

        var config = VLESSServerConfig(
            name: name.isEmpty ? "\(address):\(port)" : name,
            address: address,
            port: port,
            uuid: uuid,
            flow: params["flow"] ?? "",
            encryption: params["encryption"] ?? "none",
            network: (params["type"] ?? "tcp").lowercased(),
            headerType: params["headertype"] ?? "",
            security: (params["security"] ?? "none").lowercased(),
            sni: params["sni"] ?? params["peer"] ?? "",
            alpn: (params["alpn"] ?? "").split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
            fingerprint: params["fp"] ?? "",
            publicKey: params["pbk"] ?? "",
            shortId: params["sid"] ?? "",
            spiderX: params["spx"] ?? "",
            path: params["path"] ?? "",
            host: params["host"] ?? "",
            serviceName: params["servicename"] ?? "",
            allowInsecure: {
                let value = (params["allowinsecure"] ?? params["insecure"] ?? "").lowercased()
                return value == "1" || value == "true"
            }(),
            link: text
        )
        if config.network.isEmpty {
            config.network = "tcp"
        }
        if config.security.isEmpty {
            config.security = "none"
        }
        return config
    }

    // MARK: - Subscription content

    struct ParsedContent {
        var servers: [VLESSServerConfig]
        var title: String?
        var otherCount: Int
    }

    static func parseSubscriptionContent(_ data: Data) -> ParsedContent {
        var text = String(data: data, encoding: .utf8) ?? ""
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{") || text.hasPrefix("[") {
            if let parsed = parseJSONConfig(text), !parsed.servers.isEmpty || parsed.otherCount > 0 {
                return parsed
            }
        }
        if !text.contains("://") {
            if let decoded = base64DecodeFlexible(text), let string = String(data: decoded, encoding: .utf8) {
                let inner = string.trimmingCharacters(in: .whitespacesAndNewlines)
                if inner.hasPrefix("{") || inner.hasPrefix("[") {
                    if let parsed = parseJSONConfig(inner), !parsed.servers.isEmpty || parsed.otherCount > 0 {
                        return parsed
                    }
                }
                if inner.contains("://") {
                    text = inner
                }
            }
        }
        var servers: [VLESSServerConfig] = []
        var others = 0
        for rawLine in text.split(whereSeparator: { $0.isNewline }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else {
                continue
            }
            let lower = line.lowercased()
            if lower.hasPrefix("vless://") {
                if let config = parseVLESSLink(line) {
                    servers.append(config)
                }
            } else if lower.contains("://") {
                others += 1
            }
        }
        return ParsedContent(servers: dedupe(servers), title: nil, otherCount: others)
    }

    static func parseUserInfo(_ header: String) -> VPNUserInfo {
        var info = VPNUserInfo()
        for pair in header.split(separator: ";") {
            let parts = pair.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else {
                continue
            }
            let value = Int64(parts[1]) ?? 0
            switch parts[0].lowercased() {
            case "upload":
                info.upload = value
            case "download":
                info.download = value
            case "total":
                info.total = value
            case "expire":
                info.expire = value
            default:
                break
            }
        }
        return info
    }

    // MARK: - JSON subscriptions (sing-box and Xray outbound lists)

    private static func parseJSONConfig(_ text: String) -> ParsedContent? {
        guard let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        guard let root = object as? [String: Any] else {
            return nil
        }
        var servers: [VLESSServerConfig] = []
        var others = 0
        let title = root["remarks"] as? String
        let outbounds = (root["outbounds"] as? [[String: Any]]) ?? (root["nodes"] as? [[String: Any]]) ?? []
        for outbound in outbounds {
            if let config = self.server(fromJSON: outbound) {
                servers.append(config)
                continue
            }
            let type = ((outbound["type"] as? String) ?? (outbound["protocol"] as? String) ?? "").lowercased()
            if !type.isEmpty && !["vless", "direct", "block", "dns", "selector", "urltest", "freedom"].contains(type) {
                others += 1
            }
        }
        return ParsedContent(servers: dedupe(servers), title: title, otherCount: others)
    }

    private static func string(_ value: Any?) -> String {
        return (value as? String) ?? ""
    }

    private static func int(_ value: Any?) -> Int {
        if let number = value as? NSNumber {
            return number.intValue
        }
        if let text = value as? String, let number = Int(text) {
            return number
        }
        return 0
    }

    private static func server(fromJSON outbound: [String: Any]) -> VLESSServerConfig? {
        let type = (outbound["type"] as? String ?? outbound["protocol"] as? String ?? "").lowercased()
        guard type == "vless" else {
            return nil
        }
        // sing-box outbound
        if outbound["server"] != nil || outbound["server_port"] != nil {
            let address = self.string(outbound["server"])
            let portValue = self.int(outbound["server_port"])
            let uuidText = self.string(outbound["uuid"])
            guard !address.isEmpty, portValue > 0, portValue <= 65535, let uuid = UUID(uuidString: uuidText)?.uuidString else {
                return nil
            }
            var config = VLESSServerConfig(name: self.string(outbound["tag"]), address: address, port: UInt16(portValue), uuid: uuid)
            config.flow = self.string(outbound["flow"])
            if let tls = outbound["tls"] as? [String: Any] {
                if (tls["enabled"] as? Bool) == true {
                    config.security = "tls"
                    config.sni = self.string(tls["server_name"])
                    config.allowInsecure = (tls["insecure"] as? Bool) ?? false
                    if let alpn = tls["alpn"] as? [String] {
                        config.alpn = alpn
                    }
                    if let utls = tls["utls"] as? [String: Any] {
                        config.fingerprint = self.string(utls["fingerprint"])
                    }
                    if let reality = tls["reality"] as? [String: Any], (reality["enabled"] as? Bool) == true {
                        config.security = "reality"
                        config.publicKey = self.string(reality["public_key"])
                        config.shortId = self.string(reality["short_id"])
                    }
                }
            }
            if let transport = outbound["transport"] as? [String: Any] {
                let transportType = self.string(transport["type"]).lowercased()
                if !transportType.isEmpty {
                    config.network = transportType
                }
                config.path = self.string(transport["path"])
                if let headers = transport["headers"] as? [String: Any] {
                    config.host = self.string(headers["Host"]).isEmpty ? self.string(headers["host"]) : self.string(headers["Host"])
                }
                if let host = transport["host"] as? String {
                    config.host = host
                } else if let hosts = transport["host"] as? [String], let first = hosts.first {
                    config.host = first
                }
                config.serviceName = self.string(transport["service_name"])
            }
            if config.name.isEmpty {
                config.name = "\(address):\(portValue)"
            }
            return config
        }
        // Xray outbound
        guard let settings = outbound["settings"] as? [String: Any], let vnext = (settings["vnext"] as? [[String: Any]])?.first else {
            return nil
        }
        let address = self.string(vnext["address"])
        let portValue = self.int(vnext["port"])
        guard let users = vnext["users"] as? [[String: Any]], let user = users.first, let uuidText = user["id"] as? String, let uuid = UUID(uuidString: uuidText)?.uuidString, !address.isEmpty, portValue > 0, portValue <= 65535 else {
            return nil
        }
        var config = VLESSServerConfig(name: self.string(outbound["tag"]), address: address, port: UInt16(portValue), uuid: uuid)
        config.flow = self.string(user["flow"])
        let encryption = self.string(user["encryption"])
        if !encryption.isEmpty {
            config.encryption = encryption
        }
        if let stream = outbound["streamSettings"] as? [String: Any] {
            let network = self.string(stream["network"]).lowercased()
            if !network.isEmpty {
                config.network = network
            }
            let security = self.string(stream["security"]).lowercased()
            if !security.isEmpty {
                config.security = security
            }
            if let tls = stream["tlsSettings"] as? [String: Any] {
                config.sni = self.string(tls["serverName"])
                config.allowInsecure = (tls["allowInsecure"] as? Bool) ?? false
                if let alpn = tls["alpn"] as? [String] {
                    config.alpn = alpn
                }
                let fingerprint = self.string(tls["fingerprint"])
                if !fingerprint.isEmpty {
                    config.fingerprint = fingerprint
                }
            }
            if let reality = stream["realitySettings"] as? [String: Any] {
                config.security = "reality"
                let sni = self.string(reality["serverName"])
                if !sni.isEmpty {
                    config.sni = sni
                }
                config.publicKey = self.string(reality["publicKey"])
                config.shortId = self.string(reality["shortId"])
                config.spiderX = self.string(reality["spiderX"])
                let fingerprint = self.string(reality["fingerprint"])
                if !fingerprint.isEmpty {
                    config.fingerprint = fingerprint
                }
            }
            if let ws = stream["wsSettings"] as? [String: Any] {
                config.path = self.string(ws["path"])
                if let headers = ws["headers"] as? [String: Any] {
                    config.host = self.string(headers["Host"]).isEmpty ? self.string(headers["host"]) : self.string(headers["Host"])
                }
            }
            if let upgrade = stream["httpupgradeSettings"] as? [String: Any] {
                config.path = self.string(upgrade["path"])
                config.host = self.string(upgrade["host"])
            }
            if let grpc = stream["grpcSettings"] as? [String: Any] {
                config.serviceName = self.string(grpc["serviceName"])
            }
            if let tcp = stream["tcpSettings"] as? [String: Any], let header = tcp["header"] as? [String: Any] {
                config.headerType = self.string(header["type"])
            }
        }
        if config.name.isEmpty {
            config.name = "\(address):\(portValue)"
        }
        return config
    }
}

/// Downloads a subscription over HTTP(S) with a client user agent and decodes servers, title and traffic quota.
enum VPNSubscriptionFetcher {
    static func fetch(urlString: String, completion: @escaping (Result<VPNSubscription, String>) -> Void) {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else {
            DispatchQueue.main.async {
                completion(.failure("Некорректная ссылка подписки"))
            }
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 25.0
        request.setValue("v2rayNG/1.8.5", forHTTPHeaderField: "User-Agent")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 25.0
        configuration.timeoutIntervalForResource = 40.0
        let session = URLSession(configuration: configuration)
        session.dataTask(with: request) { data, response, error in
            defer {
                session.finishTasksAndInvalidate()
            }
            let finish: (Result<VPNSubscription, String>) -> Void = { result in
                DispatchQueue.main.async {
                    completion(result)
                }
            }
            if let error {
                finish(.failure("Ошибка загрузки подписки: \(error.localizedDescription)"))
                return
            }
            guard let http = response as? HTTPURLResponse else {
                finish(.failure("Сервер подписки вернул неожиданный ответ"))
                return
            }
            guard http.statusCode == 200 else {
                finish(.failure("Сервер подписки вернул HTTP \(http.statusCode)"))
                return
            }
            guard let data, !data.isEmpty else {
                finish(.failure("Пустой ответ подписки"))
                return
            }
            guard data.count <= 4 * 1024 * 1024 else {
                finish(.failure("Ответ подписки слишком большой"))
                return
            }
            let parsed = VPNLinkParser.parseSubscriptionContent(data)

            var title = ""
            if let header = http.value(forHTTPHeaderField: "profile-title") {
                title = header.trimmingCharacters(in: .whitespacesAndNewlines)
                if title.lowercased().hasPrefix("base64:") {
                    let payload = String(title.dropFirst("base64:".count))
                    if let decoded = VPNLinkParser.base64DecodeFlexible(payload) {
                        title = String(decoding: decoded, as: UTF8.self)
                    }
                } else if let decoded = VPNLinkParser.base64DecodeFlexible(title), let text = String(data: decoded, encoding: .utf8), text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) {
                    title = text
                }
                title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if title.isEmpty, let parsedTitle = parsed.title, !parsedTitle.isEmpty {
                title = parsedTitle
            }
            if title.isEmpty {
                title = host
            }

            var userInfo: VPNUserInfo?
            if let header = http.value(forHTTPHeaderField: "subscription-userinfo") {
                let info = VPNLinkParser.parseUserInfo(header)
                if info.total > 0 || info.expire > 0 || info.upload > 0 || info.download > 0 {
                    userInfo = info
                }
            }

            if parsed.servers.isEmpty {
                if parsed.otherCount > 0 {
                    finish(.failure("В подписке нет VLESS-серверов (найдено \(parsed.otherCount) других протоколов)"))
                } else {
                    finish(.failure("В ответе не найдено ни одного VLESS-сервера"))
                }
                return
            }

            let subscription = VPNSubscription(id: "sub-" + VPNLinkParser.stableHash(url.absoluteString), url: url.absoluteString, title: title, servers: parsed.servers, updatedAt: Date(), userInfo: userInfo, lastError: nil)
            finish(.success(subscription))
        }.resume()
    }
}
