#!/usr/bin/env bash
# Applies the Blatomatica look: the desktop palette, the launch animation and the settings header.
# Usage: apply-theme.sh <checkout-dir>
set -euo pipefail

src="${1:?usage: apply-theme.sh <checkout-dir>}"
overlay="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

theme_dir="$src/submodules/TelegramPresentationData/Sources"
splash_dir="$src/submodules/TelegramUI/Sources"
assets_dir="$src/submodules/TelegramUI/Images.xcassets"
make_theme="$theme_dir/MakePresentationTheme.swift"
app_delegate="$splash_dir/AppDelegate.swift"
profile_screen="$src/submodules/TelegramUI/Components/PeerInfo/ProfileScreen/Sources/ProfileScreenComponent.swift"
card_view="$src/submodules/TelegramUI/Components/PeerInfo/ProfileScreen/Sources/ProfileInfoCardView.swift"

for f in "$make_theme" "$app_delegate" "$profile_screen" "$card_view"; do
  [ -f "$f" ] || { echo "missing file: $f" >&2; exit 1; }
done
[ -f "$overlay/theme/BlatomaticaTheme.swift" ] || { echo "missing theme/BlatomaticaTheme.swift" >&2; exit 1; }
[ -f "$overlay/theme/BlatomaticaSplash.swift" ] || { echo "missing theme/BlatomaticaSplash.swift" >&2; exit 1; }
[ -f "$overlay/assets/ios-icon-1024.png" ] || { echo "missing assets/ios-icon-1024.png" >&2; exit 1; }

cp "$overlay/theme/BlatomaticaTheme.swift" "$theme_dir/BlatomaticaTheme.swift"
cp "$overlay/theme/BlatomaticaSplash.swift" "$splash_dir/BlatomaticaSplash.swift"

