#!/bin/bash
# Build the standalone arm64 guest tool from the existing identity implementation.
set -euo pipefail
root="$(cd "$(dirname "$0")/../../.." && pwd)"
output="${1:?usage: build-identity.sh OUTPUT}"
sysroot="$(rustc --print sysroot)"
host="$(rustc -vV | sed -n 's/^host: //p')"
mkdir -p "$(dirname "$output")"
rustc --target aarch64-unknown-linux-musl --edition 2024 \
  -C linker-flavor=ld.lld -C "linker=$sysroot/lib/rustlib/$host/bin/rust-lld" \
  -C opt-level=s -C strip=symbols \
  "$root/crates/miko-backend/guest/identity-main.rs" -o "$output"
