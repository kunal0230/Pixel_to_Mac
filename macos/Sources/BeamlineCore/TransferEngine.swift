import Foundation
import CryptoKit
import Darwin

/// Thread-safe work queue of chunk tasks shared across parallel data lanes.
/// Blocks workers only when all remaining chunks are in-flight so CRC retries
/// are never missed by lanes finishing early.
private final class ChunkWorkQueue: @unchecked Sendable {
    struct Item: Sendable {
        let fileId: UInt32
        let chunkIndex: UInt32
        let offset: UInt64
        let length: Int
        let filePath: String
        let fileSize: UInt64
    }

    private let condition = NSCondition()
    private var items: [Item]
    private var cursor = 0
    private var retries: [Item] = []
    private var outstanding: Int
    private var aborted = false

    init(items: [Item]) {
        self.items = items
        self.outstanding = items.count
    }

    func next() -> Item? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if aborted { return nil }
            if !retries.isEmpty {
                return retries.removeFirst()
            }
            if cursor < items.count {
                let item = items[cursor]
                cursor += 1
                return item
            }
            if outstanding <= 0 {
                return nil
            }
            condition.wait()
        }
    }

    func markAcked() {
        condition.lock()
        outstanding = max(0, outstanding - 1)
        if outstanding == 0 {
            condition.broadcast()
        }
        condition.unlock()
    }

    func requeue(_ item: Item) {
        condition.lock()
        retries.append(item)
        condition.signal()
        condition.unlock()
    }

    func abort() {
        condition.lock()
        aborted = true
        condition.broadcast()
        condition.unlock()
    }
}

/// Manages incoming/outgoing transfers, pairing, speed benchmarks, and live progress telemetry.
public final class TransferEngine: @unchecked Sendable {
    public let store: IdentityAndTrustStore
    public let adbManager: ADBManager
    public private(set) var discovery: DiscoveryService?

    public var onPeersChanged: (@Sendable ([PeerDevice]) -> Void)?
    public var onTransfersChanged: (@Sendable ([TransferItem]) -> Void)?
    public var onHistoryChanged: (@Sendable ([TransferHistoryRecord]) -> Void)?
    public var onIncomingPrompt: (@Sendable (IncomingTransferPrompt) -> Void)?
    public var onADBDevicesChanged: (@Sendable ([ADBDeviceInfo]) -> Void)?
    public var onBenchmarkComplete: (@Sendable (BenchmarkReport) -> Void)?
    public var onServerError: (@Sendable (String) -> Void)?

    public private(set) var listenPort: UInt16 = BeamlineConstants.defaultPort
    private let server = TcpServer()
    private let lock = NSLock()
    private var running = false

    private var activeTransfers: [String: TransferItem] = [:]
    private var cancelledSessions = Set<String>()
    private var activeSockets: [String: [TcpSocket]] = [:]

    // Active incoming sessions accepting data lanes
    private var incomingSessions: [String: IncomingSessionContext] = [:]
    private var benchmarkSessions: [String: BenchmarkSessionContext] = [:]

    // Track last probed ADB peer info
    private var adbProbeTimer: DispatchSourceTimer?

    public init(store: IdentityAndTrustStore = IdentityAndTrustStore(), enableServices: Bool = true) {
        self.store = store
        self.adbManager = ADBManager()
        if enableServices {
            adbManager.onDevicesChanged = { [weak self] devices in
                self?.onADBDevicesChanged?(devices)
                self?.probeADBPeer(devices: devices)
            }
        }
    }

    public func start(port: UInt16 = BeamlineConstants.defaultPort, enableDiscovery: Bool = true, enableADB: Bool = true) throws {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lock.unlock()

        listenPort = try server.start(port: port)

        let acceptThread = Thread { [weak self] in
            self?.acceptLoop()
        }
        acceptThread.name = "com.beamline.accept"
        acceptThread.start()

        if enableDiscovery {
            let disc = DiscoveryService(store: store, listenPort: listenPort)
            disc.onPeersChanged = { [weak self] peers in
                self?.onPeersChanged?(peers)
            }
            self.discovery = disc
            disc.start()
        }

        if enableADB && store.settings.enableADBMonitor {
            adbManager.startMonitoring()
            startADBProbeLoop()
        }
    }

    public func stop() {
        lock.lock()
        running = false
        let sockets = activeSockets.values.flatMap { $0 }
        activeSockets.removeAll()
        let probeT = adbProbeTimer
        adbProbeTimer = nil
        lock.unlock()

        probeT?.cancel()
        adbManager.stopMonitoring()
        discovery?.stop()
        server.stop()
        sockets.forEach { $0.close() }
    }

    public func currentTransfers() -> [TransferItem] {
        lock.lock()
        defer { lock.unlock() }
        return Array(activeTransfers.values).sorted { $0.startedAt > $1.startedAt }
    }

    public func cancelTransfer(sessionId: String) {
        lock.lock()
        cancelledSessions.insert(sessionId)
        let sockets = activeSockets[sessionId] ?? []
        if var item = activeTransfers[sessionId],
           item.state == .connecting || item.state == .waitingApproval || item.state == .transferring || item.state == .verifying {
            item.state = .cancelled
            item.finishedAt = Date()
            activeTransfers[sessionId] = item
        }
        lock.unlock()
        sockets.forEach { $0.close() }
        emitTransfers()
    }

    public func clearFinishedTransfers() {
        lock.lock()
        activeTransfers = activeTransfers.filter { _, v in
            v.state == .connecting || v.state == .waitingApproval || v.state == .transferring || v.state == .verifying
        }
        lock.unlock()
        emitTransfers()
    }

    public func stagingCacheSizeBytes() -> UInt64 {
        store.stagingCacheSizeBytes()
    }

    public func clearStagingCache() -> UInt64 {
        lock.lock()
        let activeIds = Set(incomingSessions.keys)
        lock.unlock()
        return store.clearStagingCache(excludingSessionIds: activeIds)
    }

    public func refreshDiscovery() {
        discovery?.refreshNow()
        adbManager.refreshNow()
        probeADBPeer(devices: adbManager.currentDevices())
    }

    // MARK: - ADB Tunnel Probing

    private func startADBProbeLoop() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.beamline.adb-probe", qos: .utility))
        timer.schedule(deadline: .now() + 1.5, repeating: 4.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.probeADBPeer(devices: self.adbManager.currentDevices())
        }
        lock.lock()
        adbProbeTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func probeADBPeer(devices: [ADBDeviceInfo]) {
        guard let dev = devices.first(where: { $0.state == "device" && $0.forwardActive }) else {
            discovery?.setADBProbeResult(peer: nil)
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            guard let hello = try? self.probeEndpoint(
                host: "127.0.0.1",
                port: BeamlineConstants.adbForwardPort,
                interfaceName: "lo0",
                timeout: 1.5
            ), hello.deviceId != self.store.deviceId else {
                self.discovery?.setADBProbeResult(peer: nil)
                return
            }
            let ep = PeerEndpoint(
                host: "127.0.0.1",
                port: BeamlineConstants.adbForwardPort,
                interfaceName: "lo0",
                linkType: .usbADB,
                source: "adb",
                lastSeen: Date()
            )
            let peer = PeerDevice(
                id: hello.deviceId,
                name: hello.deviceName,
                model: hello.deviceModel.isEmpty ? dev.model : hello.deviceModel,
                platform: hello.platform,
                endpoints: [ep],
                isTrusted: self.store.isTrusted(deviceId: hello.deviceId),
                lastSeen: Date()
            )
            self.discovery?.setADBProbeResult(peer: peer)
        }
    }

    // MARK: - Probe & Manual Connect & Pairing

    public func probeEndpoint(host: String, port: UInt16, interfaceName: String? = nil, timeout: Double = 4.0) throws -> HelloPayload {
        let sock = try TcpSocket.connect(host: host, port: port, interfaceName: interfaceName, timeoutSeconds: timeout)
        defer { sock.close() }
        try sock.writeAll(BeamlineConstants.magic + [ConnectionRole.control.rawValue])
        let hello = makeHelloPayload(authNonce: nil, requiresPairing: nil, isKnownPeer: nil)
        try sock.sendControlFrame(type: .hello, payload: hello)
        let (type, data) = try sock.receiveControlFrame()
        guard type == .helloAck else {
            throw BeamlineError.protocolViolation("Expected HELLO_ACK, got \(type)")
        }
        return try JSONDecoder().decode(HelloPayload.self, from: data)
    }

    public func connectAndRegisterManualPeer(host: String, port: UInt16, pin: String? = nil) throws -> PeerDevice {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let iface = LinkInspector.inferInterface(forRemoteHost: cleanHost)
        let hello = try probeEndpoint(host: cleanHost, port: port, interfaceName: iface, timeout: 5.0)
        if let pin, !pin.trimmingCharacters(in: .whitespaces).isEmpty {
            try pairWithPeer(host: cleanHost, port: port, interfaceName: iface, pin: pin.trimmingCharacters(in: .whitespaces))
        }
        discovery?.registerManualPeer(
            id: hello.deviceId,
            name: hello.deviceName,
            model: hello.deviceModel,
            platform: hello.platform,
            host: cleanHost,
            port: port
        )
        let linkType = LinkInspector.classify(interfaceName: iface, remoteHost: cleanHost)
        return PeerDevice(
            id: hello.deviceId,
            name: hello.deviceName,
            model: hello.deviceModel,
            platform: hello.platform,
            endpoints: [PeerEndpoint(host: cleanHost, port: port, interfaceName: iface, linkType: linkType, source: "manual")],
            isTrusted: store.isTrusted(deviceId: hello.deviceId)
        )
    }

