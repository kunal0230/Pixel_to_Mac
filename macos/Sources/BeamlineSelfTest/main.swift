import Foundation
import BeamlineCore

func assertEq<T: Equatable>(_ actual: T, _ expected: T, _ label: String) {
    if actual != expected {
        fputs("FAIL: \(label) — expected \(expected), got \(actual)\n", stderr)
        exit(1)
    }
}

func assertTrue(_ cond: Bool, _ label: String) {
    if !cond {
        fputs("FAIL: \(label)\n", stderr)
        exit(1)
    }
}

func makePseudoRandomData(size: Int, seed: UInt64) -> Data {
    var x = seed
    var bytes = [UInt8](repeating: 0, count: size)
    for i in stride(from: 0, to: size, by: 8) {
        x &+= 0x9E3779B97F4A7C15
        var z = x
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        z = z ^ (z >> 31)
        let limit = min(8, size - i)
        for j in 0..<limit {
            bytes[i + j] = UInt8((z >> (j * 8)) & 0xFF)
        }
    }
    return Data(bytes)
}

func runAllTests() throws {
    let args = CommandLine.arguments
    if args.count >= 2 && args[1] == "--ab-bench" {
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("beamline-ab-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        let recvDir = tmpRoot.appendingPathComponent("recv")
        let srcDir = tmpRoot.appendingPathComponent("src")
        let smallDir = tmpRoot.appendingPathComponent("small_200")
        try FileManager.default.createDirectory(at: recvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: smallDir, withIntermediateDirectories: true)

        let bigFile = srcDir.appendingPathComponent("big_256MB.bin")
        let chunk = makePseudoRandomData(size: 8 * 1024 * 1024, seed: 1337)
        FileManager.default.createFile(atPath: bigFile.path, contents: nil)
        let fh = try FileHandle(forWritingTo: bigFile)
        for _ in 0..<32 { try fh.write(contentsOf: chunk) } // 256 MB
        try fh.close()

        for i in 0..<200 {
            let f = smallDir.appendingPathComponent(String(format: "file_%03d.dat", i))
            try makePseudoRandomData(size: 64 * 1024, seed: UInt64(i + 1)).write(to: f)
        }

        let rStore = IdentityAndTrustStore(appSupportDirectory: tmpRoot.appendingPathComponent("rstate"))
        rStore.updateSettings { $0.receiveDirectory = recvDir.path; $0.autoAcceptTrusted = true; $0.verifySha256 = true; $0.useMerkleVerify = true }
        let receiver = TransferEngine(store: rStore, enableServices: false)
        try receiver.start(port: 0, enableDiscovery: false, enableADB: false)
        defer { receiver.stop() }

        let sStore = IdentityAndTrustStore(appSupportDirectory: tmpRoot.appendingPathComponent("sstate"))
        let sender = TransferEngine(store: sStore, enableServices: false)

        print("=== Controlled macOS A/B Benchmark (256 MB file & 200x64KB folder) ===")
        func measure(_ label: String, urls: [URL], link: LinkType = .thunderbolt, configure: (inout TransferSettings) -> Void) throws {
            sStore.updateSettings(configure)
            rStore.updateSettings { $0.receiveDirectory = recvDir.path; $0.autoAcceptTrusted = true; $0.verifySha256 = sStore.settings.verifySha256; $0.useMerkleVerify = sStore.settings.useMerkleVerify }
            let t0 = CFAbsoluteTimeGetCurrent()
            let item = try sender.sendFiles(toHost: "127.0.0.1", port: receiver.listenPort, linkType: link, urls: urls)
            let wall = CFAbsoluteTimeGetCurrent() - t0
            let mb = Double(item.totalBytes) / (1024.0 * 1024.0)
            print(String(format: "  %-44s %8.1f MB/s  (wall %.2fs, state=%@, saved=%d)", (label as NSString).utf8String!, mb / wall, wall, item.state.rawValue, item.savedPaths.count))
        }

        try measure("256MB RAW  [OLD: full SHA-256 post-read]", urls: [bigFile]) {
            $0.encryptWired = false; $0.verifySha256 = true; $0.useMerkleVerify = false; $0.useSendfileZeroCopy = false; $0.parallelLanes = 4; $0.chunkSizeMB = 4
        }
        try measure("256MB RAW  [NEW: Inline Merkle]", urls: [bigFile]) {
            $0.encryptWired = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.useSendfileZeroCopy = false; $0.parallelLanes = 4; $0.chunkSizeMB = 4
        }
        try measure("256MB RAW  [NEW: sendfile() zero-copy]", urls: [bigFile]) {
            $0.encryptWired = false; $0.verifySha256 = false; $0.useMerkleVerify = false; $0.useSendfileZeroCopy = true; $0.parallelLanes = 4; $0.chunkSizeMB = 4
        }
        try measure("256MB GCM  [OLD: full SHA-256 post-read]", urls: [bigFile], link: .wifi) {
            $0.encryptWireless = true; $0.verifySha256 = true; $0.useMerkleVerify = false; $0.parallelLanes = 4; $0.chunkSizeMB = 4
        }
        try measure("256MB GCM  [NEW: Inline Merkle]", urls: [bigFile], link: .wifi) {
            $0.encryptWireless = true; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.parallelLanes = 4; $0.chunkSizeMB = 4
        }
        try measure("200x64KB   [OLD: Unbundled individual]", urls: [smallDir]) {
            $0.encryptWired = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.enableFolderBundling = false; $0.parallelLanes = 4; $0.chunkSizeMB = 2
        }
        try measure("200x64KB   [NEW: BLB1 Streaming Bundle]", urls: [smallDir]) {
            $0.encryptWired = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.enableFolderBundling = true; $0.parallelLanes = 4; $0.chunkSizeMB = 2
        }

        // Verify dual-link striping across 2 endpoints pointing to receiver
        sStore.updateSettings { $0.encryptWired = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.enableDualLinkStriping = true; $0.parallelLanes = 4; $0.chunkSizeMB = 4 }
        let dualPeer = PeerDevice(
            id: rStore.deviceId,
            name: "DualTest",
            model: "Mac",
            platform: "macos",
            endpoints: [
                PeerEndpoint(host: "127.0.0.1", port: receiver.listenPort, interfaceName: "lo0", linkType: .thunderbolt, source: "manual"),
                PeerEndpoint(host: "::1", port: receiver.listenPort, interfaceName: "lo0", linkType: .wifi, source: "manual")
            ]
        )
        final class ResultBox: @unchecked Sendable {
            private let lock = NSLock()
            var value: Result<TransferItem, Error>?
            func set(_ v: Result<TransferItem, Error>) { lock.lock(); value = v; lock.unlock() }
            func get() -> Result<TransferItem, Error>? { lock.lock(); defer { lock.unlock() }; return value }
        }
        let sem = DispatchSemaphore(value: 0)
        let dualBox = ResultBox()
        let dt0 = CFAbsoluteTimeGetCurrent()
        sender.sendFiles(to: dualPeer, mode: .auto, urls: [bigFile]) { res in
            dualBox.set(res)
            sem.signal()
        }
        sem.wait()
        let dWall = CFAbsoluteTimeGetCurrent() - dt0
        let dualResult = dualBox.get()
        if case let .success(dItem) = dualResult {
            print(String(format: "  %-44s %8.1f MB/s  (wall %.2fs, lanes=%d, state=%@)", ("256MB DUAL [NEW: IPv4+IPv6 striping]" as NSString).utf8String!, 256.0 / dWall, dWall, dItem.lanes, dItem.state.rawValue))
        } else {
            print("  DUAL FAILED: \(String(describing: dualResult))")
        }

        // Verify staging cache cleanup helper
        let dummyPart = rStore.stagingDirectory.appendingPathComponent("old-cancelled/0.part")
        try FileManager.default.createDirectory(at: dummyPart.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(count: 1024 * 1024).write(to: dummyPart)
        assertEq(receiver.stagingCacheSizeBytes(), 1024 * 1024, "staging cache size")
        let freed = receiver.clearStagingCache()
        assertEq(freed, 1024 * 1024, "staging cache freed")
        assertEq(receiver.stagingCacheSizeBytes(), 0, "staging cache empty")
        print("  Staging cache clear verified (freed \(BeamlineFormat.bytes(freed)))")
        return
    }
    if args.count >= 4 && args[1] == "--ab-peer" {
        let host = args[2]
        let port = UInt16(args[3]) ?? BeamlineConstants.defaultPort
        let sizeMB = args.count >= 5 ? (Int(args[4]) ?? 128) : 128
        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("beamline-abp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot.appendingPathComponent("small"), withIntermediateDirectories: true)

        let bigFile = tmpRoot.appendingPathComponent("ab_\(sizeMB)MB.bin")
        let chunk = makePseudoRandomData(size: 8 * 1024 * 1024, seed: 2026)
        FileManager.default.createFile(atPath: bigFile.path, contents: nil)
        let fh = try FileHandle(forWritingTo: bigFile)
        var left = sizeMB
        while left > 0 {
            let take = min(8, left)
            try fh.write(contentsOf: take == 8 ? chunk : chunk.prefix(take * 1024 * 1024))
            left -= take
        }
        try fh.close()

        for i in 0..<100 {
            try makePseudoRandomData(size: 64 * 1024, seed: UInt64(i + 100))
                .write(to: tmpRoot.appendingPathComponent(String(format: "small/f_%03d.dat", i)))
        }
        let smallDir = tmpRoot.appendingPathComponent("small")
        let sStore = IdentityAndTrustStore(appSupportDirectory: tmpRoot.appendingPathComponent("sstate"))
        let sender = TransferEngine(store: sStore, enableServices: false)
        print("=== Live Pixel 11 A/B Benchmark (\(host):\(port), \(sizeMB) MB & 100x64KB folder) ===")

        func run(_ label: String, urls: [URL], configure: (inout TransferSettings) -> Void) throws {
            sStore.updateSettings(configure)
            let t0 = CFAbsoluteTimeGetCurrent()
            let item = try sender.sendFiles(toHost: host, port: port, linkType: .wifi, urls: urls)
            let wall = CFAbsoluteTimeGetCurrent() - t0
            let mb = Double(item.totalBytes) / (1024.0 * 1024.0)
            print(String(format: "  %-42s %8.1f MB/s  (wall %.2fs, lanes=%d)", (label as NSString).utf8String!, mb / wall, wall, item.lanes))
        }

        try run("\(sizeMB)MB RAW  [OLD: SHA-256 readback]", urls: [bigFile]) {
            $0.encryptWireless = false; $0.verifySha256 = true; $0.useMerkleVerify = false; $0.parallelLanes = 0; $0.chunkSizeMB = 0
        }
        try run("\(sizeMB)MB RAW  [NEW: Inline Merkle]", urls: [bigFile]) {
            $0.encryptWireless = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.parallelLanes = 0; $0.chunkSizeMB = 0
        }
        try run("\(sizeMB)MB GCM  [OLD: SHA-256 readback]", urls: [bigFile]) {
            $0.encryptWireless = true; $0.verifySha256 = true; $0.useMerkleVerify = false; $0.parallelLanes = 0; $0.chunkSizeMB = 0
        }
        try run("\(sizeMB)MB GCM  [NEW: Inline Merkle]", urls: [bigFile]) {
            $0.encryptWireless = true; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.parallelLanes = 0; $0.chunkSizeMB = 0
        }
        try run("100x64KB   [OLD: Unbundled]", urls: [smallDir]) {
            $0.encryptWireless = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.enableFolderBundling = false; $0.parallelLanes = 0; $0.chunkSizeMB = 0
        }
        try run("100x64KB   [NEW: BLB1 Bundle]", urls: [smallDir]) {
            $0.encryptWireless = false; $0.verifySha256 = true; $0.useMerkleVerify = true; $0.enableFolderBundling = true; $0.parallelLanes = 0; $0.chunkSizeMB = 0
        }
        return
    }
    if args.count >= 4 && args[1] == "--test-peer" {
        let host = args[2]
        let port = UInt16(args[3]) ?? BeamlineConstants.defaultPort
        let sizeMB = args.count >= 5 ? (Int(args[4]) ?? 32) : 32
        let linkType: LinkType = (host == "127.0.0.1" || host == "::1") ? .usbADB : .wifi

        let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("beamline-live-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpRoot) }
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

        let sendStore = IdentityAndTrustStore(appSupportDirectory: tmpRoot.appendingPathComponent("state"))
        sendStore.updateSettings {
            $0.chunkSizeMB = linkType.isWired ? 4 : 2
            $0.parallelLanes = 4
            $0.encryptWired = false
            $0.encryptWireless = true
            $0.verifySha256 = true
        }
        let sender = TransferEngine(store: sendStore, enableServices: false)

        print("Probing \(host):\(port) (\(linkType.displayName))...")
        let hello = try sender.probeEndpoint(host: host, port: port, timeout: 5.0)
        print("Connected: \(hello.deviceName) | model=\(hello.deviceModel) | platform=\(hello.platform) | proto=v\(hello.protocolVersion)")

        let ep = PeerEndpoint(host: host, port: port, interfaceName: linkType == .usbADB ? "lo0" : nil, linkType: linkType, source: "manual")
        for laneCount in [1, 2, 4, 8] {
            let rep = try sender.performBenchmark(peerName: hello.deviceName, endpoint: ep, durationSeconds: 3.0, lanes: laneCount)
            print("BENCH [\(laneCount) lane(s)]: \(BeamlineFormat.speed(mbps: rep.megabytesPerSec)) (\(String(format: "%.2f", rep.gigabitsPerSec)) Gbps) — \(BeamlineFormat.bytes(rep.bytesTransferred)) in \(rep.elapsedMs) ms")
        }

        let testFile = tmpRoot.appendingPathComponent("beamline_\(sizeMB)MB_test.bin")
        let data = makePseudoRandomData(size: sizeMB * 1024 * 1024, seed: 2026)
        try data.write(to: testFile)

        // Turbo RAW
        sendStore.updateSettings { $0.encryptWireless = false; $0.encryptWired = false }
        let rawItem = try sender.sendFiles(toHost: host, port: port, linkType: linkType, urls: [testFile])
        print("FILE TURBO RAW (\(sizeMB) MB, 4 lanes, SHA-256 verified): \(BeamlineFormat.speed(mbps: rawItem.averageMBps)) (\(String(format: "%.2f", BeamlineFormat.gbps(fromMBps: rawItem.averageMBps))) Gbps) | saved=\(rawItem.savedPaths.first ?? "")")

        // Encrypted AES-256-GCM
        sendStore.updateSettings { $0.encryptWireless = true; $0.encryptWired = true }
        let encItem = try sender.sendFiles(toHost: host, port: port, linkType: linkType, urls: [testFile])
        print("FILE AES-256-GCM (\(sizeMB) MB, 4 lanes, SHA-256 verified): \(BeamlineFormat.speed(mbps: encItem.averageMBps)) (\(String(format: "%.2f", BeamlineFormat.gbps(fromMBps: encItem.averageMBps))) Gbps) | saved=\(encItem.savedPaths.first ?? "")")
        return
    }
    if args.count >= 3 && args[1] == "--serve" {
        let outDir = URL(fileURLWithPath: args[2], isDirectory: true)
        let stateDir = outDir.appendingPathComponent(".state", isDirectory: true)
        let store = IdentityAndTrustStore(appSupportDirectory: stateDir)
        store.updateSettings {
            $0.receiveDirectory = outDir.path
            $0.autoAcceptTrusted = true
            $0.verifySha256 = true
        }
        let server = TransferEngine(store: store, enableServices: false)
        try server.start(port: args.count >= 4 ? (UInt16(args[3]) ?? 0) : 0, enableDiscovery: false, enableADB: false)
        print("READY \(server.listenPort)")
        fflush(stdout)
        Thread.sleep(forTimeInterval: 60)
        return
    }

    print("1/6 CRC32 IEEE vector...")
    assertEq(BeamlineCrypto.crc32(Data("123456789".utf8)), 0xCBF43926, "CRC32 123456789")
    assertEq(BeamlineCrypto.crc32(Data()), 0, "CRC32 empty")

    print("2/6 AES-256-GCM round-trip & AAD tamper detection...")
    let token = BeamlineCrypto.randomBytes(count: 32)
    let key = BeamlineCrypto.deriveChunkKey(sessionToken: token)
    let pt = BeamlineCrypto.randomBytes(count: 65536)
    let sealed = try BeamlineCrypto.sealChunk(plaintext: pt, key: key, fileId: 3, chunkIndex: 7, offset: 7 * 65536)
    assertEq(sealed.count, pt.count + 12 + 16, "GCM overhead")
    let opened = try BeamlineCrypto.openChunk(wirePayload: sealed, key: key, fileId: 3, chunkIndex: 7, offset: 7 * 65536, plaintextLength: UInt32(pt.count))
    assertEq(opened, pt, "GCM decrypted equality")
    var tamperedFailed = false
    do {
        _ = try BeamlineCrypto.openChunk(wirePayload: sealed, key: key, fileId: 3, chunkIndex: 8, offset: 7 * 65536, plaintextLength: UInt32(pt.count))
    } catch {
        tamperedFailed = true
    }
    assertTrue(tamperedFailed, "GCM AAD mismatch must fail")

    print("3/6 Resume range merging & path sanitization...")
    var ranges: [ChunkRange] = []
    ResumeTracker.insert(chunkIndex: 0, into: &ranges)
    ResumeTracker.insert(chunkIndex: 2, into: &ranges)
    ResumeTracker.insert(chunkIndex: 1, into: &ranges)
    ResumeTracker.insert(chunkIndex: 5, into: &ranges)
    ResumeTracker.insert(chunkIndex: 6, into: &ranges)
    assertEq(ranges, [ChunkRange(start: 0, end: 3), ChunkRange(start: 5, end: 7)], "Merged ranges")
    assertEq(ResumeTracker.missingChunkIndices(totalChunks: 9, completedRanges: ranges), [3, 4, 7, 8], "Missing indices")
    assertEq(TransferEngine.sanitizeRelativePath("../../etc/passwd"), "etc/passwd", "Traversal stripped")

    let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("beamline-selftest-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    print("4/6 Parallel file/folder/empty-file transfer (Turbo RAW + AES-256-GCM)...")
    let senderDir = tmpRoot.appendingPathComponent("sender")
    let recvDir = tmpRoot.appendingPathComponent("recv")
    try FileManager.default.createDirectory(at: senderDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: recvDir, withIntermediateDirectories: true)

    let bigFile = senderDir.appendingPathComponent("video_4k.bin")
    let bigData = makePseudoRandomData(size: 32 * 1024 * 1024, seed: 42)
    try bigData.write(to: bigFile)
    let bigSha = BeamlineCrypto.sha256Hex(bigData)

    let nestedFile = senderDir.appendingPathComponent("sub/notes.txt")
    let nestedData = Data("Beamline M1 <-> M5 <-> Pixel 11".utf8)
    try nestedData.write(to: nestedFile)

    let emptyFile = senderDir.appendingPathComponent("empty.dat")
    try Data().write(to: emptyFile)

    let recvStore = IdentityAndTrustStore(appSupportDirectory: tmpRoot.appendingPathComponent("rstate"))
    recvStore.updateSettings {
        $0.receiveDirectory = recvDir.path
        $0.autoAcceptTrusted = true
        $0.verifySha256 = true
    }
    let sendStore = IdentityAndTrustStore(appSupportDirectory: tmpRoot.appendingPathComponent("sstate"))
    sendStore.updateSettings {
        $0.chunkSizeMB = 4
        $0.parallelLanes = 4
        $0.encryptWired = false
        $0.encryptWireless = true
        $0.verifySha256 = true
    }

    let receiver = TransferEngine(store: recvStore, enableServices: false)
    try receiver.start(port: 0, enableDiscovery: false, enableADB: false)
    defer { receiver.stop() }
    let sender = TransferEngine(store: sendStore, enableServices: false)

    let turboItem = try sender.sendFiles(
        toHost: "127.0.0.1",
        port: receiver.listenPort,
        linkType: .thunderbolt,
        urls: [bigFile, senderDir.appendingPathComponent("sub"), emptyFile]
    )
    assertEq(turboItem.state, .completed, "Turbo transfer completed")
    assertEq(turboItem.savedPaths.count, 3, "Turbo saved count")
    assertEq(BeamlineCrypto.sha256Hex(try Data(contentsOf: recvDir.appendingPathComponent("video_4k.bin"))), bigSha, "Turbo SHA-256")
    assertEq(try Data(contentsOf: recvDir.appendingPathComponent("sub/notes.txt")), nestedData, "Nested file match")
    assertEq(try Data(contentsOf: recvDir.appendingPathComponent("empty.dat")).count, 0, "Empty file match")
    print("    Turbo 32 MB transfer: \(BeamlineFormat.speed(mbps: turboItem.averageMBps))")

    let encItem = try sender.sendFiles(
        toHost: "127.0.0.1",
        port: receiver.listenPort,
        linkType: .wifi,
        urls: [bigFile]
    )
    assertEq(encItem.state, .completed, "Encrypted transfer completed")
    assertTrue(encItem.encrypted, "Encrypted flag true")
    assertEq(BeamlineCrypto.sha256Hex(try Data(contentsOf: recvDir.appendingPathComponent("video_4k (1).bin"))), bigSha, "Encrypted SHA-256")
    print("    Encrypted AES-256-GCM 32 MB transfer: \(BeamlineFormat.speed(mbps: encItem.averageMBps))")

    print("5/6 Pairing PIN enforcement & token auth...")
    recvStore.updateSettings { $0.requirePairingPin = true }
    var unauthRejected = false
    do { _ = try sender.sendFiles(toHost: "127.0.0.1", port: receiver.listenPort, urls: [emptyFile]) } catch { unauthRejected = true }
    assertTrue(unauthRejected, "Unpaired peer rejected")

    var wrongPinRejected = false
    do { try sender.pairWithPeer(host: "127.0.0.1", port: receiver.listenPort, pin: recvStore.pairingPin == "000000" ? "111111" : "000000") } catch { wrongPinRejected = true }
    assertTrue(wrongPinRejected, "Wrong PIN rejected")

    try sender.pairWithPeer(host: "127.0.0.1", port: receiver.listenPort, pin: recvStore.pairingPin)
    let authItem = try sender.sendFiles(toHost: "127.0.0.1", port: receiver.listenPort, urls: [emptyFile])
    assertEq(authItem.state, .completed, "Paired transfer succeeded")
    recvStore.updateSettings { $0.requirePairingPin = false }

    print("6/6 In-memory multi-lane benchmark (4 lanes & 8 lanes)...")
    let ep = PeerEndpoint(host: "127.0.0.1", port: receiver.listenPort, interfaceName: "lo0", linkType: .thunderbolt, source: "manual")
    for laneCount in [1, 4, 8] {
        let rep = try sender.performBenchmark(peerName: "Loopback", endpoint: ep, durationSeconds: 1.5, lanes: laneCount)
        print("    \(laneCount) lane(s): \(BeamlineFormat.speed(mbps: rep.megabytesPerSec)) (\(String(format: "%.2f", rep.gigabitsPerSec)) Gbps) — \(BeamlineFormat.bytes(rep.bytesTransferred)) in \(rep.elapsedMs) ms")
        assertTrue(rep.megabytesPerSec > 100.0, "Benchmark > 100 MB/s")
    }

    print("ALL MACOS SELF-TESTS PASSED!")
}

do {
    try runAllTests()
} catch {
    fputs("FATAL TEST ERROR: \(error)\n", stderr)
    exit(1)
}
