import AudioToolbox
import Darwin
import Foundation
import JavaScriptCore
import TelegramCore
import AccountContext
import Postbox
import SwiftSignalKit
import UIKit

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

        init(id: String, entry: URL, root: URL, js: JSContext) {
            self.id = id
            self.entry = entry
            self.root = root
            self.currentURL = entry
            self.js = js
        }
    }

    weak var context: AccountContext?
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
        instance.modules.removeAll()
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
    }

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
    __timers[id] = { fn, due: Date.now() + Math.max(1, ms || 1), once: false };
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

const tg = {
    log: (...parts) => __log('info', parts.map(String).join(' ')),
    storage: {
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

            // Live app views.
            find: query => { __need('ui'); return __uiFind(query || {}); },
            findOne: query => { __need('ui'); const list = __uiFind(query || {}); return list.length ? list[0] : 0; },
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
    schedule: () => ({ dispose() {} }),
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
