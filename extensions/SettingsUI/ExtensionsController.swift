import Foundation
import UIKit
import Display
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import ItemListUI
import PresentationDataUtils
import AccountContext
import Postbox
import AppBundle
import UniformTypeIdentifiers
import ObjectiveC

/// Two lines: English, then Russian. The runtime langpack does not know these keys.
private func L(_ english: String, _ russian: String) -> String {
    return english + "\n\n" + russian
}

private func TT(_ english: String, _ russian: String) -> String {
    return english + " · " + russian
}

private final class ExtensionObserver {
    private var token: NSObjectProtocol?
    init(_ block: @escaping (Notification) -> Void) {
        self.token = NotificationCenter.default.addObserver(forName: .extensionsChanged, object: nil, queue: .main, using: block)
    }
    deinit {
        if let token = self.token {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

private func grantDescription(_ grant: String) -> String {
    switch grant {
    case "network":
        return L("Downloads from the web with fetch().", "Скачивание из сети через fetch().")
    case "fs":
        return L("Reads and writes files in its own data area.", "Читает и пишет файлы в своей папке данных.")
    case "ghost":
        return L("Reads and changes the Ghost Mode switches.", "Читает и меняет переключатели режима призрака.")
    case "options":
        return L("Reads and writes shared options.", "Читает и пишет общие параметры.")
    case "app":
        return L("Interface details such as the title.", "Детали интерфейса, например заголовок.")
    case "ui":
        return L("Draws its own views above the app.", "Рисует свои элементы поверх приложения.")
    case "system":
        return L("Sound, vibration, clipboard, battery, memory, notifications, share and brightness.", "Звук, вибрация, буфер обмена, батарея, память, уведомления, share и яркость.")
    case "chat":
        return L("Reads chats, messages and peers; sends, edits and forwards.", "Читает чаты, сообщения и профили; отправляет, правит и пересылает.")
    default:
        return L("Used by desktop-only APIs; accepted on iOS.", "Нужно для API десктопа; на iOS принимается.")
    }
}

private func grantedByRuntime(_ grant: String) -> Bool {
    switch grant {
    case "network", "fs", "ghost", "options", "app", "ui", "system", "chat":
        return true
    default:
        return false
    }
}

private enum ListSection: Int32 {
    case intro
    case scripts
    case install
}

private enum ListEntry: ItemListNodeEntry {
    case intro(String)
    case header(section: ListSection, text: String)
    case script(index: Int, title: String, text: String, enabled: Bool, broken: Bool)
    case empty(String)
    case action(index: Int, title: String)
    case footer(String)

    var section: ItemListSectionId {
        switch self {
        case .intro:
            return ListSection.intro.rawValue
        case let .header(section, _):
            return section.rawValue
        case .script, .empty:
            return ListSection.scripts.rawValue
        case .action, .footer:
            return ListSection.install.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .intro: return 0
        case let .header(section, _): return section.rawValue * 10_000
        case let .script(index, _, _, _, _): return 10_001 + Int32(index)
        case .empty: return 10_100
        case let .action(index, _): return 20_100 + Int32(index)
        case .footer: return 30_000
        }
    }

    static func < (lhs: ListEntry, rhs: ListEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! ListArguments
        switch self {
        case let .intro(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .header(_, text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .script(index, title, text, enabled, broken):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, text: text, value: enabled, enabled: !broken, sectionId: self.section, style: .blocks, updated: { value in
                arguments.toggle(value, index)
            }, action: {
                arguments.open(index)
            })
        case let .empty(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .action(_, title):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: title, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.action(title)
            })
        case let .footer(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private final class ListArguments {
    var toggle: (Bool, Int) -> Void = { _, _ in }
    var open: (Int) -> Void = { _ in }
    var action: (String) -> Void = { _ in }
    var pushDetail: ((Int) -> Void)?
    var newScript: (() -> Void)?
}

/// The Extensions tab. Scripts live in Documents/Blatomatica/Extensions, which the Files app shows because the
/// app declares file sharing. A new script stays off until its switch is turned on.
public func extensionsController(context: AccountContext) -> ViewController {
    ExtensionManager.shared.start(context: context)
    let arguments = ListArguments()
    let revision = ValuePromise<Int>(0, ignoreRepeated: true)
    var counter = 0
    let manager = ExtensionManager.shared
    let observer = ExtensionObserver { _ in
        counter += 1
        revision.set(counter)
    }

    func bump() {
        counter += 1
        revision.set(counter)
    }

    // The bar label is short: the screen title keeps the bilingual pair, seven tabs do not fit long labels.
    let tabBarItem: Signal<ItemListControllerTabBarItem, NoError> = Signal<ItemListControllerTabBarItem, NoError> { subscriber in
        let image = UIImage(bundleImageName: "Chat List/Tabs/IconExtensions")
        subscriber.putNext(ItemListControllerTabBarItem(title: "Extensions", image: image, selectedImage: image))
        return EmptyDisposable
    }

    let controller = ItemListController(context: context, state: combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        revision.get()
    )
    |> deliverOnMainQueue
    |> map { presentationData, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        _ = observer
        var presentationData = presentationData
        presentationData = presentationData.withUpdated(theme: presentationData.theme.withModalBlocksBackground())

        let scripts = ExtensionStore.shared.scripts()
        arguments.toggle = { value, index in
            guard index >= 0 && index < scripts.count else { return }
            let script = scripts[index]
            if value {
                if ExtensionStore.shared.covers(script.grants, id: script.id) || script.grants.isEmpty {
                    ExtensionStore.shared.setGranted(script.grants, id: script.id)
                    _ = manager.enable(script.id)
                } else {
                    self_showConsent(context: context, script: script) { bump() }
                }
            } else {
                manager.disable(script.id)
            }
            bump()
        }
        arguments.open = { index in
            arguments.pushDetail?(index)
        }
        arguments.action = { title in
            if title.contains("New Script") || title.contains("Новый скрипт") {
                arguments.newScript?()
            } else if title.contains("File") || title.contains("файла") {
                self_pickFile(context: context) { message in
                    if let message {
                        self_alert(context, message)
                    }
                    bump()
                }
            } else if title.contains("Link") || title.contains("ссылке") {
                self_link(context: context) { message in
                    if let message {
                        self_alert(context, message)
                    }
                    bump()
                }
            } else if title.contains("Rescan") || title.contains("сканировать") {
                manager.rescan()
                bump()
            } else if title.contains("Updates") || title.contains("обновлен") {
                manager.checkUpdates(manual: true)
                bump()
            } else {
                self_shareFolder(context: context)
            }
        }

        var entries: [ListEntry] = [
            .intro(L("Scripts are JavaScript and run separately for each account. They live in Blatomatica/Extensions in the app's Documents, which the Files app shows under On My iPhone → Blatomatica. A script stays off until you turn it on here; saving it from Files or the editor restarts it. Names starting with _ are helpers and are skipped.", "Скрипты — это JavaScript, они выполняются отдельно для каждого аккаунта. Лежат в Blatomatica/Extensions в Documents приложения; Файлы показывают эту папку в разделе «На моём iPhone» → Blatomatica. Скрипт выключен, пока его не включат здесь; сохранение из Файлов или редактора перезапускает его. Имена, начинающиеся с _, считаются вспомогательными и пропускаются.")),
            .header(section: .scripts, text: TT("Scripts", "Скрипты"))
        ]
        if scripts.isEmpty {
            entries.append(.empty(L("No scripts yet. Put a .js or .ts file, or a folder with an index.js, into the folder, or install one below.", "Скриптов пока нет. Положите файл .js или .ts либо папку с index.js в папку — или установите скрипт ниже.")))
        } else {
            for (index, script) in scripts.enumerated() {
                var text = script.description.isEmpty ? script.id : "\(script.description)\n\(script.id)"
                if !script.version.isEmpty {
                    text += "\n" + TT("v\(script.version)", "версия \(script.version)")
                }
                if let broken = script.broken {
                    text += "\n" + broken
                }
                if manager.running(script.id) {
                    text += "\n" + TT("Running", "Работает")
                } else if manager.failureCount(script.id) > 0 {
                    let count = manager.failureCount(script.id)
                    text += "\n" + TT("\(count) failure(s)", "сбоев: \(count)")
                }
                entries.append(.script(index: index, title: script.name.isEmpty ? script.id : script.name, text: text, enabled: ExtensionStore.shared.isEnabled(script.id), broken: script.broken != nil))
            }
        }
        entries.append(.header(section: .install, text: TT("Install", "Установка")))
        entries.append(.action(index: 0, title: TT("Install from a File", "Установить из файла")))
        entries.append(.action(index: 1, title: TT("Install from a Link", "Установить по ссылке")))
        entries.append(.action(index: 2, title: TT("Check for Updates", "Проверить обновления")))
        entries.append(.action(index: 3, title: TT("Open the Scripts Folder", "Открыть папку скриптов")))
        entries.append(.action(index: 4, title: TT("New Script", "Новый скрипт")))
        entries.append(.footer(L("No rebuild is needed for a new script: put it in the folder, or write it here. API helpers can be edited in Blatomatica/api/glue.js, which restarts scripts. Grants are asked before the first start and can be revoked on the script page. Logs stay in memory. tg.ui mounts panels and widgets (tabs, toggles, sliders, fields, cards, images) and can also reach live app views. `tg.system` adds sound, vibration, clipboard, battery, memory, notifications, share, brightness and quick actions. `tg.chat` reads and drives chats, `tg.events` delivers messages and screen changes. See docs/extension-ui.md; the Clock and Demo Panel samples show both.", "Для нового скрипта не нужна пересборка: положите файл в папку или напишите его здесь. Хелперы API редактируются в Blatomatica/api/glue.js и перезапускают скрипты. Разрешения спрашиваются перед первым запуском и отзываются на странице скрипта. Журнал хранится в памяти. tg.ui монтирует панели и элементы (вкладки, тоглы, слайдеры, поля, карточки, картинки) и умеет доставать живые элементы приложения. `tg.system` добавляет звук, вибрацию, буфер обмена, батарею, память, уведомления, share, яркость и быстрые действия. `tg.chat` читает чаты и управляет ими, `tg.events` присылает сообщения и смену экранов. Справка — docs/extension-ui.md, примеры — Clock и Demo Panel.")))

        let state = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(TT("Extensions", "Расширения")), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: nil)
        let list = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: true)
        return (state, (list, arguments))
    }, tabBarItem: tabBarItem)
    controller.navigationPresentation = .master
    controller.tabBarItem.title = "Extensions"
    controller.tabBarItem.image = UIImage(bundleImageName: "Chat List/Tabs/IconExtensions")
    controller.tabBarItem.selectedImage = UIImage(bundleImageName: "Chat List/Tabs/IconExtensions")
    controller.tabBarItemContextActionType = .always

    arguments.pushDetail = { index in
        let scripts = ExtensionStore.shared.scripts()
        guard index >= 0 && index < scripts.count else { return }
        controller.push(extensionDetailController(context: context, id: scripts[index].id, onChange: bump))
    }
    arguments.newScript = {
        guard let id = manager.create() else {
            self_alert(context, TT("Could not create the file.", "Не удалось создать файл."))
            return
        }
        controller.push(extensionEditorController(context: context, id: id, onChange: bump))
    }
    return controller
}

// MARK: - Consent and alerts

private func self_showConsent(context: AccountContext, script: ExtensionScript, done: @escaping () -> Void) {
    let new = script.grants.filter { !ExtensionStore.shared.granted(script.id).contains($0) }
    let lines = new.map { "• \($0): " + grantDescription($0).replacingOccurrences(of: "\n\n", with: " / ") }.joined(separator: "\n\n")
    let alert = UIAlertController(title: TT("Allow?", "Разрешить?"), message: L("\(script.name) asks for:\n\n\(lines)", "\(script.name) запрашивает:\n\n\(lines)"), preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: TT("Allow", "Разрешить"), style: .default, handler: { _ in
        var grants = ExtensionStore.shared.granted(script.id)
        for grant in script.grants where !grants.contains(grant) {
            grants.append(grant)
        }
        ExtensionStore.shared.setGranted(grants, id: script.id)
        _ = ExtensionManager.shared.enable(script.id)
        done()
    }))
    alert.addAction(UIAlertAction(title: TT("Cancel", "Отмена"), style: .cancel, handler: { _ in
        done()
    }))
    context.sharedContext.applicationBindings.presentNativeController(alert)
}

private func self_alert(_ context: AccountContext, _ message: String) {
    let alert = UIAlertController(title: nil, message: message, preferredStyle: .alert)
    alert.addAction(UIAlertAction(title: context.sharedContext.currentPresentationData.with { $0 }.strings.Common_OK, style: .default))
    context.sharedContext.applicationBindings.presentNativeController(alert)
}

private func self_pickFile(context: AccountContext, done: @escaping (String?) -> Void) {
    let types: [UTType] = [UTType(filenameExtension: "js"), UTType(filenameExtension: "mjs"), UTType(filenameExtension: "ts"), UTType(filenameExtension: "mts")].compactMap { $0 }
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: types.isEmpty ? [.plainText] : types, asCopy: true)
    picker.allowsMultipleSelection = false
    let delegate = FilePickerDelegate { url in
        guard let url else {
            done(nil)
            return
        }
        ExtensionManager.shared.install(file: url, completion: done)
    }
    picker.delegate = delegate
    objc_setAssociatedObject(picker, &filePickerKey, delegate, .OBJC_ASSOCIATION_RETAIN)
    context.sharedContext.applicationBindings.presentNativeController(picker)
}

private var filePickerKey: UInt8 = 0

private final class FilePickerDelegate: NSObject, UIDocumentPickerDelegate {
    private let done: (URL?) -> Void
    init(done: @escaping (URL?) -> Void) {
        self.done = done
    }
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        self.done(urls.first)
    }
    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        self.done(nil)
    }
}

