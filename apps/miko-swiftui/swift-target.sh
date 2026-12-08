#!/bin/bash
# Source after setting root to the repository root. The production bundle's
# minimum version is also the compiler deployment target, independent of the
# SDK/host version or an inherited MACOSX_DEPLOYMENT_TARGET.
miko_minimum_macos="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$root/packaging/swiftui/Miko-Info.plist.in")"
# Match the native Rust helpers (production is arm64; CI may run on Intel).
miko_swift_target="$(uname -m)-apple-macosx${miko_minimum_macos}"

# The player uses the same C ABI for production, snapshots and Swift checks.
miko_prepare_input() {
  local mode="${1:-debug}"
  local cargo_profile=dev
  if [[ "$mode" == release ]]; then cargo_profile=release; fi
  # A workspace build can relink the bridge with a different feature set
  # while swiftc is reading its archive. Keep this input stable for Swift.
  local target_dir="${CARGO_TARGET_DIR:-$root/target}/swift-input"
  cargo build --manifest-path "$root/Cargo.toml" --target-dir "$target_dir" -p miko-swiftui-bridge --lib --profile "$cargo_profile" --locked
  miko_input_flags=(-I "$root/apps/miko-swiftui/bridge/include" "$target_dir/$mode/libmiko_input.a")
}
