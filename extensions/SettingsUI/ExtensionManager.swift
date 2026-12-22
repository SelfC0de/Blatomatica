import Foundation
import UIKit
import TelegramCore
import AccountContext
import Postbox
import SwiftSignalKit

struct ExtensionLogLine {
    let date: Date
    let level: ExtensionLogLevel
    let text: String
}

extension Notification.Name {
    static let extensionsChanged = Notification.Name("Blatomatica.ExtensionsChanged")
}

/// Keeps the running scripts alive outside the Extensions tab and owns everything the tab shows: the log, the failure
/// counters, the folder watcher and the update checks for scripts installed from a link.
///
/// The desktop rules are kept: a new script stays off, saving restarts it, five consecutive failures switch it off,
/// and edits on disk are picked up by a watcher.
public final class ExtensionManager {
    public static let shared = ExtensionManager()

    private(set) var context: AccountContext?
    private let runtime = ExtensionRuntime()
    private let store = ExtensionStore.shared
    private let fileManager = FileManager.default
    private var logs: [String: [ExtensionLogLine]] = [:]
    private var failures: [String: Int] = [:]
    private var stamps: [String: String] = [:]
    private var ghostDisposable: Disposable?
    private var watcher: Foundation.Timer?
    private var updatesTimer: Foundation.Timer?
    private var firstUpdateTimer: Foundation.Timer?
    private var notifyScheduled = false
    private var updateTask: URLSessionDataTask?
    private var lastUpdateCheck: [String: Date] = [:]
    private var checkingUpdates = false
    private var glueStamp: String?
    private(set) var updatesAvailable: [String: String] = [:]

    private init() {}

    var isStarted: Bool {
        return self.context != nil
    }

    public func start(context: AccountContext) {
        guard self.context == nil else {
            return
        }
        self.context = context
        self.runtime.context = context
        self.runtime.snapshot = { [weak self] in
            return self?.ghost ?? GhostSettings()
        }
        self.runtime.granted = { [weak self] id in
            return self?.store.granted(id) ?? []
        }
        self.runtime.log = { [weak self] id, level, text in
            self?.appendLog(id, level, text)
        }
        self.runtime.fault = { [weak self] id, text in
            self?.fault(id, text)
        }
        self.runtime.succeeded = { [weak self] id in
            self?.success(id)
        }
        self.runtime.changed = { [weak self] in
            self?.notify()
        }
        ExtensionUIHost.shared.palette = { [weak context] in
            guard let theme = context?.sharedContext.currentPresentationData.with({ $0 }).theme else {
                return UIPalette.fallback
            }
            let list = theme.list
            let text = list.itemPrimaryTextColor
            let background = list.blocksBackgroundColor
            return UIPalette(
                background: background,
                card: ExtensionUIHost.blend(background, with: text, amount: 0.08),
                elevated: ExtensionUIHost.blend(background, with: text, amount: 0.14),
                text: text,
                secondary: list.itemSecondaryTextColor,
                accent: list.itemAccentColor,
                separator: list.itemBlocksSeparatorColor,
                danger: list.itemDestructiveColor
            )
        }
        self.ghostDisposable = (ghostSettings(postbox: context.account.postbox)
        |> deliverOnMainQueue).start(next: { [weak self] settings in
            self?.ghost = settings
        })
        self.restore()
        self.startWatcher()
        self.scheduleUpdates(first: 60)
    }

    func stop() {
        self.runtime.stopAll()
        self.ghostDisposable?.dispose()
        self.ghostDisposable = nil
        self.watcher?.invalidate()
        self.watcher = nil
        self.updatesTimer?.invalidate()
        self.updatesTimer = nil
        self.firstUpdateTimer?.invalidate()
        self.firstUpdateTimer = nil
        self.updateTask?.cancel()
        self.updateTask = nil
        self.context = nil
    }

    private var ghost = GhostSettings()

    // MARK: - Log and failures

    func lines(_ id: String) -> [ExtensionLogLine] {
        return self.logs[id] ?? []
    }

    private func appendLog(_ id: String, _ level: ExtensionLogLevel, _ text: String) {
        var lines = self.logs[id] ?? []
        lines.append(ExtensionLogLine(date: Date(), level: level, text: text))
        if lines.count > 400 {
            lines.removeFirst(lines.count - 400)
        }
        self.logs[id] = lines
        self.notify()
    }

