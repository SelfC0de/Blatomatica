import Foundation
import UIKit

/// One script in the Extensions folder. The folder follows the desktop rules: `.js`/`.mjs`/`.ts`/`.mts` files and
/// folders with an `index.js`/`index.ts`; names starting with `_` or `.` are helpers and stay hidden.
struct ExtensionScript: Equatable {
    let id: String
    let entry: URL
    let root: URL
    let isFolder: Bool
    let code: String
    let name: String
    let version: String
    let description: String
    let author: String
    let homepage: String
    let grants: [String]
    let size: Int
    let modified: Date
    let broken: String?

    var isLinkInstalled: Bool {
        return ExtensionStore.shared.source(for: self.id) != nil
    }
}

struct ExtensionSource: Codable, Equatable {
    var url: String
    var etag: String
    var latest: String
}

enum ExtensionInstallResult {
    case installed(String)
    case exists(String)
    case failed(String)
}

/// The Extensions folder, its state file and the per-script file area. State mirrors the desktop
/// `tele_scripts.json`: enabled ids, granted permissions and download sources. Nothing lives in a database.
final class ExtensionStore {
    static let shared = ExtensionStore()

    private struct State: Codable {
        var enabled: [String] = []
        var granted: [String: [String]] = [:]
        var sources: [String: ExtensionSource] = [:]
        var seeded = false
    }

    private let fileManager = FileManager.default
    private let base: URL
    let directory: URL
    let trash: URL
    let apiDirectory: URL
    let stateURL: URL
    private var state: State

    private init() {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.base = documents.appendingPathComponent("Blatomatica", isDirectory: true)
        self.directory = self.base.appendingPathComponent("Extensions", isDirectory: true)
        self.trash = self.base.appendingPathComponent("Trash", isDirectory: true)
        self.apiDirectory = self.base.appendingPathComponent("api", isDirectory: true)
        self.stateURL = self.base.appendingPathComponent("scripts.json")
        try? self.fileManager.createDirectory(at: self.directory, withIntermediateDirectories: true)
        try? self.fileManager.createDirectory(at: self.trash, withIntermediateDirectories: true)
        try? self.fileManager.createDirectory(at: self.apiDirectory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: self.stateURL), let decoded = try? JSONDecoder().decode(State.self, from: data) {
            self.state = decoded
        } else {
            self.state = State()
        }
        if !self.state.seeded {
            self.state.seeded = true
            self.seedSamples()
            self.save()
        }
    }

    // MARK: - Scanning

    func scripts() -> [ExtensionScript] {
        guard let entries = try? self.fileManager.contentsOfDirectory(at: self.directory, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var result: [ExtensionScript] = []
        for url in entries.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
            let id = url.lastPathComponent
            if id.hasPrefix("_") || id.hasPrefix(".") || id == "node_modules" {
                continue
            }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? url.hasDirectoryPath
            if isDirectory {
                let entry = ["index.ts", "index.js"].map { url.appendingPathComponent($0) }.first { self.fileManager.fileExists(atPath: $0.path) }
                guard let entry else {
                    continue
                }
                let meta = self.peek(entry: entry, id: id, isFolder: true)
                result.append(meta)
            } else if self.isScriptFile(id) {
                result.append(self.peek(entry: url, id: id, isFolder: false))
            }
        }
        return result
    }

    func script(id: String) -> ExtensionScript? {
        return self.scripts().first { $0.id == id }
    }

    private func isScriptFile(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasSuffix(".d.ts") || lower.hasSuffix(".d.mts") {
            return false
        }
        return lower.hasSuffix(".js") || lower.hasSuffix(".mjs") || lower.hasSuffix(".ts") || lower.hasSuffix(".mts")
    }

