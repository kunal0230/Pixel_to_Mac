import Foundation

public enum BeamlineConstants {
    public static let protocolVersion = 1
    public static let appVersion = "1.0.0"
    public static let defaultPort: UInt16 = 47470
    public static let adbForwardPort: UInt16 = 47471
    public static let udpBeaconPort: UInt16 = 47472
    public static let mdnsServiceType = "_beamline._tcp."
    public static let magic: [UInt8] = [0x42, 0x4C, 0x4E, 0x31] // "BLN1"
    public static let maxControlFrameBytes = 16 * 1024 * 1024
    public static let maxChunkPayloadBytes = 32 * 1024 * 1024
    public static let defaultSocketBufferBytes = 8 * 1024 * 1024
    public static let defaultInFlightPerLane = 8
    public static let gcmKeySalt = Data("beamline-gcm-v1".utf8)
}

public enum ConnectionRole: UInt8, Sendable {
    case control = 0x01
    case dataLane = 0x02
}

public enum ControlFrameType: UInt8, Sendable {
    case hello = 0x01
    case helloAck = 0x02
    case pairRequest = 0x03
    case pairResult = 0x04
    case transferOffer = 0x10
    case transferAccept = 0x11
    case transferCancel = 0x12
    case fileHash = 0x14
    case fileVerified = 0x15
    case sessionComplete = 0x16
    case ping = 0x17
    case pong = 0x18
    case progress = 0x19
    case error = 0x1F
    case benchmarkStart = 0x20
    case benchmarkReady = 0x21
    case benchmarkResult = 0x22
}

public enum DataFrameType: UInt8, Sendable {
    case chunk = 0xD0
    case benchmarkBurst = 0xD1
    case laneDone = 0xDF
    case chunkAck = 0xA0
    case laneDoneAck = 0xAF
}

public enum ConnectionMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case wiredOnly = "wired"
    case wirelessOnly = "wireless"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .auto: return "Auto (Fastest)"
        case .wiredOnly: return "Wired Only"
        case .wirelessOnly: return "Wireless Only"
        }
    }

    public var shortLabel: String {
        switch self {
        case .auto: return "Auto"
        case .wiredOnly: return "Wired"
        case .wirelessOnly: return "Wireless"
        }
    }
}

public enum LinkType: String, Codable, Sendable, Comparable {
    case thunderbolt
    case usbADB
    case wiredEthernet
    case peerToPeerWiFi
    case wifi
    case manual

    public var priority: Int {
        switch self {
        case .thunderbolt: return 100
        case .usbADB: return 90
        case .wiredEthernet: return 85
        case .peerToPeerWiFi: return 60
        case .wifi: return 50
        case .manual: return 40
        }
    }

    public var isWired: Bool {
        switch self {
        case .thunderbolt, .usbADB, .wiredEthernet: return true
        case .peerToPeerWiFi, .wifi, .manual: return false
        }
    }

    public var displayName: String {
        switch self {
        case .thunderbolt: return "Thunderbolt Bridge"
        case .usbADB: return "USB-C Cable (ADB)"
        case .wiredEthernet: return "Wired Ethernet / USB"
        case .peerToPeerWiFi: return "Direct Wi-Fi (AWDL)"
        case .wifi: return "Wi-Fi"
        case .manual: return "Direct IP"
        }
    }

    public var shortName: String {
        switch self {
        case .thunderbolt: return "Thunderbolt"
        case .usbADB: return "USB-C"
        case .wiredEthernet: return "Ethernet"
        case .peerToPeerWiFi: return "AWDL"
        case .wifi: return "Wi-Fi"
        case .manual: return "Direct"
        }
    }

    public var recommendedChunkSize: Int {
        switch self {
        case .thunderbolt, .wiredEthernet: return 8 * 1024 * 1024
        case .usbADB: return 4 * 1024 * 1024
        case .peerToPeerWiFi, .wifi, .manual: return 2 * 1024 * 1024
        }
    }

    public var recommendedLanes: Int {
        switch self {
        case .thunderbolt: return 4
        case .wiredEthernet: return 4
        case .usbADB: return 4
        case .peerToPeerWiFi, .wifi, .manual: return 4
        }
    }

    public static func < (lhs: LinkType, rhs: LinkType) -> Bool {
        lhs.priority < rhs.priority
    }
}

public struct PeerEndpoint: Codable, Hashable, Identifiable, Sendable {
    public var host: String
    public var port: UInt16
    public var interfaceName: String?
    public var linkType: LinkType
    public var source: String // "mdns", "udp", "adb", "manual"
    public var lastSeen: Date