private func self_link(context: AccountContext, done: @escaping (String?) -> Void) {
    let alert = UIAlertController(title: TT("Install from a Link", "Установка по ссылке"), message: L("A direct link to a .js or .ts file. It goes into the scripts folder, stays off until you turn it on, and is checked for new versions.", "Прямая ссылка на файл .js или .ts. Он попадёт в папку скриптов, будет выключен до включения и будет проверяться на новые версии."), preferredStyle: .alert)
    alert.addTextField { field in
        field.placeholder = "https://example.com/script.js"
        field.keyboardType = .URL
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
    }
    alert.addAction(UIAlertAction(title: TT("Install", "Установить"), style: .default, handler: { _ in
        let link = alert.textFields?.first?.text ?? ""
        ExtensionManager.shared.install(link: link, completion: done)
    }))
    alert.addAction(UIAlertAction(title: TT("Cancel", "Отмена"), style: .cancel, handler: { _ in
        done(nil)
    }))
    context.sharedContext.applicationBindings.presentNativeController(alert)
}

private func self_shareFolder(context: AccountContext) {
    let url = ExtensionStore.shared.directory
    let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
    context.sharedContext.applicationBindings.presentNativeController(activity)
}

// MARK: - Detail

private enum DetailSection: Int32 {
    case header
    case state
    case actions
    case permissions
    case source
    case data
}

