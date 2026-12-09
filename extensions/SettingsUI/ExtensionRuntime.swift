import AudioToolbox
import Darwin
import Display
import Foundation
import JavaScriptCore
import TelegramCore
import AccountContext
import Postbox
import SwiftSignalKit
import UIKit
import UserNotifications

enum ExtensionLogLevel: String {
    case info = "Info"
    case warning = "Warning"
    case fault = "Fault"
}

/// Runs one enabled script in its own `JSContext`. The lifecycle follows the desktop build: load → `defineScript`
/// → `setup(tg)` → work → `cleanup()` → `onUnload()`. A script that fails five times in a row is switched off.
/// Timers are implemented in JS with a single native runloop hint, so `setInterval` cannot outlive a stop.
final class ExtensionRuntime {
    private final class Instance {
        let id: String
        let entry: URL
        let root: URL
        let js: JSContext
        var modules: [String: JSValue] = [:]
        var currentURL: URL
        var unloads: [JSValue] = []
        var cleanup: JSValue?
        var definition: JSValue?
        var running = true
        var armTimer: Foundation.Timer?
        var calling = false
        var pendingFault: String?
        var fetchIds: Set<String> = []
        var events: [String: Int] = [:]
        var awake = false
        var schedule: [String: (due: TimeInterval, every: Bool, source: String)] = [:]

        init(id: String, entry: URL, root: URL, js: JSContext) {
            self.id = id
            self.entry = entry
            self.root = root
            self.currentURL = entry
            self.js = js
        }
    }

    weak var context: AccountContext? {
        didSet {
            ExtensionRuntime.activeContext = self.context
        }
    }
    private static weak var activeContext: AccountContext?
    var snapshot: () -> GhostSettings = { GhostSettings() }
    var granted: (String) -> [String] = { _ in [] }
    var log: (String, ExtensionLogLevel, String) -> Void = { _, _, _ in }
    var fault: (String, String) -> Void = { _, _ in }
    var succeeded: (String) -> Void = { _ in }
    var changed: () -> Void = {}

    private var instances: [String: Instance] = [:]
    private var fetchTasks: [String: URLSessionDataTask] = [:]
    private var fetchResults: [String: (status: Int, body: String, error: String?)] = [:]
    private var nextFetch = 1

    private var callResults: [Int: String] = [:]
    private var nextCall = 1
    private var pollTimer: Foundation.Timer?
    private var lastChatPeer: Int64?
    private var lastTop: [Int64: Int32] = [:]
    private var eventSubscribers = 0
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var idleTimerWasOn = false

