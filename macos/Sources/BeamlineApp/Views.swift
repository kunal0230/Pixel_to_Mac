import SwiftUI
import BeamlineCore
import UniformTypeIdentifiers

private let beamBlue = Color(red: 0.04, green: 0.52, blue: 1.0)
private let beamIndigo = Color(red: 0.16, green: 0.32, blue: 0.96)

struct ContentView: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        NavigationSplitView {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(min: 210, ideal: 226, max: 260)
        } detail: {
            ZStack(alignment: .bottom) {
                Group {
                    switch store.selectedTab {
                    case .send:
                        TransferHomeView(store: store)
                    case .history:
                        HistoryView(store: store)
                    case .settings:
                        SettingsView(store: store)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))

                VStack(spacing: 8) {
                    if let err = store.errorBanner {
                        ErrorToast(message: err) { store.errorBanner = nil }
                    }
                    if let notice = store.completionNotice {
                        CompletionToast(
                            notice: notice,
                            onOpen: {
                                if let first = notice.localPaths.first {
                                    store.openFile(path: first)
                                } else {
                                    store.openReceiveFolder()
                                }
                            },
                            onReveal: {
                                if let first = notice.localPaths.first {
                                    store.revealInFinder(path: first)
                                } else {
                                    store.openReceiveFolder()
                                }
                            },
                            onDismiss: { store.completionNotice = nil }
                        )
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 18)
                .animation(.spring(response: 0.32, dampingFraction: 0.85), value: store.completionNotice?.id)
            }
            .toolbar {
                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        store.openReceiveFolder()
                    } label: {
                        Label("Downloads", systemImage: "folder")
                    }
                    .help("Open \(store.shortReceivePath) in Finder")

                    Button {
                        store.showConnectSheet = true
                    } label: {
                        Label("Connect", systemImage: "plus")
                    }
                    .help("Connect manually by IP or pair with PIN")

                    Button {
                        store.refreshAll()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .help("Rescan nearby devices")
                }
            }
        }
        .sheet(isPresented: $store.showConnectSheet) {
            ConnectByIPSheet(store: store)
        }
        .sheet(item: $store.pendingSend) { draft in
            ConfirmSendSheet(store: store, draft: draft)
        }
        .sheet(item: $store.pendingPrompt) { prompt in
            IncomingPromptSheet(prompt: prompt) { accept in
                store.answerPrompt(accept: accept)
            }
            .interactiveDismissDisabled(true)
        }
    }
}

// MARK: - Sidebar

