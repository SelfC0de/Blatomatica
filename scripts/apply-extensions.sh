#!/usr/bin/env bash
# Adds the Extensions tab (scripts, editor, JavaScriptCore runtime) and the two bar tabs after Settings.
# Usage: apply-extensions.sh <checkout-dir>
set -euo pipefail

src="${1:?usage: apply-extensions.sh <checkout-dir>}"
overlay="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

settings_ui="$src/submodules/SettingsUI/Sources"
settings_build="$src/submodules/SettingsUI/BUILD"
root_controller="$src/submodules/TelegramUI/Sources/TelegramRootController.swift"
tabs_assets="$src/submodules/TelegramUI/Images.xcassets/Chat List/Tabs"
postbox_allowlist="$src/submodules/Postbox/AllowedPostboxAccess.txt"
postbox_importers="$src/submodules/Postbox/AllowedImporters.txt"
info_plist="$src/Telegram/Telegram-iOS/Info.plist"
info_bazel_plist="$src/Telegram/Telegram-iOS/InfoBazel.plist"
telegram_build="$src/Telegram/BUILD"
tabbar_node="$src/submodules/TabBarUI/Sources/TabBarNode.swift"
tabbar_component="$src/submodules/TelegramUI/Components/TabBarComponent/Sources/TabBarComponent.swift"
chat_list_bar="$src/submodules/TelegramUI/Components/ChatListHeaderComponent/Sources/ChatListNavigationBar.swift"
chat_list_header="$src/submodules/TelegramUI/Components/ChatListHeaderComponent/Sources/ChatListHeaderComponent.swift"
chat_list_controller="$src/submodules/ChatListUI/Sources/ChatListController.swift"
app_delegate="$src/submodules/TelegramUI/Sources/AppDelegate.swift"

for f in "$settings_build" "$root_controller" "$postbox_allowlist" "$postbox_importers" "$info_plist" "$info_bazel_plist" "$telegram_build" "$tabbar_component" "$chat_list_bar" "$chat_list_header" "$chat_list_controller" "$app_delegate"; do
  [ -f "$f" ] || { echo "missing file: $f" >&2; exit 1; }
done
for f in ExtensionStore.swift ExtensionRuntime.swift ExtensionManager.swift ExtensionsController.swift ExtensionUI.swift; do
  [ -f "$overlay/extensions/SettingsUI/$f" ] || { echo "missing extensions/SettingsUI/$f" >&2; exit 1; }
done

cp "$overlay/extensions/SettingsUI/ExtensionStore.swift" "$settings_ui/ExtensionStore.swift"
cp "$overlay/extensions/SettingsUI/ExtensionRuntime.swift" "$settings_ui/ExtensionRuntime.swift"
cp "$overlay/extensions/SettingsUI/ExtensionManager.swift" "$settings_ui/ExtensionManager.swift"
cp "$overlay/extensions/SettingsUI/ExtensionsController.swift" "$settings_ui/ExtensionsController.swift"
cp "$overlay/extensions/SettingsUI/ExtensionUI.swift" "$settings_ui/ExtensionUI.swift"

