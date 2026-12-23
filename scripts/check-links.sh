#!/usr/bin/env bash
set -euo pipefail

echo "=== Beamline Link Diagnostic ==="
echo "Device: $(scutil --get ComputerName 2>/dev/null || hostname) ($(sysctl -n machdep.cpu.brand_string))"
echo

echo "--- Thunderbolt Bridge (Mac <-> Mac 10-40 Gbps) ---"
ifconfig bridge0 2>/dev/null | grep -E "flags=|inet |inet6 |status:" || echo "bridge0 not active"
echo

echo "--- Active IPv4 Interfaces (Wi-Fi / USB Ethernet / NCM) ---"
ifconfig | awk '
/^[a-z0-9]+:/ { iface=$1 }
/inet / && $2 != "127.0.0.1" { print "  " iface " " $2 }
'
echo

echo "--- USB-C Android (ADB) ---"
ADB=""
for cand in "$(command -v adb 2>/dev/null || true)" \
    "/opt/homebrew/share/android-commandlinetools/platform-tools/adb" \
    "$HOME/Library/Android/sdk/platform-tools/adb"; do
    if [[ -n "$cand" && -x "$cand" ]]; then ADB="$cand"; break; fi
done
if [[ -n "$ADB" ]]; then
    echo "adb: $ADB"
    "$ADB" devices -l
    echo "forwards:"
    "$ADB" forward --list || true
    echo "reverses:"
    "$ADB" reverse --list || true
else
    echo "adb not installed (optional for wired Pixel transfer; install with: brew install android-platform-tools)"
fi
