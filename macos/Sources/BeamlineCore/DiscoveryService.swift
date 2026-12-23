import Foundation
import Network
import Darwin

/// Multi-layer discovery:
/// 1) Bonjour / mDNS (`_beamline._tcp.`) with `includesPeerToPeer = true` (covers LAN Wi-Fi, Thunderbolt Bridge, USB Ethernet, and AWDL!).
/// 2) UDP broadcast beacon fallback on port 47472 (covers hotspots/routers that lag or block mDNS).
/// 3) Direct ADB loopback probing when an Android device is attached over USB-C.
public final class DiscoveryService: NSObject, @unchecked Sendable, NetServiceDelegate {
    public var onPeersChanged: (@Sendable ([PeerDevice]) -> Void)?

    private let store: IdentityAndTrustStore
    private let listenPort: UInt16
    private let lock = NSLock()
    private var running = false

    private var netService: NetService?
    private var browser: NWBrowser?
    private var udpSendTimer: DispatchSourceTimer?
    private var udpRecvFd: Int32 = -1
    private var udpRecvThread: Thread?
    private var cleanupTimer: DispatchSourceTimer?
    private var resolveConnections: [String: NWConnection] = [:]

    // Keyed by deviceId
    private var peers: [String: PeerDevice] = [:]
    // Keyed by "deviceId|endpointId" for staleness expiry
    private var adbProbePeers: [String: PeerDevice] = [:]

    private let queue = DispatchQueue(label: "com.beamline.discovery", qos: .utility)

    public init(store: IdentityAndTrustStore, listenPort: UInt16) {
        self.store = store
        self.listenPort = listenPort
        super.init()
    }

    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lock.unlock()

