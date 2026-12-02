#!/bin/bash
# Compatibility entry point for the current native window checks.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
exec bash "$root/apps/miko-swiftui/test-center-ui.sh" "$@"