    public func pairWithPeer(host: String, port: UInt16, interfaceName: String? = nil, pin: String) throws {
        let sock = try TcpSocket.connect(host: host, port: port, interfaceName: interfaceName, timeoutSeconds: 5.0)
        defer { sock.close() }
        try sock.writeAll(BeamlineConstants.magic + [ConnectionRole.control.rawValue])
        try sock.sendControlFrame(type: .hello, payload: makeHelloPayload(authNonce: nil, requiresPairing: nil, isKnownPeer: nil))
        let (ackType, ackData) = try sock.receiveControlFrame()
        guard ackType == .helloAck else {
            throw BeamlineError.protocolViolation("Expected HELLO_ACK during pairing")
        }
        let ack = try JSONDecoder().decode(HelloPayload.self, from: ackData)
        guard let nonce = ack.authNonce else {
            throw BeamlineError.protocolViolation("Peer did not supply authNonce")
        }
        let proof = BeamlineCrypto.hmacSHA256Hex(key: Data(pin.utf8), message: nonce)
        let req = PairRequestPayload(
            deviceId: store.deviceId,
            deviceName: store.deviceName,
            deviceModel: store.deviceModel,
            platform: "macos",
            mode: "pin",
            proof: proof
        )
        try sock.sendControlFrame(type: .pairRequest, payload: req)
        let (resType, resData) = try sock.receiveControlFrame()
        guard resType == .pairResult else {
            throw BeamlineError.protocolViolation("Expected PAIR_RESULT, got \(resType)")
        }
        let res = try JSONDecoder().decode(PairResultPayload.self, from: resData)
        guard res.accepted, let secretHex = res.pairSecret else {
            throw BeamlineError.authFailed(res.reason ?? "Invalid pairing PIN")
        }
        store.savePairedPeer(PairedPeerRecord(
            id: ack.deviceId,
            name: ack.deviceName,
            model: ack.deviceModel,
            platform: ack.platform,
            pairSecretHex: secretHex,
            pairedAt: Date()
        ))
    }

    // MARK: - Outgoing Transfer