private struct SidebarView: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(LinearGradient(colors: [beamBlue, beamIndigo], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 30, height: 30)
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                }
                Text("Beamline")
                    .font(.headline.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            List(BeamlineStore.SidebarTab.allCases, selection: $store.selectedTab) { tab in
                HStack {
                    Label(tab.rawValue, systemImage: tab.icon)
                    Spacer()
                    if tab == .history && store.activeTransferCount > 0 {
                        Text("\(store.activeTransferCount)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(beamBlue, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                .tag(tab)
            }
            .listStyle(.sidebar)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text(store.deviceName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                HStack(spacing: 10) {
                    MiniDot(active: store.thunderboltActive, text: "Thunderbolt")
                    MiniDot(active: store.adbDevices.contains(where: { $0.forwardActive }), text: "USB-C")
                    MiniDot(active: store.wifiInterface != nil, text: "Wi-Fi")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
        }
    }
}

private struct MiniDot: View {
    let active: Bool
    let text: String
    var body: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(active ? Color.green : Color.secondary.opacity(0.3))
                .frame(width: 6, height: 6)
            Text(text)
                .font(.caption2)
                .foregroundStyle(active ? .primary : .secondary)
        }
    }
}

// MARK: - Main Transfer Home (Clean, Calm, Unmistakable Destination)

private struct TransferHomeView: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Top Row: Title + Compact Mode Toggle
                HStack(alignment: .center) {
                    Text("Transfer")
                        .font(.system(size: 28, weight: .bold))
                    Spacer()
                    Picker("Mode", selection: Binding(
                        get: { store.settings.connectionMode },
                        set: { mode in store.updateSettings { $0.connectionMode = mode } }
                    )) {
                        ForEach(ConnectionMode.allCases) { mode in
                            Text(mode.shortLabel).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }

                // Step 1: Pick a Device
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Send to")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Add by IP…") {
                            store.showConnectSheet = true
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }

                    if store.peers.isEmpty {
                        SearchingDevicesRow()
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(store.peers) { peer in
                                    DeviceChipCard(
                                        peer: peer,
                                        isSelected: store.selectedPeer?.id == peer.id,
                                        mode: store.settings.connectionMode
                                    ) {
                                        store.selectedPeerId = peer.id
                                    }
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                // Step 2: Big Clean Drop Zone
                HeroDropZone(store: store)

                // Active transfer live bar (only shown while transferring!)
                if !store.activeTransfers.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(store.activeTransfers) { item in
                            ActiveTransferCard(item: item) {
                                store.cancelTransfer(item.id)
                            }
                        }
                    }
                }

                // Optional Speed Test result strip
                if let report = store.latestBenchmark {
                    BenchmarkStrip(report: report) {
                        store.latestBenchmark = nil
                    }
                }

                // ALWAYS VISIBLE: Where received files go!
                DestinationBar(
                    pathDisplay: store.shortReceivePath,
                    onOpen: { store.openReceiveFolder() },
                    onChange: { store.chooseReceiveDirectory() }
                )

                // Quick recent files preview (max 3 clean rows)
                if !store.history.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Recent")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("See all") { store.selectedTab = .history }
                                .buttonStyle(.link)
                                .font(.caption)
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(store.history.prefix(3).enumerated()), id: \.element.id) { idx, rec in
                                HistoryCompactRow(
                                    record: rec,
                                    receiveFolderDisplay: store.shortReceivePath,
                                    onOpen: {
                                        if let p = rec.savedPaths.first {
                                            store.openFile(path: p)
                                        } else {
                                            store.openReceiveFolder()
                                        }
                                    },
                                    onReveal: {
                                        if let p = rec.savedPaths.first {
                                            store.revealInFinder(path: p)
                                        } else {
                                            store.openReceiveFolder()
                                        }
                                    }
                                )
                                if idx < min(2, store.history.count - 1) {
                                    Divider().padding(.leading, 46)
                                }
                            }
                        }
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06), lineWidth: 1))
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct SearchingDevicesRow: View {
    var body: some View {
        HStack(spacing: 12) {
            ProgressView().controlSize(.small)
            Text("Looking for your MacBook Air & Pixel 11…")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06), lineWidth: 1))
    }
}

private struct DeviceChipCard: View {
    let peer: PeerDevice
    let isSelected: Bool
    let mode: ConnectionMode
    let onSelect: () -> Void