private enum DetailEntry: ItemListNodeEntry {
    case title(String, String)
    case status(String)
    case action(section: DetailSection, index: Int, title: String, destructive: Bool)
    case header(DetailSection, String)
    case permission(index: Int, grant: String, text: String)
    case footer(DetailSection, index: Int, text: String)

    var section: ItemListSectionId {
        switch self {
        case .title: return DetailSection.header.rawValue
        case .status: return DetailSection.state.rawValue
        case let .action(section, _, _, _): return section.rawValue
        case let .header(section, _): return section.rawValue
        case .permission: return DetailSection.permissions.rawValue
        case let .footer(section, _, _): return section.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .title: return 0
        case .status: return 10_000
        case let .action(section, index, _, _): return section.rawValue * 10_000 + 100 + Int32(index)
        case let .header(section, _): return section.rawValue * 10_000
        case let .permission(index, _, _): return DetailSection.permissions.rawValue * 10_000 + 200 + Int32(index)
        case let .footer(section, index, _):
            let base: Int32 = section == .permissions ? 500 : 10
            return section.rawValue * 10_000 + base + Int32(index)
        }
    }

    static func < (lhs: DetailEntry, rhs: DetailEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! DetailArguments
        switch self {
        case let .title(title, text):
            return ItemListInfoItem(presentationData: presentationData, systemStyle: .glass, title: title, text: .plain(text), style: .blocks, sectionId: self.section, closeAction: nil)
        case let .status(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .action(_, _, title, destructive):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: title, kind: destructive ? .destructive : .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.action(title)
            })
        case let .header(_, text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
        case let .permission(_, grant, text):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: grant, label: text, labelStyle: .multilineDetailText, sectionId: self.section, style: .blocks, disclosureStyle: .arrow, action: {
                arguments.action("revoke:\(grant)")
            })
        case let .footer(_, _, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private final class DetailArguments {
    var action: (String) -> Void = { _ in }
    var pushEditor: (AccountContext, String, @escaping () -> Void) -> Void = { _, _, _ in }
    var pushLog: (AccountContext, String) -> Void = { _, _ in }
    var confirmDelete: (ViewController, AccountContext, String, @escaping () -> Void) -> Void = { _, _, _, _ in }
}

private func extensionDetailController(context: AccountContext, id: String, onChange: @escaping () -> Void) -> ViewController {
    let arguments = DetailArguments()
    let revision = ValuePromise<Int>(0, ignoreRepeated: true)
    var counter = 0
    let manager = ExtensionManager.shared
    let observer = ExtensionObserver { _ in
        counter += 1
        revision.set(counter)
    }
    func bump() {
        counter += 1
        revision.set(counter)
    }

    var controller: ItemListController!
    controller = ItemListController(context: context, state: combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        revision.get()
    )
    |> deliverOnMainQueue
    |> map { presentationData, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        _ = observer
        var presentationData = presentationData
        presentationData = presentationData.withUpdated(theme: presentationData.theme.withModalBlocksBackground())
        guard let script = ExtensionStore.shared.script(id: id) else {
            let state = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text("Extensions"), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
            return (state, (ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: [DetailEntry.status("The script is gone.")], style: .blocks, animateChanges: false), arguments))
        }

        let enabled = ExtensionStore.shared.isEnabled(script.id)
        var entries: [DetailEntry] = [
            .title(script.name.isEmpty ? script.id : script.name, L(script.description.isEmpty ? script.id : script.description, script.description.isEmpty ? script.id : script.description)),
            .status(statusText(script)),
            .action(section: .actions, index: 0, title: enabled ? TT("Disable", "Выключить") : TT("Enable", "Включить"), destructive: false),
            .action(section: .actions, index: 1, title: TT("Reload", "Перезапустить"), destructive: false),
            .action(section: .actions, index: 2, title: TT("Edit", "Изменить"), destructive: false),
            .action(section: .actions, index: 3, title: TT("Log", "Журнал"), destructive: false),
            .header(.permissions, TT("Permissions", "Разрешения"))
        ]
        if script.grants.isEmpty {
            entries.append(.footer(.permissions, index: 0, text: L("It asks for nothing.", "Скрипт ничего не запрашивает.")))
        } else {
            for (index, grant) in script.grants.enumerated() {
                entries.append(.permission(index: index, grant: grant, text: grantDescription(grant)))
            }
            entries.append(.footer(.permissions, index: 90, text: L("Tap a permission to revoke it. Revoking takes effect on the next start.", "Нажмите на разрешение, чтобы отозвать. Отзыв действует со следующего запуска.")))
        }
        var nextAction = 4
        entries.append(.header(.source, TT("Source", "Источник")))
        if let source = manager.updateSource(for: script.id) {
            entries.append(.footer(.source, index: 0, text: source))
            entries.append(.action(section: .source, index: nextAction, title: TT("Check for Updates", "Проверить обновления"), destructive: false))
            nextAction += 1
        } else {
            entries.append(.footer(.source, index: 0, text: L("Installed by hand, no update source.", "Установлен вручную, источник обновлений не задан.")))
        }
        entries.append(.header(.data, TT("Data", "Данные")))
        entries.append(.footer(.data, index: 0, text: L("Its own keys live in the app's preferences, its files in Blatomatica/Script Data/\(script.id).", "Ключи скрипта лежат в настройках приложения, файлы — в Blatomatica/Script Data/\(script.id).")))
        entries.append(.action(section: .data, index: nextAction, title: TT("Clear Storage", "Очистить хранилище"), destructive: false))
        nextAction += 1
        entries.append(.action(section: .data, index: nextAction, title: TT("Delete", "Удалить"), destructive: true))
        entries.append(.footer(.data, index: 9_000, text: script.entry.path))

        arguments.action = { title in
            if title.hasPrefix("revoke:") {
                ExtensionStore.shared.revoke(String(title.dropFirst("revoke:".count)), id: script.id)
                bump()
            } else if title.contains("Enable") || title.contains("Включить") {
                if ExtensionStore.shared.covers(script.grants, id: script.id) || script.grants.isEmpty {
                    ExtensionStore.shared.setGranted(script.grants, id: script.id)
                    _ = manager.enable(script.id)
                } else {
                    self_showConsent(context: context, script: script) { bump() }
                }
                bump()
            } else if title.contains("Disable") || title.contains("Выключить") {
                manager.disable(script.id)
                bump()
            } else if title.contains("Reload") || title.contains("Перезапустить") {
                _ = manager.reload(script.id)
                bump()
            } else if title.contains("Edit") || title.contains("Изменить") {
                arguments.pushEditor(context, script.id, bump)
            } else if title.contains("Log") || title.contains("Журнал") {
                arguments.pushLog(context, script.id)
            } else if title.contains("Check for Updates") || title.contains("обновления") {
                manager.checkUpdates(manual: true)
                bump()
            } else if title.contains("Clear Storage") || title.contains("хранилище") {
                for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("blatomatica.script." + script.id + ".") {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                ExtensionStore.shared.deleteArea(id: script.id)
                self_alert(context, TT("Storage cleared.", "Хранилище очищено."))
                bump()
            } else if title.contains("Delete") || title.contains("Удалить") {
                arguments.confirmDelete(controller, context, script.id, onChange)
            }
        }

        let state = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(script.name), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let list = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: true)
        return (state, (list, arguments))
    })
    controller.navigationPresentation = .modal

    arguments.pushEditor = { context, id, onChange in
        controller.push(extensionEditorController(context: context, id: id, onChange: onChange))
    }
    arguments.pushLog = { context, id in
        controller.push(extensionLogController(context: context, id: id))
    }
    arguments.confirmDelete = { controller, context, id, onChange in
        let alert = UIAlertController(title: nil, message: TT("Remove \(id)? It moves to Blatomatica/Trash.", "Удалить \(id)? Файл переедет в Blatomatica/Trash."), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: TT("Remove", "Удалить"), style: .destructive, handler: { _ in
            if let error = ExtensionManager.shared.remove(id, deleteData: false) {
                self_alert(context, error)
                return
            }
            let area = ExtensionStore.shared.area(id: id)
            let hasData = (try? FileManager.default.contentsOfDirectory(atPath: area.path).isEmpty) == false
            if hasData {
                let dataAlert = UIAlertController(title: nil, message: TT("Also delete its data folder?", "Удалить также папку данных?"), preferredStyle: .alert)
                dataAlert.addAction(UIAlertAction(title: TT("Delete Data", "Удалить данные"), style: .destructive, handler: { _ in
                    ExtensionStore.shared.deleteArea(id: id)
                }))
                dataAlert.addAction(UIAlertAction(title: TT("Keep", "Оставить"), style: .cancel))
                context.sharedContext.applicationBindings.presentNativeController(dataAlert)
            }
            onChange()
            if let navigation = controller.navigationController {
                let _ = navigation.popViewController(animated: true)
            }
        }))
        alert.addAction(UIAlertAction(title: TT("Cancel", "Отмена"), style: .cancel))
        context.sharedContext.applicationBindings.presentNativeController(alert)
    }