    func clearLog(_ id: String) {
        self.logs.removeValue(forKey: id)
        self.notify()
    }

    /// Coalesced: a burst of log lines from a script posts a single change for the open screens.
    private func notify() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.notify()
            }
            return
        }
        if self.notifyScheduled {
            return
        }
        self.notifyScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            self.notifyScheduled = false
            NotificationCenter.default.post(name: .extensionsChanged, object: nil)
        }
    }

    func allText(_ id: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return self.lines(id).map { "\(formatter.string(from: $0.date)) \($0.level.rawValue): \($0.text)" }.joined(separator: "\n")
    }

    private func fault(_ id: String, _ text: String) {
        self.appendLog(id, .fault, text)
        let count = (self.failures[id] ?? 0) + 1
        self.failures[id] = count
        if count >= 5 {
            self.failures[id] = 0
            if self.store.isEnabled(id) {
                self.appendLog(id, .warning, "Failed 5 times in a row, turning it off.")
                self.disable(id)
            }
        }
        self.notify()
    }

    private func success(_ id: String) {
        if (self.failures[id] ?? 0) != 0 {
            self.failures[id] = 0
        }
    }

    func failureCount(_ id: String) -> Int {
        return self.failures[id] ?? 0
    }

    // MARK: - Enable and disable

    @discardableResult
    func enable(_ id: String) -> Bool {
        guard let context = self.context, let script = self.store.script(id: id) else {
            return false
        }
        guard self.store.covers(script.grants, id: id) else {
            self.appendLog(id, .warning, "Grant the requested permissions first.")
            return false
        }
        let wasEnabled = self.store.isEnabled(id)
        self.store.setEnabled(true, id: id)
        if wasEnabled && self.runtime.isRunning(id) {
            return true
        }
        let ok = self.runtime.run(script, context: context, snapshot: self.ghost)
        if ok {
            self.stamps[id] = self.stamp(script)
        }
        self.notify()
        return ok
    }

    func disable(_ id: String) {
        self.store.setEnabled(false, id: id)
        self.runtime.stop(id)
        self.notify()
    }

    func setEnabled(_ on: Bool, id: String) {
        if on {
            _ = self.enable(id)
        } else {
            self.disable(id)
        }
    }

    @discardableResult
    func reload(_ id: String) -> Bool {
        guard let context = self.context, let script = self.store.script(id: id) else {
            return false
        }
        self.runtime.stop(id)
        guard self.store.isEnabled(id) else {
            self.notify()
            return false
        }
        let ok = self.runtime.run(script, context: context, snapshot: self.ghost)
        if ok {
            self.stamps[id] = self.stamp(script)
        }
        self.notify()
        return ok
    }

    func running(_ id: String) -> Bool {
        return self.runtime.isRunning(id)
    }

    func rescan() {
        self.scanForChanges()
        self.notify()
    }

    private func restore() {
        for id in self.store.enabled.sorted() {
            guard let script = self.store.script(id: id), self.store.covers(script.grants, id: id) else {
                continue
            }
            _ = self.enable(id)
        }
    }

    // MARK: - Install and delete

    /// Installs from a document picker URL and turns the script on right away, like a desktop install from a file
    /// followed by its switch. Failures come back as a message.
    func install(file url: URL, completion: @escaping (String?) -> Void) {
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let data = try? Data(contentsOf: url), data.count <= 1_048_576 else {
            completion("Can't read the file, or it is larger than 1 MB.")
            return
        }
        let name = url.lastPathComponent
        var result = self.store.install(name: name, data: data, source: nil, etag: nil)
        if case let .exists(existing) = result {
            // Replace, then restart if it was on.
            if let error = self.store.replace(id: existing, data: data) {
                result = .failed(error)
            } else {
                result = .installed(existing)
            }
        }
        switch result {
        case let .installed(id), let .exists(id):
            self.appendLog(id, .info, "installed from a file")
            self.stamps[id] = self.currentStamp(id)
            if self.store.isEnabled(id) {
                _ = self.reload(id)
            }
            self.notify()
            completion(nil)
        case let .failed(text):
            completion(text)
        }
    }

    /// Installs from a direct http(s) link. The link is remembered and checked for updates later.
    func install(link: String, completion: @escaping (String?) -> Void) {
        guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            completion("That link doesn't point to a script.")
            return
        }
        self.appendLog(url.lastPathComponent, .info, "Downloading \(link)…")
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        self.updateTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    completion("Can't download it: \(error.localizedDescription)")
                    return
                }
                guard let data, data.count <= 1_048_576 else {
                    completion("The download failed or is larger than 1 MB.")
                    return
                }
                let name = Self.fileName(for: url, response: response)
                var result = self.store.install(name: name, data: data, source: url.absoluteString, etag: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag"))
                if case let .exists(existing) = result {
                    if let error = self.store.replace(id: existing, data: data) {
                        result = .failed(error)
                    } else {
                        let version = self.store.manifestVersion(String(decoding: data, as: UTF8.self))
                        self.store.setSource(ExtensionSource(url: url.absoluteString, etag: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag") ?? "", latest: version), id: existing)
                        result = .installed(existing)
                    }
                }
                switch result {
                case let .installed(id), let .exists(id):
                    self.appendLog(id, .info, "installed from \(url.absoluteString)")
                    self.stamps[id] = self.currentStamp(id)
                    if self.store.isEnabled(id) {
                        _ = self.reload(id)
                    }
                    self.notify()
                    completion(nil)
                case let .failed(text):
                    completion(text)
                }
            }
        }
        self.updateTask?.resume()
    }

    private static func fileName(for url: URL, response: URLResponse?) -> String {
        if let suggested = response?.suggestedFilename, ExtensionStore.validFileName(suggested) != nil {
            return suggested
        }
        let last = url.lastPathComponent
        if ExtensionStore.validFileName(last) != nil {
            return last
        }
        return "script.js"
    }

    func remove(_ id: String, deleteData: Bool) -> String? {
        let error = self.store.remove(id: id)
        if error == nil {
            self.runtime.stop(id)
            self.logs.removeValue(forKey: id)
            self.failures.removeValue(forKey: id)
            self.stamps.removeValue(forKey: id)
            self.updatesAvailable.removeValue(forKey: id)
            if deleteData {
                self.store.deleteArea(id: id)
            }
            self.notify()
        }
        return error
    }

    /// Makes an empty script and returns its id. The editor is opened on it by the tab; a new script stays off.
    func create() -> String? {
        let id = self.store.create()
        if let id {
            self.appendLog(id, .info, "created")
            self.stamps[id] = self.currentStamp(id)
            self.notify()
        }
        return id
    }

    func save(id: String, name: String, code: String, grants: [String]) -> String? {        let error = self.store.save(id: id, name: name, code: code, grants: grants)
        if error == nil {
            self.failures[id] = 0
            self.stamps[id] = self.currentStamp(id)
            if self.store.isEnabled(id) {
                _ = self.reload(id)
            }
            self.notify()
        }
        return error
    }

    // MARK: - Watcher

    private func currentStamp(_ id: String) -> String {
        guard let script = self.store.script(id: id) else {
            return ""
        }
        return self.stamp(script)
    }

    private func stamp(_ script: ExtensionScript) -> String {
        var value = "\(script.size):\(script.modified.timeIntervalSince1970)"
        if script.isFolder, let list = try? self.fileManager.contentsOfDirectory(at: script.root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) {
            for url in list.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                value += "|\(url.lastPathComponent):\(attributes?.fileSize ?? 0):\(attributes?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
            }
        }
        return value
    }

    private func startWatcher() {
        self.watcher?.invalidate()
        let timer = Foundation.Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true, block: { [weak self] _ in
            self?.scanForChanges()
        })
        RunLoop.main.add(timer, forMode: .common)
        self.watcher = timer
        self.glueStamp = self.apiStamp()
        self.scanForChanges(initial: true)
    }

    /// Changing the shared API helpers restarts every running script, so a new helper can be tried without a rebuild.
    private func apiStamp() -> String? {
        let url = self.store.apiDirectory.appendingPathComponent("glue.js")
        guard let attributes = try? self.fileManager.attributesOfItem(atPath: url.path) else {
            return nil
        }
        let date = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        return "\(size):\(date)"
    }

    private func reloadRunningScripts() {
        guard let context = self.context else {
            return
        }
        for script in self.store.scripts() where self.store.isEnabled(script.id) && self.store.covers(script.grants, id: script.id) {
            self.runtime.stop(script.id)
            _ = self.runtime.run(script, context: context, snapshot: self.ghost)
        }
    }

    /// Picks up files added, removed or saved from Files. New files stay off; a saved running file restarts.
    private func scanForChanges(initial: Bool = false) {
        let currentGlue = self.apiStamp()
        if currentGlue != self.glueStamp {
            self.glueStamp = currentGlue
            self.reloadRunningScripts()
            self.notify()
        }
        let scripts = self.store.scripts()
        let ids = Set(scripts.map { $0.id })
        var changed = false
        for id in Array(self.stamps.keys) where !ids.contains(id) {
            self.stamps.removeValue(forKey: id)
            if self.runtime.isRunning(id) {
                self.runtime.stop(id)
            }
            changed = true
        }
        for script in scripts {
            let value = self.stamp(script)
            guard let old = self.stamps[script.id] else {
                self.stamps[script.id] = value
                if !initial {
                    changed = true
                }
                continue
            }
            if old != value {
                self.stamps[script.id] = value
                changed = true
                if self.store.isEnabled(script.id) && self.store.covers(script.grants, id: script.id) {
                    let context = self.context
                    self.runtime.stop(script.id)
                    if let context {
                        _ = self.runtime.run(script, context: context, snapshot: self.ghost)
                    }
                }
            }
        }
        if changed {
            self.notify()
        }
    }

    // MARK: - Updates

    private func scheduleUpdates(first: TimeInterval) {
        self.updatesTimer?.invalidate()
        let timer = Foundation.Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true, block: { [weak self] _ in
            self?.checkUpdates(manual: false)
        })
        RunLoop.main.add(timer, forMode: .common)
        self.updatesTimer = timer
        let firstTimer = Foundation.Timer.scheduledTimer(withTimeInterval: first, repeats: false, block: { [weak self] _ in
            self?.firstUpdateTimer = nil
            self?.checkUpdates(manual: false)
        })
        RunLoop.main.add(firstTimer, forMode: .common)
        self.firstUpdateTimer = firstTimer
    }

    /// Checks link-installed scripts only, with an ETag and a 1 MB cap, at most every 60 s per script.
    func checkUpdates(manual: Bool) {
        guard !self.checkingUpdates else {
            return
        }
        let sources = self.store.scripts().filter { self.store.source(for: $0.id) != nil }
        guard !sources.isEmpty else {
            if manual {
                self.appendLog("", .info, "Nothing to check: no script was installed from a link.")
            }
            return
        }
        self.checkingUpdates = true
        self.checkNext(sources, manual: manual)
    }

    private func checkNext(_ scripts: [ExtensionScript], manual: Bool) {
        var remaining = scripts
        guard let script = remaining.first else {
            self.checkingUpdates = false
            self.notify()
            return
        }
        remaining.removeFirst()
        guard let source = self.store.source(for: script.id) else {
            self.checkNext(remaining, manual: manual)
            return
        }
        if !manual, let last = self.lastUpdateCheck[script.id], Date().timeIntervalSince(last) < 60 {
            self.checkNext(remaining, manual: manual)
            return
        }
        self.lastUpdateCheck[script.id] = Date()
        guard let url = URL(string: source.url) else {
            self.checkNext(remaining, manual: manual)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        if !source.etag.isEmpty {
            request.setValue(source.etag, forHTTPHeaderField: "If-None-Match")
        }
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if error == nil,
                   let http = response as? HTTPURLResponse,
                   http.statusCode == 200,
                   let data,
                   data.count <= 1_048_576,
                   let code = String(data: data, encoding: .utf8) {
                    let version = self.store.manifestVersion(code)
                    if self.isNewer(version, than: source.latest) {
                        let name = script.entry.lastPathComponent
                        if self.store.installReplacing(id: script.id, name: name, data: data) == nil {
                            self.store.setSource(ExtensionSource(url: source.url, etag: http.value(forHTTPHeaderField: "ETag") ?? "", latest: version), id: script.id)
                            self.appendLog(script.id, .info, "Updated to \(version).")
                            self.updatesAvailable.removeValue(forKey: script.id)
                            if self.store.isEnabled(script.id) {
                                _ = self.reload(script.id)
                            }
                        }
                    }
                }
                self.stamps[script.id] = self.currentStamp(script.id)
                self.checkNext(remaining, manual: manual)
            }
        }.resume()
    }

    private func isNewer(_ version: String, than old: String) -> Bool {
        if old.isEmpty {
            return !version.isEmpty
        }
        return version.compare(old, options: .numeric) == .orderedDescending
    }

    func updateSource(for id: String) -> String? {
        return self.store.source(for: id)?.url
    }
}