    public func sendFiles(
        to peer: PeerDevice,
        mode: ConnectionMode,
        urls: [URL],
        completion: (@Sendable (Result<TransferItem, Error>) -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let item = try self.performSend(to: peer, mode: mode, urls: urls)
                completion?(.success(item))
            } catch {
                completion?(.failure(error))
            }
        }
    }

    public func sendFiles(
        toHost host: String,
        port: UInt16,
        linkType: LinkType? = nil,
        urls: [URL]
    ) throws -> TransferItem {
        let iface = LinkInspector.inferInterface(forRemoteHost: host)
        let resolvedType = linkType ?? LinkInspector.classify(interfaceName: iface, remoteHost: host)
        let endpoint = PeerEndpoint(host: host, port: port, interfaceName: iface, linkType: resolvedType, source: "manual")
        let peer = PeerDevice(id: "direct-\(host)", name: host, model: "", platform: "macos", endpoints: [endpoint])
        return try performSend(to: peer, mode: .auto, urls: urls)
    }

    private func performSend(to peer: PeerDevice, mode: ConnectionMode, urls: [URL]) throws -> TransferItem {
        guard let endpoint = peer.bestEndpoint(for: mode) else {
            throw BeamlineError.noCompatibleEndpoint(
                mode == .wiredOnly
                    ? "No wired connection detected to \(peer.name). Connect a Thunderbolt/USB-C cable and wait a second."
                    : mode == .wirelessOnly
                        ? "No wireless connection detected to \(peer.name). Ensure both devices are on Wi-Fi."
                        : "No reachable endpoint for \(peer.name)."
            )
        }

        let origExpanded = try Self.expandURLs(urls)
        guard !origExpanded.isEmpty else {
            throw BeamlineError.ioError("No readable files selected.")
        }

        let settings = store.settings
        let sessionId = UUID().uuidString.lowercased()
        let origTotalBytes = origExpanded.reduce(UInt64(0)) { $0 + $1.meta.size }
        let origBatchName = origExpanded.count == 1
            ? (origExpanded[0].meta.relativePath as NSString).lastPathComponent
            : "\(origExpanded.count) files"
        var chunkSize = settings.chunkSizeMB > 0 ? settings.chunkSizeMB * 1024 * 1024 : endpoint.linkType.recommendedChunkSize
        var lanes = settings.parallelLanes > 0 ? max(1, min(12, settings.parallelLanes)) : endpoint.linkType.recommendedLanes
        let encrypt = endpoint.linkType.isWired ? settings.encryptWired : settings.encryptWireless

        var item = TransferItem(
            id: sessionId,
            direction: .sending,
            peerId: peer.id,
            peerName: peer.name,
            linkType: endpoint.linkType,
            interfaceName: endpoint.interfaceName,
            batchName: origBatchName,
            fileCount: origExpanded.count,
            totalBytes: origTotalBytes,
            bytesTransferred: 0,
            currentMBps: 0,
            averageMBps: 0,
            peakMBps: 0,
            lanes: lanes,
            chunkSize: chunkSize,
            encrypted: encrypt,
            state: .connecting,
            errorMessage: nil,
            savedPaths: [],
            startedAt: Date(),
            finishedAt: nil,
            samples: [],
            currentFileLabel: origExpanded.first?.meta.relativePath
        )
        upsertTransfer(item)

        let startedAt = Date()
        var tempBundleURL: URL?
        defer {
            if let tempBundleURL {
                try? FileManager.default.removeItem(at: tempBundleURL)
            }
        }
        let controlSocket: TcpSocket
        do {
            controlSocket = try TcpSocket.connect(
                host: endpoint.host,
                port: endpoint.port,
                interfaceName: endpoint.interfaceName,
                timeoutSeconds: 8.0
            )
            registerSocket(sessionId: sessionId, socket: controlSocket)
        } catch {
            markTransferFailed(sessionId: sessionId, error: error.localizedDescription)
            throw error
        }
        defer {
            controlSocket.close()
            removeSockets(sessionId: sessionId)
        }

        do {
            try controlSocket.writeAll(BeamlineConstants.magic + [ConnectionRole.control.rawValue])
            try controlSocket.sendControlFrame(
                type: .hello,
                payload: makeHelloPayload(authNonce: nil, requiresPairing: nil, isKnownPeer: nil)
            )
            let (ackType, ackData) = try controlSocket.receiveControlFrame()
            guard ackType == .helloAck else {
                throw BeamlineError.protocolViolation("Expected HELLO_ACK, got \(ackType)")
            }
            let ack = try JSONDecoder().decode(HelloPayload.self, from: ackData)
            item.peerName = ack.deviceName
            item.peerId = ack.deviceId

            // Authenticate automatically if peer requires pairing and we have a saved secret
            if ack.requiresPairing == true {
                guard let secret = store.pairSecret(for: ack.deviceId), let nonce = ack.authNonce else {
                    throw BeamlineError.authFailed("Peer requires pairing first. Enter its 6-digit PIN via Pair / Connect.")
                }
                let proof = BeamlineCrypto.hmacSHA256Hex(key: secret, message: nonce)
                try controlSocket.sendControlFrame(
                    type: .pairRequest,
                    payload: PairRequestPayload(
                        deviceId: store.deviceId,
                        deviceName: store.deviceName,
                        deviceModel: store.deviceModel,
                        platform: "macos",
                        mode: "token",
                        proof: proof
                    )
                )
                let (prType, prData) = try controlSocket.receiveControlFrame()
                guard prType == .pairResult else {
                    throw BeamlineError.authFailed("Unexpected pairing response")
                }
                let pr = try JSONDecoder().decode(PairResultPayload.self, from: prData)
                guard pr.accepted else {
                    throw BeamlineError.authFailed(pr.reason ?? "Token authentication failed")
                }
            }

            // Measure live RTT via PING/PONG to adapt lanes & chunk size for current Wi-Fi/wired conditions
            let rttMs = measureRTT(controlSocket: controlSocket)
            if settings.parallelLanes == 0 || settings.chunkSizeMB == 0 {
                let tuned = Self.adaptiveTuning(for: endpoint.linkType, rttMs: rttMs)
                if settings.parallelLanes == 0 { lanes = tuned.lanes }
                if settings.chunkSizeMB == 0 { chunkSize = tuned.chunkSize }
            }

            // Optional tar-style bundling for small-file folders when peer advertises "bundle"
            let peerSupportsBundle = ack.capabilities.contains("bundle")
            let peerSupportsMerkle = ack.capabilities.contains("merkle")
            let peerSupportsSkipCRC = ack.capabilities.contains("skip-crc")

            var expanded = origExpanded
            var isBundle = false
            if settings.enableFolderBundling && peerSupportsBundle && BundlePacker.shouldBundle(files: origExpanded.map { $0.meta }) {
                let bURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("beamline-\(sessionId).blb")
                let bSize = try BundlePacker.pack(
                    entries: origExpanded.map { ($0.url, $0.meta) },
                    to: bURL
                )
                tempBundleURL = bURL
                expanded = [ExpandedFile(
                    url: bURL,
                    meta: FileMetadata(fileId: 0, relativePath: "bundle_\(sessionId.prefix(8)).blb", size: bSize, mtimeMs: Int64(Date().timeIntervalSince1970 * 1000))
                )]
                isBundle = true
            }

            let totalBytes = expanded.reduce(UInt64(0)) { $0 + $1.meta.size }
            let batchName = origBatchName

            let desiredChecksumMode: String
            if !settings.verifySha256 {
                desiredChecksumMode = "none"
            } else if settings.useMerkleVerify && peerSupportsMerkle {
                desiredChecksumMode = "merkle"
            } else {
                desiredChecksumMode = "sha256"
            }

            // Zero-copy kernel sendfile() skips user-space pread & CRC32 when unencrypted & not hashing inline.
            let desiredSkipCRC = !encrypt && settings.useSendfileZeroCopy && peerSupportsSkipCRC && desiredChecksumMode == "none"

            item.state = .waitingApproval
            item.lanes = lanes
            item.chunkSize = chunkSize
            upsertTransfer(item)

            let offer = TransferOfferPayload(
                sessionId: sessionId,
                senderDeviceId: store.deviceId,
                senderName: store.deviceName,
                batchName: batchName,
                totalBytes: totalBytes,
                chunkSize: chunkSize,
                parallelLanes: lanes,
                encrypt: encrypt,
                verifySha256: settings.verifySha256,
                checksumMode: desiredChecksumMode,
                skipChunkCRC: desiredSkipCRC,
                isBundle: isBundle,
                bundleRootName: isBundle ? origBatchName : nil,
                files: expanded.map { $0.meta }
            )
            try controlSocket.sendControlFrame(type: .transferOffer, payload: offer)

            let (respType, respData) = try controlSocket.receiveControlFrame()
            if respType == .error {
                let err = try JSONDecoder().decode(ErrorPayload.self, from: respData)
                throw BeamlineError.rejected(err.message)
            }
            guard respType == .transferAccept else {
                throw BeamlineError.protocolViolation("Expected TRANSFER_ACCEPT, got \(respType)")
            }
            let accept = try JSONDecoder().decode(TransferAcceptPayload.self, from: respData)
            guard accept.accepted, let tokenHex = accept.sessionToken,
                  let sessionToken = BeamlineCrypto.hexDecode(tokenHex) else {
                throw BeamlineError.rejected(accept.reason ?? "Declined by receiver")
            }

            let negotiatedLanes = max(1, min(16, accept.lanes))
            let negotiatedChunkSize = accept.chunkSize > 0 ? accept.chunkSize : chunkSize
            let negotiatedEncrypt = accept.encrypt
            let negotiatedChecksumMode = accept.checksumMode ?? (accept.verifySha256 ? "sha256" : "none")
            let negotiatedVerify = (negotiatedChecksumMode != "none")
            let useMerkle = (negotiatedChecksumMode == "merkle")
            let useSkipCRC = (accept.skipChunkCRC == true) && !negotiatedEncrypt && !useMerkle
            let useSendfile = useSkipCRC && settings.useSendfileZeroCopy
            let gcmKey = negotiatedEncrypt ? BeamlineCrypto.deriveChunkKey(sessionToken: sessionToken) : nil

            // Build missing chunk list honoring receiver resume state
            let resumeMap = Dictionary(uniqueKeysWithValues: accept.resumeState.map { ($0.fileId, $0.completedRanges) })
            var workItems: [ChunkWorkQueue.Item] = []
            var alreadyCompletedBytes: UInt64 = 0
            var totalChunkCounts: [UInt32: Int] = [:]
            for entry in expanded {
                let totalChunks = entry.meta.size == 0
                    ? UInt32(0)
                    : UInt32((entry.meta.size + UInt64(negotiatedChunkSize) - 1) / UInt64(negotiatedChunkSize))
                totalChunkCounts[entry.meta.fileId] = Int(totalChunks)
                let completed = resumeMap[entry.meta.fileId] ?? []
                let missing = ResumeTracker.missingChunkIndices(totalChunks: totalChunks, completedRanges: completed)
                let completedCount = Int(totalChunks) - missing.count
                for idx in missing {
                    let offset = UInt64(idx) * UInt64(negotiatedChunkSize)
                    let len = Int(min(UInt64(negotiatedChunkSize), entry.meta.size - offset))
                    workItems.append(ChunkWorkQueue.Item(
                        fileId: entry.meta.fileId,
                        chunkIndex: idx,
                        offset: offset,
                        length: len,
                        filePath: entry.url.path,
                        fileSize: entry.meta.size
                    ))
                }
                if completedCount > 0 {
                    let fullMissingBytes = missing.reduce(UInt64(0)) { acc, idx in
                        let off = UInt64(idx) * UInt64(negotiatedChunkSize)
                        return acc + min(UInt64(negotiatedChunkSize), entry.meta.size - off)
                    }
                    alreadyCompletedBytes += (entry.meta.size - fullMissingBytes)
                }
            }

            // Optional dual-link striping when enabled and >= 2 endpoints exist on the peer
            let secondaryEndpoint: PeerEndpoint? = {
                guard mode == .auto, settings.enableDualLinkStriping else { return nil }
                return peer.sortedEndpoints.first { ep in
                    ep.host != endpoint.host || ep.port != endpoint.port
                }
            }()

            let actualLanes = max(1, min(negotiatedLanes, max(1, workItems.count)))
            let dataStart = Date()
            item.lanes = actualLanes + (secondaryEndpoint != nil && workItems.count > 1 ? min(2, max(1, actualLanes / 2)) : 0)
            item.chunkSize = negotiatedChunkSize
            item.encrypted = negotiatedEncrypt
            item.bytesTransferred = alreadyCompletedBytes
            item.state = .transferring
            upsertTransfer(item)

            // Inline Merkle chunk digest map (zero extra disk readback on sender!)
            let merkleBox = MerkleDigestBox()
            let hashBox = HashResultBox()
            let hashGroup = DispatchGroup()
            if negotiatedVerify && !useMerkle {
                hashGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    for entry in expanded {
                        if let digest = try? BeamlineCrypto.sha256OfFile(at: entry.url.path) {
                            hashBox.set(fileId: entry.meta.fileId, sha256: digest)
                        }
                    }
                    hashGroup.leave()
                }
            }

            // Shared progress counter across lanes
            let progress = ProgressMeter(
                initialBytes: alreadyCompletedBytes,
                totalBytes: totalBytes,
                startTime: dataStart
            ) { [weak self] bytes, curMBps, avgMBps, peakMBps, sample in
                self?.updateTransferProgress(
                    sessionId: sessionId,
                    bytes: bytes,
                    currentMBps: curMBps,
                    averageMBps: avgMBps,
                    peakMBps: peakMBps,
                    sample: sample
                )
            }

            // Build lane assignment list (primary + optional secondary dual-link lanes!)
            var laneSpecs: [(endpoint: PeerEndpoint, isSecondary: Bool)] = Array(repeating: (endpoint, false), count: actualLanes)
            if let sec = secondaryEndpoint, workItems.count > 1 {
                let secCount = min(2, max(1, actualLanes / 2))
                for _ in 0..<secCount {
                    laneSpecs.append((sec, true))
                }
            }

            // Launch parallel data lanes
            let workQueue = ChunkWorkQueue(items: workItems)
            let laneErrorBox = ErrorBox()
            let laneGroup = DispatchGroup()
            let noCache = settings.useNoCacheDiskIO
            let wireSessionId = accept.sessionId

            for (laneIndex, spec) in laneSpecs.enumerated() {
                laneGroup.enter()
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    defer { laneGroup.leave() }
                    guard let self else { return }
                    do {
                        try self.runSendLane(
                            sessionId: sessionId,
                            wireSessionId: wireSessionId,
                            endpoint: spec.endpoint,
                            laneIndex: UInt16(laneIndex),
                            sessionToken: sessionToken,
                            workQueue: workQueue,
                            gcmKey: gcmKey,
                            noCache: noCache,
                            useMerkle: useMerkle,
                            useSendfile: useSendfile,
                            skipCRC: useSkipCRC,
                            isSecondary: spec.isSecondary,
                            merkleBox: merkleBox,
                            progress: progress
                        )
                    } catch {
                        if spec.isSecondary {
                            // Gracefully degrade dual-link striping back to primary lanes!
                            return
                        }
                        laneErrorBox.record(error)
                        self.lock.lock()
                        let cancelled = self.cancelledSessions.contains(sessionId)
                        self.lock.unlock()
                        if !cancelled {
                            self.cancelTransfer(sessionId: sessionId)
                        }
                    }
                }
            }

            laneGroup.wait()

            if isCancelled(sessionId) {
                if let laneErr = laneErrorBox.first {
                    markTransferFailed(sessionId: sessionId, error: laneErr.localizedDescription)
                    throw laneErr
                }
                throw BeamlineError.cancelled
            }
            if let laneErr = laneErrorBox.first {
                throw laneErr
            }

            // Verify phase: send Merkle root (zero disk read!) or full-file SHA-256 digests
            setTransferState(sessionId: sessionId, state: .verifying)
            if negotiatedVerify {
                if useMerkle {
                    for entry in expanded {
                        let count = totalChunkCounts[entry.meta.fileId] ?? 0
                        let rootHex: String
                        if count == 0 {
                            rootHex = BeamlineCrypto.merkleRootHex(chunkDigests: [])
                        } else if let inlineRoot = merkleBox.rootHex(fileId: entry.meta.fileId, totalChunks: count) {
                            rootHex = inlineRoot
                        } else {
                            // Resumed transfer fallback: compute SHA-256 of full file
                            rootHex = (try? BeamlineCrypto.sha256OfFile(at: entry.url.path)) ?? ""
                        }
                        try controlSocket.sendControlFrame(
                            type: .fileHash,
                            payload: FileHashPayload(sessionId: wireSessionId, fileId: entry.meta.fileId, sha256: rootHex)
                        )
                    }
                } else {
                    hashGroup.wait()
                    for entry in expanded {
                        if let sha = hashBox.get(fileId: entry.meta.fileId) {
                            try controlSocket.sendControlFrame(
                                type: .fileHash,
                                payload: FileHashPayload(sessionId: wireSessionId, fileId: entry.meta.fileId, sha256: sha)
                            )
                        }
                    }
                }
            }

            var completePayload: SessionCompletePayload?
            while completePayload == nil {
                let (cType, cData) = try controlSocket.receiveControlFrame()
                switch cType {
                case .fileVerified:
                    let fv = try JSONDecoder().decode(FileVerifiedPayload.self, from: cData)
                    if !fv.ok {
                        throw BeamlineError.ioError(fv.error ?? "File verification failed on receiver")
                    }
                case .progress:
                    continue
                case .sessionComplete:
                    completePayload = try JSONDecoder().decode(SessionCompletePayload.self, from: cData)
                case .transferCancel:
                    throw BeamlineError.cancelled
                case .error:
                    let err = try JSONDecoder().decode(ErrorPayload.self, from: cData)
                    throw BeamlineError.ioError(err.message)
                default:
                    continue
                }
            }

            let elapsed = max(0.001, Date().timeIntervalSince(startedAt))
            let sentNewBytes = Double(totalBytes - alreadyCompletedBytes) / (1024.0 * 1024.0)
            let dataElapsed = max(0.001, Date().timeIntervalSince(dataStart))
            let avgMBps = max(completePayload?.averageMBps ?? 0, sentNewBytes / dataElapsed)
            let finalItem = finishTransferSuccess(
                sessionId: sessionId,
                totalBytes: totalBytes,
                averageMBps: avgMBps,
                savedPaths: completePayload?.savedPaths ?? [],
                elapsed: elapsed
            )
            discovery?.recordSpeed(peerId: item.peerId, linkType: endpoint.linkType, mbps: avgMBps)
            return finalItem
        } catch {
            if isCancelled(sessionId) {
                if case BeamlineError.cancelled = error {
                    markTransferCancelled(sessionId: sessionId)
                    throw BeamlineError.cancelled
                }
                markTransferFailed(sessionId: sessionId, error: error.localizedDescription)
                throw error
            }
            markTransferFailed(sessionId: sessionId, error: error.localizedDescription)
            throw error
        }
    }

    private func runSendLane(
        sessionId: String,
        wireSessionId: String,
        endpoint: PeerEndpoint,
        laneIndex: UInt16,
        sessionToken: Data,
        workQueue: ChunkWorkQueue,
        gcmKey: SymmetricKey?,
        noCache: Bool,
        useMerkle: Bool,
        useSendfile: Bool,
        skipCRC: Bool,
        isSecondary: Bool,
        merkleBox: MerkleDigestBox,
        progress: ProgressMeter
    ) throws {
        let sock = try TcpSocket.connect(
            host: endpoint.host,
            port: endpoint.port,
            interfaceName: endpoint.interfaceName,
            timeoutSeconds: isSecondary ? 3.0 : 8.0
        )
        registerSocket(sessionId: sessionId, socket: sock)
        defer { sock.close() }

        // Lane handshake: "BLN1" + 0x02 + sessionId(36) + laneIndex(u16 BE) + HMAC(32)
        guard let sidData = wireSessionId.data(using: .ascii), sidData.count == 36 else {
            throw BeamlineError.protocolViolation("Invalid sessionId length")
        }
        let mac = BeamlineCrypto.hmacSHA256(
            key: sessionToken,
            message: Data("\(wireSessionId):\(laneIndex)".utf8)
        )
        var handshake = Data(capacity: 5 + 36 + 2 + 32)
        handshake.append(contentsOf: BeamlineConstants.magic)
        handshake.append(ConnectionRole.dataLane.rawValue)
        handshake.append(sidData)
        handshake.appendBE(laneIndex)
        handshake.append(mac)
        try sock.writeAll(handshake)

        let ready = try sock.readUInt8()
        guard ready == 0x01 else {
            throw BeamlineError.authFailed("Data lane \(laneIndex) rejected by receiver")
        }

        // Open file descriptor cache per lane to avoid open/close thrash across chunks
        var fdCache: [String: Int32] = [:]
        defer {
            for fd in fdCache.values { Darwin.close(fd) }
        }

        // Pipelined ack reader state (wrapped in a Sendable box for Swift 6 cleanliness)
        let ackState = LaneAckState()
        let ackSem = DispatchSemaphore(value: BeamlineConstants.defaultInFlightPerLane)
        let doneSem = DispatchSemaphore(value: 0)

        let ackThread = Thread {
            defer { doneSem.signal() }
            do {
                while true {
                    let frameType = try sock.readUInt8()
                    if frameType == DataFrameType.laneDoneAck.rawValue {
                        break
                    }
                    guard frameType == DataFrameType.chunkAck.rawValue else {
                        throw BeamlineError.protocolViolation("Unexpected ack frame \(frameType)")
                    }
                    let rest = try sock.readExact(count: 9)
                    let fileId = rest.readUInt32BE(at: 0)
                    let chunkIndex = rest.readUInt32BE(at: 4)
                    let status = rest[rest.startIndex + 8]
                    let key = (UInt64(fileId) << 32) | UInt64(chunkIndex)
                    let entry = ackState.remove(key: key)

                    if status == 0 {
                        if let entry {
                            progress.add(bytes: UInt64(entry.item.length))
                        }
                        workQueue.markAcked()
                    } else if status == 1, let entry, entry.attempts < 3 {
                        workQueue.requeue(entry.item)
                    } else {
                        workQueue.abort()
                        throw BeamlineError.ioError("Receiver reported chunk error status \(status) on chunk \(fileId):\(chunkIndex)")
                    }
                    ackSem.signal()
                }
            } catch {
                if isSecondary {
                    for pending in ackState.drainAll() {
                        workQueue.requeue(pending.item)
                    }
                }
                ackState.setError(error)
                if !isSecondary {
                    workQueue.abort()
                }
                for _ in 0..<BeamlineConstants.defaultInFlightPerLane {
                    ackSem.signal()
                }
            }
        }
        ackThread.name = "com.beamline.send-ack-\(laneIndex)"
        ackThread.start()

        while let item = workQueue.next() {
            if isCancelled(sessionId) {
                throw BeamlineError.cancelled
            }
            ackSem.wait()
            if let err = ackState.error() {
                workQueue.requeue(item)
                throw err
            }

            let fd: Int32
            if let cached = fdCache[item.filePath] {
                fd = cached
            } else {
                let opened = try PositionalFileIO.openForReading(path: item.filePath, noCache: noCache)
                fdCache[item.filePath] = opened
                fd = opened
            }

            let key = (UInt64(item.fileId) << 32) | UInt64(item.chunkIndex)
            ackState.recordSent(key: key, item: item)

            if useSendfile && gcmKey == nil && skipCRC && !useMerkle {
                // Zero-copy kernel sendfile() fast path!
                var header = Data(capacity: 29)
                header.append(DataFrameType.chunk.rawValue)
                header.appendBE(item.fileId)
                header.appendBE(item.chunkIndex)
                header.appendBE(item.offset)
                header.appendBE(UInt32(item.length))
                header.appendBE(UInt32(item.length))
                header.appendBE(UInt32(0))
                do {
                    try sock.sendfileChunk(header: header, fileFD: fd, fileOffset: item.offset, length: item.length)
                } catch {
                    if isSecondary {
                        _ = ackState.remove(key: key)
                        workQueue.requeue(item)
                    }
                    throw error
                }
                continue
            }

            let plaintext = try PositionalFileIO.preadAll(fd: fd, offset: item.offset, length: item.length)
            if useMerkle {
                merkleBox.set(fileId: item.fileId, chunkIndex: item.chunkIndex, digest: BeamlineCrypto.sha256Raw(plaintext))
            }
            let crc: UInt32
            let wirePayload: Data
            if let gKey = gcmKey {
                // AES-256-GCM 128-bit tag authenticates plaintext; receiver trusts GCM tag.
                crc = 0
                wirePayload = try BeamlineCrypto.sealChunk(
                    plaintext: plaintext,
                    key: gKey,
                    fileId: item.fileId,
                    chunkIndex: item.chunkIndex,
                    offset: item.offset
                )
            } else {
                crc = skipCRC ? 0 : BeamlineCrypto.crc32(plaintext)
                wirePayload = plaintext
            }

            var header = Data(capacity: 29)
            header.append(DataFrameType.chunk.rawValue)
            header.appendBE(item.fileId)
            header.appendBE(item.chunkIndex)
            header.appendBE(item.offset)
            header.appendBE(UInt32(plaintext.count))
            header.appendBE(UInt32(wirePayload.count))
            header.appendBE(crc)
            do {
                try sock.writeHeaderAndPayload(header: header, payload: wirePayload)
            } catch {
                if isSecondary {
                    _ = ackState.remove(key: key)
                    workQueue.requeue(item)
                }
                throw error
            }
        }

        try sock.writeAll([DataFrameType.laneDone.rawValue])
        doneSem.wait()
        if let finalErr = ackState.error() { throw finalErr }
    }

    // MARK: - Speed Benchmark (In-Memory, Zero Disk Overhead)

    public func runBenchmark(
        to peer: PeerDevice,
        mode: ConnectionMode,
        durationSeconds: Double = 4.0,
        completion: (@Sendable (Result<BenchmarkReport, Error>) -> Void)? = nil
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                guard let endpoint = peer.bestEndpoint(for: mode) else {
                    throw BeamlineError.noCompatibleEndpoint("No matching endpoint for \(mode.label)")
                }
                let report = try self.performBenchmark(
                    peerId: peer.id,
                    peerName: peer.name,
                    endpoint: endpoint,
                    durationSeconds: durationSeconds
                )
                completion?(.success(report))
            } catch {
                completion?(.failure(error))
            }
        }
    }

    public func performBenchmark(
        peerId: String = "direct",
        peerName: String,
        endpoint: PeerEndpoint,
        durationSeconds: Double = 4.0,
        lanes: Int? = nil
    ) throws -> BenchmarkReport {
        let sessionId = UUID().uuidString.lowercased()
        let laneCount = lanes ?? (store.settings.parallelLanes > 0 ? store.settings.parallelLanes : endpoint.linkType.recommendedLanes)
        let chunkSize = endpoint.linkType.recommendedChunkSize

        let control = try TcpSocket.connect(host: endpoint.host, port: endpoint.port, interfaceName: endpoint.interfaceName, timeoutSeconds: 6.0)
        defer { control.close() }
        try control.writeAll(BeamlineConstants.magic + [ConnectionRole.control.rawValue])
        try control.sendControlFrame(type: .hello, payload: makeHelloPayload(authNonce: nil, requiresPairing: nil, isKnownPeer: nil))
        let (ackType, ackData) = try control.receiveControlFrame()
        guard ackType == .helloAck else { throw BeamlineError.protocolViolation("Expected HELLO_ACK") }
        let ack = try JSONDecoder().decode(HelloPayload.self, from: ackData)

        let req = BenchmarkStartPayload(
            sessionId: sessionId,
            senderDeviceId: store.deviceId,
            senderName: store.deviceName,
            plannedBytes: 0,
            durationMs: Int64(durationSeconds * 1000.0),
            parallelLanes: laneCount,
            chunkSize: chunkSize
        )
        try control.sendControlFrame(type: .benchmarkStart, payload: req)
        let (readyType, readyData) = try control.receiveControlFrame()
        guard readyType == .benchmarkReady else { throw BeamlineError.protocolViolation("Expected BENCHMARK_READY") }
        let ready = try JSONDecoder().decode(BenchmarkReadyPayload.self, from: readyData)
        guard ready.accepted, let token = BeamlineCrypto.hexDecode(ready.sessionToken) else {
            throw BeamlineError.rejected("Benchmark rejected")
        }

        let synthetic = Data(repeating: 0x5A, count: chunkSize)
        let deadline = Date().addingTimeInterval(durationSeconds)
        let group = DispatchGroup()
        let errBox = ErrorBox()

        for laneIndex in 0..<max(1, ready.lanes) {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                do {
                    let sock = try TcpSocket.connect(host: endpoint.host, port: endpoint.port, interfaceName: endpoint.interfaceName, timeoutSeconds: 6.0)
                    defer { sock.close() }
                    let mac = BeamlineCrypto.hmacSHA256(key: token, message: Data("\(sessionId):\(laneIndex)".utf8))
                    var hs = Data(capacity: 5 + 36 + 2 + 32)
                    hs.append(contentsOf: BeamlineConstants.magic)
                    hs.append(ConnectionRole.dataLane.rawValue)
                    hs.append(sessionId.data(using: .ascii)!)
                    hs.appendBE(UInt16(laneIndex))
                    hs.append(mac)
                    try sock.writeAll(hs)
                    guard try sock.readUInt8() == 0x01 else {
                        throw BeamlineError.authFailed("Benchmark lane rejected")
                    }
                    var seq: UInt32 = 0
                    while Date() < deadline {
                        var hdr = Data(capacity: 9)
                        hdr.append(DataFrameType.benchmarkBurst.rawValue)
                        hdr.appendBE(seq)
                        hdr.appendBE(UInt32(synthetic.count))
                        try sock.writeAll(hdr)
                        try sock.writeAll(synthetic)
                        seq &+= 1
                    }
                    try sock.writeAll([DataFrameType.laneDone.rawValue])
                    _ = try sock.readUInt8() // 0xAF
                } catch {
                    errBox.record(error)
                }
            }
        }
        group.wait()
        if let e = errBox.first { throw e }

        let (resType, resData) = try control.receiveControlFrame()
        guard resType == .benchmarkResult else { throw BeamlineError.protocolViolation("Expected BENCHMARK_RESULT") }
        let res = try JSONDecoder().decode(BenchmarkResultPayload.self, from: resData)
        let report = BenchmarkReport(
            peerName: ack.deviceName.isEmpty ? peerName : ack.deviceName,
            linkType: endpoint.linkType,
            interfaceName: endpoint.interfaceName,
            bytesTransferred: res.bytesReceived,
            elapsedMs: res.elapsedMs,
            megabytesPerSec: res.averageMBps,
            gigabitsPerSec: BeamlineFormat.gbps(fromMBps: res.averageMBps),
            lanes: ready.lanes,
            timestamp: Date()
        )
        discovery?.recordSpeed(peerId: ack.deviceId, linkType: endpoint.linkType, mbps: report.megabytesPerSec)
        onBenchmarkComplete?(report)
        return report
    }

    // MARK: - Server Loop

    private func acceptLoop() {
        while true {
            lock.lock()
            let active = running
            lock.unlock()
            if !active { break }
            guard let client = server.acceptClient() else {
                lock.lock()
                let stillActive = running
                lock.unlock()
                if !stillActive { break }
                continue
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.handleIncomingConnection(client)
            }
        }
    }

    private func handleIncomingConnection(_ sock: TcpSocket) {
        do {
            let prefix = try sock.readExact(count: 5)
            guard Array(prefix[0..<4]) == BeamlineConstants.magic else {
                sock.close()
                return
            }
            guard let role = ConnectionRole(rawValue: prefix[4]) else {
                sock.close()
                return
            }
            switch role {
            case .control:
                handleIncomingControl(sock)
            case .dataLane:
                handleIncomingDataLane(sock)
            }
        } catch {
            sock.close()
        }
    }

    private func handleIncomingControl(_ sock: TcpSocket) {
        defer { sock.close() }
        var authenticated = false
        var remoteHello: HelloPayload?
        let authNonce = BeamlineCrypto.randomHex(byteCount: 16)
        let linkType = LinkInspector.classify(interfaceName: sock.interfaceName, remoteHost: sock.remoteHost)

        do {
            while true {
                let (type, data) = try sock.receiveControlFrame()
                switch type {
                case .hello:
                    let hello = try JSONDecoder().decode(HelloPayload.self, from: data)
                    remoteHello = hello
                    let known = store.isTrusted(deviceId: hello.deviceId)
                    let requiresPairing = store.settings.requirePairingPin && !authenticated
                    try sock.sendControlFrame(
                        type: .helloAck,
                        payload: makeHelloPayload(
                            authNonce: authNonce,
                            requiresPairing: requiresPairing,
                            isKnownPeer: known
                        )
                    )
                case .pairRequest:
                    let req = try JSONDecoder().decode(PairRequestPayload.self, from: data)
                    let ok: Bool
                    let returnSecret: String?
                    if req.mode == "pin" {
                        let expected = BeamlineCrypto.hmacSHA256Hex(key: Data(store.pairingPin.utf8), message: authNonce)
                        ok = BeamlineCrypto.constantTimeEqual(Data(expected.utf8), Data(req.proof.utf8))
                        if ok {
                            let newSecret = BeamlineCrypto.randomHex(byteCount: 32)
                            store.savePairedPeer(PairedPeerRecord(
                                id: req.deviceId,
                                name: req.deviceName,
                                model: req.deviceModel,
                                platform: req.platform,
                                pairSecretHex: newSecret,
                                pairedAt: Date()
                            ))
                            returnSecret = newSecret
                            authenticated = true
                        } else {
                            returnSecret = nil
                        }
                    } else if req.mode == "token", let savedSecret = store.pairSecret(for: req.deviceId) {
                        let expected = BeamlineCrypto.hmacSHA256Hex(key: savedSecret, message: authNonce)
                        ok = BeamlineCrypto.constantTimeEqual(Data(expected.utf8), Data(req.proof.utf8))
                        authenticated = ok
                        returnSecret = nil
                    } else {
                        ok = false
                        returnSecret = nil
                    }
                    try sock.sendControlFrame(
                        type: .pairResult,
                        payload: PairResultPayload(
                            accepted: ok,
                            reason: ok ? nil : "Invalid PIN or unknown peer",
                            pairSecret: returnSecret
                        )
                    )
                case .ping:
                    let ping = try JSONDecoder().decode(PingPongPayload.self, from: data)
                    try sock.sendControlFrame(type: .pong, payload: ping)
                case .benchmarkStart:
                    let req = try JSONDecoder().decode(BenchmarkStartPayload.self, from: data)
                    try handleBenchmarkSession(req: req, controlSock: sock, linkType: linkType)
                case .transferOffer:
                    let offer = try JSONDecoder().decode(TransferOfferPayload.self, from: data)
                    if store.settings.requirePairingPin && !authenticated {
                        try sock.sendControlFrame(
                            type: .transferAccept,
                            payload: TransferAcceptPayload(
                                sessionId: offer.sessionId,
                                accepted: false,
                                reason: "Pairing required",
                                sessionToken: nil,
                                lanes: 0,
                                chunkSize: offer.chunkSize,
                                encrypt: offer.encrypt,
                                verifySha256: offer.verifySha256,
                                resumeState: []
                            )
                        )
                        continue
                    }
                    try handleIncomingTransfer(offer: offer, controlSock: sock, remoteHello: remoteHello, linkType: linkType)
                case .transferCancel:
                    let cancel = try JSONDecoder().decode(TransferCancelPayload.self, from: data)
                    cancelTransfer(sessionId: cancel.sessionId)
                default:
                    continue
                }
            }
        } catch {
            // Normal close or interrupted connection
        }
    }

    private func handleBenchmarkSession(req: BenchmarkStartPayload, controlSock: TcpSocket, linkType: LinkType) throws {
        let token = BeamlineCrypto.randomBytes(count: 32)
        let ctx = BenchmarkSessionContext(sessionId: req.sessionId, token: token, expectedLanes: max(1, req.parallelLanes))
        lock.lock()
        benchmarkSessions[req.sessionId] = ctx
        lock.unlock()
        defer {
            lock.lock()
            benchmarkSessions.removeValue(forKey: req.sessionId)
            lock.unlock()
        }

        try controlSock.sendControlFrame(
            type: .benchmarkReady,
            payload: BenchmarkReadyPayload(
                sessionId: req.sessionId,
                sessionToken: BeamlineCrypto.hexEncode(token),
                accepted: true,
                lanes: ctx.expectedLanes
            )
        )
        let timeoutSec = max(15.0, Double(req.durationMs) / 1000.0 + 15.0)
        _ = ctx.allLanesDone.wait(timeout: .now() + timeoutSec)
        let (bytes, elapsedMs) = ctx.summary()
        let avgMBps = elapsedMs > 0 ? (Double(bytes) / (1024.0 * 1024.0)) / (Double(elapsedMs) / 1000.0) : 0
        try controlSock.sendControlFrame(
            type: .benchmarkResult,
            payload: BenchmarkResultPayload(
                sessionId: req.sessionId,
                bytesReceived: bytes,
                elapsedMs: elapsedMs,
                averageMBps: avgMBps
            )
        )
    }

    private func handleIncomingTransfer(
        offer: TransferOfferPayload,
        controlSock: TcpSocket,
        remoteHello: HelloPayload?,
        linkType: LinkType
    ) throws {
        let trusted = store.isTrusted(deviceId: offer.senderDeviceId)
        let shouldPrompt = !(store.settings.autoAcceptTrusted || trusted)
        let accepted: Bool
        if shouldPrompt, let promptHandler = onIncomingPrompt {
            let sem = DispatchSemaphore(value: 0)
            let box = BoolBox()
            promptHandler(IncomingTransferPrompt(
                id: offer.sessionId,
                senderName: offer.senderName,
                senderDeviceId: offer.senderDeviceId,
                batchName: offer.batchName,
                fileCount: offer.files.count,
                totalBytes: offer.totalBytes,
                linkType: linkType,
                encrypted: offer.encrypt
            ) { choice in
                box.value = choice
                sem.signal()
            })
            _ = sem.wait(timeout: .now() + 60.0)
            accepted = box.value
        } else {
            accepted = true
        }

        guard accepted else {
            try controlSock.sendControlFrame(
                type: .transferAccept,
                payload: TransferAcceptPayload(
                    sessionId: offer.sessionId,
                    accepted: false,
                    reason: "Declined by user",
                    sessionToken: nil,
                    lanes: 0,
                    chunkSize: offer.chunkSize,
                    encrypt: offer.encrypt,
                    verifySha256: offer.verifySha256,
                    resumeState: []
                )
            )
            return
        }

        let token = BeamlineCrypto.randomBytes(count: 32)
        let fp = ResumeTracker.fingerprint(
            senderDeviceId: offer.senderDeviceId,
            files: offer.files,
            chunkSize: offer.chunkSize
        )
        let resume = ResumeTracker(
            stagingRoot: store.stagingDirectory,
            fingerprint: fp,
            sessionId: offer.sessionId,
            chunkSize: offer.chunkSize
        )
        let effectiveSessionId = resume.effectiveSessionId
        let resumeStates = resume.resumeFileStates(for: offer.files)
        let sessionStagingDir = store.stagingDirectory.appendingPathComponent(effectiveSessionId, isDirectory: true)
        try FileManager.default.createDirectory(at: sessionStagingDir, withIntermediateDirectories: true)

        // Compute already received bytes from resume sidecar
        var alreadyBytes: UInt64 = 0
        for f in offer.files {
            let totalChunks = f.size == 0 ? UInt32(0) : UInt32((f.size + UInt64(offer.chunkSize) - 1) / UInt64(offer.chunkSize))
            let missing = ResumeTracker.missingChunkIndices(
                totalChunks: totalChunks,
                completedRanges: resumeStates.first(where: { $0.fileId == f.fileId })?.completedRanges ?? []
            )
            let missingBytes = missing.reduce(UInt64(0)) { acc, idx in
                let off = UInt64(idx) * UInt64(offer.chunkSize)
                return acc + min(UInt64(offer.chunkSize), f.size - off)
            }
            alreadyBytes += (f.size - missingBytes)
        }

        let startedAt = Date()
        let item = TransferItem(
            id: effectiveSessionId,
            direction: .receiving,
            peerId: offer.senderDeviceId,
            peerName: offer.senderName.isEmpty ? (remoteHello?.deviceName ?? "Peer") : offer.senderName,
            linkType: linkType,
            interfaceName: controlSock.interfaceName,
            batchName: offer.batchName,
            fileCount: offer.files.count,
            totalBytes: offer.totalBytes,
            bytesTransferred: alreadyBytes,
            currentMBps: 0,
            averageMBps: 0,
            peakMBps: 0,
            lanes: max(1, offer.parallelLanes),
            chunkSize: offer.chunkSize,
            encrypted: offer.encrypt,
            state: .transferring,
            errorMessage: nil,
            savedPaths: [],
            startedAt: startedAt,
            finishedAt: nil,
            samples: [],
            currentFileLabel: offer.files.first?.relativePath
        )
        upsertTransfer(item)
        registerSocket(sessionId: effectiveSessionId, socket: controlSock)

        let progress = ProgressMeter(
            initialBytes: alreadyBytes,
            totalBytes: offer.totalBytes,
            startTime: startedAt
        ) { [weak self] bytes, curMBps, avgMBps, peakMBps, sample in
            self?.updateTransferProgress(
                sessionId: effectiveSessionId,
                bytes: bytes,
                currentMBps: curMBps,
                averageMBps: avgMBps,
                peakMBps: peakMBps,
                sample: sample
            )
        }

        let gcmKey = offer.encrypt ? BeamlineCrypto.deriveChunkKey(sessionToken: token) : nil
        let negotiatedChecksumMode = offer.checksumMode ?? (offer.verifySha256 ? "sha256" : "none")
        let useMerkle = (negotiatedChecksumMode == "merkle")
        let skipCRC = (offer.skipChunkCRC == true) && !offer.encrypt && !useMerkle
        let isBundle = (offer.isBundle == true)
        let ctx = IncomingSessionContext(
            sessionId: effectiveSessionId,
            token: token,
            files: Dictionary(uniqueKeysWithValues: offer.files.map { ($0.fileId, $0) }),
            stagingDir: sessionStagingDir,
            chunkSize: offer.chunkSize,
            gcmKey: gcmKey,
            noCache: store.settings.useNoCacheDiskIO,
            useMerkle: useMerkle,
            skipCRC: skipCRC,
            resume: resume,
            progress: progress
        )

        lock.lock()
        incomingSessions[effectiveSessionId] = ctx
        lock.unlock()

        defer {
            ctx.closeAllFiles()
            resume.flush()
            lock.lock()
            incomingSessions.removeValue(forKey: effectiveSessionId)
            lock.unlock()
            removeSockets(sessionId: effectiveSessionId)
        }

        try controlSock.sendControlFrame(
            type: .transferAccept,
            payload: TransferAcceptPayload(
                sessionId: effectiveSessionId,
                accepted: true,
                reason: nil,
                sessionToken: BeamlineCrypto.hexEncode(token),
                lanes: max(1, offer.parallelLanes),
                chunkSize: offer.chunkSize,
                encrypt: offer.encrypt,
                verifySha256: offer.verifySha256,
                checksumMode: negotiatedChecksumMode,
                skipChunkCRC: skipCRC,
                resumeState: resumeStates
            )
        )

        // Track sender-provided hashes and commit files once chunks + hash arrive
        var expectedHashes: [UInt32: String] = [:]
        var verifiedFiles = Set<UInt32>()
        var savedPaths: [String] = []
        let destRoot = URL(fileURLWithPath: store.settings.receiveDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)

        // Helper to commit any ready file
        func commitReadyFiles() throws {
            for file in offer.files where !verifiedFiles.contains(file.fileId) {
                let totalChunks = file.size == 0
                    ? UInt32(0)
                    : UInt32((file.size + UInt64(offer.chunkSize) - 1) / UInt64(offer.chunkSize))
                guard resume.isComplete(fileId: file.fileId, totalChunks: totalChunks) else { continue }
                if offer.verifySha256 && expectedHashes[file.fileId] == nil { continue }

                ctx.closeFile(fileId: file.fileId)
                let partURL = sessionStagingDir.appendingPathComponent("\(file.fileId).part")
                if file.size == 0 && !FileManager.default.fileExists(atPath: partURL.path) {
                    FileManager.default.createFile(atPath: partURL.path, contents: Data())
                }

                setTransferState(sessionId: effectiveSessionId, state: .verifying)
                if offer.verifySha256, let expectedHash = expectedHashes[file.fileId] {
                    let actualHash: String
                    if useMerkle {
                        if totalChunks == 0 {
                            actualHash = BeamlineCrypto.merkleRootHex(chunkDigests: [])
                        } else if let inlineRoot = ctx.merkleBox.rootHex(fileId: file.fileId, totalChunks: Int(totalChunks)) {
                            actualHash = inlineRoot
                        } else {
                            // Resumed fallback: compute full-file SHA-256
                            actualHash = try BeamlineCrypto.sha256OfFile(at: partURL.path)
                        }
                    } else {
                        actualHash = try BeamlineCrypto.sha256OfFile(at: partURL.path)
                    }
                    if actualHash.lowercased() != expectedHash.lowercased() {
                        try controlSock.sendControlFrame(
                            type: .fileVerified,
                            payload: FileVerifiedPayload(
                                sessionId: effectiveSessionId,
                                fileId: file.fileId,
                                ok: false,
                                savedPath: nil,
                                error: "\(useMerkle ? "Merkle" : "SHA-256") integrity mismatch on \(file.relativePath)"
                            )
                        )
                        throw BeamlineError.ioError("Integrity mismatch on \(file.relativePath)")
                    }
                }

                if isBundle {
                    let unpacked = try BundlePacker.unpack(bundleURL: partURL, into: destRoot)
                    try? FileManager.default.removeItem(at: partURL)
                    savedPaths.append(contentsOf: unpacked)
                    verifiedFiles.insert(file.fileId)
                    try controlSock.sendControlFrame(
                        type: .fileVerified,
                        payload: FileVerifiedPayload(
                            sessionId: effectiveSessionId,
                            fileId: file.fileId,
                            ok: true,
                            savedPath: unpacked.first,
                            error: nil
                        )
                    )
                } else {
                    let safeRel = Self.sanitizeRelativePath(file.relativePath)
                    let targetURL = Self.uniqueDestinationURL(root: destRoot, relativePath: safeRel)
                    try FileManager.default.createDirectory(
                        at: targetURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try FileManager.default.moveItem(at: partURL, to: targetURL)
                    savedPaths.append(targetURL.path)
                    verifiedFiles.insert(file.fileId)

                    try controlSock.sendControlFrame(
                        type: .fileVerified,
                        payload: FileVerifiedPayload(
                            sessionId: effectiveSessionId,
                            fileId: file.fileId,
                            ok: true,
                            savedPath: targetURL.path,
                            error: nil
                        )
                    )
                }
            }
        }

        // If all chunks were already complete (e.g. instant resume), commit right away
        if !offer.verifySha256 {
            try commitReadyFiles()
        }

        while verifiedFiles.count < offer.files.count {
            if isCancelled(effectiveSessionId) {
                markTransferCancelled(sessionId: effectiveSessionId)
                return
            }
            if !offer.verifySha256 {
                try commitReadyFiles()
                if verifiedFiles.count == offer.files.count { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            let (cType, cData) = try controlSock.receiveControlFrame()
            switch cType {
            case .fileHash:
                let fh = try JSONDecoder().decode(FileHashPayload.self, from: cData)
                expectedHashes[fh.fileId] = fh.sha256
                try commitReadyFiles()
            case .transferCancel:
                markTransferCancelled(sessionId: effectiveSessionId)
                return
            default:
                continue
            }
        }

        resume.deleteSidecar()
        try? FileManager.default.removeItem(at: sessionStagingDir)

        let elapsed = max(0.001, Date().timeIntervalSince(startedAt))
        let avgMBps = (Double(offer.totalBytes - alreadyBytes) / (1024.0 * 1024.0)) / elapsed
        try controlSock.sendControlFrame(
            type: .sessionComplete,
            payload: SessionCompletePayload(
                sessionId: effectiveSessionId,
                ok: true,
                totalBytes: offer.totalBytes,
                elapsedMs: Int64(elapsed * 1000.0),
                averageMBps: avgMBps,
                savedPaths: savedPaths
            )
        )
        _ = finishTransferSuccess(
            sessionId: effectiveSessionId,
            totalBytes: offer.totalBytes,
            averageMBps: avgMBps,
            savedPaths: savedPaths,
            elapsed: elapsed
        )
        discovery?.recordSpeed(peerId: offer.senderDeviceId, linkType: linkType, mbps: avgMBps)
    }

    private func handleIncomingDataLane(_ sock: TcpSocket) {
        defer { sock.close() }
        do {
            // [sessionId: 36][laneIndex: 2][hmac: 32] = 70 bytes
            let hs = try sock.readExact(count: 70)
            guard let sessionId = String(data: hs[0..<36], encoding: .ascii) else { return }
            let laneIndex = hs.readUInt16BE(at: 36)
            let providedMac = Data(hs[38..<70])

            lock.lock()
            let transferCtx = incomingSessions[sessionId]
            let benchCtx = benchmarkSessions[sessionId]
            lock.unlock()

            if let bench = benchCtx {
                let expected = BeamlineCrypto.hmacSHA256(key: bench.token, message: Data("\(sessionId):\(laneIndex)".utf8))
                guard BeamlineCrypto.constantTimeEqual(expected, providedMac) else {
                    try sock.writeAll([0x00])
                    return
                }
                try sock.writeAll([0x01])
                bench.markLaneStarted()
                defer { bench.markLaneFinished() }
                while true {
                    let frameType = try sock.readUInt8()
                    if frameType == DataFrameType.laneDone.rawValue {
                        try sock.writeAll([DataFrameType.laneDoneAck.rawValue])
                        break
                    }
                    guard frameType == DataFrameType.benchmarkBurst.rawValue else { return }
                    let meta = try sock.readExact(count: 8)
                    let payloadLen = Int(meta.readUInt32BE(at: 4))
                    guard payloadLen <= BeamlineConstants.maxChunkPayloadBytes else { return }
                    try discardBytes(sock: sock, count: payloadLen)
                    bench.addBytes(UInt64(payloadLen))
                }
                return
            }

            guard let ctx = transferCtx else {
                try sock.writeAll([0x00])
                return
            }
            let expected = BeamlineCrypto.hmacSHA256(key: ctx.token, message: Data("\(sessionId):\(laneIndex)".utf8))
            guard BeamlineCrypto.constantTimeEqual(expected, providedMac) else {
                try sock.writeAll([0x00])
                return
            }
            registerSocket(sessionId: sessionId, socket: sock)
            try sock.writeAll([0x01])

            while true {
                if isCancelled(sessionId) { break }
                let frameType = try sock.readUInt8()
                if frameType == DataFrameType.laneDone.rawValue {
                    ctx.resume.flush()
                    try sock.writeAll([DataFrameType.laneDoneAck.rawValue])
                    break
                }
                guard frameType == DataFrameType.chunk.rawValue else {
                    throw BeamlineError.protocolViolation("Unexpected data frame type \(frameType)")
                }
                // [fileId u32][chunkIndex u32][offset u64][plaintextLen u32][wireLen u32][crc32 u32] = 28 bytes
                let hdr = try sock.readExact(count: 28)
                let fileId = hdr.readUInt32BE(at: 0)
                let chunkIndex = hdr.readUInt32BE(at: 4)
                let offset = hdr.readUInt64BE(at: 8)
                let plaintextLen = hdr.readUInt32BE(at: 16)
                let wireLen = Int(hdr.readUInt32BE(at: 20))
                let expectedCRC = hdr.readUInt32BE(at: 24)
                guard wireLen <= BeamlineConstants.maxChunkPayloadBytes else {
                    throw BeamlineError.protocolViolation("Chunk wireLen exceeds limit: \(wireLen)")
                }
                let wirePayload = try sock.readExact(count: wireLen)

                var ackStatus: UInt8 = 0
                let plaintext: Data?
                if let key = ctx.gcmKey {
                    plaintext = try? BeamlineCrypto.openChunk(
                        wirePayload: wirePayload,
                        key: key,
                        fileId: fileId,
                        chunkIndex: chunkIndex,
                        offset: offset,
                        plaintextLength: plaintextLen
                    )
                    if plaintext == nil { ackStatus = 1 }
                } else {
                    plaintext = wirePayload
                }

                if let pt = plaintext {
                    let crcOk = (ctx.gcmKey != nil) || ctx.skipCRC || (BeamlineCrypto.crc32(pt) == expectedCRC)
                    if pt.count != Int(plaintextLen) || !crcOk {
                        ackStatus = 1
                    } else {
                        do {
                            if ctx.useMerkle {
                                ctx.merkleBox.set(fileId: fileId, chunkIndex: chunkIndex, digest: BeamlineCrypto.sha256Raw(pt))
                            }
                            let fd = try ctx.fileDescriptor(for: fileId)
                            try PositionalFileIO.pwriteAll(fd: fd, offset: offset, data: pt)
                            ctx.resume.markCompleted(fileId: fileId, chunkIndex: chunkIndex)
                            ctx.progress.add(bytes: UInt64(pt.count))
                        } catch {
                            ackStatus = 2
                        }
                    }
                }

                var ack = Data(capacity: 10)
                ack.append(DataFrameType.chunkAck.rawValue)
                ack.appendBE(fileId)
                ack.appendBE(chunkIndex)
                ack.append(ackStatus)
                try sock.writeAll(ack)
            }
        } catch {
            // Lane terminated
        }
    }

    private func discardBytes(sock: TcpSocket, count: Int) throws {
        var remaining = count
        var scratch = [UInt8](repeating: 0, count: min(262_144, max(1, count)))
        while remaining > 0 {
            let n = min(remaining, scratch.count)
            try scratch.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                try sock.readExact(into: base, count: n)
            }
            remaining -= n
        }
    }

    // MARK: - Helpers

    private func makeHelloPayload(authNonce: String?, requiresPairing: Bool?, isKnownPeer: Bool?) -> HelloPayload {
        HelloPayload(
            protocolVersion: BeamlineConstants.protocolVersion,
            deviceId: store.deviceId,
            deviceName: store.deviceName,
            deviceModel: store.deviceModel,
            platform: "macos",
            appVersion: BeamlineConstants.appVersion,
            port: listenPort,
            capabilities: ["parallel", "resume", "sha256", "merkle", "bundle", "skip-crc", "batch", "direct-offset", "aes-gcm", "benchmark"],
            authNonce: authNonce,
            requiresPairing: requiresPairing,
            isKnownPeer: isKnownPeer
        )
    }

    private func isCancelled(_ sessionId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledSessions.contains(sessionId)
    }

    private func registerSocket(sessionId: String, socket: TcpSocket) {
        lock.lock()
        activeSockets[sessionId, default: []].append(socket)
        lock.unlock()
    }

    private func removeSockets(sessionId: String) {
        lock.lock()
        activeSockets.removeValue(forKey: sessionId)
        lock.unlock()
    }

    private func upsertTransfer(_ item: TransferItem) {
        lock.lock()
        activeTransfers[item.id] = item
        lock.unlock()
        emitTransfers()
    }

    private func setTransferState(sessionId: String, state: TransferState) {
        lock.lock()
        activeTransfers[sessionId]?.state = state
        lock.unlock()
        emitTransfers()
    }

    private func updateTransferProgress(
        sessionId: String,
        bytes: UInt64,
        currentMBps: Double,
        averageMBps: Double,
        peakMBps: Double,
        sample: SpeedSample?
    ) {
        lock.lock()
        guard var item = activeTransfers[sessionId] else { lock.unlock(); return }
        item.bytesTransferred = min(bytes, item.totalBytes)
        item.currentMBps = currentMBps
        item.averageMBps = averageMBps
        item.peakMBps = peakMBps
        if let sample {
            item.samples.append(sample)
            if item.samples.count > 60 {
                item.samples.removeFirst(item.samples.count - 60)
            }
        }
        activeTransfers[sessionId] = item
        lock.unlock()
        emitTransfers()
    }

    private func finishTransferSuccess(
        sessionId: String,
        totalBytes: UInt64,
        averageMBps: Double,
        savedPaths: [String],
        elapsed: TimeInterval
    ) -> TransferItem {
        let finishedAt = Date()
        let fallback = TransferItem(
            id: sessionId,
            direction: .sending,
            peerId: "",
            peerName: "Device",
            linkType: .wifi,
            interfaceName: nil,
            batchName: savedPaths.first.map { ($0 as NSString).lastPathComponent } ?? "Transfer",
            fileCount: max(1, savedPaths.count),
            totalBytes: totalBytes,
            bytesTransferred: totalBytes,
            currentMBps: 0,
            averageMBps: averageMBps,
            peakMBps: averageMBps,
            lanes: 1,
            chunkSize: 0,
            encrypted: false,
            state: .completed,
            errorMessage: nil,
            savedPaths: savedPaths,
            startedAt: finishedAt,
            finishedAt: finishedAt,
            samples: [],
            currentFileLabel: nil
        )
        lock.lock()
        var item = activeTransfers[sessionId] ?? fallback
        item.bytesTransferred = totalBytes
        item.currentMBps = 0
        item.averageMBps = averageMBps
        item.peakMBps = max(item.peakMBps, averageMBps)
        item.savedPaths = savedPaths
        item.state = .completed
        item.finishedAt = finishedAt
        activeTransfers[sessionId] = item
        lock.unlock()

        store.appendHistory(TransferHistoryRecord(
            id: item.id,
            direction: item.direction,
            peerName: item.peerName,
            linkType: item.linkType,
            batchName: item.batchName,
            fileCount: item.fileCount,
            totalBytes: item.totalBytes,
            averageMBps: item.averageMBps,
            encrypted: item.encrypted,
            state: .completed,
            savedPaths: savedPaths,
            finishedAt: item.finishedAt ?? Date(),
            errorMessage: nil,
            elapsedMs: Int64(max(1.0, elapsed * 1000.0))
        ))
        onHistoryChanged?(store.history())
        emitTransfers()
        return item
    }

    private func markTransferFailed(sessionId: String, error: String) {
        lock.lock()
        guard var item = activeTransfers[sessionId] else { lock.unlock(); return }
        item.state = .failed
        item.errorMessage = error
        item.currentMBps = 0
        item.finishedAt = Date()
        activeTransfers[sessionId] = item
        lock.unlock()

        store.appendHistory(TransferHistoryRecord(
            id: item.id,
            direction: item.direction,
            peerName: item.peerName,
            linkType: item.linkType,
            batchName: item.batchName,
            fileCount: item.fileCount,
            totalBytes: item.totalBytes,
            averageMBps: item.averageMBps,
            encrypted: item.encrypted,
            state: .failed,
            savedPaths: [],
            finishedAt: Date(),
            errorMessage: error
        ))
        onHistoryChanged?(store.history())
        emitTransfers()
    }

    private func markTransferCancelled(sessionId: String) {
        lock.lock()
        guard var item = activeTransfers[sessionId] else { lock.unlock(); return }
        item.state = .cancelled
        item.currentMBps = 0
        item.finishedAt = Date()
        activeTransfers[sessionId] = item
        lock.unlock()
        emitTransfers()
    }

    private func emitTransfers() {
        onTransfersChanged?(currentTransfers())
    }

    private struct ExpandedFile {
        let url: URL
        let meta: FileMetadata
    }

    public static func inspectURLs(_ urls: [URL]) -> (files: [FileMetadata], totalBytes: UInt64) {
        let expanded = (try? expandURLs(urls)) ?? []
        let metas = expanded.map { $0.meta }
        let total = metas.reduce(UInt64(0)) { $0 + $1.size }
        return (metas, total)
    }

    private static func expandURLs(_ urls: [URL]) throws -> [ExpandedFile] {
        let fm = FileManager.default
        var results: [ExpandedFile] = []
        var fileId: UInt32 = 0

        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let rootName = url.lastPathComponent
                let basePath = url.standardizedFileURL.path
                guard let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for case let child as URL in enumerator {
                    guard let values = try? child.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                          values.isRegularFile == true else { continue }
                    let childPath = child.standardizedFileURL.path
                    let suffix = childPath.hasPrefix(basePath)
                        ? String(childPath.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        : child.lastPathComponent
                    let rel = "\(rootName)/\(suffix)"
                    let size = UInt64(max(0, values.fileSize ?? 0))
                    let mtime = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                    results.append(ExpandedFile(
                        url: child,
                        meta: FileMetadata(fileId: fileId, relativePath: rel, size: size, mtimeMs: mtime)
                    ))
                    fileId &+= 1
                }
            } else {
                guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                      values.isRegularFile != false else { continue }
                let size = UInt64(max(0, values.fileSize ?? 0))
                let mtime = Int64((values.contentModificationDate?.timeIntervalSince1970 ?? 0) * 1000)
                results.append(ExpandedFile(
                    url: url,
                    meta: FileMetadata(fileId: fileId, relativePath: url.lastPathComponent, size: size, mtimeMs: mtime)
                ))
                fileId &+= 1
            }
        }
        return results
    }

    private func measureRTT(controlSocket: TcpSocket) -> Double? {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let t0 = CFAbsoluteTimeGetCurrent()
        guard (try? controlSocket.sendControlFrame(type: .ping, payload: PingPongPayload(tsMs: nowMs))) != nil,
              let (type, _) = try? controlSocket.receiveControlFrame(),
              type == .pong else { return nil }
        return (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
    }

    public static func adaptiveTuning(for linkType: LinkType, rttMs: Double?) -> (lanes: Int, chunkSize: Int) {
        switch linkType {
        case .thunderbolt, .wiredEthernet:
            return (4, 8 * 1024 * 1024)
        case .usbADB:
            return (4, 4 * 1024 * 1024)
        case .peerToPeerWiFi, .wifi, .manual:
            if let rtt = rttMs {
                if rtt >= 20.0 { return (1, 1 * 1024 * 1024) } // Slow/2.4GHz link: avoid bufferbloat
                if rtt >= 8.0 { return (2, 2 * 1024 * 1024) }  // Crowded 5GHz router
            }
            return (4, 2 * 1024 * 1024) // Clean Wi-Fi 6/6E/7 or direct hotspot
        }
    }

    public static func sanitizeRelativePath(_ raw: String) -> String {
        let components = raw
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return components.isEmpty ? "file_\(UUID().uuidString.prefix(8))" : components.joined(separator: "/")
    }

    public static func uniqueDestinationURL(root: URL, relativePath: String) -> URL {
        let fm = FileManager.default
        let candidate = root.appendingPathComponent(relativePath)
        if !fm.fileExists(atPath: candidate.path) {
            return candidate
        }
        let dir = candidate.deletingLastPathComponent()
        let ext = candidate.pathExtension
        let stem = candidate.deletingPathExtension().lastPathComponent
        for i in 1...9999 {
            let newName = ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)"
            let alt = dir.appendingPathComponent(newName)
            if !fm.fileExists(atPath: alt.path) {
                return alt
            }
        }
        return dir.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6)).\(ext)")
    }
}

