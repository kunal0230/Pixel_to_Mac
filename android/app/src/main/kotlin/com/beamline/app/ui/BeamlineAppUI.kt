package com.beamline.app.ui

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.ArrowDownward
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.Bolt
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Folder
import androidx.compose.material.icons.rounded.FolderOpen
import androidx.compose.material.icons.rounded.History
import androidx.compose.material.icons.rounded.LaptopMac
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Send
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Smartphone
import androidx.compose.material.icons.rounded.Speed
import androidx.compose.material.icons.rounded.UploadFile
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.beamline.app.core.BeamlineFormat
import com.beamline.app.core.BeamlineSettings
import com.beamline.app.core.BenchmarkReport
import com.beamline.app.core.ConnectionMode
import com.beamline.app.core.LocalInterfaceSummary
import com.beamline.app.core.PeerDevice
import com.beamline.app.core.TransferDirection
import com.beamline.app.core.TransferHistoryRecord
import com.beamline.app.core.TransferItem
import com.beamline.app.core.TransferState

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BeamlineAppUI(
    vm: BeamlineViewModel,
    onPickFiles: () -> Unit,
    onPickFolder: () -> Unit
) {
    var tab by remember { mutableIntStateOf(0) }
    var showConnectDialog by remember { mutableStateOf(false) }

    val peers by vm.peers.collectAsState()
    val selectedPeerId by vm.selectedPeerId.collectAsState()
    val transfers by vm.transfers.collectAsState()
    val history by vm.history.collectAsState()
    val settings by vm.settings.collectAsState()
    val interfaces by vm.interfaces.collectAsState()
    val deviceName by vm.deviceName.collectAsState()
    val pairingPin by vm.pairingPin.collectAsState()
    val listenPort by vm.listenPort.collectAsState()
    val pendingPrompt by vm.pendingPrompt.collectAsState()
    val benchmark by vm.benchmarkReport.collectAsState()
    val isBenchmarking by vm.isBenchmarking.collectAsState()
    val pendingSend by vm.pendingSendDraft.collectAsState()
    val switchToHomeToken by vm.switchToHomeToken.collectAsState()
    val banner by vm.statusBanner.collectAsState()
    val completion by vm.completionNotice.collectAsState()
    val cacheBytes by vm.stagingCacheBytes.collectAsState()

    androidx.compose.runtime.LaunchedEffect(tab) {
        if (tab == 2) vm.refreshCacheSize()
    }

    androidx.compose.runtime.LaunchedEffect(switchToHomeToken) {
        if (switchToHomeToken > 0) tab = 0
    }

    val selectedPeer = peers.firstOrNull { it.id == selectedPeerId } ?: peers.firstOrNull()
    val activeTransfers = transfers.filter {
        it.state == TransferState.connecting || it.state == TransferState.waitingApproval ||
            it.state == TransferState.transferring || it.state == TransferState.verifying
    }

    Scaffold(
        containerColor = MaterialTheme.colorScheme.background,
        topBar = {
            TopAppBar(
                colors = TopAppBarDefaults.topAppBarColors(containerColor = MaterialTheme.colorScheme.background),
                title = {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Box(
                            modifier = Modifier
                                .size(28.dp)
                                .clip(RoundedCornerShape(8.dp))
                                .background(Brush.linearGradient(listOf(Color(0xFF0A84FF), Color(0xFF2952F5)))),
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(Icons.Rounded.Bolt, null, tint = Color.White, modifier = Modifier.size(18.dp))
                        }
                        Spacer(Modifier.width(10.dp))
                        Text("Beamline", fontWeight = FontWeight.Bold)
                    }
                },
                actions = {
                    IconButton(onClick = { vm.openDownloadsFolder() }) {
                        Icon(Icons.Rounded.FolderOpen, contentDescription = "Open Downloads")
                    }
                    IconButton(onClick = { showConnectDialog = true }) {
                        Icon(Icons.Rounded.Add, contentDescription = "Connect by IP")
                    }
                    IconButton(onClick = { vm.refreshAll() }) {
                        Icon(Icons.Rounded.Refresh, contentDescription = "Refresh")
                    }
                }
            )
        },
        bottomBar = {
            NavigationBar(containerColor = MaterialTheme.colorScheme.surfaceContainerLow) {
                NavigationBarItem(
                    selected = tab == 0,
                    onClick = { tab = 0 },
                    icon = { Icon(Icons.Rounded.Send, null) },
                    label = { Text("Transfer") }
                )
                NavigationBarItem(
                    selected = tab == 1,
                    onClick = { tab = 1 },
                    icon = { Icon(Icons.Rounded.History, null) },
                    label = { Text(if (activeTransfers.isNotEmpty()) "Files (${activeTransfers.size})" else "Files") }
                )
                NavigationBarItem(
                    selected = tab == 2,
                    onClick = { tab = 2 },
                    icon = { Icon(Icons.Rounded.Settings, null) },
                    label = { Text("Settings") }
                )
            }
        }
    ) { padding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            when (tab) {
                0 -> TransferHomeTab(
                    peers = peers,
                    selectedPeer = selectedPeer,
                    mode = settings.modeEnum,
                    activeTransfers = activeTransfers,
                    recentHistory = history.take(3),
                    benchmark = benchmark,
                    isBenchmarking = isBenchmarking,
                    onSelectPeer = { vm.selectPeer(it) },
                    onModeChange = { vm.setConnectionMode(it) },
                    onPickFiles = onPickFiles,
                    onPickFolder = onPickFolder,
                    onBenchmark = { vm.runBenchmark() },
                    onDismissBenchmark = { vm.dismissBenchmark() },
                    onCancelTransfer = { vm.cancelTransfer(it) },
                    onOpenDownloads = { vm.openDownloadsFolder() },
                    onOpenFile = { vm.openReceivedFile(it) },
                    onSeeAllFiles = { tab = 1 },
                    onConnectManual = { showConnectDialog = true }
                )
                1 -> FilesHistoryTab(
                    activeTransfers = activeTransfers,
                    history = history,
                    onCancel = { vm.cancelTransfer(it) },
                    onOpenDownloads = { vm.openDownloadsFolder() },
                    onOpenFile = { vm.openReceivedFile(it) },
                    onClearHistory = { vm.clearHistory() }
                )
                2 -> SettingsTab(
                    deviceName = deviceName,
                    interfaces = interfaces,
                    pairingPin = pairingPin,
                    listenPort = listenPort,
                    cacheBytes = cacheBytes,
                    settings = settings,
                    onRegeneratePin = { vm.regeneratePin() },
                    onOpenDownloads = { vm.openDownloadsFolder() },
                    onClearCache = { vm.clearStagingCache() },
                    onUpdateSettings = { vm.updateSettings(it) }
                )
            }

            // Floating bottom confirmation / error toasts
            Column(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp, vertical = 12.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                AnimatedVisibility(visible = banner != null) {
                    banner?.let { msg ->
                        Surface(
                            color = MaterialTheme.colorScheme.errorContainer,
                            shape = RoundedCornerShape(14.dp),
                            tonalElevation = 4.dp,
                            modifier = Modifier.fillMaxWidth()
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    msg,
                                    color = MaterialTheme.colorScheme.onErrorContainer,
                                    style = MaterialTheme.typography.bodySmall,
                                    modifier = Modifier.weight(1f)
                                )
                                IconButton(onClick = { vm.dismissBanner() }, modifier = Modifier.size(28.dp)) {
                                    Icon(Icons.Rounded.Close, null, tint = MaterialTheme.colorScheme.onErrorContainer, modifier = Modifier.size(16.dp))
                                }
                            }
                        }
                    }
                }

                AnimatedVisibility(visible = completion != null) {
                    completion?.let { notice ->
                        Surface(
                            color = MaterialTheme.colorScheme.surfaceContainerHigh,
                            shape = RoundedCornerShape(16.dp),
                            tonalElevation = 6.dp,
                            shadowElevation = 6.dp,
                            modifier = Modifier
                                .fillMaxWidth()
                                .border(1.dp, MaterialTheme.colorScheme.tertiary.copy(alpha = 0.45f), RoundedCornerShape(16.dp))
                        ) {
                            Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
                                Row(verticalAlignment = Alignment.CenterVertically) {
                                    Icon(Icons.Rounded.CheckCircle, null, tint = MaterialTheme.colorScheme.tertiary, modifier = Modifier.size(22.dp))
                                    Spacer(Modifier.width(10.dp))
                                    Column(Modifier.weight(1f)) {
                                        Text(notice.title, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        Text(
                                            "${notice.locationText} · Took ${notice.elapsedText} · ${notice.speedText}",
                                            style = MaterialTheme.typography.bodySmall,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis
                                        )
                                    }
                                    IconButton(onClick = { vm.dismissCompletion() }, modifier = Modifier.size(28.dp)) {
                                        Icon(Icons.Rounded.Close, null, modifier = Modifier.size(16.dp))
                                    }
                                }
                                if (notice.direction == TransferDirection.receiving) {
                                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                        Button(
                                            onClick = { vm.openReceivedFile(notice.fileUri) },
                                            modifier = Modifier.weight(1f),
                                            contentPadding = PaddingValues(vertical = 8.dp)
                                        ) { Text("Open File") }
                                        OutlinedButton(
                                            onClick = { vm.openDownloadsFolder() },
                                            modifier = Modifier.weight(1f),
                                            contentPadding = PaddingValues(vertical = 8.dp)
                                        ) { Text("Open Folder") }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (showConnectDialog) {
        ConnectDialog(
            onDismiss = { showConnectDialog = false },
            onConnect = { host, port, pin ->
                vm.connectManual(host, port, pin)
                showConnectDialog = false
            }
        )
    }

    pendingSend?.let { draft ->
        ConfirmSendDialog(
            draft = draft,
            peers = peers,
            selectedPeer = selectedPeer,
            mode = settings.modeEnum,
            onSelectPeer = { vm.selectPeer(it) },
            onModeChange = { vm.setConnectionMode(it) },
            onAddByIP = { showConnectDialog = true },
            onCancel = { vm.cancelPendingSend() },
            onConfirm = { vm.confirmPendingSend() }
        )
    }

    pendingPrompt?.let { prompt ->
        AlertDialog(
            onDismissRequest = { vm.respondPrompt(false) },
            title = { Text("Incoming Transfer") },
            text = {
                Text("${prompt.senderName} wants to send ${prompt.batchName} (${BeamlineFormat.bytes(prompt.totalBytes)}).\n\nIt will be saved to Downloads / Beamline.")
            },
            confirmButton = { Button(onClick = { vm.respondPrompt(true) }) { Text("Accept") } },
            dismissButton = { TextButton(onClick = { vm.respondPrompt(false) }) { Text("Decline") } }
        )
    }
}

// MARK: - Home Tab

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun TransferHomeTab(
    peers: List<PeerDevice>,
    selectedPeer: PeerDevice?,
    mode: ConnectionMode,
    activeTransfers: List<TransferItem>,
    recentHistory: List<TransferHistoryRecord>,
    benchmark: BenchmarkReport?,
    isBenchmarking: Boolean,
    onSelectPeer: (String) -> Unit,
    onModeChange: (ConnectionMode) -> Unit,
    onPickFiles: () -> Unit,
    onPickFolder: () -> Unit,
    onBenchmark: () -> Unit,
    onDismissBenchmark: () -> Unit,
    onCancelTransfer: (String) -> Unit,
    onOpenDownloads: () -> Unit,
    onOpenFile: (String?) -> Unit,
    onSeeAllFiles: () -> Unit,
    onConnectManual: () -> Unit
) {
    val activeEndpoint = selectedPeer?.bestEndpoint(mode)

    LazyColumn(
        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 4.dp, bottom = 92.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        // Mode segmented selector (Auto / Wired / Wireless)
        item {
            SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                val modes = ConnectionMode.entries
                modes.forEachIndexed { idx, m ->
                    SegmentedButton(
                        selected = mode == m,
                        onClick = { onModeChange(m) },
                        shape = SegmentedButtonDefaults.itemShape(index = idx, count = modes.size)
                    ) {
                        Text(m.shortLabel)
                    }
                }
            }
        }

        // Step 1: Send To device strip
        item {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Text("Send to", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                    TextButton(onClick = onConnectManual, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)) {
                        Text("Add by IP", style = MaterialTheme.typography.labelMedium)
                    }
                }
                if (peers.isEmpty()) {
                    Surface(
                        color = MaterialTheme.colorScheme.surfaceContainerLow,
                        shape = RoundedCornerShape(16.dp),
                        modifier = Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(16.dp))
                    ) {
                        Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                            CircularProgressIndicator(Modifier.size(18.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(12.dp))
                            Text(
                                "Looking for your MacBook Air…",
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                } else {
                    LazyRow(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                        items(peers, key = { it.id }) { peer ->
                            CompactDeviceChip(
                                peer = peer,
                                isSelected = peer.id == selectedPeer?.id,
                                mode = mode,
                                onClick = { onSelectPeer(peer.id) }
                            )
                        }
                    }
                }
            }
        }

        // Step 2: Big clean Send Action Card
        item {
            Surface(
                color = MaterialTheme.colorScheme.surfaceContainerLow,
                shape = RoundedCornerShape(22.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(22.dp))
            ) {
                Column(
                    modifier = Modifier.padding(20.dp),
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .size(54.dp)
                            .clip(CircleShape)
                            .background(MaterialTheme.colorScheme.primary.copy(alpha = 0.12f)),
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(Icons.Rounded.UploadFile, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(28.dp))
                    }
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        Text(
                            if (selectedPeer != null && activeEndpoint != null) "Send to ${selectedPeer.name}"
                            else if (selectedPeer != null) "No ${mode.shortLabel.lowercase()} link"
                            else "Open Beamline on your Mac",
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.SemiBold
                        )
                        Spacer(Modifier.height(2.dp))
                        Text(
                            if (selectedPeer != null && activeEndpoint != null)
                                "Via ${activeEndpoint.linkType.shortName} · Arrives in ~/Downloads/Beamline"
                            else if (selectedPeer != null)
                                "Plug in a USB-C cable or switch mode to Auto"
                            else "Connect via USB-C cable, Hotspot, or Wi-Fi",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }

                    Row(horizontalArrangement = Arrangement.spacedBy(10.dp), modifier = Modifier.fillMaxWidth()) {
                        Button(
                            onClick = onPickFiles,
                            enabled = activeEndpoint != null,
                            modifier = Modifier.weight(1f),
                            shape = RoundedCornerShape(12.dp)
                        ) {
                            Text("Choose Files")
                        }
                        FilledTonalButton(
                            onClick = onPickFolder,
                            enabled = activeEndpoint != null,
                            modifier = Modifier.weight(1f),
                            shape = RoundedCornerShape(12.dp)
                        ) {
                            Text("Folder")
                        }
                    }

                    TextButton(
                        onClick = onBenchmark,
                        enabled = activeEndpoint != null && !isBenchmarking
                    ) {
                        if (isBenchmarking) {
                            CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                            Spacer(Modifier.width(8.dp))
                            Text("Testing speed…")
                        } else {
                            Icon(Icons.Rounded.Speed, null, Modifier.size(16.dp))
                            Spacer(Modifier.width(6.dp))
                            Text("Test Link Speed")
                        }
                    }
                }
            }
        }

        // Active transfer cards (only when transferring)
        items(activeTransfers, key = { it.id }) { item ->
            ActiveTransferCard(item = item, onCancel = { onCancelTransfer(item.id) })
        }

        // Benchmark strip
        if (benchmark != null) {
            item {
                Surface(
                    color = MaterialTheme.colorScheme.surfaceContainer,
                    shape = RoundedCornerShape(14.dp),
                    modifier = Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.tertiary.copy(alpha = 0.35f), RoundedCornerShape(14.dp))
                ) {
                    Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("Speed Test · ${benchmark.peerName}", style = MaterialTheme.typography.labelLarge, fontWeight = FontWeight.SemiBold)
                            Text(benchmark.linkType.displayName, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        Text(
                            BeamlineFormat.speed(benchmark.megabytesPerSec),
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.Bold,
                            color = MaterialTheme.colorScheme.tertiary
                        )
                        IconButton(onClick = onDismissBenchmark, modifier = Modifier.size(28.dp)) {
                            Icon(Icons.Rounded.Close, null, Modifier.size(16.dp))
                        }
                    }
                }
            }
        }

        // ALWAYS VISIBLE: Where received files are saved!
        item {
            DestinationCard(onOpenDownloads = onOpenDownloads)
        }

        // Compact recent list (max 3 items)
        if (recentHistory.isNotEmpty()) {
            item {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                        Text("Recent", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                        TextButton(onClick = onSeeAllFiles, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)) {
                            Text("See all", style = MaterialTheme.typography.labelMedium)
                        }
                    }
                    Surface(
                        color = MaterialTheme.colorScheme.surfaceContainerLow,
                        shape = RoundedCornerShape(16.dp),
                        modifier = Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(16.dp))
                    ) {
                        Column {
                            recentHistory.forEachIndexed { idx, rec ->
                                HistoryRow(
                                    record = rec,
                                    onOpen = { onOpenFile(rec.savedUris.firstOrNull()) },
                                    onFolder = onOpenDownloads
                                )
                                if (idx < recentHistory.lastIndex) {
                                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.padding(start = 58.dp))
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun CompactDeviceChip(peer: PeerDevice, isSelected: Boolean, mode: ConnectionMode, onClick: () -> Unit) {
    val ep = peer.bestEndpoint(mode)
    val border = if (isSelected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outlineVariant
    val bg = if (isSelected) MaterialTheme.colorScheme.primary.copy(alpha = 0.12f) else MaterialTheme.colorScheme.surfaceContainerLow

    Surface(
        color = bg,
        shape = RoundedCornerShape(14.dp),
        modifier = Modifier
            .border(if (isSelected) 1.5.dp else 1.dp, border, RoundedCornerShape(14.dp))
            .clickable(onClick = onClick)
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Box(
                modifier = Modifier
                    .size(34.dp)
                    .clip(CircleShape)
                    .background(if (isSelected) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.surfaceVariant),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    if (peer.platform == "android") Icons.Rounded.Smartphone else Icons.Rounded.LaptopMac,
                    null,
                    tint = if (isSelected) Color.White else MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.size(18.dp)
                )
            }
            Spacer(Modifier.width(10.dp))
            Column {
                Text(peer.name, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold, maxLines = 1)
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(5.dp)) {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(
                                when {
                                    ep == null -> Color(0xFFFF9800)
                                    ep.linkType.isWired -> Color(0xFF34C759)
                                    else -> Color(0xFF26A69A)
                                }
                            )
                    )
                    Text(
                        ep?.linkType?.shortName ?: "No ${mode.shortLabel.lowercase()}",
                        style = MaterialTheme.typography.labelSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
        }
    }
}

@Composable
private fun DestinationCard(onOpenDownloads: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier
            .fillMaxWidth()
            .border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(16.dp))
            .clickable(onClick = onOpenDownloads)
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 14.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(Icons.Rounded.Folder, null, tint = MaterialTheme.colorScheme.primary, modifier = Modifier.size(26.dp))
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text("Received files are saved to", style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Text("Files → Downloads → Beamline", style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium)
            }
            FilledTonalButton(
                onClick = onOpenDownloads,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp)
            ) { Text("Open") }
        }
    }
}

@Composable
private fun ActiveTransferCard(item: TransferItem, onCancel: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier
            .fillMaxWidth()
            .border(1.dp, MaterialTheme.colorScheme.primary.copy(alpha = 0.4f), RoundedCornerShape(16.dp))
    ) {
        Column(modifier = Modifier.padding(14.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(item.batchName, fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(
                        if (item.state == TransferState.verifying) "Verifying integrity…"
                        else "${if (item.direction == TransferDirection.sending) "To" else "From"} ${item.peerName} · ${item.linkType.shortName}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                Text(
                    if (item.state == TransferState.transferring) BeamlineFormat.speed(item.currentMBps)
                    else "${(item.progress * 100).toInt()}%",
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.primary
                )
            }
            LinearProgressIndicator(progress = { item.progress }, modifier = Modifier.fillMaxWidth())
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    "${BeamlineFormat.bytes(item.bytesTransferred)} of ${BeamlineFormat.bytes(item.totalBytes)}" +
                        (item.etaSeconds?.let { " · ${BeamlineFormat.duration(it)} left" } ?: ""),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.weight(1f)
                )
                TextButton(onClick = onCancel, contentPadding = PaddingValues(horizontal = 8.dp, vertical = 0.dp)) {
                    Text("Cancel")
                }
            }
        }
    }
}

