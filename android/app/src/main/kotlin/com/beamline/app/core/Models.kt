package com.beamline.app.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json

object BeamlineConstants {
    const val PROTOCOL_VERSION = 1
    const val APP_VERSION = "1.0.0"
    const val DEFAULT_PORT = 47470
    const val ADB_FORWARD_PORT = 47471
    const val UDP_BEACON_PORT = 47472
    const val MDNS_SERVICE_TYPE = "_beamline._tcp."
    val MAGIC = byteArrayOf(0x42, 0x4C, 0x4E, 0x31) // "BLN1"
    const val ROLE_CONTROL: Byte = 0x01
    const val ROLE_DATA_LANE: Byte = 0x02

    const val FRAME_HELLO: Byte = 0x01
    const val FRAME_HELLO_ACK: Byte = 0x02
    const val FRAME_PAIR_REQUEST: Byte = 0x03
    const val FRAME_PAIR_RESULT: Byte = 0x04
    const val FRAME_TRANSFER_OFFER: Byte = 0x10
    const val FRAME_TRANSFER_ACCEPT: Byte = 0x11
    const val FRAME_TRANSFER_CANCEL: Byte = 0x12
    const val FRAME_FILE_HASH: Byte = 0x14
    const val FRAME_FILE_VERIFIED: Byte = 0x15
    const val FRAME_SESSION_COMPLETE: Byte = 0x16
    const val FRAME_PING: Byte = 0x17
    const val FRAME_PONG: Byte = 0x18
    const val FRAME_PROGRESS: Byte = 0x19
    const val FRAME_ERROR: Byte = 0x1F
    const val FRAME_BENCHMARK_START: Byte = 0x20
    const val FRAME_BENCHMARK_READY: Byte = 0x21
    const val FRAME_BENCHMARK_RESULT: Byte = 0x22

    const val DATA_CHUNK: Byte = 0xD0.toByte()
    const val DATA_BENCHMARK_BURST: Byte = 0xD1.toByte()
    const val DATA_LANE_DONE: Byte = 0xDF.toByte()
    const val DATA_CHUNK_ACK: Byte = 0xA0.toByte()
    const val DATA_LANE_DONE_ACK: Byte = 0xAF.toByte()

    const val MAX_CONTROL_FRAME_BYTES = 16 * 1024 * 1024
    const val MAX_CHUNK_PAYLOAD_BYTES = 32 * 1024 * 1024
    const val SOCKET_BUFFER_BYTES = 4 * 1024 * 1024
    const val IN_FLIGHT_PER_LANE = 8
    val GCM_KEY_SALT = "beamline-gcm-v1".toByteArray(Charsets.UTF_8)

    val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }
}

enum class ConnectionMode(val id: String, val label: String, val shortLabel: String) {
    AUTO("auto", "Auto (Fastest)", "Auto"),
    WIRED_ONLY("wired", "Wired Only", "Wired"),
    WIRELESS_ONLY("wireless", "Wireless Only", "Wireless")
}

@Serializable
enum class LinkType(val priority: Int, val isWired: Boolean, val displayName: String, val shortName: String) {
    thunderbolt(100, true, "Thunderbolt Bridge", "Thunderbolt"),
    usbADB(90, true, "USB-C Cable (ADB)", "USB-C"),
    wiredEthernet(85, true, "Wired Ethernet / USB", "USB Eth"),
    peerToPeerWiFi(60, false, "Direct Wi-Fi", "Direct"),
    wifi(50, false, "Wi-Fi", "Wi-Fi"),
    manual(40, false, "Direct IP", "Direct");

    val recommendedChunkSize: Int
        get() = when (this) {
            thunderbolt, wiredEthernet -> 4 * 1024 * 1024
            usbADB -> 4 * 1024 * 1024
            peerToPeerWiFi, wifi, manual -> 2 * 1024 * 1024
        }

    val recommendedLanes: Int
        get() = 4
}

data class PeerEndpoint(
    val host: String,
    val port: Int,
    val interfaceName: String? = null,
    val linkType: LinkType,
    val source: String,
    val lastSeenMs: Long = System.currentTimeMillis()
) {
    val id: String get() = "$host:$port:${interfaceName ?: ""}"
}

data class PeerDevice(
    val id: String,
    val name: String,
    val model: String,
    val platform: String,
    val endpoints: List<PeerEndpoint>,
    val isTrusted: Boolean = false,
    val lastSpeedMBps: Double? = null,
    val lastLinkUsed: LinkType? = null,
    val lastSeenMs: Long = System.currentTimeMillis()
) {
    val sortedEndpoints: List<PeerEndpoint>
        get() = endpoints.sortedWith(
            compareByDescending<PeerEndpoint> { it.linkType.priority }
                .thenBy { it.host.contains(":") }
                .thenByDescending { it.lastSeenMs }
        )

    fun bestEndpoint(mode: ConnectionMode): PeerEndpoint? {
        val sorted = sortedEndpoints
        return when (mode) {
            ConnectionMode.AUTO -> sorted.firstOrNull()
            ConnectionMode.WIRED_ONLY -> sorted.firstOrNull { it.linkType.isWired }
            ConnectionMode.WIRELESS_ONLY -> sorted.firstOrNull { !it.linkType.isWired && it.linkType != LinkType.manual }
                ?: sorted.firstOrNull { !it.linkType.isWired }
        }
    }
}