// MARK: - Supporting Concurrency Types

private final class IncomingSessionContext: @unchecked Sendable {
    let sessionId: String
    let token: Data
    let files: [UInt32: FileMetadata]
    let stagingDir: URL
    let chunkSize: Int
    let gcmKey: SymmetricKey?
    let noCache: Bool
    let useMerkle: Bool
    let skipCRC: Bool
    let merkleBox = MerkleDigestBox()
    let resume: ResumeTracker
    let progress: ProgressMeter

    private let fdLock = NSLock()
    private var fds: [UInt32: Int32] = [:]

    init(
        sessionId: String,
        token: Data,
        files: [UInt32: FileMetadata],
        stagingDir: URL,
        chunkSize: Int,
        gcmKey: SymmetricKey?,
        noCache: Bool,
        useMerkle: Bool,
        skipCRC: Bool,
        resume: ResumeTracker,
        progress: ProgressMeter
    ) {
        self.sessionId = sessionId
        self.token = token
        self.files = files
        self.stagingDir = stagingDir
        self.chunkSize = chunkSize
        self.gcmKey = gcmKey
        self.noCache = noCache
        self.useMerkle = useMerkle
        self.skipCRC = skipCRC
        self.resume = resume
        self.progress = progress
    }

    func fileDescriptor(for fileId: UInt32) throws -> Int32 {
        fdLock.lock()
        defer { fdLock.unlock() }
        if let existing = fds[fileId] { return existing }
        guard let meta = files[fileId] else {
            throw BeamlineError.protocolViolation("Unknown fileId \(fileId)")
        }
        let path = stagingDir.appendingPathComponent("\(fileId).part").path
        let fd = try PositionalFileIO.openForWriting(path: path, preallocateSize: meta.size, noCache: noCache)
        fds[fileId] = fd
        return fd
    }