mkdir -p "$assets_dir/BlatomaticaSplash.imageset"
cp "$overlay/assets/ios-icon-1024.png" "$assets_dir/BlatomaticaSplash.imageset/BlatomaticaSplash.png"
cat > "$assets_dir/BlatomaticaSplash.imageset/Contents.json" <<'JSON'
{
  "images" : [
    {
      "filename" : "BlatomaticaSplash.png",
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
JSON

# Lucide line icons (ISC) replace the stock settings and tab glyphs; they are white masks under the
# row tint, so only the artwork changes.
copy_icon() {
  local file="$1" dir="$2"
  [ -f "$overlay/assets/lucide/$file" ] || { echo "missing assets/lucide/$file" >&2; exit 1; }
  [ -d "$dir" ] || { echo "missing icon set: $dir" >&2; exit 1; }
  cp "$overlay/assets/lucide/$file" "$dir/$file"
}
icons="$assets_dir/Item List/Icons"
copy_icon shieldprx.pdf "$icons/Proxy.imageset"
copy_icon bookmark.pdf "$icons/SavedMessages.imageset"
copy_icon phone.pdf "$icons/Phone.imageset"
copy_icon 2members.pdf "$icons/Members.imageset"
copy_icon devices.pdf "$icons/Devices.imageset"
copy_icon folder.pdf "$icons/Folder.imageset"
copy_icon bell.pdf "$icons/Notifications.imageset"
copy_icon lock.pdf "$icons/Privacy.imageset"
copy_icon storage.pdf "$icons/Data.imageset"
copy_icon appearance.pdf "$icons/Appearance.imageset"
copy_icon globe.pdf "$icons/Language.imageset"
copy_icon battery.pdf "$icons/PowerSaving.imageset"
copy_icon business.pdf "$icons/Business.imageset"
copy_icon profile.pdf "$icons/Profile.imageset"
copy_icon gramearnings.pdf "$icons/Earnings.imageset"
copy_icon support.pdf "$icons/Support.imageset"
copy_icon question.pdf "$icons/Faq.imageset"
copy_icon lamp.pdf "$icons/Tips.imageset"
copy_icon editstatus_30.pdf "$assets_dir/Settings/EditEmojiStatus.imageset"
copy_icon addphoto_30.pdf "$assets_dir/Settings/SetAvatar.imageset"
copy_icon addstatus_30.pdf "$assets_dir/Settings/SetEmojiStatus.imageset"
copy_icon Icon-22.pdf "$assets_dir/Settings/SetUsername.imageset"
copy_icon ic_tb_chats.pdf "$assets_dir/Chat List/Tabs/IconChats.imageset"
copy_icon ic_tb_calls.pdf "$assets_dir/Chat List/Tabs/IconCalls.imageset"
copy_icon feed.pdf "$assets_dir/Chat List/Tabs/IconNews.imageset"
copy_icon ic_tb_settings.pdf "$assets_dir/Chat List/Tabs/IconSettings.imageset"

python3 - "$make_theme" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

default_anchor = "    }\n    return theme\n}\n\npublic func customizePresentationTheme"
if default_anchor not in text:
    raise SystemExit("makeDefaultPresentationTheme tail anchor not found")
text = text.replace(default_anchor, "    }\n    return applyBlatomaticaPalette(theme)\n}\n\npublic func customizePresentationTheme", 1)

# The theme globals and every customizer keep the fork's palette as their base.
anchor = "            }\n    }\n    return theme\n}\n\n/// Where the chat's look rule"
if anchor not in text:
    raise SystemExit("makePresentationTheme tail anchor not found")
head, tail = text.split(anchor, 1)
head = head + "            }\n    }\n    return applyBlatomaticaPalette(theme)\n}\n\n/// Where the chat's look rule"
path.write_text(head + tail, encoding="utf-8")
PY

python3 - "$theme_dir/DefaultDayPresentationTheme.swift" "$theme_dir/DefaultDarkPresentationTheme.swift" "$theme_dir/DefaultDarkTintedPresentationTheme.swift" <<'PY'
import pathlib
import sys

for name in sys.argv[1:]:
    path = pathlib.Path(name)
    text = path.read_text(encoding="utf-8")
    stem = path.name
    if stem == "DefaultDayPresentationTheme.swift":
        global_anchor = "public let defaultPresentationTheme = makeDefaultDayPresentationTheme(serviceBackgroundColor: defaultServiceBackgroundColor, day: false, preview: false)"
        if global_anchor not in text:
            raise SystemExit(f"{stem}: defaultPresentationTheme global anchor not found")
        text = text.replace(global_anchor, "public let defaultPresentationTheme = applyBlatomaticaPalette(makeDefaultDayPresentationTheme(serviceBackgroundColor: defaultServiceBackgroundColor, day: false, preview: false))", 1)
    elif stem == "DefaultDarkPresentationTheme.swift":
        global_anchor = "public let defaultDarkPresentationTheme = makeDefaultDarkPresentationTheme(preview: false)"
        if global_anchor not in text:
            raise SystemExit(f"{stem}: defaultDarkPresentationTheme global anchor not found")
        text = text.replace(global_anchor, "public let defaultDarkPresentationTheme = applyBlatomaticaPalette(makeDefaultDarkPresentationTheme(preview: false))", 1)
    if text.count("        preview: theme.preview\n    )\n}") != 1:
        raise SystemExit(f"{stem}: PresentationTheme tail anchor not found")
    index = text.index("        preview: theme.preview\n    )\n}")
    start = text.rindex("    return PresentationTheme(\n", 0, index)
    end = index + len("        preview: theme.preview\n    )\n}")
    block = text[start:end]
    block = block.replace("    return PresentationTheme(", "    return applyBlatomaticaPalette(PresentationTheme(", 1)
    block = block[: -len("    )\n}")] + "    ))\n}"
    text = text[:start] + block + text[end:]
    path.write_text(text, encoding="utf-8")
PY

python3 - "$app_delegate" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

anchor = "        self.window?.makeKeyAndVisible()\n"
if anchor not in text:
    raise SystemExit("AppDelegate attach makeKeyAndVisible anchor not found")
patch = anchor + """
        // Blatomatica: the mark over the name for the first few seconds of the launch. It goes after
        // the scene attach, since a window made before then has no scene and never shows.
        if let window = self.window {
            BlatomaticaSplashView.present(in: window)
        }
"""
text = text.replace(anchor, patch, 1)
path.write_text(text, encoding="utf-8")
PY

python3 - "$profile_screen" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

# This target does not see the TelegramUI module, so the header gradient is local to it.
helper_anchor = "import LensTransition\n"
if helper_anchor not in text:
    raise SystemExit("ProfileScreenComponent import anchor not found")
text = text.replace(helper_anchor, helper_anchor + """
/// Blatomatica: the fork's violet-to-page Settings header, whatever colour the profile has.
private func blatomaticaHeaderColors() -> ProfileBackdropColors {
    return ProfileBackdropColors(center: ProfileRGB(rgb24: 0x6d3bd4), edge: ProfileRGB(rgb24: 0x0d0e12), text: nil)
}
""", 1)

anchor = "            let pageLook = profilePageLook(look, extent: View.colorExtent)\n"
if anchor not in text:
    raise SystemExit("ProfileScreenComponent pageLook anchor not found")
patch = """            // Blatomatica: Settings keeps the fork's violet header, whatever colour the profile has;
            // only the header takes it and the page under it stays the plain palette.
            let isBlatomaticaSettings = self.controller?.entry == .myProfile && self.snapshot?.isMyProfile == true
            if isBlatomaticaSettings {
                look = .colorful(blatomaticaHeaderColors())
            }
            let pageLook = isBlatomaticaSettings ? .standard : profilePageLook(look, extent: View.colorExtent)
"""
if anchor not in text:
    raise SystemExit("pageLook anchor not found")
text = text.replace(anchor, patch, 1)

own_anchor = """                var ownGradient: ProfileGradient?
                if case let .colorful(colors) = snapshot.look, !snapshot.isMediaOnly {
                    ownGradient = ProfileGradient(colors)
                }
"""
if own_anchor not in text:
    raise SystemExit("ProfileScreenComponent ownGradient anchor not found")
own_patch = """                var ownGradient: ProfileGradient?
                if self.controller?.entry == .myProfile {
                    ownGradient = ProfileGradient(blatomaticaHeaderColors())
                } else if case let .colorful(colors) = snapshot.look, !snapshot.isMediaOnly {
                    ownGradient = ProfileGradient(colors)
                }
"""
text = text.replace(own_anchor, own_patch, 1)
path.write_text(text, encoding="utf-8")
PY

python3 - "$card_view" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")

anchor = "    private let fill = ProfileCardFill()\n"
if anchor not in text:
    raise SystemExit("ProfileInfoCardView fill field anchor not found")
text = text.replace(anchor, anchor + "    /// Blatomatica: a hairline over the card's edge lifts it off the page.\n    private let border = CALayer()\n", 1)

init_anchor = """        self.fill.layer.cornerRadius = ProfileInfoCardView.cornerRadius
        self.fill.layer.masksToBounds = true
"""
if init_anchor not in text:
    raise SystemExit("ProfileInfoCardView init anchor not found")
init_patch = init_anchor + """        self.layer.addSublayer(self.border)
        self.border.cornerCurve = .continuous
        self.border.cornerRadius = ProfileInfoCardView.cornerRadius
        self.border.borderWidth = 1.0 / UIScreen.main.scale
        self.border.borderColor = UIColor(rgb: 0xffffff, alpha: 0.06).cgColor
"""
text = text.replace(init_anchor, init_patch, 1)

frame_anchor = "        self.fill.layer.frame = CGRect(origin: CGPoint(), size: size)\n"
if frame_anchor not in text:
    raise SystemExit("ProfileInfoCardView update anchor not found")
text = text.replace(frame_anchor, frame_anchor + "        self.border.frame = CGRect(origin: CGPoint(), size: size)\n", 1)
path.write_text(text, encoding="utf-8")
PY

echo "theme applied: palette, launch animation, settings header"
