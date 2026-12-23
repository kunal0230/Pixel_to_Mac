# Beamline v1 Wire Protocol

Beamline is a high-speed, zero-cloud, bidirectional file transfer protocol connecting macOS (Apple Silicon M1/M5) and Android (Pixel 11) over wired (Thunderbolt Bridge, USB Ethernet/NCM, USB-C ADB tunnel) and wireless (Wi-Fi 5/6/6E/7, AWDL peer-to-peer, hotspot) links.

## Ports & Discovery

- **TCP Control & Default Server Port**: `47470`
- **ADB USB-C Forwarded Port (Mac -> Pixel)**: `47471` (forwards to Pixel `47470`)
- **ADB USB-C Reversed Port (Pixel -> Mac)**: `47470` (reverses to Mac `47470`)
- **UDP Beacon Fallback Port**: `47472` (JSON discovery packet broadcast/multicast on active subnets every 2 seconds while app is open)
- **mDNS / Bonjour Service Type**: `_beamline._tcp.`
  - TXT records:
    - `id`: UUID string (deviceId)
    - `name`: human-readable device name
    - `model`: hardware model (e.g. `MacBook Air M5`, `Pixel 11`)
    - `plat`: `macos` or `android`
    - `ver`: `1`
    - `port`: listening TCP port (decimal string)

## Link Priority Classification

When a peer is discovered on multiple paths, `Auto (Fastest)` selects the highest score:

| Link Type | Example Interface / Host | Mode | Priority |
|---|---|---|---|
| Thunderbolt / USB4 Bridge | `bridge0`, `thunderbolt` | Wired | 100 |
| USB-C ADB Direct Tunnel | `127.0.0.1:47471` (forward) / `127.0.0.1:47470` (reverse) | Wired | 90 |
| Wired Ethernet / USB NCM | `en2`/`en3`/`usb*`/`ncm*`/`eth*`/`rndis*` | Wired | 85 |
| Peer-to-Peer Wi-Fi Direct / AWDL | `awdl0` | Wireless | 60 |
| LAN Wi-Fi / Hotspot | `en0`/`wlan*`/`ap*` | Wireless | 50 |
| Manual / Unknown IP | user-supplied host | Auto/Manual | 40 |

The user can override link selection with: `Auto (Fastest)`, `Wired Only`, or `Wireless Only`.

## TCP Connection Magic & Role

Immediately after TCP connect, the client sends 5 bytes:
- Magic: `"BLN1"` (`0x42 0x4C 0x4E 0x31`)
- Role:
  - `0x01`: Control session
  - `0x02`: Parallel data lane

All multi-byte integers are **Big Endian (network byte order)**.

## Control Session (`0x01`)

Frame format:
```
[type: u8][length: u32 BE][payload: UTF-8 JSON bytes]
```

Maximum control frame length: `16 MiB` (`16 * 1024 * 1024`).

### Control Frame Types

| Type | Name | Direction | Purpose |
|---|---|---|---|
| `0x01` | `HELLO` | Client -> Server | Identify client, version, platform, capabilities |
| `0x02` | `HELLO_ACK` | Server -> Client | Identify server, pairing state, auth nonce |
| `0x03` | `PAIR_REQUEST` | Client -> Server | Submit HMAC proof of 6-digit PIN or trusted device token |
| `0x04` | `PAIR_RESULT` | Server -> Client | Accept/reject pairing; returns persistent `authToken` |
| `0x10` | `TRANSFER_OFFER` | Sender -> Receiver | Propose batch of files, chunk size, parallel lane count, encryption |
| `0x11` | `TRANSFER_ACCEPT` | Receiver -> Sender | Accept (with lane token, negotiated params, resume ranges) or reject |
| `0x12` | `TRANSFER_CANCEL` | Either | Cancel active session |
| `0x14` | `FILE_HASH` | Sender -> Receiver | Full-file SHA-256 hex digest once sender finishes reading file |
| `0x15` | `FILE_VERIFIED` | Receiver -> Sender | Confirm file size + SHA-256 verification and final commit |
| `0x16` | `SESSION_COMPLETE` | Receiver -> Sender | Confirm entire transfer batch completed cleanly |
| `0x17` | `PING` | Either | Keepalive / latency check |
| `0x18` | `PONG` | Either | Reply to `PING` |
| `0x19` | `PROGRESS` | Receiver -> Sender | Periodic byte progress & instantaneous rate feedback |
| `0x20` | `BENCHMARK_START` | Client -> Server | Request synthetic in-memory throughput test |
| `0x21` | `BENCHMARK_READY` | Server -> Client | Acknowledge benchmark with `sessionId` and `sessionToken` |
| `0x22` | `BENCHMARK_RESULT` | Server -> Client | Final bytes received, elapsed ms, throughput MB/s |
| `0x1F` | `ERROR` | Either | Human-readable error message and error code |

### Security & Pairing

- Each device generates a persistent random `deviceId` (UUID) and a rotating 6-digit pairing PIN (user can view/regenerate it in Settings or scan the pairing QR code).
- When a client connects without a trusted token, the receiver checks:
  - If `requirePairing` is enabled on the receiver: client must pass `PAIR_REQUEST` matching the 6-digit PIN (or receiver grants trust interactively).
  - Once paired, both peers store a 32-byte shared `pairSecret` (hex) keyed by `deviceId`. Subsequent connections authenticate via `HMAC-SHA256(pairSecret, nonce)`.