    func closeFile(fileId: UInt32) {
        fdLock.lock()
        let fd = fds.removeValue(forKey: fileId)
        fdLock.unlock()
        if let fd { Darwin.close(fd) }
    }

    func closeAllFiles() {
        fdLock.lock()
        let all = Array(fds.values)
        fds.removeAll()
        fdLock.unlock()
        for fd in all { Darwin.close(fd) }
    }
}

private final class BenchmarkSessionContext: @unchecked Sendable {
    let sessionId: String
    let token: Data
    let expectedLanes: Int
    let allLanesDone = DispatchSemaphore(value: 0)

    private let lock = NSLock()
    private var startedAt: Date?
    private var finishedAt: Date?
    private var bytes: UInt64 = 0
    private var finishedLanes = 0

    init(sessionId: String, token: Data, expectedLanes: Int) {
        self.sessionId = sessionId
        self.token = token
        self.expectedLanes = expectedLanes
    }

    func markLaneStarted() {
        lock.lock()
        if startedAt == nil { startedAt = Date() }
        lock.unlock()
    }

    func addBytes(_ n: UInt64) {
        lock.lock()
        bytes += n
        lock.unlock()
    }

    func markLaneFinished() {
        lock.lock()
        finishedLanes += 1
        let done = finishedLanes >= expectedLanes
        if done { finishedAt = Date() }
        lock.unlock()
        if done { allLanesDone.signal() }
    }