    public var id: String { "\(host):\(port):\(interfaceName ?? "")" }

    public init(
        host: String,
        port: UInt16,
        interfaceName: String? = nil,
        linkType: LinkType,
        source: String,
        lastSeen: Date = Date()
    ) {
        self.host = host
        self.port = port
        self.interfaceName = interfaceName
        self.linkType = linkType
        self.source = source
        self.lastSeen = lastSeen
    }
}

public struct PeerDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public var name: String
    public var model: String
    public var platform: String // "macos" | "android"
    public var endpoints: [PeerEndpoint]
    public var isTrusted: Bool
    public var lastSpeedMBps: Double?
    public var lastLinkUsed: LinkType?
    public var lastSeen: Date

    public init(
        id: String,
        name: String,
        model: String,
        platform: String,
        endpoints: [PeerEndpoint],
        isTrusted: Bool = false,
        lastSpeedMBps: Double? = nil,
        lastLinkUsed: LinkType? = nil,
        lastSeen: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.platform = platform
        self.endpoints = endpoints
        self.isTrusted = isTrusted
        self.lastSpeedMBps = lastSpeedMBps
        self.lastLinkUsed = lastLinkUsed
        self.lastSeen = lastSeen
    }

    public var sortedEndpoints: [PeerEndpoint] {
        endpoints.sorted { a, b in
            if a.linkType.priority != b.linkType.priority {
                return a.linkType.priority > b.linkType.priority
            }
            let aIPv4 = !a.host.contains(":")
            let bIPv4 = !b.host.contains(":")
            if aIPv4 != bIPv4 { return aIPv4 }
            return a.lastSeen > b.lastSeen
        }
    }

    public func bestEndpoint(for mode: ConnectionMode) -> PeerEndpoint? {
        let sorted = sortedEndpoints
        switch mode {
        case .auto:
            return sorted.first
        case .wiredOnly:
            return sorted.first(where: { $0.linkType.isWired })
        case .wirelessOnly:
            return sorted.first(where: { !$0.linkType.isWired && $0.linkType != .manual })
                ?? sorted.first(where: { !$0.linkType.isWired })
        }
    }

    public var hasWiredLink: Bool { endpoints.contains { $0.linkType.isWired } }
    public var hasWirelessLink: Bool { endpoints.contains { !$0.linkType.isWired } }
}

public struct FileMetadata: Codable, Hashable, Identifiable, Sendable {
    public var fileId: UInt32
    public var relativePath: String
    public var size: UInt64
    public var mtimeMs: Int64

    public var id: UInt32 { fileId }

    public init(fileId: UInt32, relativePath: String, size: UInt64, mtimeMs: Int64) {
        self.fileId = fileId
        self.relativePath = relativePath
        self.size = size
        self.mtimeMs = mtimeMs
    }
}

public struct ChunkRange: Codable, Hashable, Sendable {
    public var start: UInt32 // inclusive
    public var end: UInt32   // exclusive

    public init(start: UInt32, end: UInt32) {
        self.start = start
        self.end = end
    }
}

public struct ResumeFileState: Codable, Hashable, Sendable {
    public var fileId: UInt32
    public var completedRanges: [ChunkRange]
    public var chunkSize: Int

    public init(fileId: UInt32, completedRanges: [ChunkRange], chunkSize: Int) {
        self.fileId = fileId
        self.completedRanges = completedRanges
        self.chunkSize = chunkSize
    }
}

// MARK: - Control Messages

public struct HelloPayload: Codable, Sendable {
    public var protocolVersion: Int
    public var deviceId: String
    public var deviceName: String
    public var deviceModel: String
    public var platform: String
    public var appVersion: String
    public var port: UInt16
    public var capabilities: [String]
    public var authNonce: String?
    public var requiresPairing: Bool?
    public var isKnownPeer: Bool?
}

public struct PairRequestPayload: Codable, Sendable {
    public var deviceId: String
    public var deviceName: String
    public var deviceModel: String
    public var platform: String
    public var mode: String // "pin" | "token"
    public var proof: String // HMAC-SHA256 hex
}

public struct PairResultPayload: Codable, Sendable {
    public var accepted: Bool
    public var reason: String?
    public var pairSecret: String? // hex 32 bytes returned only on initial PIN pairing
}

public struct TransferOfferPayload: Codable, Sendable {
    public var sessionId: String
    public var senderDeviceId: String
    public var senderName: String
    public var batchName: String
    public var totalBytes: UInt64
    public var chunkSize: Int
    public var parallelLanes: Int
    public var encrypt: Bool
    public var verifySha256: Bool
    public var checksumMode: String? // "merkle" | "sha256" | "none"
    public var skipChunkCRC: Bool? // true when using macOS sendfile() zero-copy fast path
    public var isBundle: Bool? // true when payload is a BLB1 uncompressed folder stream
    public var bundleRootName: String?
    public var files: [FileMetadata]
}