- Each transfer session generates a random 32-byte `sessionToken` returned in `TRANSFER_ACCEPT` (or `BENCHMARK_READY`). Every parallel data lane must prove possession of `sessionToken` via `HMAC-SHA256(sessionToken, sessionId + ":" + laneIndex)`.
- Optional **Data Lane Encryption**: when `encrypt: true`, every chunk payload is encrypted using **AES-256-GCM** with key `SHA-256(sessionToken || "beamline-gcm-v1")`, fresh 12-byte random nonce, and 16-byte authentication tag. Associated data (AAD) binds `fileId || chunkIndex || offset || plaintextLength`. Wired direct cables may use Turbo (raw) mode for maximum disk-bound throughput; wireless transfers default to encryption ON.

### Protocol Extensions (Backward-Compatible Optional Fields)

- **Inline Merkle Verification (`checksumMode: "merkle"`, capability `"merkle"`)**:
  - Sender & receiver compute `SHA-256(plaintext)` per chunk in RAM during transfer (zero post-transfer disk readback on either end).
  - Final `FILE_HASH` carries `SHA-256("BLN-MERKLE-V1" || H(0) || H(1) || ... || H(n-1))` over ordered chunk digests.
  - Falls back to full-file SHA-256 automatically if resuming from chunks not hashed in the current session.
- **Zero-Copy `sendfile()` Fast Path (`skipChunkCRC: true`, capability `"skip-crc"`)**:
  - Used on macOS when encryption and per-file hashing are off, sending `[29B chunk header] + file pages` via `Darwin.sendfile()`.
- **Streaming Folder Bundling (`isBundle: true`, capability `"bundle"`)**:
  - Small-file batches (`>= 8` files, `< 2 MiB` average) pack uncompressed into one `BLB1` stream:
    `["BLB1": 4B][count: u32 BE]` followed by `[pathLen: u16 BE][utf8 relPath][size: u64 BE][mtimeMs: i64 BE][bytes]`.
  - Unpacked atomically into `Downloads/Beamline/` with traversal sanitization & collision renaming.
- **RTT-Adaptive Tuning & Dual-Link Striping**:
  - Before offering, sender runs a `PING`/`PONG` RTT probe: on Wi-Fi, `RTT >= 20 ms` selects `1` lane (`1 MiB`), `RTT >= 8 ms` selects `2` lanes (`2 MiB`), else `4` lanes (`2 MiB`).
  - Optional dual-link striping dispatches extra lanes across a secondary endpoint pulling from the shared chunk queue, degrading gracefully back to primary if the secondary link drops.

### Resume Semantics

- Each incoming file writes into a staging file (`<stagingDir>/<sessionId>/<fileId>.part`) accompanied by a resume state sidecar keyed by `(senderDeviceId, relativePath, size, mtimeMs, chunkSize)`.
- In `TRANSFER_ACCEPT`, receiver lists `completedRanges` (inclusive start, exclusive end chunk indices, e.g. `[[0, 12], [14, 20]]`).
- Sender only transmits missing chunks.
- On completion of all chunks, receiver validates `FILE_HASH` (full-file SHA-256) if `verifySha256` is enabled, atomically moves the completed file into its destination path (auto-renaming `name (1).ext` on collision to prevent accidental overwrites), and deletes the staging sidecar.

## Parallel Data Lane (`0x02`)

### Lane Handshake

Client writes immediately after `"BLN1" + 0x02`:
- `sessionId`: 36-byte ASCII UUID (lowercase hyphenated)
- `laneIndex`: `u16 BE`
- `hmac`: 32-byte `HMAC-SHA256(sessionToken, sessionId + ":" + laneIndex)`

Server responds with 1 byte:
- `0x01`: Accepted (ready for chunk frames)
- `0x00`: Rejected (connection closed)

### Data Lane Frames (Client -> Server)

1. **Chunk Frame (`0xD0`)**:
   ```
   [0xD0: u8]
   [fileId: u32 BE]
   [chunkIndex: u32 BE]
   [offset: u64 BE]
   [plaintextLen: u32 BE]
   [wireLen: u32 BE]
   [crc32: u32 BE]           // IEEE CRC32 over plaintext
   [wirePayload: wireLen]    // raw plaintext if unencrypted, or [12B nonce][ciphertext][16B tag] if encrypted
   ```
2. **Benchmark Burst Frame (`0xD1`)**:
   ```
   [0xD1: u8]
   [seq: u32 BE]
   [payloadLen: u32 BE]
   [payload: payloadLen]     // discarded immediately in memory (never written to disk)
   ```
3. **Lane Done (`0xDF`)**:
   ```
   [0xDF: u8]
   ```

### Data Lane Acks (Server -> Client, pipelined asynchronously)

1. **Chunk Ack (`0xA0`)**:
   ```
   [0xA0: u8]
   [fileId: u32 BE]
   [chunkIndex: u32 BE]
   [status: u8]   // 0 = OK, 1 = CRC/Decrypt mismatch (retry), 2 = IO error
   ```
2. **Lane Done Ack (`0xAF`)**:
   ```
   [0xAF: u8]
   ```

### Pipelining & Socket Tuning

- `TCP_NODELAY = 1` on both control and data sockets.
- Socket send/receive buffers requested: `8 MiB` on macOS, `4 MiB` on Android (OS clamps to kernel max cleanly).
- Up to `4` in-flight chunks per lane (concurrent reader handles acks while writer streams chunks).
- Default chunk sizes & lane counts:
  - Thunderbolt Bridge / Wired Ethernet: `8 MiB`, `4` lanes (user tunable up to `12` lanes)
  - USB-C ADB / USB Ethernet: `4 MiB`, `4` lanes
  - Wi-Fi / AWDL / Hotspot: `2 MiB`, `4` lanes
