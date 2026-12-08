#!/bin/bash
# Actual AppKit hosting, focus and auxiliary-window regressions. Fake bridge only.
set -euo pipefail
# These focus/responder tests intentionally open windows. Never run them
# implicitly on a maintainer's working desktop; use an isolated CI session.
if [[ "${1:-}" != --interactive || "$#" != 1 ]]; then
  echo 'This suite opens visible windows and may take focus. Use --interactive in a dedicated GUI session.' >&2
  exit 2
fi
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
source "$root/apps/miko-swiftui/swift-target.sh"
out="$root/target/swiftui-center-ui"
mkdir -p "$out/module-cache"
center_sources=()
while IFS= read -r file; do
  [[ "$file" == Center/main.swift ]] || center_sources+=("$root/apps/miko-swiftui/$file")
done < "$root/apps/miko-swiftui/production-sources.txt"
test_source="$root/apps/miko-swiftui/Tests/CenterUI/V2/main.swift"
miko_prepare_input
swiftc "${miko_input_flags[@]}" -D MIKO_TEST_PLAYER -target "$miko_swift_target" -module-cache-path "$out/module-cache" \
  "${center_sources[@]}" \
  "$test_source" -o "$out/center-ui-tests"
mkdir -p "$out/en.lproj" "$out/zh-Hans.lproj"
cp "$root/apps/miko-swiftui/Resources/en.lproj/Localizable.strings" "$out/en.lproj/"
cp "$root/apps/miko-swiftui/Resources/zh-Hans.lproj/Localizable.strings" "$out/zh-Hans.lproj/"
miko_ui_home="$(mktemp -d "${TMPDIR:-/tmp}/miko-center-ui.XXXXXX")"
trap 'rm -rf "$miko_ui_home"' EXIT
mkdir -p "$miko_ui_home/data"
cp "$root/apps/miko-swiftui/Tests/CenterUI/center-fixture.py" "$miko_ui_home/fixture"
chmod +x "$miko_ui_home/fixture"
python3 "$root/apps/miko-swiftui/Tests/CenterUI/fixture-tests.py"
# LaunchServices grants the interactive test process keyboard focus.
app="$miko_ui_home/Miko Window Tests.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$out/center-ui-tests" "$app/Contents/MacOS/CenterUITests"
cp -R "$out/en.lproj" "$out/zh-Hans.lproj" "$app/Contents/Resources/"
plist="$app/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string local.miko.window-tests "$plist"
plutil -insert CFBundleExecutable -string CenterUITests "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
open -n -W -a "$app" --env "MIKO_HOME=$miko_ui_home" --env MIKO_CENTER_FIXTURE=1 \
  --env MIKO_UI_DELETE_NOOP=00000000-0000-4000-8000-000000000002 \
  --env "MIKO_PANEL_FOCUSED_ONLY=${MIKO_PANEL_FOCUSED_ONLY:-}" \
  --env "MIKO_PANEL_RAPID_ITERATIONS=${MIKO_PANEL_RAPID_ITERATIONS:-}" \
  --env "MIKO_PANEL_RAPID_ONLY=${MIKO_PANEL_RAPID_ONLY:-}" \
  --stdout "$miko_ui_home/stdout" --stderr "$miko_ui_home/stderr" --args "$miko_ui_home/fixture"
cat "$miko_ui_home/stdout" "$miko_ui_home/stderr"
# open -W does not return the application's exit status.
grep -Eq '^(V2 native windows passed|Focused panel close passed|Rapid panel transitions passed)' "$miko_ui_home/stdout"