    var body: some View {
        let endpoint = peer.bestEndpoint(for: mode)
        Button(action: onSelect) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(isSelected ? beamBlue : Color.secondary.opacity(0.14))
                        .frame(width: 40, height: 40)
                    Image(systemName: peer.platform == "android" ? "smartphone" : "laptopcomputer")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(isSelected ? .white : .primary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(peer.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if let ep = endpoint {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(ep.linkType.isWired ? Color.green : Color.teal)
                                .frame(width: 6, height: 6)
                            Text(ep.linkType.shortName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let spd = peer.lastSpeedMBps {
                                Text("· \(BeamlineFormat.speed(mbps: spd))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Text("No \(mode.shortLabel.lowercased()) link")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isSelected ? beamBlue.opacity(0.11) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(isSelected ? beamBlue : Color.primary.opacity(0.08), lineWidth: isSelected ? 1.8 : 1)
            )
        }
        .buttonStyle(.plain)
    }
}

private struct HeroDropZone: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        let peer = store.selectedPeer
        let endpoint = peer?.bestEndpoint(for: store.settings.connectionMode)

        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(beamBlue.opacity(store.isDropTargeted ? 0.22 : 0.11))
                    .frame(width: 64, height: 64)
                Image(systemName: store.isDropTargeted ? "arrow.down.circle.fill" : "arrow.up.doc.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(beamBlue)
            }

            VStack(spacing: 5) {
                if let peer, let ep = endpoint {
                    Text("Drop files to send to \(peer.name)")
                        .font(.title3.weight(.semibold))
                    Text("Via \(ep.linkType.displayName) · Arrives in \(peer.platform == "android" ? "Downloads/Beamline" : "~/Downloads/Beamline")")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if let peer {
                    Text("No \(store.settings.connectionMode.label.lowercased()) connection to \(peer.name)")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text("Plug in a cable or switch mode to Auto.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Open Beamline on your other device")
                        .font(.title3.weight(.semibold))
                    Text("Drag files or folders here once it appears above.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                Button {
                    store.chooseAndSendFiles()
                } label: {
                    Label("Choose Files", systemImage: "doc.badge.plus")
                        .frame(minWidth: 124)
                }
                .buttonStyle(.borderedProminent)
                .tint(beamBlue)
                .controlSize(.large)
                .disabled(endpoint == nil)

                Button {
                    store.chooseAndSendFolder()
                } label: {
                    Label("Folder", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(endpoint == nil)

                Button {
                    store.runBenchmark()
                } label: {
                    if store.isBenchmarking {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Speed Test", systemImage: "speedometer")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(endpoint == nil || store.isBenchmarking)
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
        .padding(.horizontal, 24)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(store.isDropTargeted ? beamBlue.opacity(0.08) : Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(
                    store.isDropTargeted ? beamBlue : Color.primary.opacity(0.10),
                    style: StrokeStyle(lineWidth: store.isDropTargeted ? 2 : 1, dash: store.isDropTargeted ? [8, 6] : [])
                )
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $store.isDropTargeted) { providers in
            store.handleDrop(providers: providers)
        }
    }
}

private struct DestinationBar: View {
    let pathDisplay: String
    let onOpen: () -> Void
    let onChange: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "folder.fill")
                .font(.title3)
                .foregroundStyle(beamBlue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Received files are saved to")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(pathDisplay)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button("Change…", action: onChange)
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button("Open Folder", action: onOpen)
                .buttonStyle(.borderedProminent)
                .tint(beamBlue)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06), lineWidth: 1))
    }
}

private struct BenchmarkStrip: View {
    let report: BenchmarkReport
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speedometer")
                .font(.title3)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("Speed test to \(report.peerName)")
                    .font(.subheadline.weight(.semibold))
                Text(report.linkType.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(BeamlineFormat.speed(mbps: report.megabytesPerSec))
                .font(.headline.monospacedDigit())
                .foregroundStyle(.green)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.green.opacity(0.09), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Active & History Cards

private struct ActiveTransferCard: View {
    let item: TransferItem
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: item.direction == .sending ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .font(.title2)
                    .foregroundStyle(beamBlue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.batchName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(item.state == .verifying
                        ? "Verifying file integrity…"
                        : "\(item.direction == .sending ? "Sending to" : "Receiving from") \(item.peerName) · \(item.linkType.shortName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(item.state == .transferring ? BeamlineFormat.speed(mbps: item.currentMBps) : "\(Int((item.progress * 100).rounded()))%")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                    if let eta = item.etaSeconds {
                        Text("\(BeamlineFormat.duration(seconds: eta)) left")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if item.samples.count >= 2 {
                SpeedSparkline(samples: item.samples, tint: beamBlue)
                    .frame(height: 30)
            }

            ProgressView(value: item.progress)
                .tint(beamBlue)

            HStack {
                Text("\(BeamlineFormat.bytes(item.bytesTransferred)) of \(BeamlineFormat.bytes(item.totalBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(beamBlue.opacity(0.28), lineWidth: 1))
    }
}

private struct HistoryView: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center) {
                    Text("History")
                        .font(.system(size: 28, weight: .bold))
                    Spacer()
                    Picker("Filter", selection: $store.historyFilter) {
                        ForEach(BeamlineStore.HistoryFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 210)

                    if !store.history.isEmpty {
                        Button("Clear") { store.clearHistory() }
                            .buttonStyle(.bordered)
                    }
                }

                DestinationBar(
                    pathDisplay: store.shortReceivePath,
                    onOpen: { store.openReceiveFolder() },
                    onChange: { store.chooseReceiveDirectory() }
                )

                if !store.activeTransfers.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("In Progress")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(store.activeTransfers) { item in
                            ActiveTransferCard(item: item) { store.cancelTransfer(item.id) }
                        }
                    }
                }

                if store.filteredHistory.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "tray")
                            .font(.system(size: 36))
                            .foregroundStyle(.secondary.opacity(0.6))
                        Text("No transfers yet")
                            .font(.headline)
                        Text("Every file you send or receive is listed here with its exact saved location.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 60)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(store.filteredHistory.enumerated()), id: \.element.id) { idx, rec in
                            HistoryCompactRow(
                                record: rec,
                                receiveFolderDisplay: store.shortReceivePath,
                                onOpen: {
                                    if let p = rec.savedPaths.first {
                                        store.openFile(path: p)
                                    } else {
                                        store.openReceiveFolder()
                                    }
                                },
                                onReveal: {
                                    if let p = rec.savedPaths.first {
                                        store.revealInFinder(path: p)
                                    } else {
                                        store.openReceiveFolder()
                                    }
                                }
                            )
                            if idx < store.filteredHistory.count - 1 {
                                Divider().padding(.leading, 46)
                            }
                        }
                    }
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.06), lineWidth: 1))
                }
            }
            .padding(28)
            .frame(maxWidth: 880)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct HistoryCompactRow: View {
    let record: TransferHistoryRecord
    let receiveFolderDisplay: String
    let onOpen: () -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 34, height: 34)
                Image(systemName: record.state != .completed
                    ? "exclamationmark.triangle.fill"
                    : (record.direction == .sending ? "arrow.up" : "arrow.down"))
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(iconColor)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(record.batchName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if record.state == .completed {
                    let took = record.elapsedMs.map { " · Took \(BeamlineFormat.elapsed(Double($0) / 1000.0))" } ?? ""
                    Text(record.direction == .receiving
                        ? "Saved to \(receiveFolderDisplay) · \(BeamlineFormat.bytes(record.totalBytes))\(took) · \(BeamlineFormat.speed(mbps: record.averageMBps))"
                        : "Sent to \(record.peerName) (Downloads/Beamline) · \(BeamlineFormat.bytes(record.totalBytes))\(took) · \(BeamlineFormat.speed(mbps: record.averageMBps))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(record.errorMessage ?? record.state.rawValue.capitalized)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                }
            }
            Spacer()
            if record.state == .completed && record.direction == .receiving {
                Button("Open", action: onOpen)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Show", action: onReveal)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Show in Finder")
            } else {
                Text(record.finishedAt.formatted(date: .omitted, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private var iconColor: Color {
        if record.state != .completed { return .red }
        return record.direction == .receiving ? .green : beamBlue
    }
}

private struct SpeedSparkline: View {
    let samples: [SpeedSample]
    let tint: Color

    var body: some View {
        Canvas { ctx, size in
            let maxVal = max(1.0, samples.map(\.megabytesPerSec).max() ?? 1.0)
            let stepX = samples.count > 1 ? size.width / CGFloat(samples.count - 1) : size.width
            var linePath = Path()
            var fillPath = Path()
            for (i, s) in samples.enumerated() {
                let x = CGFloat(i) * stepX
                let y = size.height - CGFloat(s.megabytesPerSec / maxVal) * (size.height - 4) - 2
                if i == 0 {
                    linePath.move(to: CGPoint(x: x, y: y))
                    fillPath.move(to: CGPoint(x: x, y: size.height))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                } else {
                    linePath.addLine(to: CGPoint(x: x, y: y))
                    fillPath.addLine(to: CGPoint(x: x, y: y))
                }
            }
            fillPath.addLine(to: CGPoint(x: CGFloat(samples.count - 1) * stepX, y: size.height))
            fillPath.closeSubpath()
            ctx.fill(fillPath, with: .linearGradient(
                Gradient(colors: [tint.opacity(0.24), tint.opacity(0.02)]),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: 0, y: size.height)
            ))
            ctx.stroke(linePath, with: .color(tint), lineWidth: 2)
        }
    }
}

// MARK: - Settings (Cleanly Combines Destination + Connections + Speed/Security)

private struct SettingsView: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        Form {
            Section("Where Received Files Go") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(store.shortReceivePath)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("Files keep their folder structure and never overwrite existing files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Change…") { store.chooseReceiveDirectory() }
                    Button("Open Finder") { store.openReceiveFolder() }
                }
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Incomplete transfer cache")
                            .font(.subheadline)
                        Text("Partial files kept so cancelled transfers can resume.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(BeamlineFormat.bytes(store.stagingCacheBytes))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button("Clear") { store.clearStagingCache() }
                        .disabled(store.stagingCacheBytes == 0)
                }
            }

            Section("Connections") {
                LabeledContent("Mac ↔ Mac (Thunderbolt)") {
                    Text(store.thunderboltActive ? "Cable connected" : "Not plugged in")
                        .foregroundStyle(store.thunderboltActive ? .green : .secondary)
                }
                LabeledContent("Pixel 11 (USB-C Cable)") {
                    HStack(spacing: 8) {
                        if let dev = store.adbDevices.first {
                            Text(dev.forwardActive ? "\(dev.model) linked" : "\(dev.model) (\(dev.state))")
                                .foregroundStyle(dev.forwardActive ? .green : .orange)
                        } else {
                            Text("Not plugged in")
                                .foregroundStyle(.secondary)
                        }
                        Button("Retry") { store.reconnectADB() }
                            .controlSize(.small)
                    }
                }
                if let wifi = store.wifiInterface {
                    LabeledContent("Wi-Fi IP") {
                        Text("\(wifi.address):\(store.serverPort)")
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                DisclosureGroup("Pair with QR Code or PIN") {
                    HStack(spacing: 18) {
                        if let qr = store.qrImage {
                            Image(nsImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 132, height: 132)
                                .padding(6)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Pairing PIN: \(store.pairingPin)")
                                .font(.headline.monospacedDigit())
                                .textSelection(.enabled)
                            Text("Use Connect by IP on your Pixel or other Mac if Wi-Fi blocks automatic discovery.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button("Regenerate PIN") { store.regeneratePin() }
                                .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 6)
                }
            }

            Section("Speed & Security") {
                Toggle("Verify file integrity (SHA-256)", isOn: Binding(
                    get: { store.settings.verifySha256 },
                    set: { v in store.updateSettings { $0.verifySha256 = v } }
                ))
                Toggle("Encrypt wireless transfers", isOn: Binding(
                    get: { store.settings.encryptWireless },
                    set: { v in store.updateSettings { $0.encryptWireless = v } }
                ))
                Toggle("Encrypt wired transfers (off = max speed)", isOn: Binding(
                    get: { store.settings.encryptWired },
                    set: { v in store.updateSettings { $0.encryptWired = v } }
                ))
                Toggle("Auto-accept incoming files", isOn: Binding(
                    get: { store.settings.autoAcceptTrusted },
                    set: { v in store.updateSettings { $0.autoAcceptTrusted = v } }
                ))
                Toggle("Require 6-digit PIN for new devices", isOn: Binding(
                    get: { store.settings.requirePairingPin },
                    set: { v in store.updateSettings { $0.requirePairingPin = v } }
                ))
                DisclosureGroup("Advanced tuning") {
                    Toggle("Inline Merkle verification (no extra disk read)", isOn: Binding(
                        get: { store.settings.useMerkleVerify },
                        set: { v in store.updateSettings { $0.useMerkleVerify = v } }
                    ))
                    Toggle("Bundle small-file folders (BLB1 stream)", isOn: Binding(
                        get: { store.settings.enableFolderBundling },
                        set: { v in store.updateSettings { $0.enableFolderBundling = v } }
                    ))
                    Toggle("Zero-copy sendfile() on raw transfers", isOn: Binding(
                        get: { store.settings.useSendfileZeroCopy },
                        set: { v in store.updateSettings { $0.useSendfileZeroCopy = v } }
                    ))
                    Toggle("Dual-link striping (combine 2 links in Auto)", isOn: Binding(
                        get: { store.settings.enableDualLinkStriping },
                        set: { v in store.updateSettings { $0.enableDualLinkStriping = v } }
                    ))
                    Picker("Parallel streams", selection: Binding(
                        get: { store.settings.parallelLanes },
                        set: { v in store.updateSettings { $0.parallelLanes = v } }
                    )) {
                        Text("Auto (Recommended)").tag(0)
                        Text("1 stream").tag(1)
                        Text("2 streams").tag(2)
                        Text("4 streams").tag(4)
                        Text("8 streams").tag(8)
                    }
                    Picker("Chunk size", selection: Binding(
                        get: { store.settings.chunkSizeMB },
                        set: { v in store.updateSettings { $0.chunkSizeMB = v } }
                    )) {
                        Text("Auto").tag(0)
                        Text("1 MB").tag(1)
                        Text("2 MB").tag(2)
                        Text("4 MB").tag(4)
                        Text("8 MB").tag(8)
                    }
                    Toggle("Bypass disk cache for huge files (F_NOCACHE)", isOn: Binding(
                        get: { store.settings.useNoCacheDiskIO },
                        set: { v in store.updateSettings { $0.useNoCacheDiskIO = v } }
                    ))
                    Toggle("Monitor USB-C Android devices (ADB)", isOn: Binding(
                        get: { store.settings.enableADBMonitor },
                        set: { v in store.updateSettings { $0.enableADBMonitor = v } }
                    ))
                }
            }

            if !store.pairedPeers.isEmpty {
                Section("Trusted Devices") {
                    ForEach(store.pairedPeers) { rec in
                        HStack {
                            Text(rec.name)
                            Spacer()
                            Button("Remove", role: .destructive) {
                                store.removePairedPeer(rec.id)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 760)
        .frame(maxWidth: .infinity)
        .onAppear { store.refreshCacheSize() }
    }
}

// MARK: - Toasts, Sheets, & Menu Bar

private struct CompletionToast: View {
    let notice: CompletionNotice
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "checkmark.circle.fill")
                .font(.title2)
                .foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(notice.elapsedText.map { "\(notice.locationText) · Took \($0) · \(notice.speedText)" } ?? "\(notice.locationText) · \(notice.speedText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if notice.direction == .receiving {
                Button("Open", action: onOpen)
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)
                Button("Show in Finder", action: onReveal)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.green.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }
}

private struct ErrorToast: View {
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.subheadline)
                .lineLimit(2)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Color.orange.opacity(0.4), lineWidth: 1))
        .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
    }
}

private struct ConnectByIPSheet: View {
    @Bindable var store: BeamlineStore
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var port = "47470"
    @State private var pin = ""
    @State private var connecting = false
    @State private var errorText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect by IP")
                .font(.title3.weight(.semibold))
            Text("Enter the IP shown in Beamline Settings on your other device.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("IP address (e.g. 192.168.0.104)", text: $host)
                .textFieldStyle(.roundedBorder)
            HStack {
                TextField("Port", text: $port)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 100)
                TextField("6-digit PIN (if required)", text: $pin)
                    .textFieldStyle(.roundedBorder)
            }
            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                Button(connecting ? "Connecting…" : "Connect") {
                    connecting = true
                    errorText = nil
                    let p = UInt16(port) ?? BeamlineConstants.defaultPort
                    let h = host
                    let pn = pin.isEmpty ? nil : pin
                    Task {
                        do {
                            try await store.connectManual(host: h, port: p, pin: pn)
                            dismiss()
                        } catch {
                            errorText = error.localizedDescription
                            connecting = false
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(beamBlue)
                .disabled(host.trimmingCharacters(in: .whitespaces).isEmpty || connecting)
            }
        }
        .padding(22)
        .frame(width: 400)
    }
}

private struct ConfirmSendSheet: View {
    @Bindable var store: BeamlineStore
    let draft: PendingSendDraft

    var body: some View {
        let peer = store.selectedPeer
        let ep = peer?.bestEndpoint(for: store.settings.connectionMode)
        let eta = ep.map {
            BeamlineFormat.estimateTransfer(bytes: draft.totalBytes, linkType: $0.linkType, measuredMBps: peer?.lastSpeedMBps)
        }

        VStack(alignment: .leading, spacing: 16) {
            Text(draft.isPreparing
                ? "Preparing files…"
                : (draft.files.count == 1 ? "Send \(draft.files[0].relativePath)?" : "Send \(draft.files.count) files?"))
                .font(.title3.weight(.semibold))
                .lineLimit(2)

            if draft.isPreparing {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Scanning files and calculating total size…")
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else {
                // Preview list
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(draft.files.prefix(5)) { f in
                        HStack {
                            Text(f.relativePath)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(BeamlineFormat.bytes(f.size))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    if draft.files.count > 5 {
                        Text("+\(draft.files.count - 5) more file(s)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                // Recipient & Mode
                if !store.peers.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Send to")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Picker("Device", selection: Binding(
                            get: { store.selectedPeer?.id ?? "" },
                            set: { store.selectedPeerId = $0 }
                        )) {
                            ForEach(store.peers) { p in
                                Text(p.name).tag(p.id)
                            }
                        }
                        .labelsHidden()
                    }
                }

                Picker("Connection Mode", selection: Binding(
                    get: { store.settings.connectionMode },
                    set: { m in store.updateSettings { $0.connectionMode = m } }
                )) {
                    ForEach(ConnectionMode.allCases) { mode in
                        Text(mode.shortLabel).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                // Summary + ETA
                VStack(spacing: 8) {
                    ConfirmDetailRow(label: "Total size", value: BeamlineFormat.bytes(draft.totalBytes))
                    ConfirmDetailRow(label: "Connection", value: ep?.linkType.displayName ?? "No \(store.settings.connectionMode.shortLabel) link")
                    ConfirmDetailRow(label: "Saves to", value: peer?.platform == "android" ? "Downloads / Beamline" : "~/Downloads/Beamline")
                    Divider()
                    HStack {
                        Text("Estimated time")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text(eta?.eta ?? "—")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(beamBlue)
                            if let basis = eta?.basis {
                                Text(basis)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { store.cancelPendingSend() }
                Button("Send Now") { store.confirmPendingSend() }
                    .buttonStyle(.borderedProminent)
                    .tint(beamBlue)
                    .disabled(draft.isPreparing || ep == nil)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

private struct ConfirmDetailRow: View {
    let label: String
    let value: String
    var body: some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
    }
}

private struct IncomingPromptSheet: View {
    let prompt: IncomingTransferPrompt
    let onDecision: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Incoming Transfer", systemImage: "arrow.down.circle.fill")
                .font(.title3.weight(.semibold))
            Text("\(prompt.senderName) wants to send **\(prompt.batchName)** (\(BeamlineFormat.bytes(prompt.totalBytes))) via \(prompt.linkType.displayName).")
            Text("It will be saved to your Beamline downloads folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Decline", role: .cancel) { onDecision(false) }
                Button("Accept") { onDecision(true) }
                    .buttonStyle(.borderedProminent)
                    .tint(beamBlue)
            }
        }
        .padding(22)
        .frame(width: 390)
    }
}

struct MenuBarView: View {
    @Bindable var store: BeamlineStore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Beamline", systemImage: "bolt.horizontal.fill")
                    .font(.headline)
                Spacer()
                Button("Downloads") { store.openReceiveFolder() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
            Divider()
            if store.peers.isEmpty {
                Text("No nearby devices")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(store.peers.prefix(4)) { peer in
                    HStack {
                        Image(systemName: peer.platform == "android" ? "smartphone" : "laptopcomputer")
                        Text(peer.name).lineLimit(1)
                        Spacer()
                        if let ep = peer.bestEndpoint(for: store.settings.connectionMode) {
                            Text(ep.linkType.shortName)
                                .font(.caption2)
                                .foregroundStyle(ep.linkType.isWired ? .green : .teal)
                        }
                    }
                    .font(.subheadline)
                }
            }
            if store.activeTransferCount > 0 {
                Divider()
                Text("\(store.activeTransferCount) active · \(BeamlineFormat.speed(mbps: store.totalLiveMBps))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(beamBlue)
            }
            Divider()
            HStack {
                Button("Open Beamline") {
                    NSApp.activate(ignoringOtherApps: true)
                    for w in NSApp.windows where w.title == "Beamline" || w.canBecomeMain {
                        w.makeKeyAndOrderFront(nil)
                    }
                }
                Spacer()
                Button("Quit") {
                    store.engine.stop()
                    NSApp.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 260)
    }
}
