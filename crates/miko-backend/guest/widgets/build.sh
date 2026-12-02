#!/bin/bash
# Build the Android widget host adapted from Avo guest/widgets.
set -euo pipefail
: "${ANDROID_HOME:?Set ANDROID_HOME to your Android SDK}"
: "${JAVA_HOME:?Set JAVA_HOME to your JDK}"
here="$(cd "$(dirname "$0")" && pwd)"
avo_source="${MIKO_AVO_SOURCE:-$here/../../../../../avo}"
scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
bt="$ANDROID_HOME/build-tools/36.1.0"
android="$ANDROID_HOME/platforms/android-36/android.jar"
mkdir -p "$scratch/res" "$scratch/classes" "$scratch/dex"
"$bt/aapt2" compile --dir "$here/res" -o "$scratch/res/compiled.zip"
"$bt/aapt2" link -I "$android" --manifest "$here/AndroidManifest.xml" -o "$scratch/unsigned.apk" "$scratch/res/compiled.zip"
"$JAVA_HOME/bin/javac" --release 17 -cp "$android" -d "$scratch/classes" "$here"/src/ly/miko/widgets/*.java
"$bt/d8" --release --min-api 34 --lib "$android" --output "$scratch/dex" "$scratch"/classes/ly/miko/widgets/*.class
TZ=UTC touch -t 198101010000 "$scratch/dex/classes.dex"
(cd "$scratch/dex" && zip -q -X -j "$scratch/unsigned.apk" classes.dex)
"$bt/zipalign" -f 4 "$scratch/unsigned.apk" "$scratch/aligned.apk"
"$bt/apksigner" sign --v4-signing-enabled false --ks "$avo_source/guest/widgets/debug.p12" --ks-type PKCS12 --ks-pass pass:android --key-pass pass:android --out "$here/miko-widgets.apk" "$scratch/aligned.apk"
"$bt/apksigner" verify "$here/miko-widgets.apk"
