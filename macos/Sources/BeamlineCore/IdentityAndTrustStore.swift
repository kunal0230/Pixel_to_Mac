import Foundation

public final class IdentityAndTrustStore: @unchecked Sendable {
    public struct PersistedState: Codable, Sendable {
        public var deviceId: String
        public var deviceName: String
        public var deviceModel: String
        public var pairingPin: String
        public var settings: TransferSettings
        public var pairedPeers: [String: PairedPeerRecord]
        public var history: [TransferHistoryRecord]
    }

    private let lock = NSLock()
    private let fileURL: URL
    private var state: PersistedState
    public let stagingDirectory: URL

    public init(appSupportDirectory: URL? = nil) {
        let base = appSupportDirectory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Beamline", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.fileURL = base.appendingPathComponent("state.json")
        self.stagingDirectory = base.appendingPathComponent("Staging", isDirectory: true)
        try? FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        if let data = try? Data(contentsOf: fileURL),
           let loaded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            self.state = loaded
        } else {
            let defaults = TransferSettings.defaultSettings()
            self.state = PersistedState(
                deviceId: UUID().uuidString.lowercased(),
                deviceName: LinkInspector.localHostDisplayName(),
                deviceModel: LinkInspector.hardwareModelName(),
                pairingPin: BeamlineCrypto.randomPin(),
                settings: defaults,
                pairedPeers: [:],
                history: []
            )
            persistLocked()
        }
    }

    public var deviceId: String {
        lock.lock(); defer { lock.unlock() }
        return state.deviceId
    }

    public var deviceName: String {
        lock.lock(); defer { lock.unlock() }
        return state.deviceName
    }

    public var deviceModel: String {
        lock.lock(); defer { lock.unlock() }
        return state.deviceModel
    }

    public var pairingPin: String {
        lock.lock(); defer { lock.unlock() }
        return state.pairingPin
    }

    public func regeneratePin() -> String {
        lock.lock()
        let pin = BeamlineCrypto.randomPin()
        state.pairingPin = pin
        persistLocked()
        lock.unlock()
        return pin
    }

    public var settings: TransferSettings {
        lock.lock(); defer { lock.unlock() }
        return state.settings
    }

    public func updateSettings(_ update: (inout TransferSettings) -> Void) {
        lock.lock()
        update(&state.settings)
        persistLocked()
        lock.unlock()
    }

    public func pairedPeers() -> [PairedPeerRecord] {
        lock.lock(); defer { lock.unlock() }
        return Array(state.pairedPeers.values).sorted { $0.pairedAt > $1.pairedAt }
    }

    public func pairSecret(for deviceId: String) -> Data? {
        lock.lock(); defer { lock.unlock() }
        guard let rec = state.pairedPeers[deviceId] else { return nil }
        return BeamlineCrypto.hexDecode(rec.pairSecretHex)
    }

    public func isTrusted(deviceId: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return state.pairedPeers[deviceId] != nil
    }

    public func savePairedPeer(_ record: PairedPeerRecord) {
        lock.lock()
        state.pairedPeers[record.id] = record
        persistLocked()
        lock.unlock()
    }

    public func removePairedPeer(deviceId: String) {
        lock.lock()
        state.pairedPeers.removeValue(forKey: deviceId)
        persistLocked()
        lock.unlock()
    }

    public func history() -> [TransferHistoryRecord] {
        lock.lock(); defer { lock.unlock() }
        return state.history
    }

    public func appendHistory(_ record: TransferHistoryRecord) {
        lock.lock()
        state.history.insert(record, at: 0)
        if state.history.count > 200 {
            state.history = Array(state.history.prefix(200))
        }
        persistLocked()
        lock.unlock()
    }

    public func clearHistory() {
        lock.lock()
        state.history.removeAll()
        persistLocked()
        lock.unlock()
    }

    public func stagingCacheSizeBytes() -> UInt64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: stagingDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        for case let url as URL in enumerator {
            if let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               v.isRegularFile == true {
                total += UInt64(max(0, v.fileSize ?? 0))
            }
        }
        return total
    }

    /// Removes incomplete staging files and resume sidecars (excluding active session folders).
    public func clearStagingCache(excludingSessionIds: Set<String> = []) -> UInt64 {
        let fm = FileManager.default
        let before = stagingCacheSizeBytes()
        guard let contents = try? fm.contentsOfDirectory(at: stagingDirectory, includingPropertiesForKeys: nil) else {
            return 0
        }
        for url in contents {
            let name = url.lastPathComponent
            if excludingSessionIds.contains(name) { continue }
            if excludingSessionIds.contains(where: { name.hasPrefix($0) }) { continue }
            try? fm.removeItem(at: url)
        }
        let after = stagingCacheSizeBytes()
        return before >= after ? (before - after) : 0
    }

    public func pairingQRString(port: UInt16) -> String {
        let hosts = LinkInspector.localInterfaces()
            .filter { !$0.isIPv6 || $0.linkType == .thunderbolt }
            .map { $0.isIPv6 ? "\($0.address)%\($0.name)" : $0.address }
        let payload = PairingQRPayload(
            v: BeamlineConstants.protocolVersion,
            id: deviceId,
            name: deviceName,
            model: deviceModel,
            port: port,
            pin: pairingPin,
            hosts: Array(hosts.prefix(6))
        )
        let data = (try? JSONEncoder().encode(payload)) ?? Data()
        return "beamline://pair?data=" + data.base64EncodedString()
    }

    private func persistLocked() {
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