    return controller
}

private func statusText(_ script: ExtensionScript) -> String {
    let manager = ExtensionManager.shared
    if manager.running(script.id) {
        return L("Running. Failure counter: \(manager.failureCount(script.id)).", "Работает. Счётчик сбоев: \(manager.failureCount(script.id)).")
    }
    let failures = manager.failureCount(script.id)
    return L("Stopped. Failure counter: \(failures). Five in a row switch it off.", "Остановлен. Счётчик сбоев: \(failures). Пять подряд выключают скрипт.")
}

// MARK: - Editor

private enum EditorSection: Int32 {
    case name
    case grants
    case code
    case save
}

private enum EditorEntry: ItemListNodeEntry {
    case name(String, String)
    case grants(String, String)
    case code(String, String)
    case save(String)
    case footer(String)

    var section: ItemListSectionId {
        switch self {
        case .name: return EditorSection.name.rawValue
        case .grants: return EditorSection.grants.rawValue
        case .code: return EditorSection.code.rawValue
        case .save, .footer: return EditorSection.save.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case .name: return 0
        case .grants: return 1
        case .code: return 2
        case .save: return 3
        case .footer: return 4
        }
    }

    static func < (lhs: EditorEntry, rhs: EditorEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! EditorArguments
        switch self {
        case let .name(value, placeholder):
            return ItemListSingleLineInputItem(presentationData: presentationData, systemStyle: .glass, title: NSAttributedString(string: TT("Name", "Имя")), text: value, placeholder: placeholder, type: .regular(capitalization: true, autocorrection: false), sectionId: self.section, textUpdated: { value in
                arguments.name = value
            }, action: {})
        case let .grants(value, placeholder):
            return ItemListSingleLineInputItem(presentationData: presentationData, systemStyle: .glass, title: NSAttributedString(string: TT("Grants", "Разрешения")), text: value, placeholder: placeholder, type: .regular(capitalization: false, autocorrection: false), sectionId: self.section, textUpdated: { value in
                arguments.grants = value
            }, action: {})
        case let .code(value, placeholder):
            return ItemListMultilineInputItem(presentationData: presentationData, systemStyle: .glass, text: value, placeholder: placeholder, maxLength: nil, sectionId: self.section, style: .blocks, capitalization: false, autocorrection: false, textUpdated: { value in
                arguments.code = value
            })
        case let .save(text):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: text, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.save()
            })
        case let .footer(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        }
    }
}

