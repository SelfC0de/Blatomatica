#!/usr/bin/env bash
# Adds the "VPN по подписке" screen: VLESS servers from https://, happ://, v2raytun://, signbox:// and vless://
# inputs, tunnelled through a loopback SOCKS5 proxy that the account's proxy settings point at.
# Usage: apply-vpn.sh <checkout-dir>
set -euo pipefail

src="${1:?usage: apply-vpn.sh <checkout-dir>}"
overlay="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

settings_ui="$src/submodules/SettingsUI/Sources"
settings_build="$src/submodules/SettingsUI/BUILD"
proxy_list="$settings_ui/Data and Storage/ProxyListSettingsController.swift"
app_delegate="$src/submodules/TelegramUI/Sources/AppDelegate.swift"
root_controller="$src/submodules/TelegramUI/Sources/TelegramRootController.swift"
telegram_build="$src/Telegram/BUILD"

for f in "$settings_build" "$proxy_list" "$app_delegate" "$root_controller" "$telegram_build"; do
  [ -f "$f" ] || { echo "missing file: $f" >&2; exit 1; }
done
for f in VPNModels.swift VPNSubscriptionParser.swift VLESSConnection.swift LocalSOCKS5Server.swift VPNTunnelManager.swift VPNSubscriptionController.swift; do
  [ -f "$overlay/vpn/SettingsUI/$f" ] || { echo "missing vpn/SettingsUI/$f" >&2; exit 1; }
done

cp "$overlay/vpn/SettingsUI/VPNModels.swift" "$settings_ui/VPNModels.swift"
cp "$overlay/vpn/SettingsUI/VPNSubscriptionParser.swift" "$settings_ui/VPNSubscriptionParser.swift"
cp "$overlay/vpn/SettingsUI/VLESSConnection.swift" "$settings_ui/VLESSConnection.swift"
cp "$overlay/vpn/SettingsUI/LocalSOCKS5Server.swift" "$settings_ui/LocalSOCKS5Server.swift"
cp "$overlay/vpn/SettingsUI/VPNTunnelManager.swift" "$settings_ui/VPNTunnelManager.swift"
cp "$overlay/vpn/SettingsUI/VPNSubscriptionController.swift" "$settings_ui/VPNSubscriptionController.swift"

# Network.framework (NWListener/NWConnection) is linked next to JavaScriptCore/UserNotifications from apply-extensions.sh.
python3 - "$settings_build" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
if '"Network"' in text:
    raise SystemExit(0)
anchor = '''        "-framework",
        "UserNotifications",
    ],
'''
if anchor not in text:
    raise SystemExit("SettingsUI BUILD linkopts anchor not found")
text = text.replace(anchor, '''        "-framework",
        "UserNotifications",
        "-framework",
        "Network",
    ],
''', 1)
path.write_text(text, encoding="utf-8")
PY

python3 - "$proxy_list" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
if "openVPNSubscriptions" in text:
    raise SystemExit(0)


def apply(old, new, count=1):
    global text
    if old not in text:
        raise SystemExit("ProxyListSettingsController anchor not found:\n" + old[:200])
    text = text.replace(old, new, count)


