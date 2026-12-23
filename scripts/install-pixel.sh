#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APK="$ROOT/android/app/build/outputs/apk/debug/app-debug.apk"

if command -v adb >/dev/null 2>&1; then
    ADB="$(command -v adb)"
elif [[ -x "/opt/homebrew/share/android-commandlinetools/platform-tools/adb" ]]; then
    ADB="/opt/homebrew/share/android-commandlinetools/platform-tools/adb"
elif [[ -x "$HOME/Library/Android/sdk/platform-tools/adb" ]]; then
    ADB="$HOME/Library/Android/sdk/platform-tools/adb"
else
    echo "ERROR: adb not found. Install via: brew install android-platform-tools" >&2
    exit 1
fi

if [[ ! -f "$APK" ]]; then
    echo "==> Building Android APK first..."
    (cd "$ROOT/android" && \
        JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home}" \
        ANDROID_HOME="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}" \
        ./gradlew assembleDebug --no-daemon)
fi

echo "==> Checking connected Pixel devices..."
"$ADB" devices -l

echo "==> Installing $APK..."
"$ADB" install -r "$APK"

FIRST_SERIAL="$("$ADB" devices | awk 'NR>1 && $2=="device" {print $1; exit}')"
if [[ -n "$FIRST_SERIAL" && "$FIRST_SERIAL" != *":"* && "$FIRST_SERIAL" != *"_adb-tls-connect"* && "$FIRST_SERIAL" != *"_adb._tcp"* ]]; then
    echo "==> Setting up wired USB-C tunnels on $FIRST_SERIAL..."
    "$ADB" -s "$FIRST_SERIAL" forward tcp:47471 tcp:47470
    "$ADB" -s "$FIRST_SERIAL" reverse tcp:47470 tcp:47470
    LINK_MSG="wired USB-C tunnel active"
else
    LINK_MSG="installed wirelessly (plug in a USB 3.2 cable anytime for wired USB-C mode)"
fi

echo "==> Launching Beamline on Pixel..."
"$ADB" shell am start -n com.beamline.app/.MainActivity
echo "==> Done! ($LINK_MSG)"
