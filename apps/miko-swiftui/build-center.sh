#!/bin/bash
# Build the native app with its real Rust helpers; never replace installed Miko.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
source "$root/apps/miko-swiftui/swift-compile.sh"
cargo build -p miko -p miko-swiftui-bridge
out="${MIKO_CENTER_OUT:-$root/target/swiftui-center}"
app="$out/miko simulator.app"
mkdir -p "$app/Contents/Resources/licenses" "$app/Contents/MacOS" "$app/Contents/Helpers" "$out/module-cache"
# Remove resources installed by earlier incremental development builds.
rm -f "$app/Contents/Resources/"{device-list,device-detail,device-stopped}.png
rm -rf "$app/Contents/Resources/fonts"
rm -f "$app/Contents/Resources/licenses/"OFL-{Geist,NotoKufiArabic}.txt
bash "$root/apps/miko-swiftui/stage-dev-runtime.sh" "$app"
bash crates/miko-backend/guest/build-identity.sh "$app/Contents/Resources/miko-identity-guest"
for helper in miko miko-center-bridge; do
  staged_helper="$(mktemp "$app/Contents/Helpers/.$helper.XXXXXX")"
  cp -p "$root/target/debug/$helper" "$staged_helper"
  mv -f "$staged_helper" "$app/Contents/Helpers/$helper"
done
miko_compile_swift "$app/Contents/MacOS/Miko" "$out/module-cache" debug
mkdir -p "$app/Contents/Resources/en.lproj" "$app/Contents/Resources/zh-Hans.lproj"
cp apps/miko-swiftui/Resources/en.lproj/InfoPlist.strings "$app/Contents/Resources/en.lproj/InfoPlist.strings"
cp apps/miko-swiftui/Resources/zh-Hans.lproj/InfoPlist.strings "$app/Contents/Resources/zh-Hans.lproj/InfoPlist.strings"
cp apps/miko-swiftui/Resources/en.lproj/Localizable.strings "$app/Contents/Resources/en.lproj/Localizable.strings"
cp apps/miko-swiftui/Resources/zh-Hans.lproj/Localizable.strings "$app/Contents/Resources/zh-Hans.lproj/Localizable.strings"
cp LICENSE-APACHE NOTICE apps/miko-swiftui/LICENSE-GPL "$app/Contents/Resources/licenses/"
cp apps/miko-swiftui/Resources/Miko.icns "$app/Contents/Resources/"
python3 "$root/apps/miko-swiftui/app-metadata.py" "$app/Contents/Info.plist" --development
printf 'APPL????' > "$app/Contents/PkgInfo"
python3 "$root/apps/miko-swiftui/check-deployment.py" "$app/Contents/MacOS/Miko" "$app/Contents/Info.plist"
python3 "$root/apps/miko-swiftui/app-metadata.py" --check "$app"
printf 'Built %s\n' "$app"
