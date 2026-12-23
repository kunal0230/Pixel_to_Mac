package com.beamline.app.ui

import android.app.Application
import android.app.DownloadManager
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.net.Uri
import android.os.IBinder
import android.util.Base64
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.beamline.app.core.BeamlineConstants
import com.beamline.app.core.BeamlineFormat
import com.beamline.app.core.BeamlineSettings
import com.beamline.app.core.BenchmarkReport
import com.beamline.app.core.ConnectionMode
import com.beamline.app.core.IncomingTransferPrompt
import com.beamline.app.core.LocalInterfaceSummary
import com.beamline.app.core.PairingQRPayload
import com.beamline.app.core.PeerDevice
import com.beamline.app.core.TransferDirection
import com.beamline.app.core.TransferEngine
import com.beamline.app.core.TransferHistoryRecord
import com.beamline.app.core.TransferItem
import com.beamline.app.core.TransferState
import com.beamline.app.net.NetworkInspector
import com.beamline.app.service.TransferService
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch

data class CompletionNotice(
    val sessionId: String,
    val direction: TransferDirection,
    val title: String,
    val locationText: String,
    val speedText: String,
    val elapsedText: String,
    val fileUri: String?
)

data class PendingSendDraft(
    val items: List<TransferEngine.PendingUriItem>,
    val inspected: List<TransferEngine.InspectedItem>,
    val totalBytes: Long,
    val fromShareSheet: Boolean,
    val isPreparing: Boolean = false
)

class BeamlineViewModel(application: Application) : AndroidViewModel(application) {
    private var service: TransferService? = null
    private var bound = false
    private val seenCompletedIds = mutableSetOf<String>()

    // Queued Share Sheet / picker items that arrived before TransferService finished binding
    private var deferredStage: Pair<List<TransferEngine.PendingUriItem>, Boolean>? = null

    private val _peers = MutableStateFlow<List<PeerDevice>>(emptyList())
    val peers: StateFlow<List<PeerDevice>> = _peers

    private val _selectedPeerId = MutableStateFlow<String?>(null)
    val selectedPeerId: StateFlow<String?> = _selectedPeerId

    private val _transfers = MutableStateFlow<List<TransferItem>>(emptyList())
    val transfers: StateFlow<List<TransferItem>> = _transfers

    private val _history = MutableStateFlow<List<TransferHistoryRecord>>(emptyList())
    val history: StateFlow<List<TransferHistoryRecord>> = _history

    private val _settings = MutableStateFlow(BeamlineSettings())
    val settings: StateFlow<BeamlineSettings> = _settings

    private val _deviceName = MutableStateFlow("Pixel")
    val deviceName: StateFlow<String> = _deviceName

    private val _pairingPin = MutableStateFlow("------")
    val pairingPin: StateFlow<String> = _pairingPin

    private val _listenPort = MutableStateFlow(BeamlineConstants.DEFAULT_PORT)
    val listenPort: StateFlow<Int> = _listenPort

    private val _interfaces = MutableStateFlow<List<LocalInterfaceSummary>>(emptyList())
    val interfaces: StateFlow<List<LocalInterfaceSummary>> = _interfaces

    private val _pendingPrompt = MutableStateFlow<IncomingTransferPrompt?>(null)
    val pendingPrompt: StateFlow<IncomingTransferPrompt?> = _pendingPrompt

    private val _pendingSendDraft = MutableStateFlow<PendingSendDraft?>(null)
    val pendingSendDraft: StateFlow<PendingSendDraft?> = _pendingSendDraft

    private val _switchToHomeToken = MutableStateFlow(0)
    val switchToHomeToken: StateFlow<Int> = _switchToHomeToken

    private val _benchmarkReport = MutableStateFlow<BenchmarkReport?>(null)
    val benchmarkReport: StateFlow<BenchmarkReport?> = _benchmarkReport

    private val _isBenchmarking = MutableStateFlow(false)
    val isBenchmarking: StateFlow<Boolean> = _isBenchmarking

    private val _statusBanner = MutableStateFlow<String?>(null)
    val statusBanner: StateFlow<String?> = _statusBanner

    private val _completionNotice = MutableStateFlow<CompletionNotice?>(null)
    val completionNotice: StateFlow<CompletionNotice?> = _completionNotice

    private val _stagingCacheBytes = MutableStateFlow(0L)
    val stagingCacheBytes: StateFlow<Long> = _stagingCacheBytes