public struct TransferAcceptPayload: Codable, Sendable {
    public var sessionId: String
    public var accepted: Bool
    public var reason: String?
    public var sessionToken: String? // hex 32 bytes
    public var lanes: Int
    public var chunkSize: Int
    public var encrypt: Bool
    public var verifySha256: Bool
    public var checksumMode: String? // negotiated "merkle" | "sha256" | "none"
    public var skipChunkCRC: Bool?
    public var resumeState: [ResumeFileState]
}

public struct TransferCancelPayload: Codable, Sendable {
    public var sessionId: String
    public var reason: String?
}

public struct FileHashPayload: Codable, Sendable {
    public var sessionId: String
    public var fileId: UInt32
    public var sha256: String
}

public struct FileVerifiedPayload: Codable, Sendable {
    public var sessionId: String
    public var fileId: UInt32
    public var ok: Bool
    public var savedPath: String?
    public var error: String?
}

public struct SessionCompletePayload: Codable, Sendable {
    public var sessionId: String
    public var ok: Bool
    public var totalBytes: UInt64
    public var elapsedMs: Int64
    public var averageMBps: Double
    public var savedPaths: [String]
}

public struct ProgressPayload: Codable, Sendable {
    public var sessionId: String
    public var bytesReceived: UInt64
    public var totalBytes: UInt64
    public var currentMBps: Double
}

public struct PingPongPayload: Codable, Sendable {
    public var tsMs: Int64
}

public struct ErrorPayload: Codable, Sendable {
    public var code: String
    public var message: String
}

public struct BenchmarkStartPayload: Codable, Sendable {
    public var sessionId: String
    public var senderDeviceId: String
    public var senderName: String
    public var plannedBytes: UInt64
    public var durationMs: Int64
    public var parallelLanes: Int
    public var chunkSize: Int
}

public struct BenchmarkReadyPayload: Codable, Sendable {
    public var sessionId: String
    public var sessionToken: String
    public var accepted: Bool
    public var lanes: Int
}

public struct BenchmarkResultPayload: Codable, Sendable {
    public var sessionId: String
    public var bytesReceived: UInt64
    public var elapsedMs: Int64
    public var averageMBps: Double
}

public struct UDPBeaconPayload: Codable, Sendable {
    public var magic: String
    public var deviceId: String
    public var deviceName: String
    public var deviceModel: String
    public var platform: String
    public var port: UInt16
    public var tsMs: Int64
}

// MARK: - App State Models

public enum TransferDirection: String, Codable, Sendable {
    case sending
    case receiving
}

public enum TransferState: String, Codable, Sendable {
    case connecting
    case waitingApproval
    case transferring
    case verifying
    case completed
    case cancelled
    case failed
}

public struct SpeedSample: Identifiable, Hashable, Sendable {
    public let id = UUID()
    public var timestamp: Date
    public var megabytesPerSec: Double

    public init(timestamp: Date = Date(), megabytesPerSec: Double) {
        self.timestamp = timestamp
        self.megabytesPerSec = megabytesPerSec
    }
}

public struct TransferItem: Identifiable, Sendable {
    public let id: String // sessionId
    public var direction: TransferDirection
    public var peerId: String
    public var peerName: String
    public var linkType: LinkType
    public var interfaceName: String?
    public var batchName: String
    public var fileCount: Int
    public var totalBytes: UInt64
    public var bytesTransferred: UInt64
    public var currentMBps: Double
    public var averageMBps: Double
    public var peakMBps: Double
    public var lanes: Int
    public var chunkSize: Int
    public var encrypted: Bool
    public var state: TransferState
    public var errorMessage: String?
    public var savedPaths: [String]
    public var startedAt: Date
    public var finishedAt: Date?
    public var samples: [SpeedSample]
    public var currentFileLabel: String?

    public var progress: Double {
        guard totalBytes > 0 else { return state == .completed ? 1.0 : 0.0 }
        return min(1.0, Double(bytesTransferred) / Double(totalBytes))
    }

    public var etaSeconds: Double? {
        guard state == .transferring, currentMBps > 0.1, bytesTransferred < totalBytes else { return nil }
        let remainingMB = Double(totalBytes - bytesTransferred) / (1024.0 * 1024.0)
        return remainingMB / currentMBps
    }
}