        startBonjourAdvertise()
        startBonjourBrowse()
        startUDPBeaconListener()
        startUDPBeaconBroadcaster()
        startCleanupTimer()
    }

    public func stop() {
        lock.lock()
        running = false
        let ns = netService
        netService = nil
        let br = browser
        browser = nil
        let t1 = udpSendTimer
        udpSendTimer = nil
        let t2 = cleanupTimer
        cleanupTimer = nil
        let fd = udpRecvFd
        udpRecvFd = -1
        let conns = Array(resolveConnections.values)
        resolveConnections.removeAll()
        lock.unlock()

        ns?.stop()
        br?.cancel()
        t1?.cancel()
        t2?.cancel()
        conns.forEach { $0.cancel() }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    public func currentPeers() -> [PeerDevice] {
        lock.lock()
        defer { lock.unlock() }
        return mergedSortedPeersLocked()
    }

    public func recordSpeed(peerId: String, linkType: LinkType, mbps: Double) {
        lock.lock()
        if var p = peers[peerId] {
            p.lastSpeedMBps = mbps
            p.lastLinkUsed = linkType
            peers[peerId] = p
        }
        if var p = adbProbePeers[peerId] {
            p.lastSpeedMBps = mbps
            p.lastLinkUsed = linkType
            adbProbePeers[peerId] = p
        }
        let snapshot = mergedSortedPeersLocked()
        lock.unlock()
        onPeersChanged?(snapshot)
    }

    public func registerManualPeer(id: String, name: String, model: String, platform: String, host: String, port: UInt16) {
        let iface = LinkInspector.inferInterface(forRemoteHost: host)
        let linkType = LinkInspector.classify(interfaceName: iface, remoteHost: host)
        upsertEndpoint(
            deviceId: id,
            name: name,
            model: model,
            platform: platform,
            endpoint: PeerEndpoint(host: host, port: port, interfaceName: iface, linkType: linkType, source: "manual")
        )
    }

    public func setADBProbeResult(peer: PeerDevice?) {
        lock.lock()
        adbProbePeers.removeAll()
        if let p = peer {
            adbProbePeers[p.id] = p
        }
        let snapshot = mergedSortedPeersLocked()
        lock.unlock()
        onPeersChanged?(snapshot)
    }

    public func refreshNow() {
        broadcastUDPBeacon()
        queue.async { [weak self] in
            guard let self else { return }
            self.browser?.cancel()
            self.startBonjourBrowse()
        }
    }

    // MARK: - Bonjour Advertise & Browse

    private func startBonjourAdvertise() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let serviceName = "\(self.store.deviceName) (\(String(self.store.deviceId.prefix(6))))"
            let svc = NetService(domain: "local.", type: BeamlineConstants.mdnsServiceType, name: serviceName, port: Int32(self.listenPort))
            svc.includesPeerToPeer = true
            let txt: [String: Data] = [
                "id": Data(self.store.deviceId.utf8),
                "name": Data(self.store.deviceName.utf8),
                "model": Data(self.store.deviceModel.utf8),
                "plat": Data("macos".utf8),
                "ver": Data("\(BeamlineConstants.protocolVersion)".utf8),
                "port": Data("\(self.listenPort)".utf8),
            ]
            svc.setTXTRecord(NetService.data(fromTXTRecord: txt))
            svc.delegate = self
            svc.publish(options: [])
            self.lock.lock()
            self.netService = svc
            self.lock.unlock()
        }
    }

    private func startBonjourBrowse() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let br = NWBrowser(for: .bonjourWithTXTRecord(type: BeamlineConstants.mdnsServiceType, domain: "local."), using: params)
        br.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            for result in results {
                self.handleBrowseResult(result)
            }
        }
        br.start(queue: queue)
        lock.lock()
        browser = br
        lock.unlock()
    }

    private func handleBrowseResult(_ result: NWBrowser.Result) {
        guard case let .bonjour(txtRecord) = result.metadata else { return }
        let dict = txtDictionary(txtRecord)
        guard let peerId = dict["id"], peerId != store.deviceId else { return }
        let name = dict["name"] ?? "Beamline Device"
        let model = dict["model"] ?? ""
        let platform = dict["plat"] ?? "macos"
        let port = UInt16(dict["port"] ?? "") ?? BeamlineConstants.defaultPort

        // Resolve via a brief NWConnection (with includePeerToPeer) so we capture exact IP & interface (bridge0 / awdl0 / en0 / en2!).
        let key = "\(peerId)|\(result.endpoint)"
        lock.lock()
        if resolveConnections[key] != nil {
            lock.unlock()
            return
        }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let conn = NWConnection(to: result.endpoint, using: params)
        resolveConnections[key] = conn
        lock.unlock()

        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self else { return }
            switch state {
            case .ready:
                if let path = conn?.currentPath,
                   case let .hostPort(host, nwPort) = path.remoteEndpoint {
                    let hostStr = self.cleanNWHost(host)
                    let ifaceName = path.availableInterfaces.first?.name
                    let linkType = LinkInspector.classify(interfaceName: ifaceName, remoteHost: hostStr)
                    if !hostStr.isEmpty {
                        self.upsertEndpoint(
                            deviceId: peerId,
                            name: name,
                            model: model,
                            platform: platform,
                            endpoint: PeerEndpoint(
                                host: hostStr,
                                port: nwPort.rawValue == 0 ? port : nwPort.rawValue,
                                interfaceName: ifaceName,
                                linkType: linkType,
                                source: "mdns"
                            )
                        )
                    }
                }
                self.finishResolve(key: key, conn: conn)
            case .failed, .cancelled:
                self.finishResolve(key: key, conn: conn)
            default:
                break
            }
        }
        conn.start(queue: queue)

        // Ensure resolve connection doesn't linger
        queue.asyncAfter(deadline: .now() + 3.0) { [weak self, weak conn] in
            self?.finishResolve(key: key, conn: conn)
        }
    }

    private func finishResolve(key: String, conn: NWConnection?) {
        lock.lock()
        let existing = resolveConnections.removeValue(forKey: key)
        lock.unlock()
        (existing ?? conn)?.cancel()
    }

    private func txtDictionary(_ record: NWTXTRecord) -> [String: String] {
        var out: [String: String] = [:]
        for key in ["id", "name", "model", "plat", "ver", "port"] {
            if let entry = record.getEntry(for: key), case let .string(val) = entry {
                out[key] = val
            }
        }
        return out
    }

    private func cleanNWHost(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr):
            return "\(addr)"
        case .ipv6(let addr):
            return "\(addr)"
        case .name(let name, _):
            return name
        @unknown default:
            return ""
        }
    }

    // MARK: - UDP Beacon Fallback

    private func startUDPBeaconListener() {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = BeamlineConstants.udpBeaconPort.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            Darwin.close(fd)
            return
        }

        lock.lock()
        udpRecvFd = fd
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.udpListenLoop(fd: fd)
        }
        thread.name = "com.beamline.udp-discovery"
        udpRecvThread = thread
        thread.start()
    }

    private func udpListenLoop(fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            lock.lock()
            let active = running
            lock.unlock()
            if !active { break }

            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &senderAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.recvfrom(fd, &buf, buf.count, 0, $0, &senderLen)
                }
            }
            if n <= 0 {
                if errno == EINTR { continue }
                break
            }
            let data = Data(buf[0..<n])
            guard let beacon = try? JSONDecoder().decode(UDPBeaconPayload.self, from: data),
                  beacon.magic == "BLN1",
                  beacon.deviceId != store.deviceId else {
                continue
            }
            var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let gniRC = withUnsafePointer(to: &senderAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo(
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.size),
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                }
            }
            if gniRC == 0 {
                let host = String(cString: hostBuf)
                let iface = LinkInspector.inferInterface(forRemoteHost: host)
                let linkType = LinkInspector.classify(interfaceName: iface, remoteHost: host)
                upsertEndpoint(
                    deviceId: beacon.deviceId,
                    name: beacon.deviceName,
                    model: beacon.deviceModel,
                    platform: beacon.platform,
                    endpoint: PeerEndpoint(
                        host: host,
                        port: beacon.port,
                        interfaceName: iface,
                        linkType: linkType,
                        source: "udp"
                    )
                )
            }
        }
    }

    private func startUDPBeaconBroadcaster() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.3, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.broadcastUDPBeacon()
        }
        lock.lock()
        udpSendTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func broadcastUDPBeacon() {
        let beacon = UDPBeaconPayload(
            magic: "BLN1",
            deviceId: store.deviceId,
            deviceName: store.deviceName,
            deviceModel: store.deviceModel,
            platform: "macos",
            port: listenPort,
            tsMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        guard let payload = try? JSONEncoder().encode(beacon) else { return }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, socklen_t(MemoryLayout<Int32>.size))

        let targets = LinkInspector.preferredBroadcastAddresses()
        for target in targets {
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = BeamlineConstants.udpBeaconPort.bigEndian
            guard inet_pton(AF_INET, target, &addr.sin_addr) == 1 else { continue }
            payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.sendto(fd, base, raw.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    // MARK: - Peer Aggregation

    private func startCleanupTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5.0, repeating: 4.0)
        timer.setEventHandler { [weak self] in
            self?.pruneStaleEndpoints()
        }
        lock.lock()
        cleanupTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func upsertEndpoint(
        deviceId: String,
        name: String,
        model: String,
        platform: String,
        endpoint: PeerEndpoint
    ) {
        guard deviceId != store.deviceId else { return }
        let trusted = store.isTrusted(deviceId: deviceId)
        lock.lock()
        var device = peers[deviceId] ?? PeerDevice(
            id: deviceId,
            name: name,
            model: model,
            platform: platform,
            endpoints: [],
            isTrusted: trusted
        )
        device.name = name
        if !model.isEmpty { device.model = model }
        device.platform = platform
        device.isTrusted = trusted
        device.lastSeen = Date()

        if let idx = device.endpoints.firstIndex(where: { $0.host == endpoint.host && $0.port == endpoint.port }) {
            // Keep higher-specificity link classification if interfaceName is available
            var updated = endpoint
            if updated.interfaceName == nil, let oldIface = device.endpoints[idx].interfaceName {
                updated.interfaceName = oldIface
                updated.linkType = LinkInspector.classify(interfaceName: oldIface, remoteHost: updated.host)
            }
            device.endpoints[idx] = updated
        } else {
            device.endpoints.append(endpoint)
        }
        peers[deviceId] = device
        let snapshot = mergedSortedPeersLocked()
        lock.unlock()
        onPeersChanged?(snapshot)
    }

    private func pruneStaleEndpoints() {
        let cutoff = Date().addingTimeInterval(-12.0)
        var changed = false
        lock.lock()
        for (id, var dev) in peers {
            let before = dev.endpoints.count
            dev.endpoints.removeAll { ep in
                ep.source != "manual" && ep.lastSeen < cutoff
            }
            if dev.endpoints.count != before { changed = true }
            if dev.endpoints.isEmpty {
                peers.removeValue(forKey: id)
                changed = true
            } else {
                peers[id] = dev
            }
        }
        let snapshot = changed ? mergedSortedPeersLocked() : nil
        lock.unlock()
        if let snapshot {
            onPeersChanged?(snapshot)
        }
    }

    private func mergedSortedPeersLocked() -> [PeerDevice] {
        var combined = peers
        for (id, adbPeer) in adbProbePeers {
            if var existing = combined[id] {
                for ep in adbPeer.endpoints {
                    if let idx = existing.endpoints.firstIndex(where: { $0.host == ep.host && $0.port == ep.port }) {
                        existing.endpoints[idx] = ep
                    } else {
                        existing.endpoints.append(ep)
                    }
                }
                existing.lastSeen = max(existing.lastSeen, adbPeer.lastSeen)
                if existing.lastSpeedMBps == nil { existing.lastSpeedMBps = adbPeer.lastSpeedMBps }
                combined[id] = existing
            } else {
                combined[id] = adbPeer
            }
        }
        return Array(combined.values).sorted { a, b in
            let ap = a.sortedEndpoints.first?.linkType.priority ?? 0
            let bp = b.sortedEndpoints.first?.linkType.priority ?? 0
            if ap != bp { return ap > bp }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }
}