    func summary() -> (UInt64, Int64) {
        lock.lock()
        defer { lock.unlock() }
        let start = startedAt ?? Date()
        let end = finishedAt ?? Date()
        let ms = max(1, Int64(end.timeIntervalSince(start) * 1000.0))
        return (bytes, ms)
    }
}

private final class ProgressMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let initialBytes: UInt64
    private let totalBytes: UInt64
    private let startTime: Date
    private var currentBytes: UInt64
    private var windowBytes: UInt64 = 0
    private var windowStart: Date
    private var lastEmit: Date
    private var lastSample: Date
    private var emaMBps: Double = 0
    private var peakMBps: Double = 0
    private let callback: @Sendable (UInt64, Double, Double, Double, SpeedSample?) -> Void

    init(
        initialBytes: UInt64,
        totalBytes: UInt64,
        startTime: Date,
        callback: @escaping @Sendable (UInt64, Double, Double, Double, SpeedSample?) -> Void
    ) {
        self.initialBytes = initialBytes
        self.totalBytes = totalBytes
        self.startTime = startTime
        self.currentBytes = initialBytes
        self.windowStart = startTime
        self.lastEmit = startTime
        self.lastSample = startTime
        self.callback = callback
    }

    func add(bytes: UInt64) {
        var emitPayload: (UInt64, Double, Double, Double, SpeedSample?)?
        lock.lock()
        currentBytes += bytes
        windowBytes += bytes
        let now = Date()
        let emitDt = now.timeIntervalSince(lastEmit)
        if emitDt >= 0.15 || currentBytes >= totalBytes {
            let winDt = max(0.05, now.timeIntervalSince(windowStart))
            let instMBps = (Double(windowBytes) / (1024.0 * 1024.0)) / winDt
            emaMBps = emaMBps == 0 ? instMBps : (emaMBps * 0.65 + instMBps * 0.35)
            peakMBps = max(peakMBps, instMBps)
            let totalDt = max(0.001, now.timeIntervalSince(startTime))
            let avgMBps = (Double(currentBytes - initialBytes) / (1024.0 * 1024.0)) / totalDt
            let sample: SpeedSample?
            if now.timeIntervalSince(lastSample) >= 0.5 || currentBytes >= totalBytes {
                sample = SpeedSample(timestamp: now, megabytesPerSec: instMBps)
                lastSample = now
            } else {
                sample = nil
            }
            windowBytes = 0
            windowStart = now
            lastEmit = now
            emitPayload = (currentBytes, emaMBps, avgMBps, peakMBps, sample)
        }
        lock.unlock()
        if let p = emitPayload {
            callback(p.0, p.1, p.2, p.3, p.4)
        }
    }
}