private final class EditorArguments {
    var name = ""
    var grants = ""
    var code = ""
    var save: () -> Void = {}
}

private func extensionEditorController(context: AccountContext, id: String, onChange: @escaping () -> Void) -> ViewController {
    let code = ExtensionStore.shared.code(id: id) ?? ""
    let grants = (ExtensionStore.shared.script(id: id)?.grants ?? []).joined(separator: ", ")
    let name = ExtensionStore.shared.script(id: id)?.name ?? ""
    let arguments = EditorArguments()
    arguments.name = name
    arguments.grants = grants
    arguments.code = code

    let controller = ItemListController(context: context, state: context.sharedContext.presentationData
    |> deliverOnMainQueue
    |> map { presentationData -> (ItemListControllerState, (ItemListNodeState, Any)) in
        var presentationData = presentationData
        presentationData = presentationData.withUpdated(theme: presentationData.theme.withModalBlocksBackground())
        let state = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(TT("Edit Script", "Изменить скрипт")), leftNavigationButton: nil, rightNavigationButton: ItemListNavigationButton(content: .text(presentationData.strings.Common_Done), style: .bold, enabled: true, action: {
            arguments.save()
        }), backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let entries: [EditorEntry] = [
            .name(name, "My script"),
            .grants(grants, "ghost, network"),
            .code(code, "export default defineScript({\n  name: 'My script',\n  setup(tg) {}\n});"),
            .save(TT("Save", "Сохранить")),
            .footer(L("Saving restarts the script if it is on. Grants are separated by commas.", "Сохранение перезапускает скрипт, если он включён. Разрешения разделяются запятыми."))
        ]
        return (state, (ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: false), arguments))
    })
    controller.navigationPresentation = .modal

    arguments.save = { [weak controller] in
        let grants = arguments.grants.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if let error = ExtensionManager.shared.save(id: id, name: arguments.name, code: arguments.code, grants: grants) {
            self_alert(context, error)
            return
        }
        onChange()
        if let navigation = controller?.navigationController {
            let _ = navigation.popViewController(animated: true)
        }
    }
    return controller
}

