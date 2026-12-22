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
        var samples: Int?
    }

    private let fileManager = FileManager.default
    private let base: URL
    let directory: URL
    let trash: URL
    let apiDirectory: URL
    let stateURL: URL
    private var state: State

    private struct PeekKey: Hashable {
        let path: String
        let size: Int
        let modified: TimeInterval
    }

    private var peekCache: [PeekKey: ExtensionScript] = [:]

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
        if !self.state.seeded || (self.state.samples ?? 0) < 3 {
            self.state.seeded = true
            self.state.samples = 3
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
        // The folder watcher rescans every 1.5 s; the first 8 KB are re-read only when the file changed.
        let key = PeekKey(path: entry.path, size: size, modified: modified.timeIntervalSince1970)
        if let cached = self.peekCache[key] {
            return cached
        }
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
        let script = ExtensionScript(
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
        if self.peekCache.count > 256 {
            self.peekCache.removeAll()
        }
        self.peekCache[key] = script
        return script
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
            // The key must stand on its own: "name:" must not match "filename:" or "iconName:".
            let escaped = NSRegularExpression.escapedPattern(for: key)
            guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_$])(?:\"\(escaped)\"|'\(escaped)'|\(escaped))\\s*:") else {
                return nil
            }
            let fullRange = NSRange(location: 0, length: (body as NSString).length)
            guard let match = regex.firstMatch(in: body, range: fullRange), let range = Range(match.range, in: body) else {
                return nil
            }
            var rest = body[range.upperBound...].drop(while: { $0 == " " || $0 == "\t" || $0 == "\n" })
            guard let quote = rest.first, quote == "'" || quote == "\"" || quote == "`" else {
                return nil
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
"""),
            ("Utility.js", #"""
// name: Utility
// Timer and stopwatch with a progress bar. Beeps and vibrates when the timer ends.
export default defineScript({
  name: 'Utility',
  description: 'Timer with presets and a stopwatch.',
  version: '1.0.0',
  grants: ['ui', 'system'],
  setup(tg) {
    const panel = tg.ui.panel({ title: 'Utility', zone: 'bottom', width: 320 });

    // --- Timer ---
    const time = tg.ui.title('00:00', { font: 'mono', fontSize: 40, align: 'center' });
    const bar = tg.ui.progress(0);
    const status = tg.ui.caption('Выбери время и нажми «Старт».');
    const presets = tg.ui.row();
    const presetButtons = [1, 3, 5, 10, 25].map(minutes =>
      tg.ui.chip(minutes + ' мин', { selected: false, onChange: () => setPreset(minutes) })
    );
    tg.ui.add(presets, ...presetButtons, tg.ui.spacer());
    const startButton = tg.ui.button('Старт', { onTap: () => toggleTimer() });
    const resetButton = tg.ui.button('Сброс', { onTap: () => resetTimer() });

    let total = 300;
    let left = 0;
    let running = false;
    let endAt = 0;

    const paintTime = () => {
      const seconds = Math.max(0, Math.ceil(left / 1000));
      tg.ui.set(time, { text: String(Math.floor(seconds / 60)).padStart(2, '0') + ':' + String(seconds % 60).padStart(2, '0') });
      tg.ui.set(bar, { progress: total > 0 ? Math.min(1, Math.max(0, 1 - left / total)) : 0 });
    };
    const setPreset = minutes => {
      if (running) return;
      total = minutes * 60000;
      left = total;
      for (const button of presetButtons) tg.ui.setValue(button, false);
      tg.ui.setValue(presetButtons[Math.max(0, [1, 3, 5, 10, 25].indexOf(minutes))], true);
      tg.ui.set(status, { text: 'Готово: ' + minutes + ' мин.' });
      tg.ui.set(startButton, { text: 'Старт' });
      paintTime();
    };
    const resetTimer = () => {
      running = false;
      left = 0;
      tg.ui.set(startButton, { text: 'Старт' });
      tg.ui.set(status, { text: 'Выбери время и нажми «Старт».' });
      for (const button of presetButtons) tg.ui.setValue(button, false);
      tg.ui.set(bar, { progress: 0 });
      tg.ui.set(time, { text: '00:00' });
    };
    const toggleTimer = () => {
      if (left <= 0) {
        if (total <= 0) return;
        left = total;
      }
      if (running) {
        left = Math.max(0, endAt - Date.now());
        running = false;
        tg.ui.set(startButton, { text: 'Продолжить' });
        tg.ui.set(status, { text: 'Пауза.' });
      } else {
        running = true;
        endAt = Date.now() + left;
        tg.ui.set(startButton, { text: 'Пауза' });
        tg.ui.set(status, { text: 'Идёт отсчёт.' });
      }
      paintTime();
    };

    const timerPage = tg.ui.column();
    tg.ui.add(timerPage, status, time, bar, presets, tg.ui.row({ children: [startButton, resetButton] }));

    // --- Stopwatch ---
    const watchTime = tg.ui.title('00:00.0', { font: 'mono', fontSize: 40, align: 'center' });
    const watchStatus = tg.ui.caption('0 отметок');
    const watchStart = tg.ui.button('Старт', { onTap: () => toggleWatch() });
    const watchLap = tg.ui.button('Отметка', { onTap: () => lap() });
    const watchReset = tg.ui.button('Сброс', { onTap: () => resetWatch() });
    const laps = tg.ui.column();

    let watchStartedAt = 0;
    let watchElapsed = 0;
    let watchRunning = false;
    let lapCount = 0;
    const lapHandles = [];

    const watchValue = () => watchElapsed + (watchRunning ? Date.now() - watchStartedAt : 0);
    const paintWatch = () => {
      const ms = watchValue();
      const minutes = Math.floor(ms / 60000);
      const seconds = Math.floor(ms / 1000) % 60;
      const tenths = Math.floor(ms / 100) % 10;
      tg.ui.set(watchTime, { text: String(minutes).padStart(2, '0') + ':' + String(seconds).padStart(2, '0') + '.' + tenths });
    };
    const toggleWatch = () => {
      if (watchRunning) {
        watchElapsed = watchValue();
        watchRunning = false;
        tg.ui.set(watchStart, { text: 'Продолжить' });
      } else {
        watchStartedAt = Date.now();
        watchRunning = true;
        tg.ui.set(watchStart, { text: 'Пауза' });
      }
      paintWatch();
    };
    const lap = () => {
      if (!watchRunning) return;
      lapCount += 1;
      const line = tg.ui.caption(lapCount + '. ' + (watchValue() / 1000).toFixed(1) + ' с');
      lapHandles.push(line);
      tg.ui.add(laps, line);
      tg.ui.set(watchStatus, { text: lapCount + ' отметок' });
    };
    const resetWatch = () => {
      watchRunning = false;
      watchElapsed = 0;
      lapCount = 0;
      tg.ui.set(watchStart, { text: 'Старт' });
      tg.ui.set(watchStatus, { text: '0 отметок' });
      paintWatch();
      for (const handle of lapHandles.splice(0)) tg.ui.remove(handle);
    };

    const watchPage = tg.ui.column();
    tg.ui.add(watchPage, watchTime, watchStatus, tg.ui.row({ children: [watchStart, watchLap] }), watchReset, laps);

    const tabs = tg.ui.tabs([
      { title: 'Таймер', children: [timerPage] },
      { title: 'Секундомер', children: [watchPage] },
    ]);
    tg.ui.add(panel, tabs);

    setPreset(5);    paintWatch();

    const ticker = setInterval(() => {
      if (running) {
        left = endAt - Date.now();
        if (left <= 0) {
          left = 0;
          running = false;
          tg.ui.set(startButton, { text: 'Старт' });
          tg.ui.set(status, { text: 'Время вышло.' });
          tg.system.sound('alert');
          tg.system.vibrate();
        }
        paintTime();
      }
      if (watchRunning) paintWatch();
    }, 100);

    return () => {
      clearInterval(ticker);
      tg.ui.clear();
    };
  },
});
"""#),
            ("Calculator.js", #"""
// name: Calculator
// A draggable four-function calculator. `%` divides by 100.
export default defineScript({
  name: 'Calculator',
  description: 'Calculator panel. Drag the header to move it.',
  version: '1.0.0',
  grants: ['ui'],
  setup(tg) {
    const screen = tg.ui.screen();
    const panel = tg.ui.floating({ title: 'Калькулятор', width: 300, x: Math.max(12, (screen.width - 300) / 2), y: Math.max(80, screen.height * 0.2) });
    const expression = tg.ui.title('0', { font: 'mono', fontSize: 30, align: 'right' });
    const hint = tg.ui.caption('', { align: 'right' });
    tg.ui.add(panel, expression, hint, tg.ui.divider());

    let text = '';
    let done = false;
    const operations = ['+', '-', '*', '/'];
    const symbols = { '*': '×', '/': '÷', '-': '−' };

    const show = (value, note) => {
      tg.ui.set(expression, { text: value });
      tg.ui.set(hint, { text: note || '' });
    };
    const current = () => (done ? '' : text);
    const push = token => {
      if (done) {
        text = '';
        done = false;
      }
      if (token === '.') {
        const tail = text.split(/[+\-*/%]/).pop();
        if (tail.includes('.')) return;
        if (!tail) text += '0';
      }
      if (operations.includes(token)) {
        if (!text && token !== '-') return;
        if (operations.includes(text.slice(-1))) text = text.slice(0, -1);
      }
      if (text.length >= 40) return;
      text += token;
      show(text);
    };
    const back = () => {
      if (done) {
        text = '';
        done = false;
      }
      text = text.slice(0, -1);
      show(text || '0');
    };
    const clear = () => {
      text = '';
      done = false;
      show('0');
    };

    const calculate = source => {
      const tokens = source.match(/(\d+(?:\.\d+)?|\.\d+)|[+\-*/%()]/g) || [];
      const output = [];
      const stack = [];
      let previous = null;
      for (let token of tokens) {
        if (/^\d/.test(token) || token[0] === '.') {
          output.push(Number(token));
        } else if (token === '%') {
          output.push('%');
        } else if (token === '(') {
          stack.push(token);
        } else if (token === ')') {
          while (stack.length && stack[stack.length - 1] !== '(') output.push(stack.pop());
          stack.pop();
        } else {
          if (token === '-' && (previous === null || operations.includes(previous) || previous === '(')) output.push(0);
          const rank = token === '+' || token === '-' ? 1 : 2;
          while (stack.length && stack[stack.length - 1] !== '(') {
            const top = stack[stack.length - 1];
            const topRank = top === '+' || top === '-' ? 1 : 2;
            if (topRank < rank) break;
            output.push(stack.pop());
          }
          stack.push(token);
        }
        previous = token;
      }
      while (stack.length) output.push(stack.pop());

      const values = [];
      for (const item of output) {
        if (typeof item === 'number') {
          values.push(item);
        } else if (item === '%') {
          values.push(values.pop() / 100);
        } else {
          const right = values.pop();
          const left = values.pop();
          if (right === undefined || left === undefined) throw new Error('bad');
          if (item === '+') values.push(left + right);
          if (item === '-') values.push(left - right);
          if (item === '*') values.push(left * right);
          if (item === '/') values.push(right === 0 ? NaN : left / right);
        }
      }
      if (values.length !== 1 || !isFinite(values[0])) throw new Error('bad');
      return Math.round(values[0] * 1e10) / 1e10;
    };

    const equals = () => {
      if (!text) return;
      try {
        const result = calculate(text);
        show(String(result), text.replace(/[+\-*/%]/g, match => symbols[match] || match) + ' =');
        text = String(result);
        done = true;
      } catch (error) {
        show('Ошибка', text);
        text = '';
        done = true;
      }
    };

    const button = (label, action, style) => tg.ui.button(label, {
      onTap: action,
      ...(style || {}),
    });
    const digit = value => button(value, () => push(value));
    const op = value => button(symbols[value] || value, () => push(value));

    const rows = [
      [button('C', clear, { background: '#3a2020' }), button('⌫', back), op('%'), op('/')],
      [digit('7'), digit('8'), digit('9'), op('*')],
      [digit('4'), digit('5'), digit('6'), op('-')],
      [digit('1'), digit('2'), digit('3'), op('+')],
      [digit('0'), button('.'), button('=', equals, { background: 'accent', color: 'background' })],
    ];
    for (const row of rows) tg.ui.add(panel, tg.ui.row({ children: row, spacing: 6 }));

    return () => tg.ui.clear();
  },
});
"""#),
            ("No ADS.js", #"""
// name: No ADS
// Removes sponsored rows and the stories strip from the chat list.
export default defineScript({
  name: 'No ADS',
  description: 'Hides sponsored chat-list rows and story circles.',
  version: '1.0.0',
  grants: ['ui'],
  setup(tg) {
    const panel = tg.ui.top('No ADS', { zone: 'top-right', width: 220 });
    const adsToggle = tg.ui.toggle('Реклама', { value: tg.storage.get('ads') !== false, onChange: value => {
      tg.storage.set('ads', value);
      if (value) apply();
      else restore();
    } });
    const storiesToggle = tg.ui.toggle('Истории', { value: tg.storage.get('stories') !== false, onChange: value => {
      tg.storage.set('stories', value);
      hideStories();
    } });
    tg.ui.add(panel, adsToggle, storiesToggle, tg.ui.caption('Работает в списке чатов.'));

    const hidden = new Map();
    const screen = tg.ui.screen();
    let stopped = false;

    const restoreRow = handle => {
      const height = hidden.get(handle);
      hidden.delete(handle);
      if (height === undefined) return;
      tg.ui.show(handle);
      tg.ui.setFrame(handle, { height });
    };
    const restore = () => {
      for (const handle of [...hidden.keys()]) restoreRow(handle);
    };

    const hideStories = () => {
      if (stopped) return;
      if (tg.storage.get('stories') === false) {
        tg.chatList.setStoriesHidden(false);
        for (const handle of tg.ui.find({ class: 'StoryPeerListComponent', max: 4 })) tg.ui.show(handle);
        return;
      }
      tg.chatList.setStoriesHidden(true);
      for (const handle of tg.ui.find({ class: 'StoryPeerListComponent', max: 4 })) tg.ui.hide(handle);
    };

    const apply = () => {
      if (stopped || tg.storage.get('ads') === false) return;
      const alive = new Set();
      for (const needle of ['Реклама', 'Спонсор', 'Sponsored']) {
        for (const found of tg.ui.find({ text: needle, max: 12 })) {
          let handle = found;
          for (let level = 0; level < 9 && handle; level += 1) {
            const frame = tg.ui.frame(handle);
            if (frame.width >= screen.width * 0.7 && frame.height >= 40 && frame.height <= 220) {
              alive.add(handle);
              if (!hidden.has(handle)) {
                hidden.set(handle, frame.height);
                tg.ui.hide(handle);
                tg.ui.setFrame(handle, { height: 0 });
              }
              break;
            }
            handle = tg.ui.parent(handle);
          }
        }
      }
      // Rows that scrolled away or got reused for a normal chat come back.
      for (const handle of [...hidden.keys()]) {
        if (!alive.has(handle)) restoreRow(handle);
      }
      hideStories();
    };

    apply();
    const timer = setInterval(apply, 1500);

    return () => {
      stopped = true;
      clearInterval(timer);
      restore();
      if (tg.storage.get('stories') !== false) tg.chatList.setStoriesHidden(false);
      for (const handle of tg.ui.find({ class: 'StoryPeerListComponent', max: 4 })) tg.ui.show(handle);
      tg.ui.clear();
    };
  },
});
"""#),
            ("TabVar Switcher.js", #"""
// name: TabVar Switcher
// Recolors the tab bar (and optionally the header) with the current theme or a preset.
export default defineScript({
  name: 'TabVar Switcher',
  description: 'Paints the tab bar and header. Pick a colour or follow the theme.',
  version: '1.0.0',
  grants: ['ui'],
  setup(tg) {
    const palettes = ['#3b82f6', '#10b981', '#8b5cf6', '#f97316'];
    void palettes;
    const names = { 'Синий': '#3b82f6', 'Зелёный': '#10b981', 'Фиолет.': '#8b5cf6', 'Оранж.': '#f97316', 'Тема': 'theme', 'Как было': '' };
    const stored = tg.storage.get('color');
    let choice = typeof stored === 'string' ? stored : 'theme';
    let withHeader = tg.storage.get('header') === true;
    let stopped = false;

    const panel = tg.ui.top('Оформление', { zone: 'top-left', width: 250 });
    const chips = [];
    const row = tg.ui.row();
    const row2 = tg.ui.row();
    for (const title of Object.keys(names)) {
      const value = names[title];
      const chip = tg.ui.chip(title, { selected: value === choice, onChange: () => choose(value) });
      chips.push([chip, value]);
      tg.ui.add(chips.length <= 3 ? row : row2, chip);
    }
    const headerToggle = tg.ui.toggle('Шапка', { value: withHeader, onChange: value => {
      withHeader = value;
      tg.storage.set('header', value);
      if (!value) restoreHeader();
      else apply();
    } });
    tg.ui.add(panel, row, row2, headerToggle, tg.ui.caption('Цвет применяется к нижней панели.'));

    const screen = tg.ui.screen();
    const resolve = () => {
      if (!choice) return null;
      if (choice === 'theme') return tg.ui.palette().card || '#1c1c1e';
      return choice;
    };

    const paint = (map, handle, color) => {
      if (!handle) return;
      if (!map.has(handle)) map.set(handle, tg.ui.bgColor(handle));
      tg.ui.background(handle, color);
    };
    const restore = map => {
      for (const [handle, color] of map) tg.ui.background(handle, color || null);
      map.clear();
    };
    const tabOriginals = new Map();
    const headerOriginals = new Map();
    const restoreHeader = () => restore(headerOriginals);

    const choose = value => {
      choice = value;
      tg.storage.set('color', value);
      for (const [chip, own] of chips) tg.ui.setValue(chip, own === value);
      if (!value) {
        restore(tabOriginals);
        restore(headerOriginals);
        return;
      }
      apply();
    };

    const climb = (found, test) => {
      let handle = found;
      for (let level = 0; level < 10 && handle; level += 1) {
        const frame = tg.ui.frame(handle);
        if (test(frame)) return handle;
        handle = tg.ui.parent(handle);
      }
      return 0;
    };

    const apply = () => {
      if (stopped) return;
      const color = resolve();
      if (!color) return;
      const size = tg.ui.screen();
      const titles = ['Чаты', 'Контакты', 'Настройки', 'Chats', 'Contacts', 'Settings'];
      for (const title of titles) {
        for (const found of tg.ui.find({ text: title, max: 3 })) {
          const bar = climb(found, frame => frame.y > size.height - 260 && frame.width > size.width * 0.8 && frame.height >= 40 && frame.height <= 140);
          if (bar) {
            paint(tabOriginals, bar, color);
            break;
          }
        }
        if (tabOriginals.size) break;
      }
      if (!withHeader) return;
      for (const found of tg.ui.find({ text: 'Telegram', max: 3 })) {
        const header = climb(found, frame => frame.y < 180 && frame.width > size.width * 0.8 && frame.height >= 40 && frame.height <= 180);
        if (header) {
          if (!headerOriginals.has(header)) headerOriginals.set(header, tg.ui.bgColor(header));
          tg.ui.background(header, color);
        }      }
    };

    apply();
    const timer = setInterval(apply, 1200);

    return () => {
      stopped = true;
      clearInterval(timer);
      restore(tabOriginals);
      restore(headerOriginals);
      tg.ui.clear();
    };
  },
});
"""#),
            ("Export Database.js", #"""
// name: Export Database
// Pulls links, e-mails, phone numbers and @mentions from the open chat into one list.
export default defineScript({
  name: 'Export Database',
  description: 'Collects contacts and links from visible messages, then copies or saves them.',
  version: '1.0.0',
  grants: ['ui', 'fs', 'system'],
  setup(tg) {
    const panel = tg.ui.center({ title: 'Экспорт из чата', width: 330, maxHeight: 520 });
    const count = tg.ui.caption('Открой чат и нажми «Сканировать».');
    const list = tg.ui.column();
    const actions = tg.ui.row();
    const actions2 = tg.ui.row();
    const scanButton = tg.ui.button('Сканировать', { onTap: () => scan() });
    const copyButton = tg.ui.button('Копировать', { onTap: () => copy() });
    const fileButton = tg.ui.button('В файл', { onTap: () => save() });
    const clearButton = tg.ui.button('Очистить', { onTap: () => clear() });
    tg.ui.add(actions, scanButton, copyButton);
    tg.ui.add(actions2, fileButton, clearButton);
    tg.ui.add(panel, count, tg.ui.divider(), list, actions, actions2);

    const buckets = { links: new Set(), mails: new Set(), phones: new Set(), mentions: new Set() };
    let lines = [];

    const total = () => buckets.links.size + buckets.mails.size + buckets.phones.size + buckets.mentions.size;

    const render = () => {
      for (const handle of lines) tg.ui.remove(handle);
      lines = [];
      const groups = [
        ['Ссылки', buckets.links],
        ['Почта', buckets.mails],
        ['Телефоны', buckets.phones],
        ['Упоминания', buckets.mentions],
      ];
      for (const [title, bucket] of groups) {
        if (!bucket.size) continue;
        lines.push(tg.ui.title(title + ' · ' + bucket.size));
        for (const item of [...bucket].slice(0, 25)) lines.push(tg.ui.caption(item));
      }
      for (const handle of lines) tg.ui.add(list, handle);
      tg.ui.set(count, { text: total() ? 'Найдено: ' + total() + '. Проверь перед отправкой.' : 'Ничего не найдено.' });
    };

    const scan = () => {
      for (const bucket of Object.values(buckets)) bucket.clear();
      const texts = tg.ui.texts();
      const email = /[\w.+-]+@[\w-]+\.[\w.-]+/g;
      const url = /(?:https?:\/\/|www\.)[^\s<>"']+/gi;
      const phone = /(?:\+?\d[\d\s()\-]{7,}\d)/g;
      const mention = /(?:^|[^\w@])@([A-Za-z0-9_]{3,})/g;
      for (const raw of texts) {
        const text = String(raw).replace(/\u200b/g, ' ');
        for (const match of text.match(email) || []) buckets.mails.add(match.replace(/[.,;]$/, ''));
        for (const match of text.match(url) || []) buckets.links.add(match.replace(/[.,;]$/, ''));
        for (const match of text.match(mention) || []) {
          const name = match.replace(/^[^\w@]+/, '');
          if (!buckets.mails.has(name)) buckets.mentions.add(name);
        }
        for (const match of text.match(phone) || []) {
          const clean = match.trim().replace(/\s+/g, ' ');
          if (clean.replace(/\D/g, '').length >= 9) buckets.phones.add(clean);
        }
      }
      render();
    };

    const join = () => {
      const parts = [];
      if (buckets.links.size) parts.push('Ссылки:\n' + [...buckets.links].join('\n'));
      if (buckets.mails.size) parts.push('Почта:\n' + [...buckets.mails].join('\n'));
      if (buckets.phones.size) parts.push('Телефоны:\n' + [...buckets.phones].join('\n'));
      if (buckets.mentions.size) parts.push('Упоминания:\n' + [...buckets.mentions].join('\n'));
      return parts.join('\n\n');
    };

    const copy = () => {
      const text = join();
      if (!text) return;
      tg.system.clipboard.set(text);
      tg.ui.set(count, { text: 'Скопировано: ' + total() + ' строк.' });
    };

    const save = () => {
      const text = join();
      if (!text) return;
      const name = 'export-' + new Date().toISOString().slice(0, 19).replace(/[:T]/g, '-') + '.txt';
      tg.fs.write(name, text);
      tg.ui.set(count, { text: 'Сохранено в ' + name });
    };

    const clear = () => {
      for (const bucket of Object.values(buckets)) bucket.clear();
      render();
      tg.ui.set(count, { text: 'Открой чат и нажми «Сканировать».' });
    };

    setTimeout(scan, 500);
    return () => tg.ui.clear();
  },
});
"""#),
            ("Battery.js", #"""
// name: Battery
// Battery, charging state, low-power flag and the app's memory footprint.
export default defineScript({
  name: 'Battery',
  description: 'Small monitor for battery and memory.',
  version: '1.0.0',
  grants: ['ui', 'system'],
  setup(tg) {
    const panel = tg.ui.top('Battery', { zone: 'top-right', width: 210 });
    const percent = tg.ui.title('—', { font: 'mono', fontSize: 30, align: 'center' });
    const bar = tg.ui.progress(0);
    const state = tg.ui.caption('…');
    const memory = tg.ui.caption('…');
    tg.ui.add(panel, percent, bar, state, tg.ui.divider(), memory);

    const mb = value => (value / 1048576).toFixed(0);

    const tick = () => {
      const battery = tg.system.battery();
      const level = Math.max(0, Math.min(1, Number(battery.level) || 0));
      const map = { charging: 'Заряжается', full: 'Заряжен', unplugged: 'От сети', unknown: 'Состояние неизвестно' };
      tg.ui.set(percent, { text: Math.round(level * 100) + '%' });
      tg.ui.set(bar, { progress: level });
      tg.ui.set(state, { text: (map[battery.state] || map.unknown) + (battery.low ? ' · экономный режим' : '') });
      const usage = tg.system.memory();
      tg.ui.set(memory, { text: 'Память: ' + mb(usage.used) + ' МБ из ' + (usage.total / 1073741824).toFixed(1) + ' ГБ' });
    };

    tick();
    const timer = setInterval(tick, 2000);
    return () => {
      clearInterval(timer);
      tg.ui.clear();
    };
  },
});
"""#),
            ("Chat Tools.js", #"""
// name: Chat Tools
export default defineScript({
  name: 'Chat Tools',
  version: '1.0.0',
  grants: ['ui', 'chat'],
  setup(tg) {
    const panel = tg.ui.panel({ title: 'Чат', zone: 'top-right', width: 260 });
    const state = tg.ui.caption('Открой чат');
    const template = tg.ui.field('', { placeholder: 'Текст ответа' });
    const send = tg.ui.button('Отправить', {
      onTap: async () => {
        const chat = tg.chat.current();
        const text = tg.ui.value(template) || tg.storage.get('template') || '';
        if (!chat || !text) return tg.ui.toast('Открой чат и введи текст');
        tg.storage.set('template', text);
        const result = await tg.chat.send(chat.peerId, text, { replyTo: tg.storage.get('reply') || 0 });
        tg.ui.toast(result ? 'Отправлено' : 'Не вышло');
      },
    });
    const copy = tg.ui.button('Копировать ввод', {
      onTap: () => {
        const text = tg.chat.input();
        tg.system.clipboard.set(text);
        tg.ui.toast(text ? 'Скопировано' : 'Поле пусто');
      },
    });
    const draft = tg.ui.button('Вставить шаблон', {
      onTap: () => {
        const text = tg.storage.get('template');
        if (text) tg.chat.setInput(text);
      },
    });
    const refresh = () => {
      const chat = tg.chat.current();
      tg.ui.set(state, { text: chat ? 'peer ' + chat.peerId : 'Открой чат', color: chat ? 'accent' : 'secondary' });
    };
    const open = tg.events.on('chatOpen', refresh);
    const close = tg.events.on('chatClose', refresh);
    refresh();
    tg.ui.add(panel, state, draft, template, send, copy);
    return () => {
      open.dispose();
      close.dispose();
      tg.ui.clear();
    };
  },
});
"""#),
            ("Auto Reply.js", #"""
// name: Auto Reply
export default defineScript({
  name: 'Auto Reply',
  version: '1.0.0',
  grants: ['ui', 'chat', 'system'],
  setup(tg) {
    const panel = tg.ui.panel({ title: 'Автоответ', zone: 'bottom', width: 280 });
    const enabled = tg.ui.toggle('Включен', { value: tg.storage.get('on') === '1' });
    const text = tg.ui.field(tg.storage.get('text') || 'Сейчас не могу ответить, напишу позже.', { placeholder: 'Текст ответа' });
    const onlyNew = tg.ui.checkbox('Только личные', { value: tg.storage.get('direct') !== '0' });
    const status = tg.ui.caption('Жду сообщений');
    const last = {};
    const save = () => {
      tg.storage.set('text', tg.ui.value(text) || '');
      tg.storage.set('direct', tg.ui.value(onlyNew) ? '1' : '0');
    };
    tg.ui.on(text, 'submit', save);
    tg.ui.on(onlyNew, 'change', save);
    const sub = tg.events.on('message', async m => {
      if (!tg.ui.value(enabled) || m.outgoing || !m.text) return;
      if (tg.ui.value(onlyNew) && m.peerId < 0) return;
      const now = Date.now();
      if (last[m.peerId] && now - last[m.peerId] < 60000) return;
      last[m.peerId] = now;
      const body = (tg.ui.value(text) || tg.storage.get('text') || '').replace('{text}', m.text);
      if (!body) return;
      const result = await tg.chat.send(m.peerId, body);
      tg.ui.set(status, { text: result ? 'Ответил: ' + m.peerTitle : 'Не смог ответить', color: result ? 'accent' : 'danger' });
    });
    tg.ui.add(panel, enabled, onlyNew, text, tg.ui.caption('{text} подставит входящее.'), status);
    return () => {
      sub.dispose();
      tg.ui.clear();
    };
  },
});
"""#),
            ("Quick Note.js", #"""
// name: Quick Note
export default defineScript({
  name: 'Quick Note',
  version: '1.0.0',
  grants: ['ui', 'chat', 'system', 'fs'],
  setup(tg) {
    const panel = tg.ui.panel({ title: 'Заметки', zone: 'top-left', width: 240 });
    const view = tg.ui.caption('Пусто');
    const count = tg.ui.caption('0');
    const field = tg.ui.field('', { placeholder: 'Своя заметка' });
    const add = tg.ui.button('Сохранить', {
      onTap: () => {
        const chat = tg.chat.current();
        const text = tg.ui.value(field) || tg.chat.input() || tg.system.clipboard.get();
        if (!text) return tg.ui.toast('Нет текста');
        const day = new Date().toISOString().slice(0, 10);
        const path = 'notes/' + day + '.txt';
        const old = tg.fs.read(path) || '';
        const line = new Date().toLocaleTimeString() + (chat ? ' peer ' + chat.peerId : '') + ': ' + text + '\n';
        tg.fs.write(path, old + line);
        tg.ui.toast('Заметка сохранена');
        refresh();
      },
    });
    function refresh() {
      const files = tg.fs.list('notes');
      tg.ui.set(count, { text: files.length + ' дн.' });
      const day = new Date().toISOString().slice(0, 10);
      const lines = (tg.fs.read('notes/' + day + '.txt') || '').trim().split('\n').slice(-6);
      tg.ui.set(view, { text: lines.join('\n') || 'Пусто' });
    }
    const timer = setInterval(refresh, 5000);
    refresh();
    tg.ui.add(panel, count, view, tg.ui.divider(), field, add);
    return () => { clearInterval(timer); tg.ui.clear(); };
  },
});
"""#)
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