    init() {
        let center = NotificationCenter.default
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.emit("appActive")
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.emit("appBackground")
        })
        self.lifecycleObservers.append(center.addObserver(forName: Notification.Name("blatomatica.shortcut"), object: nil, queue: .main) { [weak self] note in
            let raw = note.object as? String ?? ""
            self?.emit("shortcut", ["id": raw.hasPrefix("blatomatica.") ? String(raw.dropFirst("blatomatica.".count)) : raw])
        })
    }

    deinit {
        self.pollTimer?.invalidate()
        for observer in self.lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func isRunning(_ id: String) -> Bool {
        return self.instances[id] != nil
    }

    // MARK: - Lifecycle

    /// Loads and starts `script`. Returns false when the load or `setup` failed; the reason went to `fault`.
    @discardableResult
    func run(_ script: ExtensionScript, context: AccountContext, snapshot: GhostSettings) -> Bool {
        self.stop(script.id)
        guard let js = JSContext() else {
            self.fault(script.id, "JavaScriptCore is unavailable.")
            return false
        }
        let instance = Instance(id: script.id, entry: script.entry, root: script.root, js: js)
        self.instances[script.id] = instance
        instance.calling = true
        defer { instance.calling = false }

        js.exceptionHandler = { [weak self, weak instance] _, exception in
            guard let self, let value = exception else {
                return
            }
            let text = value.toString() ?? "Unknown script error"
            if let instance, instance.calling {
                instance.pendingFault = text
            } else {
                self.fault(script.id, text)
            }
        }

        self.installNatives(instance)
        _ = js.evaluateScript(Self.glue, withSourceURL: URL(string: "blatomatica://tg.js"))
        if let exception = js.exception {
            self.fault(script.id, exception.toString() ?? "Could not prepare the script API.")
            self.stop(script.id)
            return false
        }
        if let glue = ExtensionStore.shared.apiGlue() {
            _ = js.evaluateScript(glue, withSourceURL: ExtensionStore.shared.apiDirectory.appendingPathComponent("glue.js"))
            if let exception = js.exception {
                js.exception = nil
                self.log(script.id, .warning, "api/glue.js failed: \(exception.toString() ?? "unknown error")")
            }
        }

        let definition: JSValue
        do {
            let exports = try self.loadModule(script.entry, instance: instance, stack: [])
            var value: JSValue?
            if let candidate = exports.objectForKeyedSubscript("default"), !candidate.isUndefined {
                value = candidate
            } else if let set = js.objectForKeyedSubscript("__definition"), !set.isUndefined {
                value = set
            }
            guard let resolved = value, resolved.isObject else {
                self.fault(script.id, "The default export isn't defineScript({ ... }).")
                self.stop(script.id)
                return false
            }
            definition = resolved
        } catch {
            self.fault(script.id, error.localizedDescription)
            self.stop(script.id)
            return false
        }
        instance.definition = definition

        if let declared = definition.objectForKeyedSubscript("permissions"), !declared.isUndefined {
            self.fault(script.id, "'permissions' is now 'grants'.")
            self.stop(script.id)
            return false
        }

        guard let setup = definition.objectForKeyedSubscript("setup"), Self.isFunction(setup) else {
            self.fault(script.id, "defineScript({ ... }) has no setup(tg) function.")
            self.stop(script.id)
            return false
        }

        js.exception = nil
        instance.pendingFault = nil
        let tg = js.objectForKeyedSubscript("tg")!
        let result = setup.call(withArguments: [tg])
        if let pending = instance.pendingFault {
            instance.pendingFault = nil
            self.fault(script.id, pending)
            self.stop(script.id)
            return false
        }
        if let result, Self.isFunction(result) {
            instance.cleanup = result
        }
        self.log(script.id, .info, "started")
        self.changed()
        return true
    }

    /// Calls the cleanup and every `onUnload`, then drops the context. Safe on a script that never started.
    func stop(_ id: String) {
        guard let instance = self.instances.removeValue(forKey: id) else {
            return
        }
        instance.running = false
        instance.armTimer?.invalidate()
        instance.armTimer = nil
        if let cleanup = instance.cleanup {
            _ = cleanup.call(withArguments: [])
        }
        for unload in instance.unloads.reversed() {
            _ = unload.call(withArguments: [])
        }
        for requestId in instance.fetchIds {
            self.fetchTasks.removeValue(forKey: requestId)?.cancel()
        }
        instance.fetchIds.removeAll()
        instance.js.exceptionHandler = nil
        instance.cleanup = nil
        instance.unloads.removeAll()
        instance.events.removeAll()
        instance.modules.removeAll()
        if instance.awake {
            instance.awake = false
            self.refreshIdleTimer()
        }
        self.updatePolling()
        ExtensionUIHost.shared.destroy(script: id)
        self.log(id, .info, "stopped")
        self.changed()
    }

    func stopAll() {
        for id in Array(self.instances.keys) {
            self.stop(id)
        }
    }

    /// JavaScriptCore has no `isFunction`, so ask the engine for the type of the value.
    private static func isFunction(_ value: JSValue?) -> Bool {
        guard let value, let context = value.context else {
            return false
        }
        let key = "__blatomaticaCheckValue"
        context.setObject(value, forKeyedSubscript: key as NSString)
        let result = context.evaluateScript("typeof \(key) === 'function'")
        context.setObject(JSValue(undefinedIn: context), forKeyedSubscript: key as NSString)
        return result?.toBool() ?? false
    }

    // MARK: - Modules

    private func loadModule(_ url: URL, instance: Instance, stack: [String]) throws -> JSValue {
        let key = url.standardizedFileURL.path
        if let cached = instance.modules[key] {
            return cached
        }
        if stack.contains(key) {
            throw Self.error("Circular import: \(url.lastPathComponent)")
        }
        let source: String
        do {
            source = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw Self.error("Can't read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let isTypeScript = ["ts", "mts"].contains(url.pathExtension.lowercased())
        let code = Self.transpile(source, isTypeScript: isTypeScript)
        let wrapper = """
(function(__require, __exports, __module) {
"use strict";
\(code)
return __module.exports;
})
"""
        let module = JSValue(newObjectIn: instance.js)!
        let exports = JSValue(newObjectIn: instance.js)!
        module.setObject(exports, forKeyedSubscript: "exports" as NSString)
        let requireBlock: @convention(block) (String) -> JSValue = { [weak instance] specifier in
            guard let instance else {
                return JSValue(undefinedIn: nil)
            }
            let js = instance.js
            do {
                if specifier == "tele" {
                    return Self.teleModule(in: js)
                }
                guard let target = self.resolve(specifier, from: url, root: instance.root) else {
                    throw Self.error("Only relative imports, 'tele' and files in the scripts folder: \(specifier)")
                }
                return try self.loadModule(target, instance: instance, stack: stack + [key])
            } catch {
                js.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: js)
                return JSValue(undefinedIn: js)
            }
        }
        let requireValue = JSValue(object: unsafeBitCast(requireBlock, to: AnyObject.self), in: instance.js)!
        let previous = instance.currentURL
        instance.currentURL = url
        var function = instance.js.evaluateScript(wrapper, withSourceURL: url)
        if let exception = instance.js.exception {
            instance.js.exception = nil
            instance.currentURL = previous
            throw Self.error(exception.toString() ?? "Could not compile \(url.lastPathComponent)")
        }
        if function != nil && !Self.isFunction(function) {
            function = nil
        }
        guard let function else {
            instance.currentURL = previous
            throw Self.error("Could not compile \(url.lastPathComponent)")
        }
        let value = function.call(withArguments: [requireValue as Any, exports, module])
        instance.currentURL = previous
        if let exception = instance.js.exception {
            instance.js.exception = nil
            throw Self.error(exception.toString() ?? "Could not run \(url.lastPathComponent)")
        }
        let result = module.objectForKeyedSubscript("exports") ?? value ?? exports
        instance.modules[key] = result
        return result
    }

    private func resolve(_ specifier: String, from url: URL, root: URL) -> URL? {
        guard !specifier.isEmpty, !specifier.hasPrefix("/"), !specifier.hasPrefix("http") else {
            return nil
        }
        let candidatesRoot = url.deletingLastPathComponent()
        let bases = [candidatesRoot, root]
        let rootPath = root.standardizedFileURL.path
        for base in bases {
            let raw = URL(fileURLWithPath: specifier, relativeTo: base).standardizedFileURL
            guard raw.path.hasPrefix(rootPath) else {
                continue
            }
            let extensions = ["", ".js", ".mjs", ".ts", ".mts"]
            for suffix in extensions {
                let path = suffix.isEmpty ? raw : URL(fileURLWithPath: raw.path + suffix)
                if FileManager.default.fileExists(atPath: path.path) {
                    return path
                }
            }
            for index in ["index.js", "index.ts"] {
                let path = raw.appendingPathComponent(index)
                if FileManager.default.fileExists(atPath: path.path) {
                    return path
                }
            }
        }
        return nil
    }

    private static func teleModule(in js: JSContext) -> JSValue {
        let object = JSValue(newObjectIn: js)!
        if let error = js.evaluateScript("""
        (class TeleError extends Error {
          constructor(code, message, grant) { super(message || code); this.name = 'TeleError'; this.code = code; this.grant = grant; }
        })
        """) {
            object.setObject(error, forKeyedSubscript: "TeleError" as NSString)
        }
        if let error = js.evaluateScript("""
        (class RpcError extends Error {
          constructor(code, type) { super(type); this.name = 'RpcError'; this.code = code; this.type = type; }
        })
        """) {
            object.setObject(error, forKeyedSubscript: "RpcError" as NSString)
        }
        return object
    }

    // MARK: - Natives

    private func installNatives(_ instance: Instance) {
        let js = instance.js
        let id = instance.id

        func set(_ name: String, _ block: Any) {
            js.setObject(block, forKeyedSubscript: name as NSString)
        }

        let logBlock: @convention(block) (String, String) -> Void = { [weak self] level, text in
            guard let self else { return }
            let kind: ExtensionLogLevel = level == "warning" ? .warning : (level == "fault" ? .fault : .info)
            self.log(id, kind, text)
            self.changed()
        }
        set("__log", logBlock)

        let storageGet: @convention(block) (String) -> String? = { key in
            return UserDefaults.standard.string(forKey: Self.storageKey(id, key))
        }
        set("__storageGet", storageGet)

        let storageSet: @convention(block) (String, String) -> Void = { key, value in
            UserDefaults.standard.set(value, forKey: Self.storageKey(id, key))
        }
        set("__storageSet", storageSet)

        let storageRemove: @convention(block) (String) -> Void = { key in
            UserDefaults.standard.removeObject(forKey: Self.storageKey(id, key))
        }
        set("__storageRemove", storageRemove)

        let storageKeys: @convention(block) () -> [String] = {
            let prefix = "blatomatica.script." + id + "."
            return UserDefaults.standard.dictionaryRepresentation().keys
                .filter { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
                .sorted()
        }
        set("__storageKeys", storageKeys)

        let storageClear: @convention(block) () -> Void = {
            let prefix = "blatomatica.script." + id + "."
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }
        set("__storageClear", storageClear)

        let grants: @convention(block) (String) -> Bool = { [weak self] grant in
            guard let self else { return false }
            return self.granted(id).contains(grant)
        }
        set("__granted", grants)

        let ghostAll: @convention(block) () -> String = { [weak self] in
            guard let self else { return "{}" }
            let ghost = self.snapshot().global
            let object: [String: Bool] = [
                "read": ghost.read, "readOnReply": ghost.readOnReply, "typing": ghost.typing,
                "online": ghost.online, "stories": ghost.stories
            ]
            let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
            return String(decoding: data, as: UTF8.self)
        }
        set("__ghostAll", ghostAll)

        let ghostSet: @convention(block) (String, Bool) -> Void = { [weak self] key, value in
            guard let self, let context = self.context else { return }
            let _ = updateGhostSettingsInteractively(postbox: context.account.postbox, { settings in
                var settings = settings
                switch key {
                case "read": settings.global.read = value
                case "readOnReply": settings.global.readOnReply = value
                case "typing": settings.global.typing = value
                case "online": settings.global.online = value
                case "stories": settings.global.stories = value
                default: break
                }
                return settings
            }).start()
            self.changed()
        }
        set("__ghostSet", ghostSet)

        let area = ExtensionStore.shared.area(id: id)
        let fsResolve: (String) -> URL? = { relative in
            let clean = relative.replacingOccurrences(of: "..", with: "__")
            let url = area.appendingPathComponent(clean)
            guard url.standardizedFileURL.path.hasPrefix(area.standardizedFileURL.path) else { return nil }
            return url
        }
        let fsRead: @convention(block) (String) -> String? = { path in
            guard let url = fsResolve(path) else { return nil }
            return try? String(contentsOf: url, encoding: .utf8)
        }
        set("__fsRead", fsRead)
        let fsWrite: @convention(block) (String, String) -> Bool = { path, text in
            guard let url = fsResolve(path) else { return false }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil
        }
        set("__fsWrite", fsWrite)
        let fsExists: @convention(block) (String) -> Bool = { path in
            guard let url = fsResolve(path) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        set("__fsExists", fsExists)
        let fsList: @convention(block) (String) -> [String] = { path in
            guard let url = fsResolve(path),
                  let list = try? FileManager.default.contentsOfDirectory(atPath: url.path) else { return [] }
            return list.sorted()
        }
        set("__fsList", fsList)
        let fsRemove: @convention(block) (String) -> Void = { path in
            guard let url = fsResolve(path) else { return }
            try? FileManager.default.removeItem(at: url)
        }
        set("__fsRemove", fsRemove)

        let optionsGet: @convention(block) (String) -> String? = { key in
            return UserDefaults.standard.string(forKey: "blatomatica.option." + key)
        }
        set("__optionsGet", optionsGet)
        let optionsSet: @convention(block) (String, String) -> Void = { key, value in
            UserDefaults.standard.set(value, forKey: "blatomatica.option." + key)
        }
        set("__optionsSet", optionsSet)
        let optionsKeys: @convention(block) () -> [String] = {
            let prefix = "blatomatica.option."
            return UserDefaults.standard.dictionaryRepresentation().keys
                .filter { $0.hasPrefix(prefix) }
                .map { String($0.dropFirst(prefix.count)) }
                .sorted()
        }
        set("__optionsKeys", optionsKeys)

        let uiCreate: @convention(block) (String, JSValue) -> Double = { [weak instance] kind, props in
            guard let instance, instance.running else { return 0 }
            return Double(ExtensionUIHost.shared.create(script: id, js: instance.js, kind: kind, props: props))
        }
        set("__uiCreate", uiCreate)
        let uiSet: @convention(block) (Double, JSValue) -> Void = { [weak instance] raw, props in
            guard instance != nil else { return }
            ExtensionUIHost.shared.set(script: id, handle: Int(raw), props: props)
        }
        set("__uiSet", uiSet)
        let uiValue: @convention(block) (Double) -> JSValue = { raw in
            return ExtensionUIHost.shared.value(script: id, handle: Int(raw)) ?? (JSValue(undefinedIn: nil) ?? JSValue(undefinedIn: nil)!)
        }
        set("__uiValue", uiValue)
        let uiSetValue: @convention(block) (Double, JSValue) -> Void = { raw, value in
            ExtensionUIHost.shared.setValue(script: id, handle: Int(raw), value: value)
        }
        set("__uiSetValue", uiSetValue)
        let uiOn: @convention(block) (Double, String, JSValue?) -> Void = { raw, event, function in
            ExtensionUIHost.shared.callback(script: id, handle: Int(raw), event: event, function: function)
        }
        set("__uiOn", uiOn)
        let uiAnimate: @convention(block) (Double, JSValue, Double) -> Void = { raw, props, duration in
            ExtensionUIHost.shared.animate(script: id, handle: Int(raw), props: props, duration: duration)
        }
        set("__uiAnimate", uiAnimate)
        let uiPalette: @convention(block) () -> String = {
            return ExtensionUIHost.shared.paletteJSON()
        }
        set("__uiPalette", uiPalette)
        let uiRemove: @convention(block) (Double) -> Void = { raw in
            ExtensionUIHost.shared.remove(script: id, handle: Int(raw))
        }
        set("__uiRemove", uiRemove)
        let uiClear: @convention(block) () -> Void = {
            ExtensionUIHost.shared.clear(script: id)
        }
        set("__uiClear", uiClear)
        let uiSize: @convention(block) () -> String = {
            ExtensionUIHost.shared.screen(script: id)
        }
        set("__uiSize", uiSize)
        let uiFind: @convention(block) (JSValue) -> [Double] = { [weak instance] query in
            guard let instance, instance.running else { return [] }
            return ExtensionUIHost.shared.find(script: id, js: instance.js, query: query).map(Double.init)
        }
        set("__uiFind", uiFind)
        let uiDescribe: @convention(block) (Double) -> String = { raw in
            ExtensionUIHost.shared.describe(script: id, handle: Int(raw))
        }
        set("__uiDescribe", uiDescribe)
        let uiParent: @convention(block) (Double) -> Double = { raw in
            Double(ExtensionUIHost.shared.parent(script: id, handle: Int(raw)))
        }
        set("__uiParent", uiParent)
        let uiTexts: @convention(block) () -> String = {
            ExtensionUIHost.shared.visibleTexts()
        }
        set("__uiTexts", uiTexts)
        let uiBg: @convention(block) (Double) -> String = { raw in
            ExtensionUIHost.shared.backgroundColor(script: id, handle: Int(raw))
        }
        set("__uiBg", uiBg)
        let uiFrame: @convention(block) (Double) -> String = { raw in
            ExtensionUIHost.shared.frameInfo(script: id, handle: Int(raw))
        }
        set("__uiFrame", uiFrame)
        let uiMeasure: @convention(block) (Double) -> String = { raw in
            ExtensionUIHost.shared.measureInfo(script: id, handle: Int(raw))
        }
        set("__uiMeasure", uiMeasure)
        let uiHide: @convention(block) (Double, Bool) -> Void = { raw, hidden in
            ExtensionUIHost.shared.setHidden(script: id, handle: Int(raw), hidden: hidden)
        }
        set("__uiHide", uiHide)
        let uiAlpha: @convention(block) (Double, Double) -> Void = { raw, alpha in
            ExtensionUIHost.shared.setAlpha(script: id, handle: Int(raw), alpha: alpha)
        }
        set("__uiAlpha", uiAlpha)
        let uiText: @convention(block) (Double, String) -> Void = { raw, text in
            ExtensionUIHost.shared.setText(script: id, handle: Int(raw), text: text)
        }
        set("__uiText", uiText)
        let uiBackground: @convention(block) (Double, JSValue) -> Void = { raw, value in
            let color: String?
            if value.isUndefined || value.isNull {
                color = nil
            } else {
                color = value.toString()
            }
            ExtensionUIHost.shared.setBackground(script: id, handle: Int(raw), color: color)
        }
        set("__uiBackground", uiBackground)
        let uiTap: @convention(block) (Double) -> Void = { raw in
            ExtensionUIHost.shared.tap(script: id, handle: Int(raw))
        }
        set("__uiTap", uiTap)
        let uiSetFrame: @convention(block) (Double, JSValue) -> Void = { raw, options in
            ExtensionUIHost.shared.setFrame(script: id, handle: Int(raw), options: options)
        }
        set("__uiSetFrame", uiSetFrame)
        let uiSuperview: @convention(block) (Double, Double) -> Void = { raw, target in
            ExtensionUIHost.shared.reparent(script: id, handle: Int(raw), into: Int(target))
        }
        set("__uiSuperview", uiSuperview)
        let uiReparent: @convention(block) (Double, Double) -> Void = { raw, target in
            ExtensionUIHost.shared.reparent(script: id, handle: Int(raw), into: Int(target))
        }
        set("__uiReparent", uiReparent)
        let uiAttach: @convention(block) () -> Void = {
            ExtensionUIHost.shared.attach()
        }
        set("__uiAttach", uiAttach)
        let uiToast: @convention(block) (String, Double) -> Void = { text, ms in
            ExtensionUIHost.shared.toast(script: id, text: text, milliseconds: ms)
        }
        set("__uiToast", uiToast)

        let chatListStories: @convention(block) (Bool) -> Void = { hidden in
            UserDefaults.standard.set(hidden, forKey: "blatomatica.hideStories")
            NotificationCenter.default.post(name: Notification.Name("blatomatica.hideStoriesChanged"), object: nil)
        }
        set("__chatListStories", chatListStories)
        let chatListStoriesHidden: @convention(block) () -> Bool = {
            return UserDefaults.standard.bool(forKey: "blatomatica.hideStories")
        }
        set("__chatListStoriesHidden", chatListStoriesHidden)

        let onUnload: @convention(block) (JSValue) -> Void = { [weak instance] function in
            guard let instance, Self.isFunction(function) else { return }
            instance.unloads.append(function)
        }
        set("__onUnload", onUnload)

        let arm: @convention(block) (Double) -> Void = { [weak instance, weak self] milliseconds in
            guard let instance else { return }
            instance.armTimer?.invalidate()
            let interval = max(0.01, milliseconds / 1000.0)
            let timer = Foundation.Timer.scheduledTimer(withTimeInterval: interval, repeats: false, block: { [weak instance, weak self] _ in
                guard let instance, instance.running else { return }
                instance.calling = true
                _ = instance.js.evaluateScript("__fireDue(Date.now())")
                instance.calling = false
                guard let self else { return }
                if let pending = instance.pendingFault {
                    instance.pendingFault = nil
                    self.fault(id, pending)
                } else {
                    self.succeeded(id)
                }
            })
            RunLoop.main.add(timer, forMode: .common)
            instance.armTimer = timer
        }
        set("__arm", arm)

        let scriptId: @convention(block) () -> String = { id }
        set("__scriptId", scriptId)
        let scriptPath: @convention(block) () -> String = { instance.entry.path }
        set("__scriptPath", scriptPath)

        let notify: @convention(block) () -> Void = { [weak self] in
            self?.changed()
        }
        set("__changed", notify)

        let fetch: @convention(block) (String) -> Double = { [weak self] url in
            guard let self, let context = self.context else { return 0 }
            guard URL(string: url)?.scheme?.hasPrefix("http") == true else {
                self.log(id, .warning, "fetch: not an HTTP URL: \(url)")
                return 0
            }
            self.nextFetch += 1
            let requestId = self.nextFetch
            var request = URLRequest(url: URL(string: url)!)
            request.timeoutInterval = 30
            let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    let body = data.flatMap { String(data: $0.prefix(1_048_576), encoding: .utf8) } ?? ""
                    self.fetchResults[String(requestId)] = (status, body, error?.localizedDescription)
                    self.fetchTasks.removeValue(forKey: String(requestId))
                    if let instance = self.instances[id] {
                        instance.fetchIds.remove(String(requestId))
                        instance.calling = true
                        _ = instance.js.evaluateScript("__fetchDone(\(requestId))")
                        instance.calling = false
                        if let pending = instance.pendingFault {
                            instance.pendingFault = nil
                            self.fault(id, pending)
                        }
                    }
                    self.fetchResults.removeValue(forKey: String(requestId))
                }
            }
            self.fetchTasks[String(requestId)] = task
            self.instances[id]?.fetchIds.insert(String(requestId))
            task.resume()
            _ = context
            return Double(requestId)
        }
        set("__fetch", fetch)

        let fetchBody: @convention(block) (Double) -> String = { [weak self] raw in
            return self?.fetchResults[String(Int(raw))]?.body ?? ""
        }
        set("__fetchBody", fetchBody)
        let fetchStatus: @convention(block) (Double) -> Double = { [weak self] raw in
            return Double(self?.fetchResults[String(Int(raw))]?.status ?? 0)
        }
        set("__fetchStatus", fetchStatus)
        let fetchError: @convention(block) (Double) -> String = { [weak self] raw in
            return self?.fetchResults[String(Int(raw))]?.error ?? ""
        }
        set("__fetchError", fetchError)

        let systemSound: @convention(block) (String) -> Void = { name in
            let ids: [String: SystemSoundID] = ["done": 1057, "alert": 1005, "tick": 1104, "start": 1113]
            AudioServicesPlaySystemSound(ids[name] ?? 1057)
        }
        set("__systemSound", systemSound)
        let systemVibrate: @convention(block) () -> Void = {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
        set("__systemVibrate", systemVibrate)
        let clipboardGet: @convention(block) () -> String = {
            UIPasteboard.general.string ?? ""
        }
        set("__clipboardGet", clipboardGet)
        let clipboardSet: @convention(block) (String) -> Void = { text in
            UIPasteboard.general.string = text
        }
        set("__clipboardSet", clipboardSet)
        let battery: @convention(block) () -> String = {
            let device = UIDevice.current
            if !device.isBatteryMonitoringEnabled {
                device.isBatteryMonitoringEnabled = true
            }
            let state: String
            switch device.batteryState {
            case .charging: state = "charging"
            case .full: state = "full"
            case .unplugged: state = "unplugged"
            default: state = "unknown"
            }
            let level = device.batteryLevel < 0 ? 1.0 : Double(device.batteryLevel)
            let low = ProcessInfo.processInfo.isLowPowerModeEnabled
            return "{\"level\":\(level),\"state\":\"\(state)\",\"low\":\(low)}"
        }
        set("__battery", battery)
        let memory: @convention(block) () -> String = {
            var info = mach_task_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
                }
            }
            let used = result == KERN_SUCCESS ? Double(info.resident_size) : 0
            let total = Double(ProcessInfo.processInfo.physicalMemory)
            return "{\"used\":\(used),\"total\":\(total)}"
        }
        set("__memory", memory)
        let openURL: @convention(block) (String) -> Void = { text in
            if let url = URL(string: text) {
                UIApplication.shared.open(url)
            }
        }
        set("__openURL", openURL)

        let eventOn: @convention(block) (String) -> Void = { [weak self, weak instance] name in
            guard let instance else { return }
            instance.events[name, default: 0] += 1
            self?.updatePolling()
        }
        set("__eventOn", eventOn)
        let eventOff: @convention(block) (String) -> Void = { [weak self, weak instance] name in
            guard let instance else { return }
            let count = (instance.events[name] ?? 1) - 1
            if count <= 0 {
                instance.events.removeValue(forKey: name)
            } else {
                instance.events[name] = count
            }
            self?.updatePolling()
        }
        set("__eventOff", eventOff)

        let callResult: @convention(block) (Double) -> String = { [weak self] raw in
            return self?.callResults[Int(raw)] ?? ""
        }
        set("__callResult", callResult)

        let chatCurrent: @convention(block) () -> String = {
            guard let chat = Self.chatController(), let peerId = chat.chatLocation.peerId else {
                return "null"
            }
            return Self.encode([
                "peerId": peerId.toInt64(),
                "threadId": chat.chatLocation.threadId ?? 0,
            ])
        }
        set("__chatCurrent", chatCurrent)

        let chatInput: @convention(block) () -> String = {
            guard let view = Self.chatController()?.view, let field = Self.inputField(in: view) else { return "" }
            return field.text ?? ""
        }
        set("__chatInput", chatInput)
        let chatSetInput: @convention(block) (String) -> Void = { text in
            DispatchQueue.main.async {
                guard let view = Self.chatController()?.view, let field = Self.inputField(in: view) else { return }
                field.text = text
                field.delegate?.textViewDidChange?(field)
            }
        }
        set("__chatSetInput", chatSetInput)

        let chatOpen: @convention(block) (Double) -> Void = { [weak self] raw in
            guard let self, let context = self.context else { return }
            let peerId = PeerId(Int64(raw))
            let _ = context.account.postbox.transaction { transaction -> EnginePeer? in
                guard let peer = transaction.getPeer(peerId) else { return nil }
                return EnginePeer(peer)
            }.start(next: { peer in
                guard let peer else { return }
                DispatchQueue.main.async {
                    guard let controller = Self.topViewController() else { return }
                    var navigation = context.sharedContext.mainWindow?.viewController as? NavigationController
                    if navigation == nil {
                        var probe: UIViewController? = controller
                        while let current = probe {
                            if let found = current as? NavigationController {
                                navigation = found
                                break
                            }
                            probe = current.parent
                        }
                    }
                    guard let navigation else { return }
                    context.sharedContext.navigateToChatController(NavigateToChatControllerParams(
                        navigationController: navigation,
                        context: context,
                        chatLocation: .peer(peer),
                        forceOpenChat: true
                    ))
                }
            })
        }
        set("__chatOpen", chatOpen)

        let chatList: @convention(block) (Double) -> Double = { [weak self] raw in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let count = max(1, min(200, Int(raw)))
            // The chat list signal emits a partial snapshot first, so settle on the largest one that arrives within
            // a short window instead of resolving with the first (often single-item) emission.
            var latest: [EngineChatList.Item] = []
            var done = false
            var armed = false
            let settle: () -> Void = { [weak self] in
                guard let self, !done else { return }
                done = true
                self.finishCall(id, request, Self.encode(latest.map(Self.chatJSON)))
            }
            let _ = context.engine.messages.chatList(group: .root, count: count).start(next: { list in
                latest = Array(list.items.prefix(count))
                if latest.count >= count {
                    settle()
                } else if !armed {
                    armed = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: settle)
                }
            })
            return Double(request)
        }
        set("__chatList", chatList)

        let chatSearch: @convention(block) (String, Double) -> Double = { [weak self] query, limit in
            guard let self, let context = self.context, let peerId = Self.chatController()?.chatLocation.peerId else { return 0 }
            let request = self.newCall(id)
            let location = SearchMessagesLocation.peer(peerId: peerId, fromId: nil, tags: nil, reactions: nil, threadId: nil, minDate: nil, maxDate: nil)
            let _ = context.engine.messages.searchMessages(location: location, query: query, state: nil, centerId: nil, limit: Int32(max(1, min(100, Int(limit))))).start(next: { result in
                let items = result.0.messages.map(Self.messageJSON)
                self.finishCall(id, request, Self.encode(items))
            })
            return Double(request)
        }
        set("__chatSearch", chatSearch)

        let peerGet: @convention(block) (Double) -> Double = { [weak self] raw in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let _ = context.account.postbox.transaction { transaction -> String in
                guard let peer = transaction.getPeer(PeerId(Int64(raw))) else { return "null" }
                return Self.encode(Self.peerJSON(peer))
            }.start(next: { json in
                self.finishCall(id, request, json)
            })
            return Double(request)
        }
        set("__peerGet", peerGet)

        let peerMe: @convention(block) () -> Double = { [weak self] in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let _ = context.account.postbox.transaction { transaction -> String in
                guard let peer = transaction.getPeer(context.account.peerId) else { return "null" }
                return Self.encode(Self.peerJSON(peer))
            }.start(next: { json in
                self.finishCall(id, request, json)
            })
            return Double(request)
        }
        set("__peerMe", peerMe)

        let folders: @convention(block) () -> Double = { [weak self] in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let _ = (context.engine.peers.updatedChatListFilters()
            |> take(1)
            |> deliverOnMainQueue).start(next: { filters in
                let items: [[String: Any]] = filters.map { filter in
                    switch filter {
                    case .allChats:
                        return ["id": 0, "title": "All", "emoticon": ""]
                    case let .filter(fid, title, emoticon, _):
                        return ["id": Int(fid), "title": title.text, "emoticon": emoticon ?? ""]
                    }
                }
                self.finishCall(id, request, Self.encode(items))
            })
            return Double(request)
        }
        set("__folders", folders)

        let chatSend: @convention(block) (Double, String, Double, Double, Bool) -> Double = { [weak self] rawPeer, text, rawReplyNamespace, rawReply, silent in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let peerId = PeerId(Int64(rawPeer))
            var attributes: [MessageAttribute] = []
            if silent {
                attributes.append(NotificationInfoMessageAttribute(flags: .muted))
            }
            var reply: EngineMessageReplySubject?
            if rawReply > 0 {
                reply = EngineMessageReplySubject(messageId: MessageId(peerId: peerId, namespace: Int32(rawReplyNamespace), id: Int32(rawReply)), quote: nil, innerSubject: nil)
            }
            // A correlation id lets us resolve the message id of the *sent* (cloud) message instead of returning the
            // throw-away local id, which stops resolving once the message is synced.
            let correlationId = Self.nextCorrelationId()
            let message = EnqueueMessage.message(text: text, attributes: attributes, inlineStickers: [:], mediaReference: nil, threadId: nil, replyToMessageId: reply, replyToStoryId: nil, localGroupingKey: nil, correlationId: correlationId, bubbleUpEmojiOrStickersets: [])
            let _ = enqueueMessages(account: context.account, peerId: peerId, messages: [message]).start(next: { ids in
                let local = ids.compactMap({ $0 }).first
                var attempts = 0
                var poll: (() -> Void)?
                poll = {
                    if let sent = context.account.pendingMessageManager.synchronouslyLookupCorrelationId(correlationId: correlationId) {
                        self.finishCall(id, request, Self.encode(["id": sent.id, "peerId": sent.peerId.toInt64(), "namespace": sent.namespace]))
                        return
                    }
                    attempts += 1
                    // Offline or slow network: fall back to the local id after ~4 s, it still edits/replies until sync.
                    if attempts < 40, local != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll!)
                        return
                    }
                    guard let local else {
                        self.finishCall(id, request, "null")
                        return
                    }
                    self.finishCall(id, request, Self.encode(["id": local.id, "peerId": local.peerId.toInt64(), "namespace": local.namespace]))
                }
                poll?()
            })
            return Double(request)
        }
        set("__chatSend", chatSend)

        let chatEdit: @convention(block) (Double, Double, Double, String) -> Double = { [weak self] peer, namespace, message, text in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let messageId = Self.messageId(peer, namespace, message)
            let _ = context.engine.messages.requestEditMessage(messageId: messageId, text: text, media: .keep, entities: nil, richText: nil, inlineStickers: [:], webpagePreviewAttribute: nil).start(next: { result in
                switch result {
                case let .done(value):
                    self.finishCall(id, request, Self.encode(["ok": value]))
                case .progress:
                    break
                }
            }, error: { _ in
                self.finishCall(id, request, "null")
            }, completed: {
                self.finishCall(id, request, Self.encode(["ok": true]))
            })
            return Double(request)
        }
        set("__chatEdit", chatEdit)

        let chatDelete: @convention(block) (Double, [Double], [Double]) -> Double = { [weak self] peer, ids, namespaces in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let messageIds = ids.enumerated().map { index, value in
                MessageId(peerId: PeerId(Int64(peer)), namespace: Int32(index < namespaces.count ? namespaces[index] : 1), id: Int32(value))
            }
            let _ = context.engine.messages.deleteMessagesInteractively(messageIds: messageIds, type: .forEveryone).start(completed: {
                self.finishCall(id, request, Self.encode(["ok": true]))
            })
            return Double(request)
        }
        set("__chatDelete", chatDelete)

        let chatForward: @convention(block) (Double, [Double], [Double], Double) -> Double = { [weak self] source, ids, namespaces, target in
            guard let self, let context = self.context else { return 0 }
            let request = self.newCall(id)
            let peerId = PeerId(Int64(target))
            let messages: [EnqueueMessage] = ids.enumerated().map { index, value in
                .forward(source: MessageId(peerId: PeerId(Int64(source)), namespace: Int32(index < namespaces.count ? namespaces[index] : 1), id: Int32(value)), threadId: nil, grouping: .auto, attributes: [], correlationId: nil)
            }
            let _ = enqueueMessages(account: context.account, peerId: peerId, messages: messages).start(next: { result in
                self.finishCall(id, request, Self.encode(["count": result.count]))
            })
            return Double(request)
        }
        set("__chatForward", chatForward)

        let chatPin: @convention(block) (Double, Double, Double, Bool) -> Void = { [weak self] peer, namespace, message, unpin in
            guard let self, let context = self.context else { return }
            let peerId = PeerId(Int64(peer))
            let id = Self.messageId(peer, namespace, message)
            let update: PinnedMessageUpdate = unpin ? .clear(id: id) : .pin(id: id, silent: false, forThisPeerOnlyIfPossible: true)
            let _ = context.engine.messages.requestUpdatePinnedMessage(peerId: peerId, update: update).start()
        }
        set("__chatPin", chatPin)

        let chatReact: @convention(block) (Double, Double, Double, String, Bool) -> Void = { [weak self] peer, namespace, message, emoji, remove in
            guard let self, let context = self.context else { return }
            let id = Self.messageId(peer, namespace, message)
            if remove {
                context.engine.messages.setMessageReactions(ids: [id], reactions: [])
            } else {
                context.engine.messages.setMessageReactions(ids: [id], reactions: [.builtin(emoji)])
            }
        }
        set("__chatReact", chatReact)

        let notifyNative: @convention(block) (String, String, Double) -> Double = { [weak self] title, body, delay in
            guard let self else { return 0 }
            let request = self.newCall(id)
            let center = UNUserNotificationCenter.current()
            center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                guard granted else {
                    self.finishCall(id, request, "false")
                    return
                }
                let content = UNMutableNotificationContent()
                content.title = title
                content.body = body
                content.sound = .default
                // Telegram's foreground delegate only presents notifications that carry an account id or a url, so
                // provide both: the banner then shows while the app is in the foreground.
                if let context = self.context {
                    content.userInfo["accountId"] = context.account.id.int64
                }
                content.userInfo["url"] = "tg://"
                let trigger = delay > 0 ? UNTimeIntervalNotificationTrigger(timeInterval: max(1, delay), repeats: false) : nil
                let item = UNNotificationRequest(identifier: "blatomatica.\(id).\(request)", content: content, trigger: trigger)
                center.add(item) { _ in
                    self.finishCall(id, request, "true")
                }
            }
            return Double(request)
        }
        set("__notify", notifyNative)

        let share: @convention(block) (String) -> Void = { text in
            DispatchQueue.main.async {
                guard let top = Self.topViewController() else { return }
                let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
                if let popover = controller.popoverPresentationController {
                    popover.sourceView = top.view
                    popover.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
                }
                top.present(controller, animated: true)
            }
        }
        set("__share", share)

        let keepAwake: @convention(block) (Bool) -> Void = { [weak self, weak instance] value in
            guard let self, let instance else { return }
            instance.awake = value
            self.refreshIdleTimer()
        }
        set("__keepAwake", keepAwake)

        let brightness: @convention(block) () -> Double = {
            return Double(UIScreen.main.brightness)
        }
        set("__brightness", brightness)
        let setBrightness: @convention(block) (Double) -> Void = { value in
            DispatchQueue.main.async { UIScreen.main.brightness = CGFloat(max(0, min(1, value))) }
        }
        set("__setBrightness", setBrightness)

        let shortcuts: @convention(block) (String) -> Void = { json in
            let items = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[String: Any]] ?? []
            let built: [UIApplicationShortcutItem] = items.compactMap { item in
                guard let type = item["id"] as? String, let title = item["title"] as? String else { return nil }
                let icon = (item["symbol"] as? String).map { UIApplicationShortcutIcon(templateImageName: $0) }
                return UIApplicationShortcutItem(type: "blatomatica." + type, localizedTitle: title, localizedSubtitle: item["subtitle"] as? String, icon: icon)
            }
            DispatchQueue.main.async {
                UIApplication.shared.shortcutItems = built.isEmpty ? nil : built
            }
        }
        set("__shortcuts", shortcuts)
    }

    // MARK: - Events

    private static func jsLiteral(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let wrapped = String(decoding: data, as: UTF8.self)
        return String(wrapped.dropFirst().dropLast())
    }

    /// Monotonic correlation ids used to look the sent (cloud) id of a freshly enqueued message back up.
    private static var correlationCounter: Int64 = 0
    private static func nextCorrelationId() -> Int64 {
        Self.correlationCounter &+= 1
        return Int64(Date().timeIntervalSince1970 * 1000) &* 1000 &+ (Self.correlationCounter % 1000)
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes where scene.activationState == .foregroundActive {
            if let window = scene.windows.first(where: { $0.isKeyWindow }) {
                return window
            }
        }
        return scenes.first?.windows.first(where: { $0.isKeyWindow }) ?? scenes.first?.windows.first
    }

    private static func topViewController() -> UIViewController? {
        if let navigation = Self.activeContext?.sharedContext.mainWindow?.viewController as? NavigationController {
            return navigation.visibleViewController ?? navigation
        }
        var controller = self.keyWindow()?.rootViewController
        while let current = controller {
            if let presented = current.presentedViewController, !presented.isBeingDismissed {
                controller = presented
                continue
            }
            if let navigation = current as? UINavigationController, let visible = navigation.visibleViewController {
                controller = visible
                continue
            }
            if let tabs = current as? UITabBarController, let selected = tabs.selectedViewController {
                controller = selected
                continue
            }
            break
        }
        return controller
    }

    private static func chatController() -> ChatController? {
        return self.topViewController() as? ChatController
    }

    private static func inputField(in view: UIView) -> UITextView? {
        if let field = view as? UITextView, field.isEditable, field.window != nil, field.bounds.width > 60.0 {
            return field
        }
        for subview in view.subviews {
            if let found = self.inputField(in: subview) {
                return found
            }
        }
        return nil
    }

    private func emit(_ name: String, _ payload: [String: Any] = [:]) {
        guard self.eventSubscribers > 0 else { return }
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
        let json = String(decoding: data, as: UTF8.self)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for (id, instance) in self.instances {
                guard instance.running, (instance.events[name] ?? 0) > 0 else { continue }
                instance.calling = true
                _ = instance.js.evaluateScript("__eventEmit(\(Self.jsLiteral(name)), \(Self.jsLiteral(json)))")
                instance.calling = false
                if let pending = instance.pendingFault {
                    instance.pendingFault = nil
                    self.fault(id, pending)
                }
            }
        }
    }

    private func updatePolling() {
        self.eventSubscribers = self.instances.values.reduce(0) { $0 + $1.events.values.reduce(0, +) }
        if self.eventSubscribers > 0 {
            if self.pollTimer == nil {
                let timer = Foundation.Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true, block: { [weak self] _ in
                    self?.tick()
                })
                RunLoop.main.add(timer, forMode: .common)
                self.pollTimer = timer
                self.tick()
            }
        } else {
            self.pollTimer?.invalidate()
            self.pollTimer = nil
            self.lastChatPeer = nil
            self.lastTop.removeAll()
        }
    }

    private var tickCount = 0

    private func tick() {
        self.tickCount += 1
        let peerId = Self.chatController()?.chatLocation.peerId?.toInt64()
        if peerId != self.lastChatPeer {
            if self.lastChatPeer != nil {
                self.emit("chatClose")
            }
            self.lastChatPeer = peerId
            if let peerId {
                self.emit("chatOpen", ["peerId": peerId])
            }
        }
        guard self.tickCount % 2 == 0, let context = self.context else { return }
        if self.instances.values.contains(where: { ($0.events["message"] ?? 0) > 0 }) {
            self.pollMessages(context)
        }
    }

    private func pollMessages(_ context: AccountContext) {
        let _ = context.engine.messages.chatList(group: .root, count: 40).start(next: { [weak self] list in
            guard let self else { return }
            var seen: [Int64: Int32] = [:]
            for item in list.items {
                guard let message = item.messages.first else { continue }
                let peerId = Self.peerId(item.id)
                seen[peerId] = message.timestamp
                if self.lastTop[peerId] != message.timestamp {
                    let previous = self.lastTop[peerId]
                    self.lastTop[peerId] = message.timestamp
                    guard previous != nil else { continue }
                    let peer = item.renderedPeer.chatMainPeer ?? item.renderedPeer.peer
                    let media = message.media.first.map { String(describing: type(of: $0)) } ?? ""
                    self.emit("message", [
                        "peerId": peerId,
                        "peerTitle": peer?.debugDisplayTitle ?? "",
                        "messageId": message.id.id,
                        "namespace": message.id.namespace,
                        "text": message.text,
                        "authorId": message.author?.id.toInt64() ?? 0,
                        "timestamp": Int(message.timestamp),
                        "outgoing": !message.flags.contains(.Incoming),
                        "media": media,
                        "threadId": message.threadId ?? 0,
                    ])
                }
            }
            self.lastTop = seen
        })
    }

    private func refreshIdleTimer() {
        let wanted = self.instances.values.contains { $0.awake }
        UIApplication.shared.isIdleTimerDisabled = wanted
    }

    // MARK: - Async calls

    private func newCall(_ script: String) -> Int {
        self.nextCall += 1
        return self.nextCall
    }

    private func finishCall(_ script: String, _ id: Int, _ json: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.callResults[id] = json
            guard let instance = self.instances[script], instance.running else {
                self.callResults.removeValue(forKey: id)
                return
            }
            instance.calling = true
            _ = instance.js.evaluateScript("__callDone(\(id))")
            instance.calling = false
            if let pending = instance.pendingFault {
                instance.pendingFault = nil
                self.fault(script, pending)
            }
            self.callResults.removeValue(forKey: id)
        }
    }

    private static func encode(_ object: Any) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("null".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    private static func messageJSON(_ message: EngineMessage) -> [String: Any] {
        return [
            "id": message.id.id,
            "peerId": message.id.peerId.toInt64(),
            "namespace": message.id.namespace,
            "text": message.text,
            "authorId": message.author?.id.toInt64() ?? 0,
            "authorTitle": message.author?.debugDisplayTitle ?? "",
            "timestamp": Int(message.timestamp),
            "outgoing": !message.flags.contains(.Incoming),
            "threadId": message.threadId ?? 0,
            "media": message.media.first.map { String(describing: type(of: $0)) } ?? "",
        ]
    }

    private static func messageJSON(_ message: Message) -> [String: Any] {
        return [
            "id": message.id.id,
            "peerId": message.id.peerId.toInt64(),
            "namespace": message.id.namespace,
            "text": message.text,
            "authorId": message.author?.id.toInt64() ?? 0,
            "authorTitle": message.author.map { EnginePeer($0).debugDisplayTitle } ?? "",
            "timestamp": Int(message.timestamp),
            "outgoing": !message.flags.contains(.Incoming),
            "threadId": message.threadId ?? 0,
            "media": message.media.first.map { String(describing: type(of: $0)) } ?? "",
        ]
    }

    private static func chatJSON(_ item: EngineChatList.Item) -> [String: Any] {
        let peer = item.renderedPeer.chatMainPeer ?? item.renderedPeer.peer
        var kind = "chat"
        if let peer {
            switch peer {
            case let .user(user): kind = user.botInfo != nil ? "bot" : "user"
            case .legacyGroup: kind = "group"
            case let .channel(channel): kind = { if case .group = channel.info { return "supergroup" } else { return "channel" } }()
            case .community: kind = "community"
            case .secretChat: kind = "secret"
            }
        }
        let pinned: Bool
        if case let .chatList(index) = item.index {
            pinned = index.pinningIndex != nil
        } else {
            pinned = false
        }
        return [
            "id": Self.peerId(item.id),
            "title": peer?.debugDisplayTitle ?? "",
            "username": peer?.addressName ?? "",
            "kind": kind,
            "unread": Int(item.readCounters?.count ?? 0),
            "markedUnread": item.readCounters?.markedUnread ?? false,
            "muted": item.isMuted,
            "pinned": pinned,
            "topMessage": item.messages.first?.text ?? "",
            "timestamp": Int(item.messages.first?.timestamp ?? 0),
        ]
    }

    private static func peerJSON(_ peer: Peer) -> [String: Any] {
        let engine = EnginePeer(peer)
        var kind = "chat"
        switch engine {
        case let .user(user): kind = user.botInfo != nil ? "bot" : "user"
        case .legacyGroup: kind = "group"
        case let .channel(channel): kind = { if case .group = channel.info { return "supergroup" } else { return "channel" } }()
        case .community: kind = "community"
        case .secretChat: kind = "secret"
        }
        var phone = ""
        if case let .user(user) = engine, let value = user.phone {
            phone = value
        }
        return [
            "id": peer.id.toInt64(),
            "title": engine.debugDisplayTitle,
            "username": engine.addressName ?? "",
            "phone": phone,
            "kind": kind,
            "isVerified": engine.isVerified,
            "isPremium": engine.isPremium,
        ]
    }

    private static func messageId(_ peer: Double, _ namespace: Double, _ id: Double) -> MessageId {
        return MessageId(peerId: PeerId(Int64(peer)), namespace: Int32(namespace), id: Int32(id))
    }

    private static func peerId(_ id: EngineChatList.Item.Id) -> Int64 {
        switch id {
        case let .chatList(peerId):
            return peerId.toInt64()
        case let .forum(value):
            return value
        }
    }

    // MARK: - Natives

    private static func storageKey(_ id: String, _ key: String) -> String {
        return "blatomatica.script." + id + "." + key
    }

    static func error(_ text: String) -> NSError {
        return NSError(domain: "Blatomatica.Extensions", code: 1, userInfo: [NSLocalizedDescriptionKey: text])
    }

    // MARK: - Source transform

    /// Strips ESM keywords into a CommonJS-ish wrapper and erases the TypeScript bits JSC does not parse.
    /// Deliberately reuses the desktop rules: relative imports only, `tele` and files in the folder.
    static func transpile(_ source: String, isTypeScript: Bool) -> String {
        var text = source
        if isTypeScript {
            text = eraseTypes(text)
        }
        var exported: [String] = []
        text = replace(text, #"export\s+default\s+"#, "__exports.default = ")
        text = replace(text, #"export\s+\*\s+from\s+['"]([^'"]+)['"]"#, "Object.assign(__exports, __require('$1'))")
        text = replace(text, #"export\s+(async\s+)?function\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "$1function $2", collect: &exported, group: 2)
        text = replace(text, #"export\s+(const|let|var)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "$1 $2", collect: &exported, group: 2)
        text = replace(text, #"export\s+class\s+([A-Za-z_$][A-Za-z0-9_$]*)"#, "class $1", collect: &exported, group: 1)
        if let regex = try? NSRegularExpression(pattern: #"export\s*\{([^}]*)\}"#) {
            let range = NSRange(text.startIndex..., in: text)
            var removed: [NSRange] = []
            for match in regex.matches(in: text, range: range) {
                guard let bodyRange = Range(match.range(at: 1), in: text) else { continue }
                for part in text[bodyRange].split(separator: ",") {
                    let pieces = part.split(separator: " ", omittingEmptySubsequences: true)
                    if pieces.count == 3, pieces[1] == "as" {
                        exported.append("\(pieces[2]) = \(pieces[0])")
                    } else if let name = pieces.first {
                        exported.append("\(name) = \(name)")
                    }
                }
                removed.append(match.range)
            }
            for range in removed.reversed() {
                if let swiftRange = Range(range, in: text) {
                    text.replaceSubrange(swiftRange, with: "")
                }
            }
        }
        text = replace(text, #"import\s+\*\s+as\s+([A-Za-z_$][A-Za-z0-9_$]*)\s+from\s+['"]([^'"]+)['"]"#, "const $1 = __require('$2')")
        text = replace(text, #"import\s+([A-Za-z_$][A-Za-z0-9_$]*)\s+from\s+['"]([^'"]+)['"]"#, "const $1 = __require('$2').default")
        text = replace(text, #"import\s*\{([^}]*)\}\s*from\s+['"]([^'"]+)['"]"#, "const {$1} = __require('$2')")
        text = replace(text, #"import\s+['"]([^'"]+)['"]"#, "__require('$1')")
        if !exported.isEmpty {
            text += "\n" + exported.map { "__exports.\($0);" }.joined(separator: "\n")
        }
        return text
    }

    private static func eraseTypes(_ source: String) -> String {
        var text = source
        text = removeBlocks(text, keyword: "interface")
        text = replace(text, #"(?m)^\s*(export\s+)?(declare\s+)?type\s+[A-Za-z_$][A-Za-z0-9_$]*(<[^>]*>)?\s*=[^;]*;"#, "")
        text = replace(text, #"(?m)^\s*(export\s+)?declare\s+[^;\n]+[;\n]"#, "")
        text = replace(text, #"\breadonly\s+"#, "")
        text = replace(text, #"\b(public|private|protected)\s+"#, "")
        text = replace(text, #"\s+as\s+const\b"#, "")
        text = replace(text, #"\s+as\s+[A-Za-z_$][A-Za-z0-9_$.<>\[\]| ]*"#, "")
        let type = #"(?:[A-Z][A-Za-z0-9_$.]*(?:<[^>]*>)?(?:\[\])?|string|number|boolean|void|any|unknown|never|null|undefined)"#
        text = replace(text, #":\s*"# + type + #"(\s*(?:[=,);{>\n]))"#, "$1")
        text = replace(text, #"\?\s*:\s*"#, ": ")
        text = replace(text, #"([A-Za-z0-9_$\)\]])!\s*([.;,)])"#, "$1$2")
        text = replace(text, #"([A-Za-z0-9_$\)\]])!\."#, "$1.")
        text = replace(text, #"(?<=[A-Za-z0-9_$])<[A-Z][A-Za-z0-9_$. ,]*>(?=\()"#, "")
        return text
    }

    private static func removeBlocks(_ source: String, keyword: String) -> String {
        var text = source
        guard let regex = try? NSRegularExpression(pattern: #"(?m)^\s*(export\s+)?"# + keyword + #"\s+[A-Za-z_$][A-Za-z0-9_$]*(<[^>]*>)?\s*\{?"#) else {
            return text
        }
        while true {
            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, range: range), let swiftRange = Range(match.range, in: text) else {
                return text
            }
            var depth = 0
            var index = swiftRange.upperBound
            var end = swiftRange.upperBound
            var started = false
            while index < text.endIndex {
                let character = text[index]
                if character == "{" {
                    depth += 1
                    started = true
                } else if character == "}" {
                    depth -= 1
                    if depth == 0 && started {
                        end = text.index(after: index)
                        break
                    }
                }
                index = text.index(after: index)
            }
            text.removeSubrange(swiftRange.lowerBound..<end)
        }
    }

    private static func replace(_ source: String, _ pattern: String, _ template: String, collect: inout [String], group: Int) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return source
        }
        let range = NSRange(source.startIndex..., in: source)
        var collected: [String] = []
        for match in regex.matches(in: source, range: range) {
            if match.numberOfRanges > group, let swiftRange = Range(match.range(at: group), in: source) {
                collected.append(String(source[swiftRange]))
            }
        }
        collect.append(contentsOf: collected)
        return regex.stringByReplacingMatches(in: source, range: range, withTemplate: template)
    }

    private static func replace(_ source: String, _ pattern: String, _ template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return source
        }
        let range = NSRange(source.startIndex..., in: source)
        return regex.stringByReplacingMatches(in: source, range: range, withTemplate: template)
    }

    // MARK: - JS glue

    private static let glue = #"""
const __timers = Object.create(null);
let __nextTimer = 1;
function __schedule() {
    let nearest = Infinity;
    for (const id in __timers) nearest = Math.min(nearest, __timers[id].due);
    if (nearest === Infinity) return;
    __arm(Math.max(0, nearest - Date.now()));
}
function __fireDue(now) {
    for (const id in __timers) {
        const timer = __timers[id];
        if (timer.due > now) continue;
        if (timer.once) delete __timers[id];
        else if (timer.step) timer.due = now + timer.step;
        try { timer.fn(); } catch (e) { __log('fault', String(e && e.stack || e)); }
    }
    __schedule();
}
globalThis.setTimeout = (fn, ms) => {
    const id = __nextTimer++;
    __timers[id] = { fn, due: Date.now() + (ms || 0), once: true };
    __schedule();
    return id;
};
globalThis.setInterval = (fn, ms) => {
    const id = __nextTimer++;
    const step = Math.max(1, ms || 1);
    __timers[id] = { fn, due: Date.now() + step, once: false, step };
    __schedule();
    return id;
};
globalThis.clearTimeout = globalThis.clearInterval = id => {
    delete __timers[id];
    __schedule();
};
globalThis.queueMicrotask = fn => setTimeout(fn, 0);

const __console = level => (...parts) => __log(level, parts.map(p => {
    try { return typeof p === 'string' ? p : JSON.stringify(p); } catch { return String(p); }
}).join(' '));
globalThis.console = { log: __console('info'), info: __console('info'), debug: __console('info'), warn: __console('warning'), error: __console('fault') };

const __fetches = Object.create(null);
globalThis.fetch = (url, options) => new Promise((resolve, reject) => {
    globalThis.__statsFetches = (globalThis.__statsFetches || 0) + 1;
    const id = __fetch(String(url));
    if (!id) return reject(new Error('Not an HTTP URL'));
    __fetches[id] = { resolve, reject };
});
function __fetchDone(id) {
    const entry = __fetches[id];
    if (!entry) return;
    delete __fetches[id];
    const status = __fetchStatus(id);
    const error = __fetchError(id);
    if (error && !status) return entry.reject(new Error(error));
    const body = () => __fetchBody(id);
    entry.resolve({ ok: status >= 200 && status < 300, status, text: body, json: () => JSON.parse(body()) });
}

function __need(grant) {
    if (__granted(grant)) return;
    const error = new Error('not-granted: ' + grant);
    error.code = 'not-granted';
    error.grant = grant;
    throw error;
}

const __calls = Object.create(null);
function __call(native, ...args) {
    return new Promise((resolve, reject) => {
        const id = native(...args);
        if (!id) return reject(new Error('call-failed'));
        // A native signal may occasionally never emit (e.g. acting on a message id that no longer exists); time out
        // instead of leaving the whole script await-ing forever.
        const timer = setTimeout(() => {
            if (!__calls[id]) return;
            delete __calls[id];
            reject(new Error('call-timeout'));
        }, 12000);
        __calls[id] = { resolve, reject, timer };
    });
}
function __callDone(id) {
    const entry = __calls[id];
    if (!entry) return;
    delete __calls[id];
    clearTimeout(entry.timer);
    try {
        entry.resolve(JSON.parse(__callResult(id) || 'null'));
    } catch (error) {
        entry.reject(error);
    }
}

const __events = Object.create(null);
function __eventEmit(name, json) {
    let payload = {};
    try { payload = JSON.parse(json); } catch (error) { payload = {}; }
    globalThis.__statsEvents = (globalThis.__statsEvents || 0) + 1;
    for (const handler of (__events[name] || []).slice()) {
        try { handler(payload); } catch (error) { __log('fault', String(error && error.stack || error)); }
    }
}

const __schedules = Object.create(null);
let __nextSchedule = 1;
const __schedulePrefix = 'blatomatica.schedule.';
function __scheduleWrite() {
    __storageSet(__schedulePrefix + 'list', JSON.stringify(Object.keys(__schedules).map(key => ({
        key, due: __schedules[key].due, every: __schedules[key].every, ms: __schedules[key].ms, source: __schedules[key].source,
    }))));
}
function __scheduleArm(key) {
    const item = __schedules[key];
    if (!item) return;
    clearTimeout(item.timer);
    item.timer = setTimeout(() => __scheduleFire(key), Math.max(0, item.due - Date.now()));
}
function __scheduleFire(key) {
    const item = __schedules[key];
    if (!item) return;
    if (item.every) {
        item.due = Date.now() + item.ms;
        __scheduleArm(key);
    } else {
        delete __schedules[key];
    }
    __scheduleWrite();
    try {
        // A live reference keeps closures working; the stored source only covers restores after a reload.
        const fn = item.fn || eval('(' + item.source + ')');
        if (typeof fn === 'function') fn();
    } catch (error) {
        __log('fault', String(error && error.stack || error));
    }
}
function __scheduleAdd(ms, fn, key, every) {
    const id = key ? String(key) : 's' + (__nextSchedule++);
    if (__schedules[id]) clearTimeout(__schedules[id].timer);
    __schedules[id] = { due: Date.now() + Math.max(every ? 1000 : 0, Number(ms) || 0), every: !!every, ms: Math.max(1000, Number(ms) || 0), source: String(fn), fn };
    __scheduleWrite();
    __scheduleArm(id);
    return { key: id, dispose: () => __scheduleClear(id) };
}
function __scheduleClear(key) {
    const item = __schedules[String(key)];
    if (!item) return;
    clearTimeout(item.timer);
    delete __schedules[String(key)];
    __scheduleWrite();
}
function __scheduleRestore() {
    let list = [];
    try { list = JSON.parse(__storageGet(__schedulePrefix + 'list') || '[]'); } catch (error) { list = []; }
    for (const saved of list) {
        if (!saved || !saved.key || !saved.source) continue;
        const ms = Math.max(1000, Number(saved.ms) || 1000);
        const every = !!saved.every;
        let due = Number(saved.due) || Date.now();
        if (due <= Date.now()) due = every ? Date.now() + ms : Date.now();
        __schedules[String(saved.key)] = { due, every, ms, source: String(saved.source) };
        __scheduleArm(String(saved.key));
    }
}
setTimeout(__scheduleRestore, 0);

// Message references arrive either as an object from send/reply ({ peerId, namespace, id }) or as a bare id; the
// cloud-chat namespace is 1, so a bare id must not silently target namespace 0.
function __msgId(value, fallbackNamespace) {
    if (value && typeof value === 'object') {
        const id = Number(value.id);
        return { namespace: Number(value.namespace) || 0, id: Number.isFinite(id) ? id : 0 };
    }
    const id = Number(value);
    return { namespace: Number(fallbackNamespace === undefined ? 0 : fallbackNamespace), id: Number.isFinite(id) ? id : 0 };
}

const tg = {
    log: (...parts) => __log('info', parts.map(String).join(' ')),    storage: {
        get: key => { const value = __storageGet(String(key)); return value === null ? undefined : value; },
        set: (key, value) => __storageSet(String(key), typeof value === 'string' ? value : JSON.stringify(value)),
        remove: key => __storageRemove(String(key)),
        keys: () => __storageKeys(),
        clear: () => __storageClear(),
        onChange: () => ({ dispose() {} }),
    },
    fs: {
        read: path => { __need('fs'); return __fsRead(String(path)); },
        write: (path, text) => { __need('fs'); return __fsWrite(String(path), String(text)); },
        exists: path => { __need('fs'); return __fsExists(String(path)); },
        list: path => { __need('fs'); return __fsList(String(path)); },
        remove: path => { __need('fs'); __fsRemove(String(path)); },
        path: () => { __need('fs'); return __scriptPath(); },
    },
    ghost: {
        all: () => { __need('ghost'); return JSON.parse(__ghostAll()); },
        set: (key, value) => { __need('ghost'); __ghostSet(String(key), !!value); },
        onChange: () => ({ dispose() {} }),
    },
    chatList: {
        storiesHidden: () => { __need('ui'); return __chatListStoriesHidden(); },
        setStoriesHidden: hidden => { __need('ui'); __chatListStories(!!hidden); },
    },
    events: {
        on: (name, fn) => {
            __need('chat');
            name = String(name);
            if (typeof fn !== 'function') return { dispose() {} };
            (__events[name] || (__events[name] = [])).push(fn);
            __eventOn(name);
            let active = true;
            return {
                dispose: () => {
                    if (!active) return;
                    active = false;
                    const list = __events[name] || [];
                    const index = list.indexOf(fn);
                    if (index >= 0) list.splice(index, 1);
                    __eventOff(name);
                },
            };
        },
        once: (name, fn) => {
            const handle = tg.events.on(name, payload => { handle.dispose(); fn(payload); });
            return handle;
        },
    },
    chat: {
        current: () => { __need('chat'); try { return JSON.parse(__chatCurrent()); } catch (error) { return null; } },
        open: peerId => { __need('chat'); __chatOpen(Number(peerId)); },
        input: () => { __need('chat'); return __chatInput(); },
        setInput: text => { __need('chat'); __chatSetInput(String(text)); },
        list: (count = 50) => { __need('chat'); return __call(__chatList, Number(count)); },
        search: (query, limit = 30) => { __need('chat'); return __call(__chatSearch, String(query), Number(limit)); },
        send: (peerId, text, options = {}) => {
            __need('chat');
            const r = options.replyTo ? __msgId(options.replyTo) : { namespace: 0, id: 0 };
            return __call(__chatSend, Number(peerId), String(text), Number(r.namespace), Number(r.id), !!options.silent);
        },
        reply: (peerId, messageId, text, options = {}) => {
            __need('chat');
            const r = __msgId(messageId);
            return __call(__chatSend, Number(peerId), String(text), Number(r.namespace), Number(r.id), !!options.silent);
        },
        edit: (peerId, messageId, text) => {
            __need('chat');
            const m = __msgId(messageId);
            return __call(__chatEdit, Number(peerId), Number(m.namespace), Number(m.id), String(text));
        },
        delete: (peerId, messageIds) => {
            __need('chat');
            return __call(__chatDelete, Number(peerId), (messageIds || []).map(__msgId).map(m => Number(m.id)), (messageIds || []).map(__msgId).map(m => Number(m.namespace)));
        },
        forward: (sourcePeerId, messageIds, targetPeerId) => {
            __need('chat');
            const m = (messageIds || []).map(__msgId);
            return __call(__chatForward, Number(sourcePeerId), m.map(x => Number(x.id)), m.map(x => Number(x.namespace)), Number(targetPeerId));
        },
        pin: (peerId, messageId, unpin = false) => { __need('chat'); const m = __msgId(messageId); __chatPin(Number(peerId), Number(m.namespace), Number(m.id), !!unpin); },
        react: (peerId, messageId, emoji) => { __need('chat'); const m = __msgId(messageId); __chatReact(Number(peerId), Number(m.namespace), Number(m.id), String(emoji || ''), !emoji); },
    },
    peers: {
        get: peerId => { __need('chat'); return __call(__peerGet, Number(peerId)); },
        me: () => { __need('chat'); return __call(__peerMe); },
        folders: () => { __need('chat'); return __call(__folders); },
    },
    options: {        get: key => { __need('options'); const value = __optionsGet(String(key)); return value === null ? undefined : { value }; },
        set: (key, value) => { __need('options'); __optionsSet(String(key), String(value)); },
        keys: () => { __need('options'); return __optionsKeys(); },
        onChange: () => ({ dispose() {} }),
    },
    system: {
        sound: name => { __need('system'); __systemSound(String(name || 'done')); },
        vibrate: () => { __need('system'); __systemVibrate(); },
        clipboard: {
            get: () => { __need('system'); return __clipboardGet(); },
            set: text => { __need('system'); __clipboardSet(String(text)); },
        },
        battery: () => { __need('system'); try { return JSON.parse(__battery()); } catch (error) { return { level: 1, state: 'unknown', low: false }; } },
        memory: () => { __need('system'); try { return JSON.parse(__memory()); } catch (error) { return { used: 0, total: 0 }; } },
        open: url => { __need('system'); __openURL(String(url)); },
        notify: (title, body, delay) => { __need('system'); return __call(__notify, String(title || ''), String(body || ''), Number(delay || 0)); },
        share: text => { __need('system'); __share(String(text)); },
        keepAwake: value => { __need('system'); __keepAwake(!!value); },
        brightness: () => { __need('system'); return __brightness(); },
        setBrightness: value => { __need('system'); __setBrightness(Number(value)); },
        shortcuts: list => { __need('system'); __shortcuts(JSON.stringify(list || [])); },
    },
    app: {
        window: { setTitle: () => {}, getTitle: () => '' },
        get version() { return 'Blatomatica iOS'; },
    },
    ui: (() => {
        const props = (a, b) => {
            if (typeof a === 'string') return { ...(b || {}), text: a };
            if (a && typeof a === 'object') return { ...a, ...(b || {}) };
            return { ...(b || {}) };
        };
        const make = (kind, a, b) => {
            __need('ui');
            const options = props(a, b);
            if (kind === 'toggle' || kind === 'slider' || kind === 'checkbox') {
                if (typeof a === 'string' && options.label === undefined) options.label = a;
                if (options.text !== undefined && options.label === undefined) { options.label = options.text; delete options.text; }
            }
            if (kind === 'panel' && options.title === undefined && options.text !== undefined) {
                options.title = options.text;
                delete options.text;
            }
            return __uiCreate(kind, options);
        };
        const dock = zone => (a, b) => {
            const base = (a && typeof a === 'object') ? a : (b || {});
            const title = typeof a === 'string' ? a : undefined;
            return make('panel', { zone, draggable: zone === 'free', ...(title ? { title } : {}), ...base });
        };
        const json = (text, fallback) => {
            try { return JSON.parse(text); } catch (error) { return fallback; }
        };

        const ui = {
            // Screen, theme and low level access.
            screen: () => { __need('ui'); return json(__uiSize(), { width: 0, height: 0, top: 0, bottom: 0 }); },
            palette: () => { __need('ui'); return json(__uiPalette(), {}); },
            node: (kind, a, b) => make(kind, a, b),
            create: options => make((options && options.type) || 'view', options),

            // Containers.
            panel: (a, b) => make('panel', a, b),
            top: dock('top'),
            bottom: dock('bottom'),
            center: dock('center'),
            left: dock('left'),
            right: dock('right'),
            floating: dock('free'),
            card: (a, b) => make('card', a, b),
            column: (a, b) => make('column', a, b),
            row: (a, b) => make('row', a, b),
            stack: (a, b) => make((a && a.axis === 'row') ? 'row' : 'column', a, b),
            view: (a, b) => make('view', a, b),
            scroll: (a, b) => make('scroll', a, b),
            tabs: (items, options) => make('tabs', { ...(options || {}), items: items || [] }),

            // Text.
            label: (a, b) => make('label', a, b),
            title: (a, b) => make('title', a, b),
            caption: (a, b) => make('caption', a, b),
            badge: (a, b) => make('badge', a, b),
            chip: (a, b) => make('chip', a, b),

            // Controls.
            button: (a, b) => make('button', a, b),
            icon: (a, b) => (a && typeof a === 'object') ? make('icon', a) : make('icon', { ...(b || {}), symbol: a }),
            toggle: (a, b) => make('toggle', a, b),
            checkbox: (a, b) => make('checkbox', a, b),
            slider: (a, b) => make('slider', a, b),
            field: (a, b) => make('field', a, b),
            segmented: (items, options) => make('segmented', { ...(options || {}), items: items || [] }),

            // Media and layout.
            image: (a, b) => (a && typeof a === 'object') ? make('image', a) : make('image', { ...(b || {}), src: a }),
            divider: options => make('divider', options),
            spacer: options => make('spacer', options),
            progress: (value, options) => make('progress', { ...(options || {}), progress: value }),

            // Editing after creation.
            set: (handle, patch) => { __need('ui'); __uiSet(handle, patch || {}); },
            update: (handle, patch) => { __need('ui'); __uiSet(handle, patch || {}); },
            remove: handle => { __need('ui'); __uiRemove(handle); },
            clear: () => { __need('ui'); __uiClear(); },
            add: (parent, ...children) => {
                __need('ui');
                for (const child of children.flat()) __uiReparent(child, parent);
                return parent;
            },
            on: (handle, event, fn) => { __need('ui'); __uiOn(handle, String(event), fn); return { dispose: () => __uiOn(handle, String(event), null) }; },
            value: handle => { __need('ui'); return __uiValue(handle); },
            setValue: (handle, value) => { __need('ui'); __uiSetValue(handle, value); },
            get: handle => {
                __need('ui');
                const frame = json(__uiFrame(handle), { x: 0, y: 0, width: 0, height: 0 });
                const parts = String(__uiDescribe(handle) || '').split('|');
                return { frame, type: parts[0], text: parts[2], hidden: parts[3] === 'hidden=true', alpha: Number(String(parts[4] || '').replace('alpha=', '')), value: __uiValue(handle) };
            },

            // Visibility, geometry, animation.
            hide: (handle, hidden = true) => { __need('ui'); __uiHide(handle, hidden !== false); },
            show: handle => { __need('ui'); __uiHide(handle, false); },
            alpha: (handle, value) => { __need('ui'); __uiAlpha(handle, Number(value)); },
            textOf: (handle, value) => { __need('ui'); __uiText(handle, String(value)); },
            text: (a, b) => (typeof a === 'number' && (typeof b === 'string' || typeof b === 'number')) ? ui.textOf(a, b) : make('label', a, b),
            background: (handle, value) => { __need('ui'); __uiBackground(handle, value === undefined || value === null ? null : String(value)); },
            bgColor: handle => { __need('ui'); return __uiBg(handle); },
            tap: handle => { __need('ui'); __uiTap(handle); },
            setFrame: (handle, rect) => { __need('ui'); __uiSetFrame(handle, rect || {}); },
            frame: handle => { __need('ui'); return json(__uiFrame(handle), { x: 0, y: 0, width: 0, height: 0 }); },
            measure: handle => { __need('ui'); return json(__uiMeasure(handle), { width: 0, height: 0 }); },
            describe: handle => { __need('ui'); return __uiDescribe(handle); },
            parent: handle => { __need('ui'); return __uiParent(handle); },
            texts: () => { __need('ui'); return json(__uiTexts(), []); },
            animate: (handle, options, ms) => { __need('ui'); __uiAnimate(handle, options || {}, Number(ms === undefined ? 250 : ms) / 1000); },
            attach: () => { __need('ui'); __uiAttach(); },
            toast: (text, ms) => { __need('ui'); __uiToast(String(text), Number(ms === undefined ? 1800 : ms)); },
            query: name => { __need('ui'); globalThis.__statsFinds = (globalThis.__statsFinds || 0) + 1; return Array.from(__uiFind({ id: String(name) })); },
            watch: (query, callback, interval) => {
                __need('ui');
                let handle = 0;
                let seen = '';
                const poll = () => {
                    const list = Array.from(typeof query === 'string' ? ui.query(query) : __uiFind(query || {}));
                    const signature = list.join(',');
                    if (signature !== seen) {
                        seen = signature;
                        callback(list);
                    }
                };
                poll();
                handle = setInterval(poll, Number(interval) || 800);
                return { dispose: () => clearInterval(handle) };
            },

            // Live app views.
            find: query => { __need('ui'); globalThis.__statsFinds = (globalThis.__statsFinds || 0) + 1; return __uiFind(query || {}); },
            findOne: query => { __need('ui'); globalThis.__statsFinds = (globalThis.__statsFinds || 0) + 1; const list = __uiFind(query || {}); return list.length ? list[0] : 0; },
            waitFor: (query, timeout) => new Promise(resolve => {
                __need('ui');
                const started = Date.now();
                const limit = timeout === undefined ? 10000 : timeout;
                const poll = () => {
                    const list = __uiFind(query || {});
                    if (list.length) return resolve(list);
                    if (Date.now() - started >= limit) return resolve([]);
                    setTimeout(poll, 250);
                };
                poll();
            }),

            // Stored binding: value and storage stay in sync in both directions.
            bind: (handle, key) => {
                __need('ui');
                const stored = tg.storage.get(key);
                if (stored !== undefined) __uiSetValue(handle, stored);
                __uiOn(handle, 'change', value => tg.storage.set(key, value));
                return { dispose: () => __uiOn(handle, 'change', null) };
            },

            header: text => ({ kind: 'header', text }),
            check: options => ({ kind: 'check', ...options }),
            input: options => ({ kind: 'input', ...options }),
            settingsPage: options => ({ ...options, invalidate() {} }),
        };
        return ui;
    })(),
    registerSettings: page => { globalThis.__settingsPage = page; },
    onUnload: fn => { __onUnload(fn); return { dispose() {} }; },
    interceptRpc: () => ({ dispose() {} }),
    interceptUpdate: () => ({ dispose() {} }),
    interceptLink: () => ({ dispose() {} }),
    interceptNotification: () => ({ dispose() {} }),
    onUpdate: () => ({ dispose() {} }),
    registerQuickAction: () => ({ dispose() {} }),
    registerButton: () => ({ dispose() {} }),
    registerShortcut: () => ({ dispose() {} }),
    schedule: {
        after: (ms, fn, key) => __scheduleAdd(ms, fn, key, false),
        every: (ms, fn, key) => __scheduleAdd(ms, fn, key, true),
        clear: key => __scheduleClear(key),
        list: () => Object.keys(__schedules).map(key => ({ key, due: __schedules[key].due, every: __schedules[key].every })),
    },
    stats: () => ({
        events: globalThis.__statsEvents || 0,
        finds: globalThis.__statsFinds || 0,
        fetches: globalThis.__statsFetches || 0,
    }),
};
globalThis.tg = tg;
globalThis.defineScript = definition => { globalThis.__definition = definition; return definition; };
globalThis.TeleError = class TeleError extends Error {
    constructor(code, message, grant) { super(message || code); this.name = 'TeleError'; this.code = code; this.grant = grant; }
};
globalThis.RpcError = class RpcError extends Error {
    constructor(code, type) { super(type); this.name = 'RpcError'; this.code = code; this.type = type; }
};
"""#
}