// MARK: - Log

private func extensionLogController(context: AccountContext, id: String) -> ViewController {
    let arguments = LogArguments()
    let revision = ValuePromise<Int>(0, ignoreRepeated: true)
    var counter = 0
    let observer = ExtensionObserver { _ in
        counter += 1
        revision.set(counter)
    }
    let controller = ItemListController(context: context, state: combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, revision.get())
    |> deliverOnMainQueue
    |> map { presentationData, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        _ = observer
        var presentationData = presentationData
        presentationData = presentationData.withUpdated(theme: presentationData.theme.withModalBlocksBackground())
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let lines = ExtensionManager.shared.lines(id)
        var entries: [LogEntry] = lines.enumerated().map { index, line in
            .line(index: index, text: "\(formatter.string(from: line.date)) \(line.level.rawValue): \(line.text)")
        }
        if lines.isEmpty {
            entries.append(.empty(L("The log is empty.", "Журнал пуст.")))
        }
        entries.append(.action(index: 0, title: TT("Copy", "Скопировать")))
        entries.append(.action(index: 1, title: TT("Clear", "Очистить")))
        arguments.action = { title in
            if title.contains("Copy") || title.contains("Скопировать") {
                UIPasteboard.general.string = ExtensionManager.shared.allText(id)
            } else {
                ExtensionManager.shared.clearLog(id)
                counter += 1
                revision.set(counter)
            }
        }
        let state = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: .text(TT("Log", "Журнал")), leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        return (state, (ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, animateChanges: true), arguments))
    })
    controller.navigationPresentation = .modal
    return controller
}

private enum LogSection: Int32 {
    case lines
    case actions
}

private enum LogEntry: ItemListNodeEntry {
    case line(index: Int, text: String)
    case empty(String)
    case action(index: Int, title: String)

    var section: ItemListSectionId {
        switch self {
        case .line, .empty:
            return LogSection.lines.rawValue
        case .action:
            return LogSection.actions.rawValue
        }
    }

    var stableId: Int32 {
        switch self {
        case let .line(index, _): return Int32(index)
        case .empty: return 1_000_000
        case let .action(index, _): return 2_000_000 + Int32(index)
        }
    }

    static func < (lhs: LogEntry, rhs: LogEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! LogArguments
        switch self {
        case let .line(_, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .empty(text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: self.section)
        case let .action(_, title):
            return ItemListActionItem(presentationData: presentationData, systemStyle: .glass, title: title, kind: .generic, alignment: .natural, sectionId: self.section, style: .blocks, action: {
                arguments.action(title)
            })
        }
    }
}

private final class LogArguments {
    var action: (String) -> Void = { _ in }
}