@Serializable
data class FileMetadata(
    val fileId: Int,
    val relativePath: String,
    val size: Long,
    val mtimeMs: Long
)

@Serializable
data class ChunkRange(
    val start: Int, // inclusive
    val end: Int    // exclusive
)

@Serializable
data class ResumeFileState(
    val fileId: Int,
    val completedRanges: List<ChunkRange>,
    val chunkSize: Int
)

// MARK: - Control Payloads

@Serializable
data class HelloPayload(
    val protocolVersion: Int,
    val deviceId: String,
    val deviceName: String,
    val deviceModel: String,
    val platform: String,
    val appVersion: String,
    val port: Int,
    val capabilities: List<String>,
    val authNonce: String? = null,
    val requiresPairing: Boolean? = null,
    val isKnownPeer: Boolean? = null
)

@Serializable
data class PairRequestPayload(
    val deviceId: String,
    val deviceName: String,
    val deviceModel: String,
    val platform: String,
    val mode: String,
    val proof: String
)

@Serializable
data class PairResultPayload(
    val accepted: Boolean,
    val reason: String? = null,
    val pairSecret: String? = null
)

@Serializable
data class TransferOfferPayload(
    val sessionId: String,
    val senderDeviceId: String,
    val senderName: String,
    val batchName: String,
    val totalBytes: Long,
    val chunkSize: Int,
    val parallelLanes: Int,
    val encrypt: Boolean,
    val verifySha256: Boolean,
    val checksumMode: String? = null,
    val skipChunkCRC: Boolean? = null,
    val isBundle: Boolean? = null,
    val bundleRootName: String? = null,
    val files: List<FileMetadata>
)

@Serializable
data class TransferAcceptPayload(
    val sessionId: String,
    val accepted: Boolean,
    val reason: String? = null,
    val sessionToken: String? = null,
    val lanes: Int,
    val chunkSize: Int,
    val encrypt: Boolean,
    val verifySha256: Boolean,
    val checksumMode: String? = null,
    val skipChunkCRC: Boolean? = null,
    val resumeState: List<ResumeFileState>
)

@Serializable
data class TransferCancelPayload(
    val sessionId: String,
    val reason: String? = null
)

@Serializable
data class FileHashPayload(
    val sessionId: String,
    val fileId: Int,
    val sha256: String
)

@Serializable
data class FileVerifiedPayload(
    val sessionId: String,
    val fileId: Int,
    val ok: Boolean,
    val savedPath: String? = null,
    val error: String? = null
)

@Serializable
data class SessionCompletePayload(
    val sessionId: String,
    val ok: Boolean,
    val totalBytes: Long,
    val elapsedMs: Long,
    val averageMBps: Double,
    val savedPaths: List<String>
)

@Serializable
data class PingPongPayload(
    val tsMs: Long
)

@Serializable
data class ErrorPayload(
    val code: String,
    val message: String
)

@Serializable
data class BenchmarkStartPayload(
    val sessionId: String,
    val senderDeviceId: String,
    val senderName: String,
    val plannedBytes: Long,
    val durationMs: Long,
    val parallelLanes: Int,
    val chunkSize: Int
)

@Serializable
data class BenchmarkReadyPayload(
    val sessionId: String,
    val sessionToken: String,
    val accepted: Boolean,
    val lanes: Int
)

@Serializable
data class BenchmarkResultPayload(
    val sessionId: String,
    val bytesReceived: Long,
    val elapsedMs: Long,
    val averageMBps: Double
)

@Serializable
data class UDPBeaconPayload(
    val magic: String,
    val deviceId: String,
    val deviceName: String,
    val deviceModel: String,
    val platform: String,
    val port: Int,
    val tsMs: Long
)

@Serializable
data class PairingQRPayload(
    val v: Int,
    val id: String,
    val name: String,
    val model: String,
    val port: Int,
    val pin: String,
    val hosts: List<String>
)

// MARK: - App State Models

@Serializable
enum class TransferDirection { sending, receiving }

@Serializable
enum class TransferState {
    connecting,
    waitingApproval,
    transferring,
    verifying,
    completed,
    cancelled,
    failed
}

data class TransferItem(
    val id: String,
    val direction: TransferDirection,
    val peerId: String,
    val peerName: String,
    val linkType: LinkType,
    val batchName: String,
    val fileCount: Int,
    val totalBytes: Long,
    val bytesTransferred: Long,
    val currentMBps: Double,
    val averageMBps: Double,
    val peakMBps: Double,
    val lanes: Int,
    val encrypted: Boolean,
    val state: TransferState,
    val errorMessage: String? = null,
    val savedPaths: List<String> = emptyList(),
    val savedUris: List<String> = emptyList(),
    val startedAtMs: Long = System.currentTimeMillis(),
    val finishedAtMs: Long? = null
) {
    val progress: Float
        get() = if (totalBytes <= 0) (if (state == TransferState.completed) 1f else 0f)
        else (bytesTransferred.toDouble() / totalBytes.toDouble()).coerceIn(0.0, 1.0).toFloat()

    val etaSeconds: Double?
        get() {
            if (state != TransferState.transferring || currentMBps <= 0.1 || bytesTransferred >= totalBytes) return null
            val remainingMB = (totalBytes - bytesTransferred).toDouble() / (1024.0 * 1024.0)
            return remainingMB / currentMBps
        }
}

