# Beamline

High-speed, zero-cloud, bidirectional file transfer app built natively for your **MacBook Air M5 (24 GB)**, **MacBook Air M1**, and **Pixel 11** — with both **wired** and **wireless** modes, automatic fastest-path selection, parallel chunked TCP streaming, resume support, per-chunk CRC32, full-file SHA-256 verification, and optional AES-256-GCM encryption.

## Architecture

Both apps implement the exact same binary wire protocol (`Beamline v1`, see [PROTOCOL.md](PROTOCOL.md)):

- **macOS app** (`macos/`): Native Swift 6 + SwiftUI + POSIX TCP (`TCP_NODELAY`, 8 MiB socket buffers, positional `pread`/`pwrite`, optional `F_NOCACHE`) + Bonjour/AWDL peer-to-peer + UDP beacon fallback + automatic Thunderbolt Bridge / USB Ethernet / ADB tunnel detection + menu bar extra + QR pairing generator.
- **Android app** (`android/`): Native Kotlin + Jetpack Compose Material 3 + foreground service (WakeLock + MulticastLock so huge transfers survive screen lock) + `NsdManager` + UDP beacon fallback + Share Sheet integration + `MediaStore.Downloads` output (`Downloads/Beamline/`).

## Wired & Wireless Speed Paths

| Link | Route | Mode | Auto Priority | Typical Real Speed |
|---|---|---|---|---|
| **Mac M1 ↔ Mac M5** | Thunderbolt / USB4 cable (`bridge0`) | Wired | 1st (`100`) | **1.5–3.0 GB/s** (SSD-bound) |
| **Pixel 11 ↔ Mac** | USB-C cable via ADB tunnel (`127.0.0.1:47471` / `:47470`) | Wired | 2nd (`90`) | **300–800+ MB/s** (USB 3.2 cable) |
| **Pixel 11 ↔ Mac** | USB Tethering (CDC-NCM Ethernet) | Wired | 3rd (`85`) | **300–900+ MB/s** (driverless) |
| **Mac ↔ Mac** | Direct Wi-Fi Peer-to-Peer (AWDL) | Wireless | 4th (`60`) | **80–180 MB/s** (no router needed) |
| **All 3 devices** | Local Wi-Fi 5/6/6E/7 or Hotspot | Wireless | 5th (`50`) | **60–250+ MB/s** |

Use the **Auto / Wired / Wireless** toggle in either app to force a specific transport or let Beamline pick the fastest active route. Use **Test Link Speed** to measure pure network throughput (in memory, no disk overhead) — useful for spotting slow USB 2.0 charging cables.

## Quick Setup

### 1. Install on MacBook Air M5 (this Mac)
```bash
chmod +x scripts/*.sh macos/build_app.sh
./scripts/install-mac.sh
open /Applications/Beamline.app
```

### 2. Install on MacBook Air M1
Copy `/Applications/Beamline.app` directly to your MacBook Air M1's `/Applications/` folder (both are Apple Silicon `arm64`, macOS 14+).
- Optional for wired Pixel ↔ M1 USB-C ADB transfers: `brew install android-platform-tools`
- For Mac M1 ↔ M5 max speed: plug a **Thunderbolt 3/4/5 or USB4 cable** between the two Macs. Beamline automatically detects `bridge0` and prioritizes it over Wi-Fi.

### 3. Install on Pixel 11
1. On Pixel 11: enable **Settings → About phone → Build number (tap 7×)** → **Developer options → USB debugging**.
2. Plug Pixel 11 into this Mac with a **USB 3.2 (10 Gbps) USB-C cable** and accept the debugging prompt.
3. Run:
   ```bash
   ./scripts/install-pixel.sh
   ```
   This installs `app-debug.apk`, sets up `adb forward tcp:47471 tcp:47470` and `adb reverse tcp:47470 tcp:47470`, and launches Beamline on Pixel 11.

> **No USB Debugging?** Enable **USB tethering** (NCM mode) on Pixel 11 while plugged in over USB-C, or just stay on the same Wi-Fi network / hotspot.

## Diagnostics & Testing

- Check active Thunderbolt, Wi-Fi, USB Ethernet, and ADB tunnels:
  ```bash
  ./scripts/check-links.sh
  ```
- Run macOS protocol tests & multi-lane loopback throughput benchmark:
  ```bash
  cd macos && swift run -c release beamline-selftest
  ```
- Run Android JVM protocol tests & rebuild APK:
  ```bash
  cd android && JAVA_HOME=/opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home \
    ANDROID_HOME=/opt/homebrew/share/android-commandlinetools \
    ./gradlew testDebugUnitTest assembleDebug --no-daemon
  ```

## Security & Reliability

- **Per-chunk IEEE CRC32** with automatic retry (up to 3 attempts) if a chunk is corrupted in transit.
- **Full-file SHA-256** verification before atomically moving `.part` staging files into `Downloads/Beamline` (macOS & Android).
- **Resumable transfers** via chunk-range sidecars if a cable is unplugged or Wi-Fi drops.
- **Optional AES-256-GCM encryption** (on by default for wireless transfers; off/Turbo raw by default on direct wired cables; both toggles are configurable in Settings).
- **Optional 6-digit PIN pairing** storing a persistent HMAC secret per device.
- **Path-traversal protection** and automatic collision renaming (`file (1).ext`) prevent overwrites.