for icon in IconGhost IconExtensions; do
  [ -f "$overlay/assets/lucide/$icon.pdf" ] || { echo "missing assets/lucide/$icon.pdf" >&2; exit 1; }
  mkdir -p "$tabs_assets/$icon.imageset"
  cp "$overlay/assets/lucide/$icon.pdf" "$tabs_assets/$icon.imageset/$icon.pdf"
  cat > "$tabs_assets/$icon.imageset/Contents.json" <<JSON
{
  "images" : [
    {
      "filename" : "$icon.pdf",
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  },
  "properties" : {
    "template-rendering-intent" : "template"
  }
}
JSON
done

python3 - "$app_delegate" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
anchor = "    func handleShortcutItem(_ shortcutItem: UIApplicationShortcutItem, completionHandler: @escaping (Bool) -> Void) {\n"
inject = anchor + """        NotificationCenter.default.post(name: Notification.Name("blatomatica.shortcut"), object: shortcutItem.type)
        if ApplicationShortcutItemType(rawValue: shortcutItem.type) == nil {
            completionHandler(true)
            return
        }
"""
if "blatomatica.shortcut" not in text:
    if anchor not in text:
        raise SystemExit("AppDelegate shortcut anchor not found")
    text = text.replace(anchor, inject, 1)
    path.write_text(text, encoding="utf-8")
PY

python3 - "$app_delegate" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
anchor = "    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {\n"
inject = anchor + """        if notification.request.identifier.hasPrefix("blatomatica.") {
            completionHandler([.banner, .list, .sound])
            return
        }
"""
marker = 'notification.request.identifier.hasPrefix("blatomatica.")'
if marker not in text:
    if anchor not in text:
        raise SystemExit("AppDelegate willPresent anchor not found")
    text = text.replace(anchor, inject, 1)
    path.write_text(text, encoding="utf-8")
PY

python3 - "$settings_build" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

anchor = """    copts = [
        "-warnings-as-errors",
    ],
"""
if anchor not in text:
    raise SystemExit("SettingsUI copts anchor not found")
if "JavaScriptCore" not in text:
    text = text.replace(anchor, anchor + """    linkopts = [
        "-framework",
        "JavaScriptCore",
        "-framework",
        "UserNotifications",
    ],
""", 1)
path.write_text(text, encoding="utf-8")
PY

python3 - "$postbox_allowlist" "$postbox_importers" <<'PY'
import pathlib
import sys

imports = [
    "submodules/SettingsUI/Sources/ExtensionManager.swift",
    "submodules/SettingsUI/Sources/ExtensionRuntime.swift",
    "submodules/SettingsUI/Sources/ExtensionsController.swift",
]
accesses = [
    "submodules/SettingsUI/Sources/ExtensionManager.swift",
    "submodules/SettingsUI/Sources/ExtensionRuntime.swift",
]

allowlist = pathlib.Path(sys.argv[1])
text = allowlist.read_text(encoding="utf-8")
anchor = "submodules/SettingsUI/Sources/GhostSettingsController.swift\n"
if anchor not in text:
    raise SystemExit("Postbox allowlist ghost anchor not found")
for entry in accesses:
    if entry + "\n" not in text:
        text = text.replace(anchor, entry + "\n" + anchor, 1)
allowlist.write_text(text, encoding="utf-8")

importers = pathlib.Path(sys.argv[2])
text = importers.read_text(encoding="utf-8")
anchor = "submodules/SettingsUI/Sources/GhostSettingsController.swift\n"
if anchor not in text:
    raise SystemExit("Postbox importers ghost anchor not found")
for entry in imports:
    if entry + "\n" not in text:
        text = text.replace(anchor, entry + "\n" + anchor, 1)
importers.write_text(text, encoding="utf-8")
PY

python3 - "$info_plist" "$info_bazel_plist" <<'PY'
import pathlib
import sys

for name in sys.argv[1:]:
    path = pathlib.Path(name)
    text = path.read_text(encoding="utf-8")
    tail = "</dict>\n</plist>\n"
    if tail not in text:
        raise SystemExit(f"{name}: plist tail anchor not found")
    if "<key>UIFileSharingEnabled</key>\n\t<false/>" in text:
        text = text.replace("<key>UIFileSharingEnabled</key>\n\t<false/>", "<key>UIFileSharingEnabled</key>\n\t<true/>", 1)
    elif "<key>UIFileSharingEnabled</key>" not in text:
        text = text.replace(tail, "\t<key>UIFileSharingEnabled</key>\n\t<true/>\n" + tail, 1)
    if "<key>LSSupportsOpeningDocumentsInPlace</key>" not in text:
        text = text.replace(tail, "\t<key>LSSupportsOpeningDocumentsInPlace</key>\n\t<true/>\n" + tail, 1)
    path.write_text(text, encoding="utf-8")
PY

# The app bundle's Info.plist is this inline plist_fragment, not Telegram-iOS/Info*.plist.
python3 - "$telegram_build" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
anchor = "    <key>UIFileSharingEnabled</key>\n    <false/>\n"
if anchor not in text:
    raise SystemExit("Telegram/BUILD UIFileSharingEnabled anchor not found")
text = text.replace(anchor, "    <key>LSSupportsOpeningDocumentsInPlace</key>\n    <true/>\n" + anchor.replace("<false/>", "<true/>"), 1)
path.write_text(text, encoding="utf-8")
PY

python3 - "$root_controller" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

properties_anchor = """    public var accountSettingsController: PeerInfoScreen?
    public var newsController: NewsScreen?
"""
if properties_anchor not in text:
    raise SystemExit("TelegramRootController properties anchor not found")
text = text.replace(properties_anchor, properties_anchor + """    /// The Blatomatica tabs after Settings: Ghost Mode and the script folder.
    public var ghostController: ViewController?
    public var extensionsController: ViewController?
""", 1)

creation_anchor = """        controllers.append(accountSettingsController)
                
        let chatsIndex = controllers.firstIndex(where: { $0 === chatListController }) ?? 0
        tabBarController.setControllers(controllers, selectedIndex: restoreSettignsController != nil ? (controllers.count - 1) : chatsIndex)
        
        self.contactsController = contactsController
        self.callListController = callListController
        self.newsController = newsController
        self.chatListController = chatListController
        self.accountSettingsController = accountSettingsController
        self.rootTabController = tabBarController
"""
if creation_anchor not in text:
    raise SystemExit("TelegramRootController creation anchor not found")
creation_patch = """        controllers.append(accountSettingsController)

        // Blatomatica: Ghost Mode and Extensions sit after Settings, so both are one tap away from the bar.
        ExtensionManager.shared.start(context: self.context)
        let ghostController = ghostSettingsController(context: self.context, isTab: true)
        ghostController.tabBarItem.title = self.presentationData.strings.GhostSettings_Tab
        ghostController.tabBarItem.image = UIImage(bundleImageName: "Chat List/Tabs/IconGhost")
        ghostController.tabBarItem.selectedImage = UIImage(bundleImageName: "Chat List/Tabs/IconGhost")
        controllers.append(ghostController)

        let extensionsTab = SettingsUI.extensionsController(context: self.context)
        controllers.append(extensionsTab)
                
        let chatsIndex = controllers.firstIndex(where: { $0 === chatListController }) ?? 0
        let settingsIndex = controllers.firstIndex(where: { $0 === accountSettingsController }) ?? chatsIndex
        tabBarController.setControllers(controllers, selectedIndex: restoreSettignsController != nil ? settingsIndex : chatsIndex)
        
        self.contactsController = contactsController
        self.callListController = callListController
        self.newsController = newsController
        self.chatListController = chatListController
        self.accountSettingsController = accountSettingsController
        self.ghostController = ghostController
        self.extensionsController = extensionsTab
        self.rootTabController = tabBarController
"""
text = text.replace(creation_anchor, creation_patch, 1)

update_anchor = """        controllers.append(self.chatListController!)
        controllers.append(self.accountSettingsController!)
"""
if update_anchor not in text:
    raise SystemExit("TelegramRootController update anchor not found")
text = text.replace(update_anchor, update_anchor + """        if let ghostController = self.ghostController {
            controllers.append(ghostController)
        }
        if let extensionsController = self.extensionsController {
            controllers.append(extensionsController)
        }
""", 1)
path.write_text(text, encoding="utf-8")
PY

# Seven bar tabs instead of five: a 9 pt label keeps the names from colliding in equal-width slots.
python3 - "$tabbar_node" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
anchor = "let font = horizontal ? Font.regular(13.0) : Font.medium(10.0)"
if anchor not in text:
    raise SystemExit("TabBarNode label font anchor not found")
text = text.replace(anchor, "let font = horizontal ? Font.regular(13.0) : Font.medium(9.0)", 1)
path.write_text(text, encoding="utf-8")
PY

# The live bar is the glass `TabBarComponent`, not `TabBarNode`: it also needs the 9 pt label, and the
# titles must stay short even if a presentation update puts a screen title back into `tabBarItem.title`
# (otherwise the seven slots collide and the icons drift apart on the next resume).
python3 - "$tabbar_component" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

anchor = 'title = tabBarItem.title ?? " "\n'
if anchor not in text:
    raise SystemExit("TabBarComponent title anchor not found")
replacement = '''title = tabBarItem.title.flatMap { raw -> String in
                    // "Extensions · Расширения" keeps the first half, "Ghost Mode" becomes "Ghost".
                    if let separator = raw.range(of: " · ") {
                        return String(raw[..<separator.lowerBound])
                    }
                    if raw.hasPrefix("Ghost ") {
                        return "Ghost"
                    }
                    return raw.count > 12 ? String(raw.prefix(11)) : raw
                } ?? " "
'''
text = text.replace(anchor, replacement, 1)

font_anchor = "let titleFont = component.isSelected ? Font.semibold(10.0) : Font.medium(10.0)"
if font_anchor not in text:
    raise SystemExit("TabBarComponent label font anchor not found")
text = text.replace(font_anchor, "let titleFont = component.isSelected ? Font.semibold(9.0) : Font.medium(9.0)", 1)
path.write_text(text, encoding="utf-8")
PY

# Blatomatica: a script can hide the chat list stories strip. The flag lives in UserDefaults and the size is
# read at layout time, so no restart is needed: the bar reacts to the change notification below.
python3 - "$chat_list_bar" "$chat_list_header" "$chat_list_controller" <<'PY'
import pathlib
import sys

bar = pathlib.Path(sys.argv[1])
text = bar.read_text(encoding="utf-8")
anchor = """    public static let searchScrollHeight: CGFloat = searchScrollHeightValue()
    public static let storiesScrollHeight: CGFloat = storiesHeightValue()
"""
if anchor not in text:
    raise SystemExit("ChatListNavigationBar stories height anchor not found")
replacement = """    public static let searchScrollHeight: CGFloat = searchScrollHeightValue()
    // Blatomatica: the stories strip can be hidden by an extension; every reserved inset then falls to zero.
    public static var storiesHidden: Bool {
        return UserDefaults.standard.bool(forKey: "blatomatica.hideStories")
    }
    public static var storiesScrollHeight: CGFloat {
        return storiesHidden ? 0.0 : storiesHeightValue()
    }
"""
text = text.replace(anchor, replacement, 1)
divide_anchor = "-offset / ChatListNavigationBar.storiesScrollHeight"
if divide_anchor not in text:
    raise SystemExit("ChatListNavigationBar stories fraction anchor not found")
text = text.replace(divide_anchor, "-offset / max(1.0, ChatListNavigationBar.storiesScrollHeight)", 1)
bar.write_text(text, encoding="utf-8")

header = pathlib.Path(sys.argv[2])
text = header.read_text(encoding="utf-8")
title_anchor = "if !isSecondary && component.storySubscriptions != nil {"
if title_anchor not in text:
    raise SystemExit("ChatListHeaderComponent stories title anchor not found")
text = text.replace(title_anchor, "if !isSecondary && component.storySubscriptions != nil && !ChatListNavigationBar.storiesHidden {", 1)
remove_anchor = """                storyListTransition.setAlpha(view: storyPeerListComponentView, alpha: storyListAlpha)
            }
"""
if remove_anchor not in text:
    raise SystemExit("ChatListHeaderComponent stories view anchor not found")
replacement = remove_anchor + """
            if ChatListNavigationBar.storiesHidden, let storyPeerList = self.storyPeerList {
                storyPeerList.view?.removeFromSuperview()
                self.storyPeerList = nil
            }
"""
text = text.replace(remove_anchor, replacement, 1)
header.write_text(text, encoding="utf-8")

controller = pathlib.Path(sys.argv[3])
text = controller.read_text(encoding="utf-8")
property_anchor = "    private var storiesPostingAvailabilityDisposable: Disposable?\n"
if property_anchor not in text:
    raise SystemExit("ChatListController stories disposable anchor not found")
text = text.replace(property_anchor, property_anchor + "    private var storiesHiddenObserver: NSObjectProtocol?\n", 1)
register_anchor = """            self.globalControlPanelsContextState = state
            self.requestLayout(transition: .animated(duration: 0.4, curve: .spring))
        })
"""
if register_anchor not in text:
    raise SystemExit("ChatListController init anchor not found")
text = text.replace(register_anchor, register_anchor + """
        self.storiesHiddenObserver = NotificationCenter.default.addObserver(forName: Notification.Name("blatomatica.hideStoriesChanged"), object: nil, queue: .main, using: { [weak self] _ in
            self?.requestLayout(transition: .immediate)
        })
""", 1)
dispose_anchor = "        self.storiesPostingAvailabilityDisposable?.dispose()\n"
if dispose_anchor not in text:
    raise SystemExit("ChatListController deinit anchor not found")
text = text.replace(dispose_anchor, dispose_anchor + """        if let storiesHiddenObserver = self.storiesHiddenObserver {
            NotificationCenter.default.removeObserver(storiesHiddenObserver)
        }
""", 1)
controller.write_text(text, encoding="utf-8")
PY

echo "extensions applied: Ghost and Extensions tabs, script runtime and editor, document sharing"