apply(
    "    let shareProxyList: () -> Void\n",
    "    let shareProxyList: () -> Void\n    let openVPNSubscriptions: () -> Void\n",
)
apply(
    "toggleUseForCalls: @escaping (Bool) -> Void, shareProxyList: @escaping () -> Void) {",
    "toggleUseForCalls: @escaping (Bool) -> Void, shareProxyList: @escaping () -> Void, openVPNSubscriptions: @escaping () -> Void) {",
)
apply(
    "        self.shareProxyList = shareProxyList\n",
    "        self.shareProxyList = shareProxyList\n        self.openVPNSubscriptions = openVPNSubscriptions\n",
)
apply(
    "    case enabled(PresentationTheme, String, Bool, Bool)\n",
    "    case enabled(PresentationTheme, String, Bool, Bool)\n    case vpnSubscriptions(PresentationTheme, String)\n",
)
apply(
    """            case .enabled:
                return ProxySettingsControllerSection.enabled.rawValue
""",
    """            case .enabled, .vpnSubscriptions:
                return ProxySettingsControllerSection.enabled.rawValue
""",
)
apply(
    """            case .enabled:
                return .index(0)
""",
    """            case .enabled:
                return .index(0)
            case .vpnSubscriptions:
                return .index(6)
""",
)
apply(
    """            case let .serversHeader(lhsTheme, lhsText):
""",
    """            case let .vpnSubscriptions(lhsTheme, lhsText):
                if case let .vpnSubscriptions(rhsTheme, rhsText) = rhs, lhsTheme === rhsTheme, lhsText == rhsText {
                    return true
                } else {
                    return false
                }
            case let .serversHeader(lhsTheme, lhsText):
""",
)
apply(
    """            case .enabled:
                switch rhs {
                    case .enabled:
                        return false
                    default:
                        return true
                }
""",
    """            case .enabled:
                switch rhs {
                    case .enabled:
                        return false
                    default:
                        return true
                }
            case .vpnSubscriptions:
                switch rhs {
                    case .enabled:
                        return false
                    default:
                        return true
                }
""",
)
apply(
    """                    case .enabled, .serversHeader:
                        return false
""",
    """                    case .enabled, .vpnSubscriptions, .serversHeader:
                        return false
""",
)
apply(
    """                    case .enabled, .serversHeader, .addServer:
                        return false
                    default:
                        return true
""",
    """                    case .enabled, .vpnSubscriptions, .serversHeader, .addServer:
                        return false
                    default:
                        return true
""",
)
apply(
    """                    case .enabled, .serversHeader, .addServer:
                        return false
                    case let .server(rhsIndex, _, _, _, _, _, _, _):
""",
    """                    case .enabled, .vpnSubscriptions, .serversHeader, .addServer:
                        return false
                    case let .server(rhsIndex, _, _, _, _, _, _, _):
""",
)
apply(
    """                    case .enabled, .serversHeader, .addServer, .server, .shareProxyList:
                        return false
""",
    """                    case .enabled, .vpnSubscriptions, .serversHeader, .addServer, .server, .shareProxyList:
                        return false
""",
)
apply(
    """                    case .enabled, .serversHeader, .addServer, .server, .shareProxyList, .useForCalls:
                        return false
""",
    """                    case .enabled, .vpnSubscriptions, .serversHeader, .addServer, .server, .shareProxyList, .useForCalls:
                        return false
""",
)
apply(
    """            case let .serversHeader(_, text):
                return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
""",
    """            case let .vpnSubscriptions(_, text):
                return ProxySettingsActionItem(presentationData: presentationData, systemStyle: .glass, title: text, icon: .add, sectionId: self.section, editing: false, action: {
                    arguments.openVPNSubscriptions()
                })
            case let .serversHeader(_, text):
                return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: self.section)
""",
)
apply(
    "    entries.append(.enabled(theme, strings.ChatSettings_ConnectionType_UseProxy, proxySettings.enabled, proxySettings.servers.isEmpty))\n",
    "    entries.append(.enabled(theme, strings.ChatSettings_ConnectionType_UseProxy, proxySettings.enabled, proxySettings.servers.isEmpty))\n"
    "    entries.append(.vpnSubscriptions(theme, \"VPN по подписке (VPS)\"))\n",
)
apply(
    """    }, shareProxyList: {
       shareProxyListImpl?()
    })
""",
    """    }, shareProxyList: {
       shareProxyListImpl?()
    }, openVPNSubscriptions: {
        if let context = context {
            pushControllerImpl?(vpnSubscriptionController(context: context))
        }
    })
""",
)
path.write_text(text, encoding="utf-8")
PY

# Deep links (happ://, v2raytun://, signbox://) arrive through handleOpenURL on both cold and warm launches.
python3 - "$app_delegate" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
if "VPNTunnelManager.shared.handleIncomingURL" in text:
    raise SystemExit(0)
anchor = """    func handleOpenURL(_ url: URL) {
        guard self.openUrlInProgress != url else {
            return
        }
        self.openUrl(url: url)
    }
"""
if anchor not in text:
    raise SystemExit("AppDelegate handleOpenURL anchor not found")
replacement = """    func handleOpenURL(_ url: URL) {
        // Blatomatica: subscription links from the VPN clients add a VPN subscription instead of opening a chat.
        if VPNTunnelManager.shared.handleIncomingURL(url) {
            return
        }
        guard self.openUrlInProgress != url else {
            return
        }
        self.openUrl(url: url)
    }
"""
text = text.replace(anchor, replacement, 1)
path.write_text(text, encoding="utf-8")
PY

# The VPN singleton exists before the UI and uses the authorized account's proxy settings.
python3 - "$root_controller" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
if "VPNTunnelManager.shared.configure" in text:
    raise SystemExit(0)
anchor = "        ExtensionManager.shared.start(context: self.context)\n"
if anchor not in text:
    raise SystemExit("TelegramRootController ExtensionManager anchor not found")
text = text.replace(anchor, anchor + "        VPNTunnelManager.shared.configure(context: self.context)\n", 1)
path.write_text(text, encoding="utf-8")
PY

# Let iOS hand happ:// and v2raytun:// and signbox:// links to Blatomatica.
python3 - "$telegram_build" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
if "<string>v2raytun</string>" in text:
    raise SystemExit(0)
anchor = """                <string>tg</string>
                <string>tonsite</string>
                <string>ton</string>
                <string>tc</string>
            </array>
        </dict>
"""
if anchor not in text:
    raise SystemExit("Telegram/BUILD CFBundleURLTypes anchor not found")
replacement = anchor + """        <dict>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>CFBundleURLName</key>
            <string>{telegram_bundle_id}.vpn</string>
            <key>CFBundleURLSchemes</key>
            <array>
                <string>happ</string>
                <string>v2raytun</string>
                <string>signbox</string>
            </array>
        </dict>
"""
text = text.replace(anchor, replacement, 1)
path.write_text(text, encoding="utf-8")
PY

echo "vpn applied: subscription screen, VLESS tunnel, loopback SOCKS5 proxy, deep links"
