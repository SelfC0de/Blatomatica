#!/usr/bin/env bash
# Makes the app survive a sideload where the App Group in the entitlements is not registered
# for the signing team (free Apple ID). Telegram-iOS resolves "group.<bundle id>" on launch and
# either bails out or spins forever when the container does not exist. Every lookup gets a
# fallback into the process' own Application Support directory, so the app still starts.
# Usage: apply-sideload.sh <checkout-dir>
set -euo pipefail

src="${1:?usage: apply-sideload.sh <checkout-dir>}"

python3 - "$src" <<'PY'
import pathlib
import sys

src = pathlib.Path(sys.argv[1])

FILES = [
    "submodules/TelegramUI/Sources/AppDelegate.swift",
    "Telegram/NotificationService/Sources/NotificationService.swift",
    "Telegram/NotificationContent/NotificationViewController.swift",
    "Telegram/Share/ShareRootController.swift",
    "Telegram/WidgetKitWidget/TodayViewController.swift",
    "Telegram/BroadcastUpload/BroadcastUploadExtension.swift",
    "submodules/WidgetItems/Sources/WidgetItems.swift",
]

COMMON = "let maybeAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName)"
FALLBACK = (
    COMMON
    + " ?? { () -> URL? in\n"
    + "    let url = URL(fileURLWithPath: NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)[0]).appendingPathComponent(\"BlatomaticaContainer\")\n"
    + "    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)\n"
    + "    return url\n"
    + "}()"
)

changed = 0
for rel in FILES:
    path = src / rel
    text = path.read_text(encoding="utf-8")
    if COMMON not in text:
        raise SystemExit("anchor not found in %s" % rel)
    path.write_text(text.replace(COMMON, FALLBACK, 1), encoding="utf-8")
    changed += 1

# SiriIntents resolves the group inline instead of via `maybeAppGroupUrl`.
intents = src / "Telegram/SiriIntents/IntentHandler.swift"
text = intents.read_text(encoding="utf-8")
anchor = (
    "    guard let appGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName) else {\n"
    "        return nil\n"
    "    }\n"
)
if anchor not in text:
    raise SystemExit("anchor not found in %s" % intents)
replacement = (
    "    var resolvedAppGroupUrl = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupName)\n"
    "    if resolvedAppGroupUrl == nil {\n"
    "        let url = URL(fileURLWithPath: NSSearchPathForDirectoriesInDomains(.applicationSupportDirectory, .userDomainMask, true)[0]).appendingPathComponent(\"BlatomaticaContainer\")\n"
    "        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)\n"
    "        resolvedAppGroupUrl = url\n"
    "    }\n"
    "    guard let appGroupUrl = resolvedAppGroupUrl else {\n"
    "        return nil\n"
    "    }\n"
)
intents.write_text(text.replace(anchor, replacement, 1), encoding="utf-8")
changed += 1

# The main app also aborts the whole launch with a bare "Error 2" alert when the group is gone.
app = src / "submodules/TelegramUI/Sources/AppDelegate.swift"
text = app.read_text(encoding="utf-8")
error_anchor = (
    "        guard let appGroupUrl = maybeAppGroupUrl else {\n"
    "            self.mainWindow?.presentNative(UIAlertController(title: nil, message: \"Error 2\", preferredStyle: .alert))\n"
    "            return true\n"
    "        }\n"
)
if error_anchor not in text:
    raise SystemExit("Error 2 guard not found in %s" % app)
error_replacement = (
    "        guard let appGroupUrl = maybeAppGroupUrl else {\n"
    "            let alert = UIAlertController(title: nil, message: \"Error 2 (app group unavailable)\", preferredStyle: .alert)\n"
    "            alert.addAction(UIAlertAction(title: \"OK\", style: .default, handler: nil))\n"
    "            self.mainWindow?.presentNative(alert)\n"
    "            return true\n"
    "        }\n"
)
app.write_text(text.replace(error_anchor, error_replacement, 1), encoding="utf-8")

print("sideload fallback applied to %d files" % changed)
PY