private final class ErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    var first: Error?
    func record(_ error: Error) {
        lock.lock()
        if first == nil { first = error }
        lock.unlock()
    }
}

private final class BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _val = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _val }
        set { lock.lock(); _val = newValue; lock.unlock() }
    }
}

private final class HashResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [UInt32: String] = [:]
    func set(fileId: UInt32, sha256: String) {
        lock.lock(); map[fileId] = sha256; lock.unlock()
    }
    func get(fileId: UInt32) -> String? {
        lock.lock(); defer { lock.unlock() }; return map[fileId]
    }
}

private final class MerkleDigestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [UInt32: [UInt32: Data]] = [:]

    func set(fileId: UInt32, chunkIndex: UInt32, digest: Data) {
        lock.lock()
        map[fileId, default: [:]][chunkIndex] = digest
        lock.unlock()
    }

    func rootHex(fileId: UInt32, totalChunks: Int) -> String? {
        lock.lock()
        guard let fileMap = map[fileId], fileMap.count >= totalChunks else {
            lock.unlock()
            return nil
        }
        var ordered: [Data] = []
        ordered.reserveCapacity(totalChunks)
        for idx in 0..<totalChunks {
            guard let d = fileMap[UInt32(idx)] else {
                lock.unlock()
                return nil
            }
            ordered.append(d)
        }
        lock.unlock()
        return BeamlineCrypto.merkleRootHex(chunkDigests: ordered)
    }
}

private final class LaneAckState: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight: [UInt64: (item: ChunkWorkQueue.Item, attempts: Int)] = [:]
    private var retryCounts: [UInt64: Int] = [:]
    private var storedError: Error?

    func recordSent(key: UInt64, item: ChunkWorkQueue.Item) {
        lock.lock()
        let attempts = (retryCounts[key] ?? 0) + 1
        retryCounts[key] = attempts
        inFlight[key] = (item, attempts)
        lock.unlock()
    }

    func remove(key: UInt64) -> (item: ChunkWorkQueue.Item, attempts: Int)? {
        lock.lock()
        defer { lock.unlock() }
        return inFlight.removeValue(forKey: key)
    }

    func drainAll() -> [(item: ChunkWorkQueue.Item, attempts: Int)] {
        lock.lock()
        defer { lock.unlock() }
        let items = Array(inFlight.values)
        inFlight.removeAll()
        return items
    }

    func setError(_ err: Error) {
        lock.lock()
        if storedError == nil { storedError = err }
        lock.unlock()
    }

    func error() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return storedError
    }
}
