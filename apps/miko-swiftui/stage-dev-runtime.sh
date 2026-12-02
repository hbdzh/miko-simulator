#!/bin/bash
# Assemble the same runtime as release builds and give the local VMM its HVF entitlement.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
app="${1:?development app path required}"
if [[ -z "${MIKO_PLATFORM_TOOLS_DIR:-}" && -z "${ANDROID_HOME:-}" && -z "${ANDROID_SDK_ROOT:-}" ]]; then
  if adb="$(command -v adb)"; then
    export MIKO_PLATFORM_TOOLS_DIR="$(dirname "$adb")"
  fi
fi
stage="$(mktemp -d "${TMPDIR:-/tmp}/miko-stage-runtime.XXXXXX")"
trap 'rm -rf -- "$stage"' EXIT
(cd "$root" && cargo xtask stage-runtime "$stage")
codesign --force --sign - --entitlements "$root/packaging/macos/avo-vmm.entitlements" "$stage/Contents/Helpers/avo-vmm"
codesign --verify --strict -R='entitlement["com.apple.security.hypervisor"] exists' "$stage/Contents/Helpers/avo-vmm"
rsync -a --checksum "$stage/Contents/" "$app/Contents/"
