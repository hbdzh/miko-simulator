#!/bin/bash
# Source after setting root; the caller supplies the output path and mode.
source "$root/apps/miko-swiftui/swift-target.sh"
miko_compile_swift() {
  local binary="$1" cache="$2" mode="$3"
  local -a flags=(-Onone)
  if [ "$mode" = release ]; then flags=(-O); fi
  mkdir -p "$cache"
  local -a swift_files=()
  local relative
  while IFS= read -r relative; do
    swift_files+=("$root/apps/miko-swiftui/$relative")
  done < "$root/apps/miko-swiftui/production-sources.txt"
  miko_prepare_input "$mode"
  CLANG_MODULE_CACHE_PATH="$cache" swiftc "${miko_input_flags[@]}" "${flags[@]}" -target "$miko_swift_target" \
    -module-cache-path "$cache" "${swift_files[@]}" -o "$binary"
}
