#!/usr/bin/env bash
# Sanity-checks the patched checkout before starting the (long) build.
set -euo pipefail

src="${1:?usage: verify-branding.sh <checkout-dir>}"

fail() { echo "FAIL: $*" >&2; exit 1; }

grep -q 'minimum_os_version = "15.0"' "$src/Telegram/BUILD" \
  || fail "minimum_os_version is not 15.0"

python3 - "$src/Telegram/BUILD" <<'PY' || exit 1
import pathlib
import sys

text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
checks = [
    ("<key>CFBundleDisplayName</key>\n    <string>Blatomatica</string>", "CFBundleDisplayName"),
    ("<key>CFBundleName</key>\n    <string>Blatomatica</string>", "CFBundleName"),
    ('app_icons = [":BlatomaticaAppIcon"]', "app_icons"),
    ('name = "BlatomaticaAppIcon"', "icon filegroup"),
]
for needle, label in checks:
    if needle not in text:
        raise SystemExit(f"FAIL: {label} is not branded")

if "<string>Telegram</string>" in text:
    raise SystemExit("FAIL: unbranded <string>Telegram</string> remains")
PY

icon_dir="$src/Telegram/Telegram-iOS/BlatomaticaIcons.xcassets/AppIcon.appiconset"
[ -f "$icon_dir/Contents.json" ] || fail "icon Contents.json missing"
[ -f "$icon_dir/Icon-1024-1024@1x.png" ] || fail "1024 icon missing"
python3 - "$icon_dir" <<'PY' || exit 1
import json
import pathlib
import sys

icon_dir = pathlib.Path(sys.argv[1])
contents = json.loads((icon_dir / "Contents.json").read_text(encoding="utf-8"))
images = contents.get("images") or []
if len(images) < 17:
    raise SystemExit(f"FAIL: expected 17 icon renditions, got {len(images)}")
for image in images:
    if not (icon_dir / image["filename"]).is_file():
        raise SystemExit(f"FAIL: missing icon file {image['filename']}")
unassigned = {p.name for p in icon_dir.glob("*.png")} - {i["filename"] for i in images}
if unassigned:
    raise SystemExit(f"FAIL: unassigned icon files: {sorted(unassigned)}")
PY

grep -q '"app": "7.4.7"' "$src/versions.json" || fail "versions.json app is not 7.4.7"
grep -q 'Blatomatica' "$src/Telegram/Telegram-iOS/InfoBazel.plist" \
  || fail "InfoBazel.plist is not branded"

make_py="$src/build-system/Make/Make.py"
grep -q "help='Build without app extensions.'" "$make_py" \
  || fail "build parser is not patched for --disableExtensions"
grep -q "common_build_args += \['--ios_signing_cert_name=-'\]" "$make_py" \
  || fail "build() is not patched for ad-hoc signing"
grep -q "common_build_args += \['--//Telegram:disableExtensions'\]" "$make_py" \
  || fail "build() is not patched for --disableExtensions"

echo "branding verification passed"
