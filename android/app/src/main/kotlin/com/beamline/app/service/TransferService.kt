package com.beamline.app.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Binder
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import com.beamline.app.MainActivity
import com.beamline.app.core.BeamlineConstants
import com.beamline.app.core.BeamlineFormat
import com.beamline.app.core.BeamlineLocalStore
import com.beamline.app.core.IncomingTransferPrompt
import com.beamline.app.core.LinkType
import com.beamline.app.core.PeerDevice
import com.beamline.app.core.PeerEndpoint
import com.beamline.app.core.TransferEngine
import com.beamline.app.core.TransferHistoryRecord
import com.beamline.app.core.TransferItem
import com.beamline.app.core.TransferState
import com.beamline.app.net.DiscoveryManager
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow

class TransferService : Service() {
    inner class LocalBinder : Binder() {
        val service: TransferService get() = this@TransferService
    }

    private val binder = LocalBinder()
    lateinit var store: BeamlineLocalStore
        private set
    lateinit var engine: TransferEngine
        private set
    lateinit var discovery: DiscoveryManager
        private set

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    private val _peers = MutableStateFlow<List<PeerDevice>>(emptyList())
    val peers: StateFlow<List<PeerDevice>> = _peers

    private val _transfers = MutableStateFlow<List<TransferItem>>(emptyList())
    val transfers: StateFlow<List<TransferItem>> = _transfers

    private val _history = MutableStateFlow<List<TransferHistoryRecord>>(emptyList())
    val history: StateFlow<List<TransferHistoryRecord>> = _history

    private val _incomingPrompt = MutableStateFlow<IncomingTransferPrompt?>(null)
    val incomingPrompt: StateFlow<IncomingTransferPrompt?> = _incomingPrompt

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
        store = BeamlineLocalStore.fromContext(this)
        _history.value = store.history()

        engine = TransferEngine(
            context = applicationContext,
            store = store,
            onTransfersChanged = { list ->
                _transfers.value = list
                updateNotification(list)
                manageWakeLock(list)
            },
            onHistoryChanged = { list ->
                _history.value = list
            },
            onIncomingPrompt = { prompt ->
                _incomingPrompt.value = prompt
            },
            onSpeedRecorded = { peerId, link, mbps ->
                discovery.recordSpeed(peerId, link, mbps)
            }
        )

        val port = runCatching { engine.start(BeamlineConstants.DEFAULT_PORT) }.getOrElse { engine.start(0) }

        discovery = DiscoveryManager(
            context = applicationContext,
            store = store,
            listenPort = port,
            probeLoopbackADB = {
                val hello = engine.probeEndpoint("127.0.0.1", BeamlineConstants.DEFAULT_PORT, timeoutMs = 1500)
                if (hello.deviceId == store.deviceId) {
                    null
                } else {
                    PeerDevice(
                        id = hello.deviceId,
                        name = hello.deviceName,
                        model = hello.deviceModel,
                        platform = hello.platform,
                        endpoints = listOf(
                            PeerEndpoint(
                                host = "127.0.0.1",
                                port = BeamlineConstants.DEFAULT_PORT,
                                linkType = LinkType.usbADB,
                                source = "adb"
                            )
                        ),
                        isTrusted = store.isTrusted(hello.deviceId)
                    )
                }
            },
            onPeersChanged = { _peers.value = it }
        )
        discovery.start()

        val notif = buildNotification("Ready for wired & wireless transfers", null)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(NOTIF_ID, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            startForeground(NOTIF_ID, notif)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onBind(intent: Intent?): IBinder = binder

    override fun onDestroy() {
        runCatching { discovery.stop() }
        runCatching { engine.stop() }
        runCatching { if (wakeLock?.isHeld == true) wakeLock?.release() }
        runCatching { if (wifiLock?.isHeld == true) wifiLock?.release() }
        super.onDestroy()
    }

    fun clearPrompt() {
        _incomingPrompt.value = null
    }

    private fun manageWakeLock(list: List<TransferItem>) {
        val active = list.any {
            it.state == TransferState.transferring || it.state == TransferState.verifying || it.state == TransferState.connecting
        }
        if (active) {
            if (wakeLock == null) {
                val pm = getSystemService(POWER_SERVICE) as PowerManager
                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Beamline:Transfer").apply {
                    setReferenceCounted(false)
                }
            }
            if (wifiLock == null) {
                val wm = applicationContext.getSystemService(WIFI_SERVICE) as WifiManager
                val lockMode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    @Suppress("DEPRECATION")
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm.createWifiLock(lockMode, "Beamline:TransferWifi").apply {
                    setReferenceCounted(false)
                }
            }
            if (wakeLock?.isHeld != true) wakeLock?.acquire(60 * 60 * 1000L)
            if (wifiLock?.isHeld != true) runCatching { wifiLock?.acquire() }
        } else {
            if (wakeLock?.isHeld == true) wakeLock?.release()
            if (wifiLock?.isHeld == true) runCatching { wifiLock?.release() }
        }
    }

    private fun ensureChannel() {
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        if (nm.getNotificationChannel(CHANNEL_ID) == null) {
            nm.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "Beamline Transfers", NotificationManager.IMPORTANCE_LOW)
            )
        }
    }

    private fun updateNotification(list: List<TransferItem>) {
        val active = list.firstOrNull { it.state == TransferState.transferring || it.state == TransferState.verifying }
        val nm = getSystemService(NOTIFICATION_SERVICE) as NotificationManager
        val notif = if (active != null) {
            val pct = (active.progress * 100).toInt()
            val text = "${active.batchName} • ${BeamlineFormat.speed(active.currentMBps)} • $pct%"
            buildNotification(text, pct)
        } else {
            buildNotification("Ready for wired & wireless transfers", null)
        }
        nm.notify(NOTIF_ID, notif)
    }

    private fun buildNotification(text: String, progress: Int?): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_upload_done)
            .setContentTitle("Beamline")
            .setContentText(text)
            .setContentIntent(openIntent)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
        if (progress != null) {
            builder.setProgress(100, progress, false)
        }
        return builder.build()
    }

    companion object {
        private const val CHANNEL_ID = "beamline_transfers"
        private const val NOTIF_ID = 47470
        const val ACTION_STOP = "com.beamline.app.STOP"
    }
}