// MARK: - Files & History Tab

@Composable
private fun FilesHistoryTab(
    activeTransfers: List<TransferItem>,
    history: List<TransferHistoryRecord>,
    onCancel: (String) -> Unit,
    onOpenDownloads: () -> Unit,
    onOpenFile: (String?) -> Unit,
    onClearHistory: () -> Unit
) {
    var filter by remember { mutableIntStateOf(0) } // 0 = All, 1 = Received, 2 = Sent
    val filtered = when (filter) {
        1 -> history.filter { it.direction == TransferDirection.receiving }
        2 -> history.filter { it.direction == TransferDirection.sending }
        else -> history
    }

    LazyColumn(
        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 100.dp),
        verticalArrangement = Arrangement.spacedBy(12.dp)
    ) {
        item { DestinationCard(onOpenDownloads = onOpenDownloads) }

        item {
            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(selected = filter == 0, onClick = { filter = 0 }, label = { Text("All") })
                FilterChip(selected = filter == 1, onClick = { filter = 1 }, label = { Text("Received") })
                FilterChip(selected = filter == 2, onClick = { filter = 2 }, label = { Text("Sent") })
                Spacer(Modifier.weight(1f))
                if (history.isNotEmpty()) {
                    TextButton(onClick = onClearHistory) { Text("Clear") }
                }
            }
        }

        items(activeTransfers, key = { it.id }) { item ->
            ActiveTransferCard(item = item, onCancel = { onCancel(item.id) })
        }

        if (filtered.isEmpty() && activeTransfers.isEmpty()) {
            item {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(vertical = 48.dp),
                    horizontalAlignment = Alignment.CenterHorizontally
                ) {
                    Icon(Icons.Rounded.FolderOpen, null, tint = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.5f), modifier = Modifier.size(44.dp))
                    Spacer(Modifier.height(10.dp))
                    Text("No files yet", style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.Medium)
                    Text(
                        "Files you receive appear here with a one-tap Open button.",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
        } else if (filtered.isNotEmpty()) {
            item {
                Surface(
                    color = MaterialTheme.colorScheme.surfaceContainerLow,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(16.dp))
                ) {
                    Column {
                        filtered.forEachIndexed { idx, rec ->
                            HistoryRow(
                                record = rec,
                                onOpen = { onOpenFile(rec.savedUris.firstOrNull()) },
                                onFolder = onOpenDownloads
                            )
                            if (idx < filtered.lastIndex) {
                                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant, modifier = Modifier.padding(start = 58.dp))
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun HistoryRow(
    record: TransferHistoryRecord,
    onOpen: () -> Unit,
    onFolder: () -> Unit
) {
    val isReceived = record.direction == TransferDirection.receiving
    val isOk = record.state == TransferState.completed
    val tint = when {
        !isOk -> MaterialTheme.colorScheme.error
        isReceived -> MaterialTheme.colorScheme.tertiary
        else -> MaterialTheme.colorScheme.primary
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(enabled = isOk && isReceived, onClick = onOpen)
            .padding(horizontal = 14.dp, vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Box(
            modifier = Modifier
                .size(34.dp)
                .clip(CircleShape)
                .background(tint.copy(alpha = 0.14f)),
            contentAlignment = Alignment.Center
        ) {
            Icon(
                if (isReceived) Icons.Rounded.ArrowDownward else Icons.Rounded.ArrowUpward,
                null,
                tint = tint,
                modifier = Modifier.size(18.dp)
            )
        }
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(record.batchName, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Text(
                if (isOk) {
                    val took = record.elapsedMs?.let { " · Took ${BeamlineFormat.elapsed(it / 1000.0)}" }.orEmpty()
                    if (isReceived) "Downloads/Beamline · ${BeamlineFormat.bytes(record.totalBytes)}$took · ${BeamlineFormat.speed(record.averageMBps)}"
                    else "Sent to ${record.peerName} · ${BeamlineFormat.bytes(record.totalBytes)}$took · ${BeamlineFormat.speed(record.averageMBps)}"
                } else {
                    record.errorMessage ?: record.state.name
                },
                style = MaterialTheme.typography.bodySmall,
                color = if (isOk) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.error,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
        if (isOk && isReceived) {
            TextButton(onClick = onOpen, contentPadding = PaddingValues(horizontal = 10.dp, vertical = 0.dp)) {
                Text("Open")
            }
        }
    }
}

// MARK: - Settings Tab

@Composable
private fun SettingsTab(
    deviceName: String,
    interfaces: List<LocalInterfaceSummary>,
    pairingPin: String,
    listenPort: Int,
    cacheBytes: Long,
    settings: BeamlineSettings,
    onRegeneratePin: () -> Unit,
    onOpenDownloads: () -> Unit,
    onClearCache: () -> Unit,
    onUpdateSettings: ((BeamlineSettings) -> BeamlineSettings) -> Unit
) {
    LazyColumn(
        contentPadding = PaddingValues(start = 16.dp, end = 16.dp, top = 8.dp, bottom = 32.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp)
    ) {
        item {
            SettingsCard("Where files are saved") {
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("Downloads / Beamline", fontWeight = FontWeight.Medium)
                        Text("Visible in the Files app & Google Photos automatically.", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    FilledTonalButton(onClick = onOpenDownloads) { Text("Open") }
                }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("Incomplete transfer cache", style = MaterialTheme.typography.bodyMedium)
                        Text(BeamlineFormat.bytes(cacheBytes), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    TextButton(onClick = onClearCache, enabled = cacheBytes > 0L) { Text("Clear") }
                }
            }
        }

        item {
            SettingsCard("Fastest ways to connect") {
                Text(
                    "• Wired (fastest): Plug in a USB 3.2 USB-C cable with USB Debugging on — Beamline connects automatically over USB-C.\n" +
                        "• Wireless (no router): Turn on this Pixel's 5 GHz Hotspot and connect your Mac.\n" +
                        "• Wireless (home): Keep both devices on the same 5 GHz Wi-Fi.",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                    Column(Modifier.weight(1f)) {
                        Text("$deviceName · PIN $pairingPin", fontFamily = FontFamily.Monospace, style = MaterialTheme.typography.bodyMedium, fontWeight = FontWeight.SemiBold)
                        val mainIp = interfaces.firstOrNull { !it.isIPv6 }?.address
                        Text(
                            if (mainIp != null) "$mainIp:$listenPort" else "Port $listenPort",
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    TextButton(onClick = onRegeneratePin) { Text("New PIN") }
                }
            }
        }

        item {
            SettingsCard("Speed & security") {
                ToggleRow("Verify file integrity (SHA-256)", settings.verifySha256) { v -> onUpdateSettings { it.copy(verifySha256 = v) } }
                ToggleRow("Inline Merkle check (faster on large files)", settings.useMerkleVerify) { v -> onUpdateSettings { it.copy(useMerkleVerify = v) } }
                ToggleRow("Bundle small-file folders", settings.enableFolderBundling) { v -> onUpdateSettings { it.copy(enableFolderBundling = v) } }
                ToggleRow("Dual-link striping (Auto mode)", settings.enableDualLinkStriping) { v -> onUpdateSettings { it.copy(enableDualLinkStriping = v) } }
                ToggleRow("Encrypt wireless transfers", settings.encryptWireless) { v -> onUpdateSettings { it.copy(encryptWireless = v) } }
                ToggleRow("Encrypt wired (off = max speed)", settings.encryptWired) { v -> onUpdateSettings { it.copy(encryptWired = v) } }
                ToggleRow("Auto-accept incoming files", settings.autoAcceptTrusted) { v -> onUpdateSettings { it.copy(autoAcceptTrusted = v) } }
                ToggleRow("Require 6-digit PIN", settings.requirePairingPin) { v -> onUpdateSettings { it.copy(requirePairingPin = v) } }
                HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                Text("Parallel streams", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    listOf(0 to "Auto", 1 to "1", 2 to "2", 4 to "4", 8 to "8").forEach { (v, label) ->
                        FilterChip(
                            selected = settings.parallelLanes == v,
                            onClick = { onUpdateSettings { it.copy(parallelLanes = v) } },
                            label = { Text(label) }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun SettingsCard(title: String, content: @Composable () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier.fillMaxWidth().border(1.dp, MaterialTheme.colorScheme.outlineVariant, RoundedCornerShape(16.dp))
    ) {
        Column(modifier = Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(10.dp)) {
            Text(title, style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.primary)
            content()
        }
    }
}

@Composable
private fun ToggleRow(label: String, checked: Boolean, onChange: (Boolean) -> Unit) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onChange)
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConfirmSendDialog(
    draft: PendingSendDraft,
    peers: List<PeerDevice>,
    selectedPeer: PeerDevice?,
    mode: ConnectionMode,
    onSelectPeer: (String) -> Unit,
    onModeChange: (ConnectionMode) -> Unit,
    onAddByIP: () -> Unit,
    onCancel: () -> Unit,
    onConfirm: () -> Unit
) {
    val activeEp = selectedPeer?.bestEndpoint(mode)
    val etaPair = activeEp?.let {
        BeamlineFormat.estimateTransfer(draft.totalBytes, it.linkType, selectedPeer.lastSpeedMBps)
    }

    AlertDialog(
        onDismissRequest = onCancel,
        title = {
            Text(
                when {
                    draft.isPreparing -> "Preparing files…"
                    draft.inspected.size == 1 -> "Send ${draft.inspected[0].displayName}?"
                    else -> "Send ${draft.inspected.size} files?"
                },
                maxLines = 2,
                overflow = TextOverflow.Ellipsis
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                if (draft.isPreparing) {
                    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                        CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                        Text("Reading file details and size…", style = MaterialTheme.typography.bodyMedium)
                    }
                } else {
                    // File list summary
                    Surface(
                        color = MaterialTheme.colorScheme.surfaceContainer,
                        shape = RoundedCornerShape(12.dp),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            draft.inspected.take(4).forEach { f ->
                                Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                    Text(
                                        f.relativePath,
                                        style = MaterialTheme.typography.bodySmall,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        modifier = Modifier.weight(1f)
                                    )
                                    Spacer(Modifier.width(8.dp))
                                    Text(
                                        BeamlineFormat.bytes(f.size),
                                        style = MaterialTheme.typography.labelSmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                            }
                            if (draft.inspected.size > 4) {
                                Text(
                                    "+${draft.inspected.size - 4} more file(s)",
                                    style = MaterialTheme.typography.labelSmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                            }
                        }
                    }

                    // Recipient selector inside popup
                    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                        Text("Send to", style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if (peers.isEmpty()) {
                            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                CircularProgressIndicator(Modifier.size(14.dp), strokeWidth = 2.dp)
                                Text("Searching for your Mac…", style = MaterialTheme.typography.bodySmall, modifier = Modifier.weight(1f))
                                TextButton(onClick = onAddByIP, contentPadding = PaddingValues(horizontal = 6.dp)) { Text("Add IP") }
                            }
                        } else {
                            LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                items(peers, key = { it.id }) { peer ->
                                    CompactDeviceChip(
                                        peer = peer,
                                        isSelected = peer.id == selectedPeer?.id,
                                        mode = mode,
                                        onClick = { onSelectPeer(peer.id) }
                                    )
                                }
                            }
                        }
                    }

                    // Mode toggle right inside popup
                    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                        val modes = ConnectionMode.entries
                        modes.forEachIndexed { idx, m ->
                            SegmentedButton(
                                selected = mode == m,
                                onClick = { onModeChange(m) },
                                shape = SegmentedButtonDefaults.itemShape(index = idx, count = modes.size)
                            ) {
                                Text(m.shortLabel, style = MaterialTheme.typography.labelSmall)
                            }
                        }
                    }

                    // Key transfer details + ETA
                    Surface(
                        color = MaterialTheme.colorScheme.surfaceContainer,
                        shape = RoundedCornerShape(12.dp),
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        Column(modifier = Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
                            DetailRow("Total size", BeamlineFormat.bytes(draft.totalBytes))
                            DetailRow("Connection", activeEp?.linkType?.displayName ?: "Unavailable (${mode.shortLabel})")
                            DetailRow("Saves to", if (selectedPeer?.platform == "android") "Downloads / Beamline" else "~/Downloads/Beamline")
                            HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                            Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
                                Text("Estimated time", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
                                Column(horizontalAlignment = Alignment.End) {
                                    Text(
                                        etaPair?.first ?: "—",
                                        style = MaterialTheme.typography.titleSmall,
                                        fontWeight = FontWeight.Bold,
                                        color = MaterialTheme.colorScheme.primary
                                    )
                                    etaPair?.second?.let {
                                        Text(it, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                onClick = onConfirm,
                enabled = !draft.isPreparing && activeEp != null
            ) {
                Text("Send Now")
            }
        },
        dismissButton = {
            TextButton(onClick = onCancel) { Text("Cancel") }
        }
    )
}

@Composable
private fun DetailRow(label: String, value: String) {
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text(label, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.weight(1f))
        Text(value, style = MaterialTheme.typography.bodySmall, fontWeight = FontWeight.Medium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun ConnectDialog(onDismiss: () -> Unit, onConnect: (String, String, String) -> Unit) {
    var host by remember { mutableStateOf("") }
    var port by remember { mutableStateOf("47470") }
    var pin by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Connect by IP") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Enter the IP shown in Beamline Settings on your Mac, or paste a pairing link.", style = MaterialTheme.typography.bodySmall)
                OutlinedTextField(value = host, onValueChange = { host = it }, label = { Text("IP address") }, singleLine = true)
                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    OutlinedTextField(value = port, onValueChange = { port = it }, label = { Text("Port") }, singleLine = true, modifier = Modifier.weight(1f))
                    OutlinedTextField(value = pin, onValueChange = { pin = it }, label = { Text("PIN (opt)") }, singleLine = true, modifier = Modifier.weight(1f))
                }
            }
        },
        confirmButton = {
            Button(onClick = { onConnect(host, port, pin) }, enabled = host.isNotBlank()) { Text("Connect") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("Cancel") }
        }
    )
}
