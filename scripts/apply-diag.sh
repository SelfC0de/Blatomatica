#!/usr/bin/env bash
# Debug-only: puts an on-screen startup trace into AppDelegate so a launch that stalls on a white
# screen shows exactly which step it reached. Not applied to release builds.
# Usage: apply-diag.sh <checkout-dir>
set -euo pipefail

src="${1:?usage: apply-diag.sh <checkout-dir>}"
overlay="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cp "$overlay/diag/BlatomaticaDiag.swift" "$src/submodules/TelegramUI/Sources/BlatomaticaDiag.swift"

python3 - "$src" <<'PY'
import pathlib
import sys

src = pathlib.Path(sys.argv[1])
path = src / "submodules/TelegramUI/Sources/AppDelegate.swift"
text = path.read_text(encoding="utf-8")


def apply(anchor, replacement):
    global text
    if anchor not in text:
        raise SystemExit("diag anchor not found:\n%s" % anchor[:160])
    text = text.replace(anchor, replacement, 1)


apply(
    "        self.window = window\n        self.nativeWindow = window\n",
    "        self.window = window\n        self.nativeWindow = window\n"
    "        BlatomaticaDiag.install(in: window)\n"
    "        blatDiag(\"launch, bundle=\\(Bundle.main.bundleIdentifier ?? \"nil\")\")\n",
)

apply(
    "}()\n        \n        let buildConfig = BuildConfig(baseAppBundleId: baseAppBundleId)",
    "}()\n"
    "        blatDiag(\"appGroup=\\(maybeAppGroupUrl?.path ?? \"nil\")\")\n"
    "        \n"
    "        let buildConfig = BuildConfig(baseAppBundleId: baseAppBundleId)",
)

apply(
    "        if !isUITest {\n"
    "            performAppGroupUpgrades(appGroupPath: appGroupUrl.path, rootPath: rootPath)\n"
    "        }\n",
    "        if !isUITest {\n"
    "            performAppGroupUpgrades(appGroupPath: appGroupUrl.path, rootPath: rootPath)\n"
    "        }\n"
    "        blatDiag(\"rootPath=\\(rootPath)\")\n"
    "        blatDiag(\"writable=\\(FileManager.default.isWritableFile(atPath: appGroupUrl.path))\")\n",
)

apply(
    "        TempBox.initializeShared(basePath: rootPath",
    "        blatDiag(\"before TempBox\")\n"
    "        TempBox.initializeShared(basePath: rootPath",
)

apply(
    "        for item in legacyLogs {\n"
    "            let _ = try? FileManager.default.removeItem(atPath: \"\\(rootPath)/\\(item)\")\n"
    "        }\n",
    "        for item in legacyLogs {\n"
    "            let _ = try? FileManager.default.removeItem(atPath: \"\\(rootPath)/\\(item)\")\n"
    "        }\n"
    "        blatDiag(\"write test=\\(writeAbilityTestSuccess)\")\n",
)

apply(
    "        Logger.setSharedLogger(Logger(rootPath: rootPath, basePath: logsPath))\n",
    "        Logger.setSharedLogger(Logger(rootPath: rootPath, basePath: logsPath))\n"
    "        blatDiag(\"logger ready\")\n",
)

apply(
    "        let sharedContextSignal = currentPresentationDataAndSettings",
    "        blatDiag(\"context signal built\")\n"
    "        let sharedContextSignal = currentPresentationDataAndSettings",
)

apply(
    "            self.mainWindow?.hostView.containerView.backgroundColor =  initialPresentationDataAndSettings",
    "            blatDiag(\"presentation data received\")\n"
    "            self.mainWindow?.hostView.containerView.backgroundColor =  initialPresentationDataAndSettings",
)

path.write_text(text, encoding="utf-8")
print("diag applied")
PY