@Serializable
data class TransferHistoryRecord(
    val id: String,
    val direction: TransferDirection,
    val peerName: String,
    val linkType: LinkType,
    val batchName: String,
    val fileCount: Int,
    val totalBytes: Long,
    val averageMBps: Double,
    val encrypted: Boolean,
    val state: TransferState,
    val savedPaths: List<String>,
    val savedUris: List<String> = emptyList(),
    val finishedAtMs: Long,
    val errorMessage: String? = null,
    val elapsedMs: Long? = null
)

@Serializable
data class PairedPeerRecord(
    val id: String,
    val name: String,
    val model: String,
    val platform: String,
    val pairSecretHex: String,
    val pairedAtMs: Long
)

@Serializable
data class BeamlineSettings(
    val connectionMode: String = "auto",
    val parallelLanes: Int = 0, // 0 = auto
    val chunkSizeMB: Int = 0,   // 0 = auto
    val encryptWireless: Boolean = true,
    val encryptWired: Boolean = false,
    val verifySha256: Boolean = true,
    val autoAcceptTrusted: Boolean = true,
    val requirePairingPin: Boolean = false,
    val useMerkleVerify: Boolean = true,
    val enableFolderBundling: Boolean = true,
    val enableDualLinkStriping: Boolean = false
) {
    val modeEnum: ConnectionMode
        get() = ConnectionMode.entries.firstOrNull { it.id == connectionMode } ?: ConnectionMode.AUTO
}

data class BenchmarkReport(
    val peerName: String,
    val linkType: LinkType,
    val bytesTransferred: Long,
    val elapsedMs: Long,
    val megabytesPerSec: Double,
    val gigabitsPerSec: Double,
    val lanes: Int
)

data class LocalInterfaceSummary(
    val name: String,
    val address: String,
    val linkType: LinkType,
    val isIPv6: Boolean
)

data class IncomingTransferPrompt(
    val sessionId: String,
    val senderName: String,
    val batchName: String,
    val fileCount: Int,
    val totalBytes: Long,
    val linkType: LinkType,
    val encrypted: Boolean,
    val decide: (Boolean) -> Unit
)

object BeamlineFormat {
    fun bytes(count: Long): String {
        val units = arrayOf("B", "KB", "MB", "GB", "TB")
        var v = count.toDouble()
        var i = 0
        while (v >= 1024.0 && i < units.lastIndex) {
            v /= 1024.0
            i++
        }
        return if (i == 0) "$count B"
        else String.format(if (v >= 100) "%.0f %s" else if (v >= 10) "%.1f %s" else "%.2f %s", v, units[i])
    }

    fun speed(mbps: Double): String {
        if (mbps >= 1024.0) return String.format("%.2f GB/s", mbps / 1024.0)
        if (mbps >= 100.0) return String.format("%.0f MB/s", mbps)
        return String.format("%.1f MB/s", mbps)
    }

    fun gbps(mbps: Double): Double = (mbps * 8.0 * 1_048_576.0) / 1_000_000_000.0

    fun duration(seconds: Double): String {
        if (!seconds.isFinite() || seconds < 0) return "—"
        if (seconds < 1.0) return "< 1s"
        val t = seconds.toInt()
        val h = t / 3600
        val m = (t % 3600) / 60
        val s = t % 60
        return when {
            h > 0 -> "${h}h ${m}m"
            m > 0 -> "${m}m ${s}s"
            else -> "${s}s"
        }
    }

    fun elapsed(seconds: Double): String {
        if (!seconds.isFinite() || seconds < 0) return "—"
        if (seconds < 10.0) return String.format("%.1fs", seconds)
        return duration(seconds)
    }

    /** Estimates transfer duration & returns (etaLabel, basisLabel). */
    fun estimateTransfer(bytes: Long, linkType: LinkType, measuredMBps: Double?): Pair<String, String> {
        val mb = bytes / (1024.0 * 1024.0)
        val (rateMBps, basis) = if (measuredMBps != null && measuredMBps >= 0.5) {
            measuredMBps to "Based on ${speed(measuredMBps)} measured"
        } else {
            val est = when (linkType) {
                LinkType.thunderbolt -> 1500.0
                LinkType.usbADB -> 400.0
                LinkType.wiredEthernet -> 450.0
                LinkType.peerToPeerWiFi -> 80.0
                LinkType.wifi -> 55.0
                LinkType.manual -> 50.0
            }
            est to "Est. at ~${speed(est)} (${linkType.shortName})"
        }
        return if (bytes <= 0L) "< 1s" to basis else duration(mb / rateMBps) to basis
    }
}
