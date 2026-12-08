#!/bin/bash
# Regression test for the AppKit game-window lifecycle. Requires a GUI session.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
bash "$root/apps/miko-swiftui/test-dock-activation.sh"
source "$root/apps/miko-swiftui/swift-target.sh"
out="$root/target/swiftui-tests"
mkdir -p "$out/module-cache"
center_sources=()
while IFS= read -r file; do
  [[ "$file" == Center/main.swift ]] || center_sources+=("$root/apps/miko-swiftui/$file")
done < "$root/apps/miko-swiftui/production-sources.txt"
miko_prepare_input
swiftc "${miko_input_flags[@]}" -D MIKO_TEST_PLAYER -target "$miko_swift_target" -module-cache-path "$out/module-cache" \
  "${center_sources[@]}" \
  apps/miko-swiftui/Tests/Window/main.swift -o "$out/window-lifecycle-tests"
"$out/window-lifecycle-tests"
