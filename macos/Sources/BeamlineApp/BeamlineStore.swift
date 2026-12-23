import Foundation
import AppKit
import CoreImage.CIFilterBuiltins
import BeamlineCore
import Observation
import UniformTypeIdentifiers

struct CompletionNotice: Identifiable, Sendable {
    let id = UUID()
    let sessionId: String
    let direction: TransferDirection
    let title: String
    let locationText: String
    let speedText: String
    let elapsedText: String?
    let localPaths: [String]
}

struct PendingSendDraft: Identifiable, Sendable {
    let id = UUID()
    let urls: [URL]
    let files: [FileMetadata]
    let totalBytes: UInt64
    var isPreparing: Bool = false
}

@MainActor
@Observable
final class BeamlineStore {
    enum SidebarTab: String, CaseIterable, Identifiable {
        case send = "Transfer"
        case history = "History"
        case settings = "Settings"

        var id: String { rawValue }
        var icon: String {
            switch self {
            case .send: return "paperplane.fill"
            case .history: return "clock.arrow.circlepath"
            case .settings: return "slider.horizontal.3"
            }
        }
    }

    enum HistoryFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case received = "Received"
        case sent = "Sent"
        var id: String { rawValue }
    }

    let engine: TransferEngine
    var selectedTab: SidebarTab = .send
    var historyFilter: HistoryFilter = .all
    var peers: [PeerDevice] = []
    var selectedPeerId: String?
    var transfers: [TransferItem] = []
    var history: [TransferHistoryRecord] = []
    var localInterfaces: [LocalInterfaceInfo] = []
    var adbDevices: [ADBDeviceInfo] = []
    var settings: TransferSettings
    var pairingPin: String
    var pairedPeers: [PairedPeerRecord] = []
    var pendingPrompt: IncomingTransferPrompt?
    var pendingSend: PendingSendDraft?
    var latestBenchmark: BenchmarkReport?
    var isBenchmarking = false
    var showConnectSheet = false
    var errorBanner: String?
    var completionNotice: CompletionNotice?
    var serverPort: UInt16 = BeamlineConstants.defaultPort
    var isDropTargeted = false
    var stagingCacheBytes: UInt64 = 0

    private var interfaceTimer: Timer?
    private var seenCompletedIds = Set<String>()

    init() {
        let store = IdentityAndTrustStore()
        self.engine = TransferEngine(store: store, enableServices: true)
        self.settings = store.settings
        self.pairingPin = store.pairingPin
        self.pairedPeers = store.pairedPeers()
        self.history = store.history()
        self.seenCompletedIds = Set(store.history().map(\.id))
        self.localInterfaces = LinkInspector.localInterfaces()
        wireCallbacks()
        startEngine()
    }

    private func wireCallbacks() {
        engine.onPeersChanged = { [weak self] list in
            Task { @MainActor in
                guard let self else { return }
                self.peers = list
                if self.selectedPeerId == nil || !list.contains(where: { $0.id == self.selectedPeerId }) {
                    self.selectedPeerId = list.first?.id
                }
            }
        }
        engine.onTransfersChanged = { [weak self] items in
            Task { @MainActor in
                guard let self else { return }
                self.transfers = items
                self.checkForNewCompletion(items)
            }
        }
        engine.onHistoryChanged = { [weak self] records in
            Task { @MainActor in
                self?.history = records
            }
        }
        engine.onADBDevicesChanged = { [weak self] devices in
            Task { @MainActor in
                self?.adbDevices = devices
            }
        }
        engine.onIncomingPrompt = { [weak self] prompt in
            Task { @MainActor in
                self?.pendingPrompt = prompt
            }
        }
        engine.onBenchmarkComplete = { [weak self] report in
            Task { @MainActor in
                self?.latestBenchmark = report
                self?.isBenchmarking = false
            }
        }
    }

    private func checkForNewCompletion(_ items: [TransferItem]) {
        guard let done = items.first(where: { $0.state == .completed && !seenCompletedIds.contains($0.id) }) else {
            return
        }
        seenCompletedIds.insert(done.id)
        let location = done.direction == .receiving
            ? "Saved to \(shortReceivePath)"
            : "Saved on \(done.peerName) → Downloads/Beamline"
        let elapsedSec = (done.finishedAt ?? Date()).timeIntervalSince(done.startedAt)
        completionNotice = CompletionNotice(
            sessionId: done.id,
            direction: done.direction,
            title: done.direction == .receiving
                ? "Received \(done.batchName)"
                : "Sent \(done.batchName)",
            locationText: location,
            speedText: BeamlineFormat.speed(mbps: done.averageMBps),
            elapsedText: BeamlineFormat.elapsed(elapsedSec),
            localPaths: done.savedPaths
        )
    }

    private func startEngine() {
        do {
            try engine.start(port: BeamlineConstants.defaultPort, enableDiscovery: true, enableADB: true)
            serverPort = engine.listenPort
        } catch {
            do {
                try engine.start(port: 0, enableDiscovery: true, enableADB: true)
                serverPort = engine.listenPort
                errorBanner = "Port 47470 is in use — listening on port \(serverPort)."
            } catch {
                errorBanner = "Could not start Beamline: \(error.localizedDescription)"
            }
        }

        interfaceTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshInterfaces()
            }
        }
        refreshCacheSize()
    }

    func refreshCacheSize() {
        stagingCacheBytes = engine.stagingCacheSizeBytes()
    }

    func clearStagingCache() {
        let freed = engine.clearStagingCache()
        stagingCacheBytes = engine.stagingCacheSizeBytes()
        if freed > 0 {
            completionNotice = CompletionNotice(
                sessionId: UUID().uuidString,
                direction: .sending,
                title: "Cleared incomplete cache",
                locationText: "Freed \(BeamlineFormat.bytes(freed)) of partial staging files",
                speedText: "Done",
                elapsedText: nil,
                localPaths: []
            )
        }
    }

    var deviceName: String { engine.store.deviceName }
    var deviceModel: String { engine.store.deviceModel }
    var adbPath: String? { engine.adbManager.adbPath }

    var shortReceivePath: String {
        let home = NSHomeDirectory()
        if settings.receiveDirectory.hasPrefix(home) {
            return "~" + settings.receiveDirectory.dropFirst(home.count)
        }
        return settings.receiveDirectory
    }

    var selectedPeer: PeerDevice? {
        guard let id = selectedPeerId else { return peers.first }
        return peers.first(where: { $0.id == id }) ?? peers.first
    }

    var activeTransfers: [TransferItem] {
        transfers.filter {
            $0.state == .connecting || $0.state == .waitingApproval ||
                $0.state == .transferring || $0.state == .verifying
        }
    }

    var activeTransferCount: Int { activeTransfers.count }

    var totalLiveMBps: Double {
        transfers.filter { $0.state == .transferring }.reduce(0) { $0 + $1.currentMBps }
    }

    var filteredHistory: [TransferHistoryRecord] {
        switch historyFilter {
        case .all: return history
        case .received: return history.filter { $0.direction == .receiving }
        case .sent: return history.filter { $0.direction == .sending }
        }
    }

    var thunderboltActive: Bool {
        localInterfaces.contains { $0.linkType == .thunderbolt }
    }

    var wifiInterface: LocalInterfaceInfo? {
        localInterfaces.first { $0.linkType == .wifi && !$0.isIPv6 }
            ?? localInterfaces.first { $0.linkType == .wifi }
    }

    var qrImage: NSImage? {
        let content = engine.store.pairingQRString(port: serverPort)
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(content.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 180, height: 180))
    }

    func refreshAll() {
        refreshInterfaces()
        engine.refreshDiscovery()
    }

    func refreshInterfaces() {
        localInterfaces = LinkInspector.localInterfaces()
    }

    func updateSettings(_ mutate: (inout TransferSettings) -> Void) {
        engine.store.updateSettings(mutate)
        settings = engine.store.settings
    }

    func regeneratePin() {
        pairingPin = engine.store.regeneratePin()
    }

    func removePairedPeer(_ id: String) {
        engine.store.removePairedPeer(deviceId: id)
        pairedPeers = engine.store.pairedPeers()
    }

    func clearHistory() {
        engine.store.clearHistory()
        history = []
    }

    func chooseAndSendFiles() {
        guard selectedPeer != nil else {
            errorBanner = "Select a device first."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Review & Send"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            stageForConfirmation(urls: panel.urls)
        }
    }

    func chooseAndSendFolder() {
        guard selectedPeer != nil else {
            errorBanner = "Select a device first."
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Review Folder"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            stageForConfirmation(urls: panel.urls)
        }
    }

    func stageForConfirmation(urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingSend = PendingSendDraft(urls: urls, files: [], totalBytes: 0, isPreparing: true)
        Task.detached(priority: .userInitiated) { [weak self] in
            let info = TransferEngine.inspectURLs(urls)
            await MainActor.run {
                guard let self else { return }
                if info.files.isEmpty {
                    self.pendingSend = nil
                    self.errorBanner = "No readable files found in selection."
                } else {
                    self.pendingSend = PendingSendDraft(urls: urls, files: info.files, totalBytes: info.totalBytes, isPreparing: false)
                }
            }
        }
    }

    func cancelPendingSend() {
        pendingSend = nil
    }

    func confirmPendingSend() {
        guard let draft = pendingSend, let peer = selectedPeer else { return }
        pendingSend = nil
        send(urls: draft.urls, to: peer)
    }

    func chooseReceiveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save Here"
        if panel.runModal() == .OK, let url = panel.url {
            updateSettings { $0.receiveDirectory = url.path }
        }
    }

    func send(urls: [URL], to peer: PeerDevice? = nil) {
        guard let target = peer ?? selectedPeer else {
            errorBanner = "Select a device first."
            return
        }
        errorBanner = nil
        engine.sendFiles(to: target, mode: settings.connectionMode, urls: urls) { [weak self] result in
            if case let .failure(err) = result {
                Task { @MainActor in
                    if case BeamlineError.cancelled = err { return }
                    self?.errorBanner = err.localizedDescription
                }
            }
        }
    }

    func runBenchmark() {
        guard let peer = selectedPeer, !isBenchmarking else { return }
        isBenchmarking = true
        errorBanner = nil
        engine.runBenchmark(to: peer, mode: settings.connectionMode, durationSeconds: 3.5) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.isBenchmarking = false
                switch result {
                case .success(let report):
                    self.latestBenchmark = report
                case .failure(let err):
                    self.errorBanner = err.localizedDescription
                }
            }
        }
    }

    func connectManual(host: String, port: UInt16, pin: String?) async throws {
        let eng = engine
        let peer = try await Task.detached(priority: .userInitiated) {
            try eng.connectAndRegisterManualPeer(host: host, port: port, pin: pin)
        }.value
        selectedPeerId = peer.id
        pairedPeers = engine.store.pairedPeers()
    }

    func answerPrompt(accept: Bool) {
        guard let prompt = pendingPrompt else { return }
        pendingPrompt = nil
        prompt.decision(accept)
    }

    func cancelTransfer(_ id: String) {
        engine.cancelTransfer(sessionId: id)
    }

    func openFile(path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.open(url)
        } else {
            openReceiveFolder()
        }
    }

    func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            openReceiveFolder()
        }
    }

    func openReceiveFolder() {
        try? FileManager.default.createDirectory(atPath: settings.receiveDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: settings.receiveDirectory))
    }

    func reconnectADB() {
        engine.adbManager.reconnectTunnels()
    }

    func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard let peer = selectedPeer else {
            errorBanner = "Select a device first before dropping files."
            return false
        }
        let group = DispatchGroup()
        let box = URLBox()
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    box.append(url)
                } else if let url = item as? URL {
                    box.append(url)
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            let urls = box.all()
            if !urls.isEmpty {
                self?.stageForConfirmation(urls: urls)
            }
        }
        return true
    }
}

private final class URLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
    func all() -> [URL] { lock.lock(); defer { lock.unlock() }; return urls }
}