public struct TransferHistoryRecord: Codable, Identifiable, Sendable {
    public var id: String
    public var direction: TransferDirection
    public var peerName: String
    public var linkType: LinkType
    public var batchName: String
    public var fileCount: Int
    public var totalBytes: UInt64
    public var averageMBps: Double
    public var encrypted: Bool
    public var state: TransferState
    public var savedPaths: [String]
    public var finishedAt: Date
    public var errorMessage: String?
    public var elapsedMs: Int64?
}

public struct PairedPeerRecord: Codable, Identifiable, Sendable {
    public var id: String // deviceId
    public var name: String
    public var model: String
    public var platform: String
    public var pairSecretHex: String
    public var pairedAt: Date
}

public struct TransferSettings: Codable, Sendable {
    public var receiveDirectory: String
    public var connectionMode: ConnectionMode
    public var parallelLanes: Int // 0 = auto
    public var chunkSizeMB: Int // 0 = auto (1, 2, 4, 8)
    public var encryptWireless: Bool
    public var encryptWired: Bool
    public var verifySha256: Bool
    public var autoAcceptTrusted: Bool
    public var requirePairingPin: Bool
    public var useNoCacheDiskIO: Bool // F_NOCACHE for huge files
    public var enableADBMonitor: Bool
    public var useMerkleVerify: Bool
    public var enableFolderBundling: Bool
    public var useSendfileZeroCopy: Bool
    public var enableDualLinkStriping: Bool

    public init(
        receiveDirectory: String,
        connectionMode: ConnectionMode,
        parallelLanes: Int,
        chunkSizeMB: Int,
        encryptWireless: Bool,
        encryptWired: Bool,
        verifySha256: Bool,
        autoAcceptTrusted: Bool,
        requirePairingPin: Bool,
        useNoCacheDiskIO: Bool,
        enableADBMonitor: Bool,
        useMerkleVerify: Bool = true,
        enableFolderBundling: Bool = true,
        useSendfileZeroCopy: Bool = true,
        enableDualLinkStriping: Bool = false
    ) {
        self.receiveDirectory = receiveDirectory
        self.connectionMode = connectionMode
        self.parallelLanes = parallelLanes
        self.chunkSizeMB = chunkSizeMB
        self.encryptWireless = encryptWireless
        self.encryptWired = encryptWired
        self.verifySha256 = verifySha256
        self.autoAcceptTrusted = autoAcceptTrusted
        self.requirePairingPin = requirePairingPin
        self.useNoCacheDiskIO = useNoCacheDiskIO
        self.enableADBMonitor = enableADBMonitor
        self.useMerkleVerify = useMerkleVerify
        self.enableFolderBundling = enableFolderBundling
        self.useSendfileZeroCopy = useSendfileZeroCopy
        self.enableDualLinkStriping = enableDualLinkStriping
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let def = TransferSettings.defaultSettings()
        receiveDirectory = try c.decodeIfPresent(String.self, forKey: .receiveDirectory) ?? def.receiveDirectory
        connectionMode = try c.decodeIfPresent(ConnectionMode.self, forKey: .connectionMode) ?? def.connectionMode
        parallelLanes = try c.decodeIfPresent(Int.self, forKey: .parallelLanes) ?? def.parallelLanes
        chunkSizeMB = try c.decodeIfPresent(Int.self, forKey: .chunkSizeMB) ?? def.chunkSizeMB
        encryptWireless = try c.decodeIfPresent(Bool.self, forKey: .encryptWireless) ?? def.encryptWireless
        encryptWired = try c.decodeIfPresent(Bool.self, forKey: .encryptWired) ?? def.encryptWired
        verifySha256 = try c.decodeIfPresent(Bool.self, forKey: .verifySha256) ?? def.verifySha256
        autoAcceptTrusted = try c.decodeIfPresent(Bool.self, forKey: .autoAcceptTrusted) ?? def.autoAcceptTrusted
        requirePairingPin = try c.decodeIfPresent(Bool.self, forKey: .requirePairingPin) ?? def.requirePairingPin
        useNoCacheDiskIO = try c.decodeIfPresent(Bool.self, forKey: .useNoCacheDiskIO) ?? def.useNoCacheDiskIO
        enableADBMonitor = try c.decodeIfPresent(Bool.self, forKey: .enableADBMonitor) ?? def.enableADBMonitor
        useMerkleVerify = try c.decodeIfPresent(Bool.self, forKey: .useMerkleVerify) ?? true
        enableFolderBundling = try c.decodeIfPresent(Bool.self, forKey: .enableFolderBundling) ?? true
        useSendfileZeroCopy = try c.decodeIfPresent(Bool.self, forKey: .useSendfileZeroCopy) ?? true
        enableDualLinkStriping = try c.decodeIfPresent(Bool.self, forKey: .enableDualLinkStriping) ?? false
    }

