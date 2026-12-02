#!/bin/bash
# The public Avo test key gives the guest APK a consistent upgrade signature.
set -euo pipefail
: "${ANDROID_HOME:?Set ANDROID_HOME to your Android SDK}"
: "${JAVA_HOME:?Set JAVA_HOME to your JDK}"
guest="$(cd "$(dirname "$0")" && pwd)"
avo_source="${MIKO_AVO_SOURCE:-$guest/../../../../../avo}"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
android="$ANDROID_HOME/platforms/android-36/android.jar"
tools="$ANDROID_HOME/build-tools/36.1.0"
"$tools/aapt2" link -I "$android" --manifest "$guest/AndroidManifest.xml" -o "$scratch/unsigned.apk"
"$JAVA_HOME/bin/javac" --release 8 -classpath "$android" -d "$scratch" "$guest/OpenActivity.java"
"$tools/d8" --release --min-api 34 --lib "$android" --output "$scratch" "$scratch/miko/guest/links/OpenActivity.class"
TZ=UTC touch -t 198101010000 "$scratch/classes.dex"
(cd "$scratch" && TZ=UTC zip -q -X unsigned.apk classes.dex)
"$tools/zipalign" -f 4 "$scratch/unsigned.apk" "$scratch/aligned.apk"
"$tools/apksigner" sign --ks "$avo_source/guest/links/debug.p12" --ks-type PKCS12 --ks-pass pass:android \
    --key-pass pass:android --v4-signing-enabled false --out "$guest/links.apk" "$scratch/aligned.apk"
"$tools/apksigner" verify "$guest/links.apk"
