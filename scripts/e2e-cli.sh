#!/bin/bash
# Smoke-test Avo through the same CLI and daemon shipped in the app.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
: "${MIKO_AVO_IMAGE:?Set MIKO_AVO_IMAGE to an unpacked Cuttlefish arm64 image}"
scratch="$(mktemp -d /tmp/miko-avo-e2e.XXXXXX)"
export MIKO_HOME="$scratch"
bin="$root/target/debug/miko"
cleanup() {
  local status=$?
  "$bin" daemon stop >/dev/null 2>&1 || true
  if [[ "$status" -eq 0 ]]; then
    rm -rf -- "$scratch"
  else
    printf 'Avo logs and test data: %s\n' "$scratch" >&2
  fi
}
trap cleanup EXIT
cargo build --locked -p miko
for device in alpha beta; do
  "$bin" device create "$device" --image-dir "$MIKO_AVO_IMAGE"
  "$bin" device start "$device"
  "$bin" call media.screenshot "{\"device\":\"$device\",\"path\":\"$scratch/$device.png\"}"
  test -s "$scratch/$device.png"
done
"$bin" device list
"$bin" input-sync start alpha beta
"$bin" input-sync stop
"$bin" device stop alpha
"$bin" device stop beta
"$bin" device list