    private val connection = object : ServiceConnection {
        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            val svc = (binder as TransferService.LocalBinder).service
            service = svc
            _deviceName.value = svc.store.deviceName
            _pairingPin.value = svc.store.pairingPin
            _settings.value = svc.store.settings
            _listenPort.value = svc.engine.listenPort
            val initialHistory = svc.store.history()
            _history.value = initialHistory
            seenCompletedIds.addAll(initialHistory.map { it.id })

            viewModelScope.launch {
                svc.peers.collect { list ->
                    _peers.value = list
                    if (_selectedPeerId.value == null || list.none { it.id == _selectedPeerId.value }) {
                        _selectedPeerId.value = list.firstOrNull()?.id
                    }
                }
            }
            viewModelScope.launch {
                svc.transfers.collect { list ->
                    _transfers.value = list
                    checkCompletion(list)
                }
            }
            viewModelScope.launch { svc.history.collect { _history.value = it } }
            viewModelScope.launch { svc.incomingPrompt.collect { _pendingPrompt.value = it } }

            deferredStage?.let { (items, fromShare) ->
                deferredStage = null
                stageItemsForConfirmation(items, fromShare)
            }
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            service = null
        }
    }

    init {
        val ctx = application.applicationContext
        val intent = Intent(ctx, TransferService::class.java)
        ctx.startForegroundService(intent)
        bound = ctx.bindService(intent, connection, Context.BIND_AUTO_CREATE)

        viewModelScope.launch(Dispatchers.IO) {
            while (true) {
                _interfaces.value = NetworkInspector.localInterfaces()
                delay(3000)
            }
        }
    }

    override fun onCleared() {
        if (bound) {
            runCatching { getApplication<Application>().unbindService(connection) }
            bound = false
        }
        super.onCleared()
    }

    private fun checkCompletion(list: List<TransferItem>) {
        val done = list.firstOrNull { it.state == TransferState.completed && it.id !in seenCompletedIds } ?: return
        seenCompletedIds.add(done.id)
        val location = if (done.direction == TransferDirection.receiving) {
            "Saved to Downloads / Beamline"
        } else {
            "Saved on ${done.peerName} → Downloads/Beamline"
        }
        val elapsedSec = ((done.finishedAtMs ?: System.currentTimeMillis()) - done.startedAtMs).coerceAtLeast(1L) / 1000.0
        _completionNotice.value = CompletionNotice(
            sessionId = done.id,
            direction = done.direction,
            title = if (done.direction == TransferDirection.receiving) "Received ${done.batchName}" else "Sent ${done.batchName}",
            locationText = location,
            speedText = BeamlineFormat.speed(done.averageMBps),
            elapsedText = BeamlineFormat.elapsed(elapsedSec),
            fileUri = done.savedUris.firstOrNull()
        )
    }

    fun selectPeer(id: String) {
        _selectedPeerId.value = id
    }

    fun selectedPeer(): PeerDevice? {
        val id = _selectedPeerId.value
        return _peers.value.firstOrNull { it.id == id } ?: _peers.value.firstOrNull()
    }

    fun setConnectionMode(mode: ConnectionMode) {
        updateSettings { it.copy(connectionMode = mode.id) }
    }

    fun updateSettings(transform: (BeamlineSettings) -> BeamlineSettings) {
        val svc = service ?: return
        _settings.value = svc.store.updateSettings(transform)
    }

    fun regeneratePin() {
        service?.let { _pairingPin.value = it.store.regeneratePin() }
    }

    fun refreshAll() {
        _interfaces.value = NetworkInspector.localInterfaces()
        service?.discovery?.refreshNow()
    }

    fun dismissBanner() {
        _statusBanner.value = null
    }

    fun dismissCompletion() {
        _completionNotice.value = null
    }

    fun dismissBenchmark() {
        _benchmarkReport.value = null
    }

    fun stageItemsForConfirmation(items: List<TransferEngine.PendingUriItem>, fromShareSheet: Boolean) {
        if (items.isEmpty()) return
        if (fromShareSheet) {
            _switchToHomeToken.value += 1
        }
        // Immediately pop up the dialog in "Preparing..." state so the user gets instant feedback!
        _pendingSendDraft.value = PendingSendDraft(
            items = items,
            inspected = emptyList(),
            totalBytes = 0L,
            fromShareSheet = fromShareSheet,
            isPreparing = true
        )
        val svc = service
        if (svc == null) {
            deferredStage = items to fromShareSheet
            return
        }
        viewModelScope.launch(Dispatchers.IO) {
            val inspected = svc.engine.inspectUris(items)
            if (inspected.isEmpty()) {
                _pendingSendDraft.value = null
                _statusBanner.value = "Could not read the shared file(s)."
                return@launch
            }
            val total = inspected.sumOf { it.size }
            _pendingSendDraft.value = PendingSendDraft(
                items = items,
                inspected = inspected,
                totalBytes = total,
                fromShareSheet = fromShareSheet,
                isPreparing = false
            )
        }
    }

    fun cancelPendingSend() {
        _pendingSendDraft.value = null
    }

    fun confirmPendingSend() {
        val draft = _pendingSendDraft.value ?: return
        val svc = service ?: return
        val peer = selectedPeer() ?: run {
            _statusBanner.value = "Waiting for a device to appear — try Refresh or Add by IP."
            return
        }
        val mode = _settings.value.modeEnum
        if (peer.bestEndpoint(mode) == null) {
            _statusBanner.value = "No ${mode.shortLabel.lowercase()} connection to ${peer.name}."
            return
        }
        _pendingSendDraft.value = null
        _statusBanner.value = null
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                svc.engine.sendPendingItems(peer, mode, draft.items)
            }.onFailure { err ->
                _statusBanner.value = err.message ?: "Transfer failed"
            }
        }
    }

    fun openReceivedFile(uriString: String?) {
        val ctx = getApplication<Application>()
        if (uriString.isNullOrBlank()) {
            openDownloadsFolder()
            return
        }
        runCatching {
            val uri = Uri.parse(uriString)
            val mime = ctx.contentResolver.getType(uri) ?: "*/*"
            val viewIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            ctx.startActivity(Intent.createChooser(viewIntent, "Open file").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        }.onFailure {
            openDownloadsFolder()
        }
    }

    fun openDownloadsFolder() {
        val ctx = getApplication<Application>()
        runCatching {
            val intent = Intent(DownloadManager.ACTION_VIEW_DOWNLOADS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            ctx.startActivity(intent)
        }.onFailure {
            _statusBanner.value = "Open the Files app → Downloads → Beamline."
        }
    }

    fun runBenchmark() {
        val svc = service ?: return
        val peer = selectedPeer() ?: return
        if (_isBenchmarking.value) return
        _isBenchmarking.value = true
        _statusBanner.value = null
        val mode = _settings.value.modeEnum
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                svc.engine.runBenchmark(peer, mode, 3500L)
            }.onSuccess { report ->
                _benchmarkReport.value = report
            }.onFailure { err ->
                _statusBanner.value = err.message ?: "Speed test failed"
            }
            _isBenchmarking.value = false
        }
    }

    fun connectManual(rawInput: String, portText: String, pin: String) {
        val svc = service ?: return
        viewModelScope.launch(Dispatchers.IO) {
            runCatching {
                val trimmed = rawInput.trim()
                if (trimmed.startsWith("beamline://pair?data=")) {
                    val b64 = trimmed.removePrefix("beamline://pair?data=")
                    val json = String(Base64.decode(b64, Base64.DEFAULT), Charsets.UTF_8)
                    val qr = BeamlineConstants.json.decodeFromString<PairingQRPayload>(json)
                    var connectedHost: String? = null
                    for (host in qr.hosts) {
                        val clean = host.substringBefore('%')
                        val ok = runCatching {
                            val hello = svc.engine.probeEndpoint(clean, qr.port, 2000)
                            if (qr.pin.isNotBlank()) runCatching { svc.engine.pairWithPeer(clean, qr.port, qr.pin) }
                            svc.discovery.registerManualPeer(hello.deviceId, hello.deviceName, hello.deviceModel, hello.platform, clean, qr.port)
                            _selectedPeerId.value = hello.deviceId
                            connectedHost = clean
                        }.isSuccess
                        if (ok) break
                    }
                    check(connectedHost != null) { "Could not reach device from QR code." }
                } else {
                    val port = portText.toIntOrNull() ?: BeamlineConstants.DEFAULT_PORT
                    val hello = svc.engine.probeEndpoint(trimmed, port, 4000)
                    if (pin.isNotBlank()) {
                        svc.engine.pairWithPeer(trimmed, port, pin.trim())
                    }
                    svc.discovery.registerManualPeer(hello.deviceId, hello.deviceName, hello.deviceModel, hello.platform, trimmed, port)
                    _selectedPeerId.value = hello.deviceId
                }
            }.onFailure { err ->
                _statusBanner.value = err.message ?: "Could not connect"
            }
        }
    }

    fun cancelTransfer(id: String) {
        service?.engine?.cancelTransfer(id)
    }

    fun clearHistory() {
        service?.store?.clearHistory()
        _history.value = emptyList()
    }

    fun refreshCacheSize() {
        service?.let { svc ->
            viewModelScope.launch(Dispatchers.IO) {
                _stagingCacheBytes.value = svc.store.stagingCacheSizeBytes()
            }
        }
    }

    fun clearStagingCache() {
        service?.let { svc ->
            viewModelScope.launch(Dispatchers.IO) {
                val freed = svc.store.clearStagingCache()
                _stagingCacheBytes.value = svc.store.stagingCacheSizeBytes()
                if (freed > 0L) {
                    _statusBanner.value = "Cleared ${BeamlineFormat.bytes(freed)} of incomplete cache."
                }
            }
        }
    }

    fun respondPrompt(accept: Boolean) {
        val p = _pendingPrompt.value ?: return
        service?.clearPrompt()
        p.decide(accept)
    }
}
