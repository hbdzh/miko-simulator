#!/bin/bash
set -euo pipefail
: "${ANDROID_HOME:?Set ANDROID_HOME to your Android SDK}"
: "${JAVA_HOME:?Set JAVA_HOME to your JDK}"
guest="$(cd "$(dirname "$0")" && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
android="$ANDROID_HOME/platforms/android-36/android.jar"
"$JAVA_HOME/bin/javac" --release 8 -classpath "$android" -d "$scratch" "$guest/GuestHelper.java" "$guest/SystemBridge.java" "$guest/AppMetadata.java" "$guest/MediaBridge.java" "$guest/SmsBridge.java" "$guest/SensorInput.java" "$guest/AudioInput.java"
"$ANDROID_HOME/build-tools/36.1.0/d8" --release --min-api 30 --lib "$android" \
    --output "$scratch" "$scratch"/miko/guest/*.class
cp "$scratch/classes.dex" "$guest/clipboard.dex"
ndk="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}"
"$ndk/toolchains/llvm/prebuilt/darwin-x86_64/bin/aarch64-linux-android30-clang" \
    -Os -shared -Wl,--strip-all -o "$guest/guest-vsock.so" "$guest/guest-vsock.c"