    public static func defaultSettings() -> TransferSettings {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Beamline", isDirectory: true).path
            ?? (NSHomeDirectory() + "/Downloads/Beamline")
        return TransferSettings(
            receiveDirectory: downloads,
            connectionMode: .auto,
            parallelLanes: 0,
            chunkSizeMB: 0,
            encryptWireless: true,
            encryptWired: false,
            verifySha256: true,
            autoAcceptTrusted: true,
            requirePairingPin: false,
            useNoCacheDiskIO: false,
            enableADBMonitor: true,
            useMerkleVerify: true,
            enableFolderBundling: true,
            useSendfileZeroCopy: true,
            enableDualLinkStriping: false
        )
    }
}

public struct IncomingTransferPrompt: Identifiable, Sendable {
    public let id: String // sessionId
    public let senderName: String
    public let senderDeviceId: String
    public let batchName: String
    public let fileCount: Int
    public let totalBytes: UInt64
    public let linkType: LinkType
    public let encrypted: Bool
    public let decision: @Sendable (Bool) -> Void
}

public struct LocalInterfaceInfo: Identifiable, Hashable, Sendable {
    public var id: String { "\(name):\(address)" }
    public var name: String
    public var address: String
    public var isIPv6: Bool
    public var linkType: LinkType
    public var description: String
    public var speedHint: String?
}

public struct ADBDeviceInfo: Identifiable, Hashable, Sendable {
    public var id: String { serial }
    public var serial: String
    public var state: String // "device", "unauthorized", "offline"
    public var model: String
    public var forwardActive: Bool
    public var reverseActive: Bool
    public var usbSpeedHint: String?
}

public struct BenchmarkReport: Identifiable, Sendable {
    public let id = UUID()
    public var peerName: String
    public var linkType: LinkType
    public var interfaceName: String?
    public var bytesTransferred: UInt64
    public var elapsedMs: Int64
    public var megabytesPerSec: Double
    public var gigabitsPerSec: Double
    public var lanes: Int
    public var timestamp: Date
}

public struct PairingQRPayload: Codable, Sendable {
    public var v: Int
    public var id: String
    public var name: String
    public var model: String
    public var port: UInt16
    public var pin: String
    public var hosts: [String]
}

// MARK: - Formatting Helpers

public enum BeamlineFormat {
    public static func bytes(_ count: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(count)
        var unit = 0
        while value >= 1024.0 && unit < units.count - 1 {
            value /= 1024.0
            unit += 1
        }
        if unit == 0 { return "\(count) B" }
        return String(format: value >= 100 ? "%.0f %@" : value >= 10 ? "%.1f %@" : "%.2f %@", value, units[unit])
    }

    public static func speed(mbps: Double) -> String {
        if mbps >= 1024.0 {
            return String(format: "%.2f GB/s", mbps / 1024.0)
        }
        if mbps >= 100.0 {
            return String(format: "%.0f MB/s", mbps)
        }
        return String(format: "%.1f MB/s", mbps)
    }

    public static func gbps(fromMBps mbps: Double) -> Double {
        (mbps * 8.0 * 1_048_576.0) / 1_000_000_000.0
    }

    public static func duration(seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "—" }
        if seconds < 1.0 { return "< 1s" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%dh %dm", h, m) }
        if m > 0 { return String(format: "%dm %ds", m, s) }
        return "\(s)s"
    }

    public static func elapsed(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "—" }
        if seconds < 10.0 { return String(format: "%.1fs", seconds) }
        return duration(seconds: seconds)
    }

    public static func estimateTransfer(bytes: UInt64, linkType: LinkType, measuredMBps: Double?) -> (eta: String, basis: String) {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        let rateMBps: Double
        let basis: String
        if let m = measuredMBps, m >= 0.5 {
            rateMBps = m
            basis = "Based on \(speed(mbps: m)) measured"
        } else {
            switch linkType {
            case .thunderbolt: rateMBps = 1500.0
            case .usbADB: rateMBps = 400.0
            case .wiredEthernet: rateMBps = 450.0
            case .peerToPeerWiFi: rateMBps = 80.0
            case .wifi: rateMBps = 55.0
            case .manual: rateMBps = 50.0
            }
            basis = "Est. at ~\(speed(mbps: rateMBps)) (\(linkType.shortName))"
        }
        return (bytes == 0 ? "< 1s" : duration(seconds: mb / rateMBps), basis)
    }
}