    /// Reads only the manifest literal, so listing never executes a script.
    private func peek(entry: URL, id: String, isFolder: Bool) -> ExtensionScript {
        let attributes = try? self.fileManager.attributesOfItem(atPath: entry.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        let modified = (attributes?[.modificationDate] as? Date) ?? Date()
        let head: String
        var broken: String?
        if let handle = try? FileHandle(forReadingFrom: entry) {
            let data = handle.readData(ofLength: 8192)
            try? handle.close()
            head = String(decoding: data, as: UTF8.self)
        } else {
            head = ""
            broken = "Can't read the file."
        }
        let manifest = self.manifest(in: head)
        // The in-app editor keeps its fields in leading comments so they also survive a copy out of the folder.
        var overrideName: String?
        var overrideGrants: [String]?
        for line in head.split(separator: "\n", omittingEmptySubsequences: false).prefix(12) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("// name:") {
                overrideName = trimmed.dropFirst("// name:".count).trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("// grants:") {
                let list = trimmed.dropFirst("// grants:".count)
                overrideGrants = list.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            }
        }
        return ExtensionScript(
            id: id,
            entry: entry,
            root: isFolder ? entry.deletingLastPathComponent() : self.directory,
            isFolder: isFolder,
            code: head,
            name: overrideName.flatMap { $0.isEmpty ? nil : $0 } ?? manifest.name ?? (id as NSString).deletingPathExtension,
            version: manifest.version ?? "",
            description: manifest.description ?? "",
            author: manifest.author ?? "",
            homepage: manifest.homepage ?? "",
            grants: overrideGrants ?? manifest.grants,
            size: size,
            modified: modified,
            broken: broken
        )
    }

    private struct Manifest {
        var name: String?
        var version: String?
        var description: String?
        var author: String?
        var homepage: String?
        var grants: [String] = []
    }

    private func manifest(in text: String) -> Manifest {
        var manifest = Manifest()
        guard let start = text.range(of: "defineScript(") else {
            return manifest
        }
        let body = String(text[start.upperBound...].prefix(4096))
        func literal(_ key: String) -> String? {
            let patterns = ["\(key):", "\"\(key)\":"]
            for pattern in patterns {
                guard let range = body.range(of: pattern) else {
                    continue
                }
                var rest = body[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
                guard let quote = rest.first, quote == "'" || quote == "\"" || quote == "`" else {
                    continue
                }
                rest = rest.dropFirst()
                var value = ""
                for character in rest {
                    if character == quote {
                        return value
                    } else if character == "\n" && quote != "`" {
                        break
                    }
                    value.append(character)
                }
            }
            return nil
        }
        manifest.name = literal("name")
        manifest.version = literal("version")
        manifest.description = literal("description")
        manifest.author = literal("author")
        manifest.homepage = literal("homepage")
        if let range = body.range(of: "grants:") {
            let rest = body[range.upperBound...]
            if let open = rest.firstIndex(of: "["), let close = rest[open...].firstIndex(of: "]") {
                let list = String(rest[rest.index(after: open)..<close])
                if let regex = try? NSRegularExpression(pattern: "['\"]([A-Za-z0-9_.:-]+)['\"]") {
                    let range = NSRange(list.startIndex..., in: list)
                    manifest.grants = regex.matches(in: list, range: range).compactMap { match in
                        guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: list) else {
                            return nil
                        }
                        return String(list[range])
                    }
                }
            }
        }
        return manifest
    }

    // MARK: - State

    var enabled: Set<String> {
        get {
            return Set(self.state.enabled)
        }
        set {
            self.state.enabled = Array(newValue).sorted()
            self.save()
        }
    }

    func isEnabled(_ id: String) -> Bool {
        return self.state.enabled.contains(id)
    }

    func setEnabled(_ on: Bool, id: String) {
        if on {
            if !self.state.enabled.contains(id) {
                self.state.enabled.append(id)
            }
        } else {
            self.state.enabled.removeAll { $0 == id }
        }
        self.save()
    }

    func granted(_ id: String) -> [String] {
        return self.state.granted[id] ?? []
    }

    func setGranted(_ grants: [String], id: String) {
        self.state.granted[id] = grants
        self.save()
    }

    func revoke(_ grant: String, id: String) {
        self.state.granted[id] = self.state.granted[id]?.filter { $0 != grant }
        self.save()
    }

    func covers(_ grants: [String], id: String) -> Bool {
        let granted = Set(self.granted(id))
        return grants.allSatisfy { granted.contains($0) }
    }

    func source(for id: String) -> ExtensionSource? {
        return self.state.sources[id]
    }

    func setSource(_ source: ExtensionSource?, id: String) {
        if let source {
            self.state.sources[id] = source
        } else {
            self.state.sources.removeValue(forKey: id)
        }
        self.save()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(self.state) else {
            return
        }
        try? data.write(to: self.stateURL, options: [.atomic])
    }

    // MARK: - File area and storage

    func area(id: String) -> URL {
        let url = self.base.appendingPathComponent("Script Data", isDirectory: true).appendingPathComponent(id, isDirectory: true)
        try? self.fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func deleteArea(id: String) {
        try? self.fileManager.removeItem(at: self.area(id: id))
    }

    // MARK: - Install and delete

    static func validFileName(_ name: String) -> String? {
        let base = (name as NSString).lastPathComponent
        let lower = base.lowercased()
        guard lower.hasSuffix(".js") || lower.hasSuffix(".mjs") || lower.hasSuffix(".ts") || lower.hasSuffix(".mts") else {
            return nil
        }
        if base.isEmpty || base.hasPrefix(".") || base.hasPrefix("_") {
            return nil
        }
        return base
    }

    /// Installs bytes under `name`. A new script always stays off; an update restarts the script instead.
    func install(name: String, data: Data, source: String?, etag: String?) -> ExtensionInstallResult {
        guard let fileName = Self.validFileName(name) else {
            return .failed("A script is a .js, .mjs, .ts or .mts file.")
        }
        let target = self.directory.appendingPathComponent(fileName)
        if self.fileManager.fileExists(atPath: target.path) {
            return .exists(fileName)
        }
        do {
            try data.write(to: target, options: [.atomic])
        } catch {
            return .failed("Can't write \(fileName): \(error.localizedDescription)")
        }
        if let source {
            let version = self.manifest(in: String(decoding: data, as: UTF8.self)).version ?? ""
            self.setSource(ExtensionSource(url: source, etag: etag ?? "", latest: version), id: fileName)
        }
        return .installed(fileName)
    }

    func replace(id: String, data: Data) -> String? {
        do {
            try data.write(to: self.directory.appendingPathComponent(id), options: [.atomic])
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Writes an update over an existing file or folder entry.
    @discardableResult
    func installReplacing(id: String, name: String, data: Data) -> String? {
        guard let script = self.script(id: id) else {
            return "The script is gone."
        }
        if script.isFolder {
            do {
                try data.write(to: script.entry, options: [.atomic])
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        return self.replace(id: script.id, data: data)
    }

    func manifestVersion(_ code: String) -> String {
        return self.manifest(in: String(code.prefix(8192))).version ?? ""
    }

    /// Moves the script to Trash first, so a delete can be undone from Files until Trash is emptied.
    @discardableResult
    func remove(id: String) -> String? {
        let url = self.directory.appendingPathComponent(id)
        let stamp = Int(Date().timeIntervalSince1970)
        let target = self.trash.appendingPathComponent("\(stamp)-\(id)")
        do {
            try self.fileManager.moveItem(at: url, to: target)
        } catch {
            return error.localizedDescription
        }
        self.setEnabled(false, id: id)
        self.state.granted.removeValue(forKey: id)
        self.state.sources.removeValue(forKey: id)
        self.save()
        return nil
    }

    func code(id: String) -> String? {
        guard let script = self.script(id: id) else {
            return nil
        }
        return try? String(contentsOf: script.entry, encoding: .utf8)
    }

    /// An optional user-editable JS file loaded into every script before its own code. It can extend `tg` with new
    /// helpers using the built-in native bridge, so adding an API does not need an app rebuild.
    func apiGlue() -> String? {
        let url = self.apiDirectory.appendingPathComponent("glue.js")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        return String(text.prefix(256 * 1024))
    }

    /// Creates a new script skeleton and returns its id. The caller opens it in the editor; it stays off until enabled.
    func create() -> String? {
        let base = "script"
        var name = "\(base).js"
        var index = 2
        while self.fileManager.fileExists(atPath: self.directory.appendingPathComponent(name).path) {
            name = "\(base)-\(index).js"
            index += 1
        }
        let body = """
        // name: New script
        // grants:
        export default defineScript({
          name: 'New script',
          setup(tg) {
            tg.log('hello from a new script');
          },
        });

        """
        do {
            try body.write(to: self.directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return name
    }

    func save(id: String, name: String, code: String, grants: [String]) -> String? {
        guard let script = self.script(id: id) else {
            return "The script is gone."
        }
        var stripped = code
        var lines = stripped.split(separator: "\n", omittingEmptySubsequences: false)
        while let first = lines.first, first.hasPrefix("// name:") || first.hasPrefix("// grants:") {
            lines.removeFirst()
        }
        stripped = lines.joined(separator: "\n")
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanGrants = grants.joined(separator: ", ")
        let body = "// name: \(cleanName)\n// grants: \(cleanGrants)\n\(stripped)\n"
        if script.isFolder {
            let entry = script.entry
            do {
                try body.write(to: entry, atomically: true, encoding: .utf8)
            } catch {
                return error.localizedDescription
            }
        } else {
            if let error = self.replace(id: script.id, data: Data(body.utf8)) {
                return error
            }
        }
        self.state.granted[id] = grants
        self.save()
        return nil
    }

    func seedSamples() {
        let samples: [(String, String)] = [
            ("blatomatica-ghost.js", """
// name: Ghost switches
// Shows how a script reads and changes the same switches as the Ghost tab.
export default defineScript({
  name: 'Ghost switches',
  description: 'Turns typing off on start and restores the title on unload.',
  version: '1.0.0',
  grants: ['ghost'],
  setup(tg) {
    tg.ghost.set('typing', true);
    tg.log('typing is off');
    return () => tg.log('stopped');
  },
});
"""),
            ("clock.js", """
// name: Clock
// A draggable clock panel: the smallest useful `tg.ui` example.
export default defineScript({
  name: 'Clock',
  description: 'Shows the time in a floating panel. Drag the header to move it.',
  version: '2.0.0',
  grants: ['ui'],
  setup(tg) {
    const time = () => new Date().toTimeString().slice(0, 8);
    const panel = tg.ui.panel({ zone: 'top-left', title: 'Clock', draggable: true, width: 150 });
    const label = tg.ui.title(time(), { font: 'mono', fontSize: 32, align: 'center' });
    tg.ui.add(panel, label);
    const timer = setInterval(() => tg.ui.set(label, { text: time() }), 1000);
    return () => {
      clearInterval(timer);
      tg.ui.clear();
    };
  },
});
"""),
            ("Demo Panel.js", """
// name: Demo Panel
// Every widget the UI API can draw, wired to a log so the events are visible.
export default defineScript({
  name: 'Demo Panel',
  description: 'A tour of the widget set: tabs, sliders, toggles, fields, chips.',
  version: '1.0.0',
  grants: ['ui'],
  setup(tg) {
    const panel = tg.ui.panel({ title: 'Demo', zone: 'bottom' });

    // Anything with `onChange` gets the current value.
    const sound = tg.ui.toggle('Sound', { value: true, onChange: v => tg.log('sound', v) });
    const level = tg.ui.slider('Level', { min: 0, max: 100, value: 40, onChange: v => tg.log('level', Math.round(v)) });
    const agree = tg.ui.checkbox('Remember choice', { onChange: v => tg.log('remember', v) });
    const name = tg.ui.field('', { placeholder: 'Your name', onSubmit: v => tg.log('name', v) });
    const mode = tg.ui.segmented(['Light', 'Dark', 'Auto'], { onChange: i => tg.log('mode', i) });

    const paragraph = tg.ui.text('A long paragraph wraps on its own and never pushes the panel past the screen edge.', { color: 'secondary' });
    const badges = tg.ui.row({ children: [tg.ui.badge('new'), tg.ui.chip('chip', { onChange: () => tg.log('chip') }), tg.ui.spacer()] });
    const action = tg.ui.button('Primary action', { onTap: () => tg.log('action') });

    // Widgets are made first, then dropped into tab pages through `children`.
    const tabs = tg.ui.tabs([
      { title: 'Controls', children: [sound, level, agree] },
      { title: 'Input', children: [name, mode] },
      { title: 'More', children: [paragraph, badges, tg.ui.progress(0.4), tg.ui.divider(), tg.ui.image('sf:sparkles', { height: 42 }), action] },
    ]);

    tg.ui.add(panel, tabs, tg.ui.caption('Tabs keep long panels short.'));
    return () => tg.ui.clear();
  },
});
"""),
            ("Hide History.js", """
// name: Hide History
// Hides the story circles above the chat list and keeps them hidden when the header rebuilds.
export default defineScript({
  name: 'Hide History',
  description: 'Hides the stories strip above the chat list.',
  version: '3.0.1',
  grants: ['ui'],
  setup(tg) {
    let stopped = false;
    const hide = () => {
      if (stopped) return;
      tg.chatList.setStoriesHidden(true);
      for (const handle of tg.ui.find({ class: 'StoryPeerListComponent', max: 20 })) {
        tg.ui.hide(handle);
      }
    };
    hide();
    const timer = setInterval(hide, 2000);
    return () => {
      stopped = true;
      clearInterval(timer);
      for (const handle of tg.ui.find({ class: 'StoryPeerListComponent', max: 20 })) {
        tg.ui.show(handle);
      }
      tg.chatList.setStoriesHidden(false);
    };
  },
});
""")
        ]
        for (name, code) in samples {
            let url = self.directory.appendingPathComponent(name)
            if !self.fileManager.fileExists(atPath: url.path) {
                try? code.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        let glue = self.apiDirectory.appendingPathComponent("glue.js")
        if !self.fileManager.fileExists(atPath: glue.path) {
            let code = """
            // Optional API helpers, loaded into every script before its own code.
            // Everything here is plain JS over the built-in tg.* bridge, so new helpers need no app rebuild.
            // Restart a script (or save it) to pick up changes.
            //
            // tg.ui draws over the app (grant "ui"). Panels size themselves to their content, respect the safe
            // area and only take touches inside themselves.
            //
            // Panels:      tg.ui.panel({ title, zone, draggable })   zone: top / top-left / top-right / bottom /
            //              left / right / center / fill / free. Shortcuts: tg.ui.top / bottom / center / left /
            //              right / floating.
            // Containers:  tg.ui.card / column / row / scroll / tabs([{ title, children }])
            // Text:        tg.ui.text / label / title / caption / badge / chip
            // Controls:    tg.ui.button / icon / toggle / checkbox / slider / field / segmented([...])
            // Layout:      tg.ui.image('sf:star', opts) / divider / spacer / progress(0.4)
            //
            // Creation returns a handle. Patch it with tg.ui.set(handle, { ... }), attach events with
            // tg.ui.on(handle, 'tap'|'change'|'input'|'submit', fn) or inline `onTap`/`onChange` options,
            // read/write values with tg.ui.value / setValue (or tg.ui.bind(handle, 'storage.key')).
            // Colours accept #rrggbb, #rrggbbaa or tokens: text, secondary, accent, background, card,
            // separator, danger. tg.ui.palette() returns the live theme.
            //
            // Live app views: tg.ui.find({ class, id, text, max }) / findOne / waitFor; describe / frame /
            // measure; hide / show / alpha; textOf / background; tap / setFrame. tg.ui.clear() removes
            // everything the script created.
            // tg.chatList.setStoriesHidden(true|false) collapses the stories strip for real.
            //
            // Full reference: docs/extension-ui.md in the repository.

            // tg.net.getText(url) -> Promise<string>
            tg.net = {
              getText: async url => (await fetch(url)).text(),
            };
            """
            try? code.write(to: glue, atomically: true, encoding: .utf8)
        }
    }
}
