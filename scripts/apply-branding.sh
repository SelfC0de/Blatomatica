#!/usr/bin/env bash
# Applies Blatomatica branding to an upstream Telegram-iOS checkout.
# Usage: apply-branding.sh <checkout-dir> <app-version>
set -euo pipefail

src="${1:?usage: apply-branding.sh <checkout-dir> <app-version>}"
version="${2:?usage: apply-branding.sh <checkout-dir> <app-version>}"

overlay="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
build_file="$src/Telegram/BUILD"
info_plist="$src/Telegram/Telegram-iOS/Info.plist"
info_bazel_plist="$src/Telegram/Telegram-iOS/InfoBazel.plist"
versions_file="$src/versions.json"
icon_dir="$src/Telegram/Telegram-iOS/BlatomaticaIcons.xcassets"

for f in "$build_file" "$info_plist" "$info_bazel_plist" "$versions_file"; do
  [ -f "$f" ] || { echo "missing file: $f" >&2; exit 1; }
done
[ -d "$overlay/assets/BlatomaticaIcons.xcassets" ] || {
  echo "missing icon asset catalog in $overlay/assets" >&2
  exit 1
}

cp -R "$overlay/assets/BlatomaticaIcons.xcassets" "$icon_dir"

python3 - "$build_file" "$versions_file" "$version" <<'PY'
import json
import pathlib
import sys

build = pathlib.Path(sys.argv[1])
versions = pathlib.Path(sys.argv[2])
app_version = sys.argv[3]

text = build.read_text(encoding="utf-8")
if "minimum_os_version = \"15.0\"" not in text:
    raise SystemExit("upstream minimum_os_version is no longer 15.0 - update the iOS 15 requirement check")

text = text.replace("<string>Telegram</string>", "<string>Blatomatica</string>")

app_icons_line = '    app_icons = [ ":{}_icon".format(name) for name in composer_icon_folders ],'
if app_icons_line not in text:
    raise SystemExit("upstream app_icons block not found")

icon_filegroup = '''filegroup(
    name = "BlatomaticaAppIcon",
    srcs = glob([
        "Telegram-iOS/BlatomaticaIcons.xcassets/**/*",
    ], exclude = ["Telegram-iOS/BlatomaticaIcons.xcassets/**/.*"]),
)

'''
marker = 'composer_icon_folders = ["Telegram"]'
if marker not in text:
    raise SystemExit("upstream composer_icon_folders marker not found")
text = text.replace(marker, icon_filegroup + marker, 1)
text = text.replace(app_icons_line, '    app_icons = [":BlatomaticaAppIcon"],', 1)
build.write_text(text, encoding="utf-8")

meta = json.loads(versions.read_text(encoding="utf-8"))
meta["app"] = app_version
versions.write_text(json.dumps(meta, indent=4) + "\n", encoding="utf-8")
PY

# Xcode project path (generateProject) uses these plists directly.
python3 - "$info_plist" "$info_bazel_plist" <<'PY'
import pathlib
import sys

for name in sys.argv[1:]:
    p = pathlib.Path(name)
    text = p.read_text(encoding="utf-8")
    p.write_text(text.replace("${APP_NAME}", "Blatomatica"), encoding="utf-8")
PY

echo "branding applied: version $version, minimum iOS 15.0, app icon replaced"
