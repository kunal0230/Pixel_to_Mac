package com.beamline.app.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import com.beamline.app.core.BeamlineConstants
import com.beamline.app.core.BeamlineLocalStore
import com.beamline.app.core.LinkType
import com.beamline.app.core.PeerDevice
import com.beamline.app.core.PeerEndpoint
import com.beamline.app.core.UDPBeaconPayload
import kotlinx.serialization.encodeToString
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

class DiscoveryManager(
    context: Context,
    private val store: BeamlineLocalStore,
    private val listenPort: Int,
    private val probeLoopbackADB: () -> PeerDevice?,
    private val onPeersChanged: (List<PeerDevice>) -> Unit
) {
    private val appContext = context.applicationContext
    private val nsdManager = appContext.getSystemService(Context.NSD_SERVICE) as? NsdManager
    private val wifiManager = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private var multicastLock: WifiManager.MulticastLock? = null

    private var regListener: NsdManager.RegistrationListener? = null
    private var discListener: NsdManager.DiscoveryListener? = null
    private var udpSocket: DatagramSocket? = null
    private var scheduler: ScheduledExecutorService? = null
    @Volatile private var running = false

    private val peers = ConcurrentHashMap<String, PeerDevice>()
    @Volatile private var adbPeer: PeerDevice? = null

    fun start() {
        if (running) return
        running = true

        runCatching {
            multicastLock = wifiManager?.createMulticastLock("beamline-mdns")?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }

        startNsdRegister()
        startNsdDiscover()
        startUdpListener()

        val sched = Executors.newSingleThreadScheduledExecutor()
        scheduler = sched
        sched.scheduleAtFixedRate({ sendUdpBeacon() }, 200, 2000, TimeUnit.MILLISECONDS)
        sched.scheduleAtFixedRate({ checkAdbReverseTunnel() }, 500, 3000, TimeUnit.MILLISECONDS)
        sched.scheduleAtFixedRate({ pruneStale() }, 4000, 4000, TimeUnit.MILLISECONDS)
    }

    fun stop() {
        running = false
        scheduler?.shutdownNow()
        scheduler = null
        runCatching { udpSocket?.close() }
        udpSocket = null
        runCatching { regListener?.let { nsdManager?.unregisterService(it) } }
        regListener = null
        runCatching { discListener?.let { nsdManager?.stopServiceDiscovery(it) } }
        discListener = null
        runCatching { if (multicastLock?.isHeld == true) multicastLock?.release() }
        multicastLock = null
    }

    fun refreshNow() {
        Thread {
            sendUdpBeacon()
            checkAdbReverseTunnel()
        }.start()
    }

    fun registerManualPeer(id: String, name: String, model: String, platform: String, host: String, port: Int) {
        val linkType = NetworkInspector.inferLinkTypeForRemoteHost(host)
        upsertEndpoint(
            deviceId = id,
            name = name,
            model = model,
            platform = platform,
            endpoint = PeerEndpoint(host = host, port = port, linkType = linkType, source = "manual")
        )
    }

    fun recordSpeed(peerId: String, linkType: LinkType, mbps: Double) {
        peers.computeIfPresent(peerId) { _, existing ->
            existing.copy(lastSpeedMBps = mbps, lastLinkUsed = linkType)
        }
        adbPeer?.let {
            if (it.id == peerId) {
                adbPeer = it.copy(lastSpeedMBps = mbps, lastLinkUsed = linkType)
            }
        }
        emit()
    }

    private fun startNsdRegister() {
        val info = NsdServiceInfo().apply {
            serviceName = "${store.deviceName} (${store.deviceId.take(6)})"
            serviceType = BeamlineConstants.MDNS_SERVICE_TYPE
            port = listenPort
            setAttribute("id", store.deviceId)
            setAttribute("name", store.deviceName)
            setAttribute("model", store.deviceModel)
            setAttribute("plat", "android")
            setAttribute("ver", BeamlineConstants.PROTOCOL_VERSION.toString())
            setAttribute("port", listenPort.toString())
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(serviceInfo: NsdServiceInfo) {}
            override fun onRegistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
            override fun onServiceUnregistered(serviceInfo: NsdServiceInfo) {}
            override fun onUnregistrationFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
        }
        regListener = listener
        runCatching { nsdManager?.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
    }

    private fun startNsdDiscover() {
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(regType: String) {}
            override fun onServiceFound(service: NsdServiceInfo) {
                if (!service.serviceType.contains("_beamline._tcp")) return
                runCatching {
                    @Suppress("DEPRECATION")
                    nsdManager?.resolveService(service, object : NsdManager.ResolveListener {
                        override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {}
                        override fun onServiceResolved(resolved: NsdServiceInfo) {
                            val attrs = resolved.attributes
                            val id = attrs["id"]?.toString(Charsets.UTF_8) ?: return
                            if (id == store.deviceId) return
                            val name = attrs["name"]?.toString(Charsets.UTF_8) ?: resolved.serviceName
                            val model = attrs["model"]?.toString(Charsets.UTF_8) ?: ""
                            val plat = attrs["plat"]?.toString(Charsets.UTF_8) ?: "macos"
                            val port = attrs["port"]?.toString(Charsets.UTF_8)?.toIntOrNull() ?: resolved.port
                            @Suppress("DEPRECATION")
                            val host = resolved.host?.hostAddress ?: return
                            val linkType = NetworkInspector.inferLinkTypeForRemoteHost(host)
                            upsertEndpoint(
                                deviceId = id,
                                name = name,
                                model = model,
                                platform = plat,
                                endpoint = PeerEndpoint(host = host, port = port, linkType = linkType, source = "mdns")
                            )
                        }
                    })
                }
            }
            override fun onServiceLost(service: NsdServiceInfo) {}
            override fun onDiscoveryStopped(serviceType: String) {}
            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {}
            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
        }
        discListener = listener
        runCatching { nsdManager?.discoverServices(BeamlineConstants.MDNS_SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener) }
    }

    private fun startUdpListener() {
        Thread({
            runCatching {
                val sock = DatagramSocket(null).apply {
                    reuseAddress = true
                    bind(InetSocketAddress(BeamlineConstants.UDP_BEACON_PORT))
                }
                udpSocket = sock
                val buf = ByteArray(4096)
                while (running) {
                    val pkt = DatagramPacket(buf, buf.size)
                    sock.receive(pkt)
                    val text = String(pkt.data, pkt.offset, pkt.length, Charsets.UTF_8)
                    val beacon = runCatching {
                        BeamlineConstants.json.decodeFromString<UDPBeaconPayload>(text)
                    }.getOrNull() ?: continue
                    if (beacon.magic != "BLN1" || beacon.deviceId == store.deviceId) continue
                    val host = pkt.address?.hostAddress ?: continue
                    val linkType = NetworkInspector.inferLinkTypeForRemoteHost(host)
                    upsertEndpoint(
                        deviceId = beacon.deviceId,
                        name = beacon.deviceName,
                        model = beacon.deviceModel,
                        platform = beacon.platform,
                        endpoint = PeerEndpoint(host = host, port = beacon.port, linkType = linkType, source = "udp")
                    )
                }
            }
        }, "beamline-udp-listen").start()
    }

    private fun sendUdpBeacon() {
        if (!running) return
        runCatching {
            val payload = BeamlineConstants.json.encodeToString(
                UDPBeaconPayload(
                    magic = "BLN1",
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                    deviceModel = store.deviceModel,
                    platform = "android",
                    port = listenPort,
                    tsMs = System.currentTimeMillis()
                )
            ).toByteArray(Charsets.UTF_8)
            DatagramSocket().use { sock ->
                sock.broadcast = true
                for (target in NetworkInspector.broadcastAddresses()) {
                    runCatching {
                        val addr = InetAddress.getByName(target)
                        sock.send(DatagramPacket(payload, payload.size, addr, BeamlineConstants.UDP_BEACON_PORT))
                    }
                }
            }
        }
    }

    private fun checkAdbReverseTunnel() {
        if (!running) return
        val probed = runCatching { probeLoopbackADB() }.getOrNull()
        val prev = adbPeer
        if (probed?.id != prev?.id || (probed == null) != (prev == null)) {
            adbPeer = probed
            emit()
        } else if (probed != null) {
            adbPeer = probed.copy(lastSpeedMBps = prev?.lastSpeedMBps ?: probed.lastSpeedMBps)
        }
    }

    private fun upsertEndpoint(
        deviceId: String,
        name: String,
        model: String,
        platform: String,
        endpoint: PeerEndpoint
    ) {
        if (deviceId == store.deviceId) return
        val trusted = store.isTrusted(deviceId)
        peers.compute(deviceId) { _, existing ->
            val current = existing ?: PeerDevice(
                id = deviceId,
                name = name,
                model = model,
                platform = platform,
                endpoints = emptyList(),
                isTrusted = trusted
            )
            val eps = current.endpoints.toMutableList()
            val idx = eps.indexOfFirst { it.host == endpoint.host && it.port == endpoint.port }
            if (idx >= 0) eps[idx] = endpoint else eps.add(endpoint)
            current.copy(
                name = name,
                model = model.ifBlank { current.model },
                platform = platform,
                endpoints = eps,
                isTrusted = trusted,
                lastSeenMs = System.currentTimeMillis()
            )
        }
        emit()
    }

    private fun pruneStale() {
        val cutoff = System.currentTimeMillis() - 12_000L
        var changed = false
        for ((id, dev) in peers) {
            val filtered = dev.endpoints.filter { it.source == "manual" || it.lastSeenMs >= cutoff }
            if (filtered.size != dev.endpoints.size) {
                changed = true
                if (filtered.isEmpty()) peers.remove(id)
                else peers[id] = dev.copy(endpoints = filtered)
            }
        }
        if (changed) emit()
    }

    private fun emit() {
        val combined = LinkedHashMap<String, PeerDevice>(peers)
        adbPeer?.let { adb ->
            val existing = combined[adb.id]
            if (existing != null) {
                val mergedEps = (existing.endpoints.filterNot { it.host == "127.0.0.1" && it.port == BeamlineConstants.DEFAULT_PORT } + adb.endpoints)
                combined[adb.id] = existing.copy(endpoints = mergedEps, lastSeenMs = maxOf(existing.lastSeenMs, adb.lastSeenMs))
            } else {
                combined[adb.id] = adb
            }
        }
        val sorted = combined.values.sortedWith(
            compareByDescending<PeerDevice> { it.sortedEndpoints.firstOrNull()?.linkType?.priority ?: 0 }
                .thenBy { it.name.lowercase() }
        )
        onPeersChanged(sorted)
    }
}
