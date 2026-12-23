package com.beamline.app.core

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import com.beamline.app.net.NetworkInspector
import kotlinx.serialization.encodeToString
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.RandomAccessFile
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.channels.FileChannel
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.Semaphore
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.spec.SecretKeySpec

/**
 * Full Beamline v1 transfer engine for Android (Pixel 11).
 * Wire-compatible with macOS BeamlineCore (Swift).
 */
class TransferEngine(
    private val context: Context?,
    val store: BeamlineLocalStore,
    private val onTransfersChanged: (List<TransferItem>) -> Unit = {},
    private val onHistoryChanged: (List<TransferHistoryRecord>) -> Unit = {},
    private val onIncomingPrompt: ((IncomingTransferPrompt) -> Unit)? = null,
    private val onSpeedRecorded: ((String, LinkType, Double) -> Unit)? = null
) {
    private var serverSocket: ServerSocket? = null
    @Volatile private var running = false
    var listenPort: Int = BeamlineConstants.DEFAULT_PORT
        private set

    private val transfers = ConcurrentHashMap<String, TransferItem>()
    private val cancelledSessions = ConcurrentHashMap.newKeySet<String>()
    private val sessionSockets = ConcurrentHashMap<String, MutableList<Socket>>()
    private val incomingSessions = ConcurrentHashMap<String, IncomingSession>()
    private val benchmarkSessions = ConcurrentHashMap<String, BenchmarkSession>()
    private val ioPool = Executors.newCachedThreadPool()

    fun start(port: Int = BeamlineConstants.DEFAULT_PORT): Int {
        if (running) return listenPort
        val ss = ServerSocket().apply {
            reuseAddress = true
            receiveBufferSize = BeamlineConstants.SOCKET_BUFFER_BYTES
            bind(InetSocketAddress(port))
        }
        serverSocket = ss
        listenPort = ss.localPort
        running = true

        Thread({
            while (running) {
                val client = runCatching { ss.accept() }.getOrNull() ?: break
                tuneSocket(client)
                ioPool.submit { handleIncomingConnection(client) }
            }
        }, "beamline-accept").start()
        return listenPort
    }

    fun stop() {
        running = false
        runCatching { serverSocket?.close() }
        serverSocket = null
        sessionSockets.values.flatten().forEach { runCatching { it.close() } }
        sessionSockets.clear()
    }

    fun currentTransfers(): List<TransferItem> =
        transfers.values.sortedByDescending { it.startedAtMs }

    fun cancelTransfer(sessionId: String) {
        cancelledSessions.add(sessionId)
        sessionSockets[sessionId]?.forEach { runCatching { it.close() } }
        transfers.computeIfPresent(sessionId) { _, item ->
            if (item.state in listOf(TransferState.connecting, TransferState.waitingApproval, TransferState.transferring, TransferState.verifying)) {
                item.copy(state = TransferState.cancelled, currentMBps = 0.0)
            } else item
        }
        emitTransfers()
    }

    fun clearFinished() {
        val activeStates = setOf(TransferState.connecting, TransferState.waitingApproval, TransferState.transferring, TransferState.verifying)
        transfers.entries.removeIf { it.value.state !in activeStates }
        emitTransfers()
    }

    // MARK: - Probe & Pair

    fun probeEndpoint(host: String, port: Int, timeoutMs: Int = 2500): HelloPayload {
        openSocket(host, port, timeoutMs).use { sock ->
            val out = DataOutputStream(BufferedOutputStream(sock.getOutputStream(), 65536))
            val inp = DataInputStream(BufferedInputStream(sock.getInputStream(), 65536))
            out.write(BeamlineConstants.MAGIC)
            out.writeByte(BeamlineConstants.ROLE_CONTROL.toInt())
            sendControlFrame(out, BeamlineConstants.FRAME_HELLO, makeHello())
            val (type, bytes) = readControlFrame(inp)
            check(type == BeamlineConstants.FRAME_HELLO_ACK) { "Expected HELLO_ACK, got $type" }
            return BeamlineConstants.json.decodeFromString(String(bytes, Charsets.UTF_8))
        }
    }

    fun pairWithPeer(host: String, port: Int, pin: String) {
        openSocket(host, port, 5000).use { sock ->
            val out = DataOutputStream(BufferedOutputStream(sock.getOutputStream(), 65536))
            val inp = DataInputStream(BufferedInputStream(sock.getInputStream(), 65536))
            out.write(BeamlineConstants.MAGIC)
            out.writeByte(BeamlineConstants.ROLE_CONTROL.toInt())
            sendControlFrame(out, BeamlineConstants.FRAME_HELLO, makeHello())
            val (ackType, ackBytes) = readControlFrame(inp)
            check(ackType == BeamlineConstants.FRAME_HELLO_ACK) { "Expected HELLO_ACK" }
            val ack = BeamlineConstants.json.decodeFromString<HelloPayload>(String(ackBytes, Charsets.UTF_8))
            val nonce = ack.authNonce ?: error("Peer did not supply authNonce")
            val proof = BeamlineCrypto.hmacSha256Hex(pin.toByteArray(Charsets.UTF_8), nonce)
            sendControlFrame(
                out,
                BeamlineConstants.FRAME_PAIR_REQUEST,
                PairRequestPayload(
                    deviceId = store.deviceId,
                    deviceName = store.deviceName,
                    deviceModel = store.deviceModel,
                    platform = "android",
                    mode = "pin",
                    proof = proof
                )
            )
            val (resType, resBytes) = readControlFrame(inp)
            check(resType == BeamlineConstants.FRAME_PAIR_RESULT) { "Expected PAIR_RESULT" }
            val res = BeamlineConstants.json.decodeFromString<PairResultPayload>(String(resBytes, Charsets.UTF_8))
            check(res.accepted && res.pairSecret != null) { res.reason ?: "Invalid PIN" }
            store.savePairedPeer(
                PairedPeerRecord(
                    id = ack.deviceId,
                    name = ack.deviceName,
                    model = ack.deviceModel,
                    platform = ack.platform,
                    pairSecretHex = res.pairSecret,
                    pairedAtMs = System.currentTimeMillis()
                )
            )
        }
    }

    // MARK: - Outgoing Transfer (Files & URIs)

    data class OutgoingSource(
        val meta: FileMetadata,
        val openStreamAtOffset: (offset: Long, length: Int) -> ByteArray,
        val computeSha256: () -> String,
        val cleanup: () -> Unit = {}
    )

    data class PendingUriItem(
        val uri: Uri,
        val relativePath: String? = null
    )

    data class InspectedItem(
        val uri: Uri,
        val displayName: String,
        val relativePath: String,
        val size: Long
    )

    fun inspectUris(items: List<PendingUriItem>): List<InspectedItem> {
        val ctx = context ?: return emptyList()
        return items.mapNotNull { entry ->
            val meta = queryUriMeta(ctx, entry.uri) ?: return@mapNotNull null
            val safeName = meta.displayName.replace('/', '_').replace('\\', '_').ifBlank { "file_${System.currentTimeMillis()}" }
            val rel = entry.relativePath?.let { sanitizeRelativePath(it) } ?: safeName
            InspectedItem(
                uri = entry.uri,
                displayName = safeName,
                relativePath = rel,
                size = maxOf(0L, meta.size)
            )
        }
    }

    fun sendFiles(peer: PeerDevice, mode: ConnectionMode, files: List<File>): TransferItem {
        val endpoint = peer.bestEndpoint(mode)
            ?: error(
                when (mode) {
                    ConnectionMode.WIRED_ONLY -> "No wired connection to ${peer.name}. Plug in USB-C cable (ADB or NCM tethering)."
                    ConnectionMode.WIRELESS_ONLY -> "No wireless connection to ${peer.name}."
                    ConnectionMode.AUTO -> "No reachable endpoint for ${peer.name}."
                }
            )
        val sources = files.mapIndexed { idx, f ->
            OutgoingSource(
                meta = FileMetadata(
                    fileId = idx,
                    relativePath = f.name,
                    size = f.length(),
                    mtimeMs = f.lastModified()
                ),
                openStreamAtOffset = { offset, len ->
                    RandomAccessFile(f, "r").use { raf ->
                        raf.seek(offset)
                        val buf = ByteArray(len)
                        raf.readFully(buf)
                        buf
                    }
                },
                computeSha256 = { BeamlineCrypto.sha256Hex(f) }
            )
        }
        return performSend(peer, endpoint, sources)
    }

    fun sendUris(peer: PeerDevice, mode: ConnectionMode, uris: List<Uri>): TransferItem =
        sendPendingItems(peer, mode, uris.map { PendingUriItem(it, null) })

    fun sendPendingItems(peer: PeerDevice, mode: ConnectionMode, items: List<PendingUriItem>): TransferItem {
        val ctx = requireNotNull(context) { "Android context required for content URIs" }
        val endpoint = peer.bestEndpoint(mode)
            ?: error("No matching ${mode.shortLabel} endpoint for ${peer.name}.")
        val cr = ctx.contentResolver
        val stageDir = File(ctx.cacheDir, "beamline_outgoing/${UUID.randomUUID()}").apply { mkdirs() }

        val sources = mutableListOf<OutgoingSource>()
        try {
            items.forEachIndexed { idx, entry ->
                val uri = entry.uri
                val info = queryUriMeta(ctx, uri) ?: return@forEachIndexed
                val safeName = info.displayName.replace('/', '_').replace('\\', '_').ifBlank { "file_$idx" }
                val relPath = entry.relativePath?.let { sanitizeRelativePath(it) } ?: safeName

                // Check whether URI supports reliable random-access FileChannel reads;
                // if size is unknown or provider is non-seekable (Google Photos/Drive/virtual streams),
                // stage once into app cache so parallel lanes & SHA-256 never fail with ESPIPE.
                val needsStage = info.size <= 0L || runCatching {
                    cr.openFileDescriptor(uri, "r")?.use { pfd ->
                        if (pfd.statSize <= 0L) return@runCatching true
                        FileInputStream(pfd.fileDescriptor).channel.use { ch ->
                            val probe = ByteBuffer.allocate(1)
                            ch.read(probe, 0L)
                        }
                        false
                    } ?: true
                }.getOrDefault(true)

                if (needsStage) {
                    val staged = File(stageDir, "${idx}_$safeName")
                    cr.openInputStream(uri)?.use { input ->
                        staged.outputStream().use { output ->
                            input.copyTo(output, 1024 * 1024)
                        }
                    } ?: error("Cannot read $safeName")
                    val meta = FileMetadata(idx, relPath, staged.length(), System.currentTimeMillis())
                    sources.add(
                        OutgoingSource(
                            meta = meta,
                            openStreamAtOffset = { offset, len ->
                                RandomAccessFile(staged, "r").use { raf ->
                                    raf.seek(offset)
                                    val buf = ByteArray(len)
                                    raf.readFully(buf)
                                    buf
                                }
                            },
                            computeSha256 = { BeamlineCrypto.sha256Hex(staged) },
                            cleanup = { runCatching { staged.delete() } }
                        )
                    )
                } else {
                    val meta = FileMetadata(idx, relPath, info.size, System.currentTimeMillis())
                    sources.add(
                        OutgoingSource(
                            meta = meta,
                            openStreamAtOffset = { offset, len ->
                                cr.openFileDescriptor(uri, "r")?.use { pfd ->
                                    FileInputStream(pfd.fileDescriptor).channel.use { ch ->
                                        val buf = ByteBuffer.allocate(len)
                                        var pos = offset
                                        while (buf.hasRemaining()) {
                                            val n = ch.read(buf, pos)
                                            if (n <= 0) break
                                            pos += n
                                        }
                                        if (buf.hasRemaining()) buf.array().copyOf(buf.position()) else buf.array()
                                    }
                                } ?: error("Unable to open $safeName")
                            },
                            computeSha256 = {
                                val md = java.security.MessageDigest.getInstance("SHA-256")
                                cr.openInputStream(uri)?.use { input ->
                                    val b = ByteArray(2 * 1024 * 1024)
                                    while (true) {
                                        val n = input.read(b)
                                        if (n <= 0) break
                                        md.update(b, 0, n)
                                    }
                                } ?: error("Unable to read $safeName")
                                BeamlineCrypto.hexEncode(md.digest())
                            }
                        )
                    )
                }
            }
            check(sources.isNotEmpty()) { "No readable files selected." }
            return performSend(peer, endpoint, sources)
        } finally {
            sources.forEach { it.cleanup() }
            runCatching { stageDir.deleteRecursively() }
        }
    }

    private fun performSend(
        peer: PeerDevice,
        endpoint: PeerEndpoint,
        sources: List<OutgoingSource>
    ): TransferItem {
        val settings = store.settings
        val sessionId = UUID.randomUUID().toString().lowercase()
        val totalBytes = sources.sumOf { it.meta.size }
        val batchName = if (sources.size == 1) sources[0].meta.relativePath.substringAfterLast('/') else "${sources.size} files"
        val chunkSize = if (settings.chunkSizeMB > 0) settings.chunkSizeMB * 1024 * 1024 else endpoint.linkType.recommendedChunkSize
        val lanes = if (settings.parallelLanes > 0) settings.parallelLanes.coerceIn(1, 12) else endpoint.linkType.recommendedLanes
        val encrypt = if (endpoint.linkType.isWired) settings.encryptWired else settings.encryptWireless

        var item = TransferItem(
            id = sessionId,
            direction = TransferDirection.sending,
            peerId = peer.id,
            peerName = peer.name,
            linkType = endpoint.linkType,
            batchName = batchName,
            fileCount = sources.size,
            totalBytes = totalBytes,
            bytesTransferred = 0,
            currentMBps = 0.0,
            averageMBps = 0.0,
            peakMBps = 0.0,
            lanes = lanes,
            encrypted = encrypt,
            state = TransferState.connecting
        )
        transfers[sessionId] = item
        emitTransfers()

        val controlSock = try {
            openSocket(endpoint.host, endpoint.port, 8000).also { registerSocket(sessionId, it) }
        } catch (t: Throwable) {
            markFailed(sessionId, t.message ?: "Connection failed")
            throw t
        }

        try {
            controlSock.use { sock ->
                val out = DataOutputStream(BufferedOutputStream(sock.getOutputStream(), 65536))
                val inp = DataInputStream(BufferedInputStream(sock.getInputStream(), 65536))
                out.write(BeamlineConstants.MAGIC)
                out.writeByte(BeamlineConstants.ROLE_CONTROL.toInt())
                sendControlFrame(out, BeamlineConstants.FRAME_HELLO, makeHello())
                val (ackType, ackBytes) = readControlFrame(inp)
                check(ackType == BeamlineConstants.FRAME_HELLO_ACK) { "Expected HELLO_ACK" }
                val ack = BeamlineConstants.json.decodeFromString<HelloPayload>(String(ackBytes, Charsets.UTF_8))

                if (ack.requiresPairing == true) {
                    val secret = store.pairSecret(ack.deviceId)
                        ?: error("Device requires pairing first. Enter its 6-digit PIN.")
                    val nonce = ack.authNonce ?: error("Missing authNonce")
                    val proof = BeamlineCrypto.hmacSha256Hex(secret, nonce)
                    sendControlFrame(
                        out,
                        BeamlineConstants.FRAME_PAIR_REQUEST,
                        PairRequestPayload(
                            deviceId = store.deviceId,
                            deviceName = store.deviceName,
                            deviceModel = store.deviceModel,
                            platform = "android",
                            mode = "token",
                            proof = proof
                        )
                    )
                    val (prType, prBytes) = readControlFrame(inp)
                    check(prType == BeamlineConstants.FRAME_PAIR_RESULT) { "Expected PAIR_RESULT" }
                    val pr = BeamlineConstants.json.decodeFromString<PairResultPayload>(String(prBytes, Charsets.UTF_8))
                    check(pr.accepted) { pr.reason ?: "Authentication failed" }
                }

                transfers[sessionId] = item.copy(peerId = ack.deviceId, peerName = ack.deviceName, state = TransferState.waitingApproval)
                emitTransfers()

                // 1) Measure live RTT via PING/PONG to auto-tune lanes & chunk size
                var tunedLanes = lanes
                var tunedChunkSize = chunkSize
                val rttMs = measureRttMs(out, inp)
                if (settings.parallelLanes == 0 || settings.chunkSizeMB == 0) {
                    val auto = adaptiveTuning(endpoint.linkType, rttMs)
                    if (settings.parallelLanes == 0) tunedLanes = auto.first
                    if (settings.chunkSizeMB == 0) tunedChunkSize = auto.second
                }

                // 2) Optional tar-style BLB1 bundling for small-file folders
                val peerSupportsBundle = "bundle" in ack.capabilities
                val peerSupportsMerkle = "merkle" in ack.capabilities
                val peerSupportsSkipCrc = "skip-crc" in ack.capabilities
                var sendSources = sources
                var tempBundleFile: File? = null
                var isBundle = false
                if (settings.enableFolderBundling && peerSupportsBundle && BundlePacker.shouldBundle(sources.map { it.meta })) {
                    val bDir = context?.cacheDir ?: store.stagingDir
                    val bFile = File(bDir, "beamline_$sessionId.blb")
                    val bSize = BundlePacker.packSources(sources, bFile)
                    tempBundleFile = bFile
                    sendSources = listOf(
                        OutgoingSource(
                            meta = FileMetadata(0, "bundle_${sessionId.take(8)}.blb", bSize, System.currentTimeMillis()),
                            openStreamAtOffset = { offset, len ->
                                RandomAccessFile(bFile, "r").use { raf ->
                                    raf.seek(offset)
                                    val buf = ByteArray(len)
                                    raf.readFully(buf)
                                    buf
                                }
                            },
                            computeSha256 = { BeamlineCrypto.sha256Hex(bFile) },
                            cleanup = { runCatching { bFile.delete() } }
                        )
                    )
                    isBundle = true
                }
                val effTotalBytes = sendSources.sumOf { it.meta.size }

                val desiredChecksumMode = when {
                    !settings.verifySha256 -> "none"
                    settings.useMerkleVerify && peerSupportsMerkle -> "merkle"
                    else -> "sha256"
                }

                sendControlFrame(
                    out,
                    BeamlineConstants.FRAME_TRANSFER_OFFER,
                    TransferOfferPayload(
                        sessionId = sessionId,
                        senderDeviceId = store.deviceId,
                        senderName = store.deviceName,
                        batchName = batchName,
                        totalBytes = effTotalBytes,
                        chunkSize = tunedChunkSize,
                        parallelLanes = tunedLanes,
                        encrypt = encrypt,
                        verifySha256 = settings.verifySha256,
                        checksumMode = desiredChecksumMode,
                        skipChunkCRC = false,
                        isBundle = isBundle,
                        bundleRootName = if (isBundle) batchName else null,
                        files = sendSources.map { it.meta }
                    )
                )

                val (respType, respBytes) = readControlFrame(inp)
                if (respType == BeamlineConstants.FRAME_ERROR) {
                    tempBundleFile?.delete()
                    val err = BeamlineConstants.json.decodeFromString<ErrorPayload>(String(respBytes, Charsets.UTF_8))
                    error(err.message)
                }
                check(respType == BeamlineConstants.FRAME_TRANSFER_ACCEPT) { "Expected TRANSFER_ACCEPT" }
                val accept = BeamlineConstants.json.decodeFromString<TransferAcceptPayload>(String(respBytes, Charsets.UTF_8))
                if (!accept.accepted || accept.sessionToken == null) {
                    tempBundleFile?.delete()
                    error(accept.reason ?: "Declined by receiver")
                }

                val token = BeamlineCrypto.hexDecode(accept.sessionToken) ?: error("Bad sessionToken")
                val wireSessionId = accept.sessionId
                val negotiatedChunkSize = if (accept.chunkSize > 0) accept.chunkSize else tunedChunkSize
                val negotiatedChecksum = accept.checksumMode ?: if (accept.verifySha256) "sha256" else "none"
                val negotiatedVerify = negotiatedChecksum != "none"
                val useMerkle = negotiatedChecksum == "merkle"
                val gcmKey = if (accept.encrypt) BeamlineCrypto.deriveChunkKey(token) else null
                val resumeMap = accept.resumeState.associate { it.fileId to it.completedRanges }

                data class ChunkJob(val source: OutgoingSource, val chunkIndex: Int, val offset: Long, val length: Int, val attempts: Int = 1)
                val queue = LinkedBlockingQueue<ChunkJob>()
                var alreadyBytes = 0L
                val totalChunkCounts = mutableMapOf<Int, Int>()
                for (src in sendSources) {
                    val totalChunks = if (src.meta.size == 0L) 0 else ((src.meta.size + negotiatedChunkSize - 1) / negotiatedChunkSize).toInt()
                    totalChunkCounts[src.meta.fileId] = totalChunks
                    val missing = ResumeTracker.missingChunkIndices(totalChunks, resumeMap[src.meta.fileId].orEmpty())
                    var missingBytes = 0L
                    for (idx in missing) {
                        val off = idx.toLong() * negotiatedChunkSize.toLong()
                        val len = minOf(negotiatedChunkSize.toLong(), src.meta.size - off).toInt()
                        missingBytes += len
                        queue.add(ChunkJob(src, idx, off, len))
                    }
                    alreadyBytes += (src.meta.size - missingBytes)
                }

                val secondaryEndpoint = if (settings.enableDualLinkStriping) {
                    peer.sortedEndpoints.firstOrNull { it.host != endpoint.host || it.port != endpoint.port }
                } else null
                val actualLanes = accept.lanes.coerceIn(1, maxOf(1, minOf(12, queue.size)))
                val laneSpecs = MutableList(actualLanes) { endpoint to false }
                if (secondaryEndpoint != null && queue.size > 1) {
                    repeat(minOf(2, maxOf(1, actualLanes / 2))) { laneSpecs.add(secondaryEndpoint to true) }
                }

                val outstanding = AtomicInteger(queue.size)
                val transferred = AtomicLong(alreadyBytes)
                val dataStartMs = System.currentTimeMillis()
                val lastEmitMs = AtomicLong(dataStartMs)
                val windowBytes = AtomicLong(0L)
                val windowStartMs = AtomicLong(dataStartMs)
                var emaMBps = 0.0
                var peakMBps = 0.0

                fun reportAdd(bytes: Long) {
                    val totalNow = transferred.addAndGet(bytes)
                    windowBytes.addAndGet(bytes)
                    val now = System.currentTimeMillis()
                    val prev = lastEmitMs.get()
                    if (now - prev >= 150 || totalNow >= effTotalBytes) {
                        if (lastEmitMs.compareAndSet(prev, now)) {
                            val wStart = windowStartMs.getAndSet(now)
                            val wb = windowBytes.getAndSet(0L)
                            val wDt = maxOf(0.05, (now - wStart) / 1000.0)
                            val inst = (wb / (1024.0 * 1024.0)) / wDt
                            emaMBps = if (emaMBps == 0.0) inst else emaMBps * 0.65 + inst * 0.35
                            peakMBps = maxOf(peakMBps, inst)
                            val tDt = maxOf(0.001, (now - dataStartMs) / 1000.0)
                            val avg = ((totalNow - alreadyBytes) / (1024.0 * 1024.0)) / tDt
                            transfers.computeIfPresent(sessionId) { _, cur ->
                                cur.copy(bytesTransferred = minOf(totalNow, effTotalBytes), currentMBps = emaMBps, averageMBps = avg, peakMBps = peakMBps)
                            }
                            emitTransfers()
                        }
                    }
                }

                transfers[sessionId] = item.copy(
                    peerId = ack.deviceId,
                    peerName = ack.deviceName,
                    totalBytes = effTotalBytes,
                    lanes = laneSpecs.size,
                    encrypted = accept.encrypt,
                    bytesTransferred = alreadyBytes,
                    state = TransferState.transferring
                )
                emitTransfers()

                // Inline Merkle digest map (zero extra disk readback!)
                val merkleDigests = ConcurrentHashMap<Int, ConcurrentHashMap<Int, ByteArray>>()
                val hashes = ConcurrentHashMap<Int, String>()
                val hashLatch = CountDownLatch(if (negotiatedVerify && !useMerkle) 1 else 0)
                if (negotiatedVerify && !useMerkle) {
                    ioPool.submit {
                        try {
                            for (src in sendSources) {
                                hashes[src.meta.fileId] = src.computeSha256()
                            }
                        } finally {
                            hashLatch.countDown()
                        }
                    }
                }

                val laneLatch = CountDownLatch(laneSpecs.size)
                val firstErr = AtomicReference<Throwable?>(null)
                val aborted = AtomicBoolean(false)

                for ((laneIdx, spec) in laneSpecs.withIndex()) {
                    val (laneEp, isSecondary) = spec
                    ioPool.submit {
                        try {
                            openSocket(laneEp.host, laneEp.port, if (isSecondary) 3000 else 8000).use { laneSock ->
                                registerSocket(sessionId, laneSock)
                                val lOut = DataOutputStream(BufferedOutputStream(laneSock.getOutputStream(), 1024 * 1024))
                                val lInp = DataInputStream(BufferedInputStream(laneSock.getInputStream(), 65536))
                                val mac = BeamlineCrypto.hmacSha256(token, "$wireSessionId:$laneIdx".toByteArray(Charsets.UTF_8))
                                lOut.write(BeamlineConstants.MAGIC)
                                lOut.writeByte(BeamlineConstants.ROLE_DATA_LANE.toInt())
                                lOut.write(wireSessionId.toByteArray(Charsets.US_ASCII))
                                lOut.writeShort(laneIdx)
                                lOut.write(mac)
                                lOut.flush()
                                check(lInp.readUnsignedByte() == 1) { "Data lane $laneIdx rejected" }

                                val ackSem = Semaphore(BeamlineConstants.IN_FLIGHT_PER_LANE)
                                val inFlight = ConcurrentHashMap<Long, ChunkJob>()
                                val ackErr = AtomicReference<Throwable?>(null)
                                val ackDone = CountDownLatch(1)

                                ioPool.submit {
                                    try {
                                        while (true) {
                                            val ft = lInp.readByte()
                                            if (ft == BeamlineConstants.DATA_LANE_DONE_ACK) break
                                            check(ft == BeamlineConstants.DATA_CHUNK_ACK) { "Unexpected ack frame $ft" }
                                            val fid = lInp.readInt()
                                            val cidx = lInp.readInt()
                                            val status = lInp.readUnsignedByte()
                                            val key = (fid.toLong() shl 32) or (cidx.toLong() and 0xFFFFFFFFL)
                                            val job = inFlight.remove(key)
                                            if (status == 0) {
                                                if (job != null) reportAdd(job.length.toLong())
                                                outstanding.decrementAndGet()
                                            } else if (status == 1 && job != null && job.attempts < 3) {
                                                queue.add(job.copy(attempts = job.attempts + 1))
                                            } else {
                                                aborted.set(true)
                                                error("Receiver chunk error $status on $fid:$cidx")
                                            }
                                            ackSem.release()
                                        }
                                    } catch (t: Throwable) {
                                        if (isSecondary) {
                                            inFlight.values.forEach { queue.add(it) }
                                            inFlight.clear()
                                        } else {
                                            ackErr.compareAndSet(null, t)
                                            aborted.set(true)
                                        }
                                        ackSem.release(BeamlineConstants.IN_FLIGHT_PER_LANE)
                                    } finally {
                                        ackDone.countDown()
                                    }
                                }

                                while (!aborted.get() && !cancelledSessions.contains(sessionId)) {
                                    val job = queue.poll(50, TimeUnit.MILLISECONDS)
                                    if (job == null) {
                                        if (outstanding.get() <= 0) break
                                        continue
                                    }
                                    ackSem.acquire()
                                    ackErr.get()?.let {
                                        queue.add(job)
                                        throw it
                                    }
                                    val pt = job.source.openStreamAtOffset(job.offset, job.length)
                                    if (useMerkle) {
                                        merkleDigests
                                            .computeIfAbsent(job.source.meta.fileId) { ConcurrentHashMap() }[job.chunkIndex] =
                                            BeamlineCrypto.sha256Raw(pt)
                                    }
                                    val crc = if (gcmKey != null || accept.skipChunkCRC == true) 0L else BeamlineCrypto.crc32(pt)
                                    val wire = if (gcmKey != null) {
                                        BeamlineCrypto.sealChunk(pt, gcmKey, job.source.meta.fileId, job.chunkIndex, job.offset)
                                    } else pt
                                    val key = (job.source.meta.fileId.toLong() shl 32) or (job.chunkIndex.toLong() and 0xFFFFFFFFL)
                                    inFlight[key] = job
                                    try {
                                        lOut.writeByte(BeamlineConstants.DATA_CHUNK.toInt())
                                        lOut.writeInt(job.source.meta.fileId)
                                        lOut.writeInt(job.chunkIndex)
                                        lOut.writeLong(job.offset)
                                        lOut.writeInt(pt.size)
                                        lOut.writeInt(wire.size)
                                        lOut.writeInt(crc.toInt())
                                        lOut.write(wire)
                                        lOut.flush()
                                    } catch (t: Throwable) {
                                        if (isSecondary) {
                                            inFlight.remove(key)
                                            queue.add(job)
                                        }
                                        throw t
                                    }
                                }
                                lOut.writeByte(BeamlineConstants.DATA_LANE_DONE.toInt())
                                lOut.flush()
                                ackDone.await(30, TimeUnit.SECONDS)
                                ackErr.get()?.let { throw it }
                            }
                        } catch (t: Throwable) {
                            if (!isSecondary) {
                                firstErr.compareAndSet(null, t)
                                aborted.set(true)
                            }
                        } finally {
                            laneLatch.countDown()
                        }
                    }
                }

                laneLatch.await()
                if (cancelledSessions.contains(sessionId)) error("Transfer cancelled")
                firstErr.get()?.let { throw it }

                transfers.computeIfPresent(sessionId) { _, cur -> cur.copy(state = TransferState.verifying) }
                emitTransfers()

                if (negotiatedVerify) {
                    if (useMerkle) {
                        for (src in sendSources) {
                            val totalC = totalChunkCounts[src.meta.fileId] ?: 0
                            val fileMap = merkleDigests[src.meta.fileId]
                            val digest = if (totalC == 0) {
                                BeamlineCrypto.merkleRootHex(emptyList())
                            } else if (fileMap != null && fileMap.size >= totalC) {
                                val ordered = (0 until totalC).mapNotNull { fileMap[it] }
                                if (ordered.size == totalC) BeamlineCrypto.merkleRootHex(ordered)
                                else src.computeSha256()
                            } else src.computeSha256()
                            sendControlFrame(out, BeamlineConstants.FRAME_FILE_HASH, FileHashPayload(wireSessionId, src.meta.fileId, digest))
                        }
                    } else {
                        hashLatch.await()
                        for (src in sendSources) {
                            val digest = hashes[src.meta.fileId] ?: continue
                            sendControlFrame(out, BeamlineConstants.FRAME_FILE_HASH, FileHashPayload(wireSessionId, src.meta.fileId, digest))
                        }
                    }
                }
                tempBundleFile?.delete()

                var completed: SessionCompletePayload? = null
                while (completed == null) {
                    val (t, b) = readControlFrame(inp)
                    when (t) {
                        BeamlineConstants.FRAME_FILE_VERIFIED -> {
                            val fv = BeamlineConstants.json.decodeFromString<FileVerifiedPayload>(String(b, Charsets.UTF_8))
                            if (!fv.ok) error(fv.error ?: "Verification failed")
                        }
                        BeamlineConstants.FRAME_SESSION_COMPLETE -> {
                            completed = BeamlineConstants.json.decodeFromString(String(b, Charsets.UTF_8))
                        }
                        BeamlineConstants.FRAME_TRANSFER_CANCEL -> error("Cancelled by receiver")
                        BeamlineConstants.FRAME_ERROR -> {
                            val e = BeamlineConstants.json.decodeFromString<ErrorPayload>(String(b, Charsets.UTF_8))
                            error(e.message)
                        }
                        else -> Unit
                    }
                }

                val elapsed = maxOf(0.001, (System.currentTimeMillis() - dataStartMs) / 1000.0)
                val avgMBps = maxOf(completed.averageMBps, ((totalBytes - alreadyBytes) / (1024.0 * 1024.0)) / elapsed)
                val finalItem = finishSuccess(sessionId, totalBytes, avgMBps, completed.savedPaths)
                onSpeedRecorded?.invoke(ack.deviceId, endpoint.linkType, avgMBps)
                return finalItem
            }
        } catch (t: Throwable) {
            if (cancelledSessions.contains(sessionId)) {
                transfers.computeIfPresent(sessionId) { _, cur -> cur.copy(state = TransferState.cancelled, currentMBps = 0.0) }
                emitTransfers()
            } else {
                markFailed(sessionId, t.message ?: "Transfer failed")
            }
            throw t
        } finally {
            sessionSockets.remove(sessionId)
        }
    }

    // MARK: - Benchmark

    fun runBenchmark(peer: PeerDevice, mode: ConnectionMode, durationMs: Long = 4000L): BenchmarkReport {
        val endpoint = peer.bestEndpoint(mode) ?: error("No matching endpoint for ${mode.label}")
        val sessionId = UUID.randomUUID().toString().lowercase()
        val laneCount = if (store.settings.parallelLanes > 0) store.settings.parallelLanes else endpoint.linkType.recommendedLanes
        val chunkSize = endpoint.linkType.recommendedChunkSize

        openSocket(endpoint.host, endpoint.port, 6000).use { sock ->
            val out = DataOutputStream(BufferedOutputStream(sock.getOutputStream(), 65536))
            val inp = DataInputStream(BufferedInputStream(sock.getInputStream(), 65536))
            out.write(BeamlineConstants.MAGIC)
            out.writeByte(BeamlineConstants.ROLE_CONTROL.toInt())
            sendControlFrame(out, BeamlineConstants.FRAME_HELLO, makeHello())
            val (ackType, ackBytes) = readControlFrame(inp)
            check(ackType == BeamlineConstants.FRAME_HELLO_ACK) { "Expected HELLO_ACK" }
            val ack = BeamlineConstants.json.decodeFromString<HelloPayload>(String(ackBytes, Charsets.UTF_8))

            sendControlFrame(
                out,
                BeamlineConstants.FRAME_BENCHMARK_START,
                BenchmarkStartPayload(sessionId, store.deviceId, store.deviceName, 0, durationMs, laneCount, chunkSize)
            )
            val (rType, rBytes) = readControlFrame(inp)
            check(rType == BeamlineConstants.FRAME_BENCHMARK_READY) { "Expected BENCHMARK_READY" }
            val ready = BeamlineConstants.json.decodeFromString<BenchmarkReadyPayload>(String(rBytes, Charsets.UTF_8))
            val token = BeamlineCrypto.hexDecode(ready.sessionToken) ?: error("Bad benchmark token")
            val synthetic = ByteArray(chunkSize) { 0x5A }
            val deadline = System.currentTimeMillis() + durationMs
            val latch = CountDownLatch(maxOf(1, ready.lanes))
            val err = AtomicReference<Throwable?>(null)

            for (laneIdx in 0 until maxOf(1, ready.lanes)) {
                ioPool.submit {
                    try {
                        openSocket(endpoint.host, endpoint.port, 6000).use { ls ->
                            val lOut = DataOutputStream(BufferedOutputStream(ls.getOutputStream(), 1024 * 1024))
                            val lInp = DataInputStream(BufferedInputStream(ls.getInputStream(), 1024))
                            val mac = BeamlineCrypto.hmacSha256(token, "$sessionId:$laneIdx".toByteArray(Charsets.UTF_8))
                            lOut.write(BeamlineConstants.MAGIC)
                            lOut.writeByte(BeamlineConstants.ROLE_DATA_LANE.toInt())
                            lOut.write(sessionId.toByteArray(Charsets.US_ASCII))
                            lOut.writeShort(laneIdx)
                            lOut.write(mac)
                            lOut.flush()
                            check(lInp.readUnsignedByte() == 1) { "Benchmark lane rejected" }
                            var seq = 0
                            while (System.currentTimeMillis() < deadline) {
                                lOut.writeByte(BeamlineConstants.DATA_BENCHMARK_BURST.toInt())
                                lOut.writeInt(seq++)
                                lOut.writeInt(synthetic.size)
                                lOut.write(synthetic)
                            }
                            lOut.writeByte(BeamlineConstants.DATA_LANE_DONE.toInt())
                            lOut.flush()
                            lInp.readUnsignedByte()
                        }
                    } catch (t: Throwable) {
                        err.compareAndSet(null, t)
                    } finally {
                        latch.countDown()
                    }
                }
            }
            latch.await()
            err.get()?.let { throw it }

            val (resType, resBytes) = readControlFrame(inp)
            check(resType == BeamlineConstants.FRAME_BENCHMARK_RESULT) { "Expected BENCHMARK_RESULT" }
            val res = BeamlineConstants.json.decodeFromString<BenchmarkResultPayload>(String(resBytes, Charsets.UTF_8))
            onSpeedRecorded?.invoke(ack.deviceId, endpoint.linkType, res.averageMBps)
            return BenchmarkReport(
                peerName = ack.deviceName.ifBlank { peer.name },
                linkType = endpoint.linkType,
                bytesTransferred = res.bytesReceived,
                elapsedMs = res.elapsedMs,
                megabytesPerSec = res.averageMBps,
                gigabitsPerSec = BeamlineFormat.gbps(res.averageMBps),
                lanes = ready.lanes
            )
        }
    }

    // MARK: - Incoming Server Connections

    private fun handleIncomingConnection(sock: Socket) {
        try {
            val inp = DataInputStream(BufferedInputStream(sock.getInputStream(), 1024 * 1024))
            val out = DataOutputStream(BufferedOutputStream(sock.getOutputStream(), 65536))
            val magic = ByteArray(4)
            inp.readFully(magic)
            if (!magic.contentEquals(BeamlineConstants.MAGIC)) {
                sock.close(); return
            }
            when (inp.readByte()) {
                BeamlineConstants.ROLE_CONTROL -> handleIncomingControl(sock, inp, out)
                BeamlineConstants.ROLE_DATA_LANE -> handleIncomingDataLane(sock, inp, out)
                else -> sock.close()
            }
        } catch (t: Throwable) {
            if (t !is java.io.EOFException && t !is java.net.SocketException) {
                System.err.println("Beamline server connection error: ${t::class.simpleName}: ${t.message}")
            }
            runCatching { sock.close() }
        }
    }

    private fun handleIncomingControl(sock: Socket, inp: DataInputStream, out: DataOutputStream) {
        val remoteHost = sock.inetAddress?.hostAddress.orEmpty()
        val linkType = NetworkInspector.inferLinkTypeForRemoteHost(remoteHost)
        val authNonce = BeamlineCrypto.randomHex(16)
        var authenticated = false
        var remoteHello: HelloPayload? = null

        sock.use {
            while (true) {
                val (type, data) = readControlFrame(inp)
                val body = String(data, Charsets.UTF_8)
                when (type) {
                    BeamlineConstants.FRAME_HELLO -> {
                        val hello = BeamlineConstants.json.decodeFromString<HelloPayload>(body)
                        remoteHello = hello
                        val reqPair = store.settings.requirePairingPin && !authenticated
                        sendControlFrame(
                            out,
                            BeamlineConstants.FRAME_HELLO_ACK,
                            makeHello(authNonce, reqPair, store.isTrusted(hello.deviceId))
                        )
                    }
                    BeamlineConstants.FRAME_PAIR_REQUEST -> {
                        val req = BeamlineConstants.json.decodeFromString<PairRequestPayload>(body)
                        val ok: Boolean
                        var issuedSecret: String? = null
                        if (req.mode == "pin") {
                            val expected = BeamlineCrypto.hmacSha256Hex(store.pairingPin.toByteArray(Charsets.UTF_8), authNonce)
                            ok = BeamlineCrypto.constantTimeEqual(expected.toByteArray(), req.proof.toByteArray())
                            if (ok) {
                                issuedSecret = BeamlineCrypto.randomHex(32)
                                store.savePairedPeer(
                                    PairedPeerRecord(req.deviceId, req.deviceName, req.deviceModel, req.platform, issuedSecret, System.currentTimeMillis())
                                )
                                authenticated = true
                            }
                        } else if (req.mode == "token") {
                            val saved = store.pairSecret(req.deviceId)
                            ok = saved != null && BeamlineCrypto.constantTimeEqual(
                                BeamlineCrypto.hmacSha256Hex(saved, authNonce).toByteArray(),
                                req.proof.toByteArray()
                            )
                            authenticated = ok
                        } else ok = false
                        sendControlFrame(
                            out,
                            BeamlineConstants.FRAME_PAIR_RESULT,
                            PairResultPayload(ok, if (ok) null else "Invalid PIN or unknown peer", issuedSecret)
                        )
                    }
                    BeamlineConstants.FRAME_PING -> {
                        val ping = BeamlineConstants.json.decodeFromString<PingPongPayload>(body)
                        sendControlFrame(out, BeamlineConstants.FRAME_PONG, ping)
                    }
                    BeamlineConstants.FRAME_BENCHMARK_START -> {
                        val req = BeamlineConstants.json.decodeFromString<BenchmarkStartPayload>(body)
                        handleBenchmarkSession(req, out)
                    }
                    BeamlineConstants.FRAME_TRANSFER_OFFER -> {
                        val offer = BeamlineConstants.json.decodeFromString<TransferOfferPayload>(body)
                        if (store.settings.requirePairingPin && !authenticated) {
                            sendControlFrame(
                                out,
                                BeamlineConstants.FRAME_TRANSFER_ACCEPT,
                                TransferAcceptPayload(offer.sessionId, false, "Pairing required", null, 0, offer.chunkSize, offer.encrypt, offer.verifySha256, resumeState = emptyList())
                            )
                        } else {
                            handleIncomingTransfer(offer, sock, inp, out, remoteHello, linkType)
                        }
                    }
                    BeamlineConstants.FRAME_TRANSFER_CANCEL -> {
                        val c = BeamlineConstants.json.decodeFromString<TransferCancelPayload>(body)
                        cancelTransfer(c.sessionId)
                    }
                    else -> Unit
                }
            }
        }
    }

    private fun handleBenchmarkSession(req: BenchmarkStartPayload, out: DataOutputStream) {
        val token = BeamlineCrypto.randomBytes(32)
        val ctx = BenchmarkSession(req.sessionId, token, maxOf(1, req.parallelLanes))
        benchmarkSessions[req.sessionId] = ctx
        try {
            sendControlFrame(
                out,
                BeamlineConstants.FRAME_BENCHMARK_READY,
                BenchmarkReadyPayload(req.sessionId, BeamlineCrypto.hexEncode(token), true, ctx.expectedLanes)
            )
            ctx.doneLatch.await(maxOf(20_000L, req.durationMs + 25_000L), TimeUnit.MILLISECONDS)
            val bytes = ctx.bytes.get()
            val now = System.currentTimeMillis()
            val start = ctx.startMs.get().let { if (it > 0L) it else now }
            val end = maxOf(ctx.endMs.get(), now)
            val ms = maxOf(1L, end - start)
            val avgMBps = (bytes / (1024.0 * 1024.0)) / (ms / 1000.0)
            sendControlFrame(out, BeamlineConstants.FRAME_BENCHMARK_RESULT, BenchmarkResultPayload(req.sessionId, bytes, ms, avgMBps))
        } finally {
            benchmarkSessions.remove(req.sessionId)
        }
    }

    private fun handleIncomingTransfer(
        offer: TransferOfferPayload,
        controlSock: Socket,
        inp: DataInputStream,
        out: DataOutputStream,
        remoteHello: HelloPayload?,
        linkType: LinkType
    ) {
        val trusted = store.isTrusted(offer.senderDeviceId)
        val accepted = if (store.settings.autoAcceptTrusted || trusted || onIncomingPrompt == null) {
            true
        } else {
            val latch = CountDownLatch(1)
            val choice = AtomicBoolean(false)
            onIncomingPrompt.invoke(
                IncomingTransferPrompt(
                    sessionId = offer.sessionId,
                    senderName = offer.senderName,
                    batchName = offer.batchName,
                    fileCount = offer.files.size,
                    totalBytes = offer.totalBytes,
                    linkType = linkType,
                    encrypted = offer.encrypt
                ) { ok ->
                    choice.set(ok)
                    latch.countDown()
                }
            )
            latch.await(60, TimeUnit.SECONDS)
            choice.get()
        }

        if (!accepted) {
            sendControlFrame(
                out,
                BeamlineConstants.FRAME_TRANSFER_ACCEPT,
                TransferAcceptPayload(offer.sessionId, false, "Declined by user", null, 0, offer.chunkSize, offer.encrypt, offer.verifySha256, resumeState = emptyList())
            )
            return
        }

        val token = BeamlineCrypto.randomBytes(32)
        val fp = ResumeTracker.fingerprint(offer.senderDeviceId, offer.files, offer.chunkSize)
        val resume = ResumeTracker(store.stagingDir, fp, offer.sessionId, offer.chunkSize)
        val sid = resume.effectiveSessionId
        val resumeStates = resume.resumeFileStates(offer.files)
        val stagingFolder = File(store.stagingDir, sid).apply { mkdirs() }

        var alreadyBytes = 0L
        for (f in offer.files) {
            val totalChunks = if (f.size == 0L) 0 else ((f.size + offer.chunkSize - 1) / offer.chunkSize).toInt()
            val missing = ResumeTracker.missingChunkIndices(
                totalChunks,
                resumeStates.firstOrNull { it.fileId == f.fileId }?.completedRanges.orEmpty()
            )
            val missingBytes = missing.sumOf { idx ->
                val off = idx.toLong() * offer.chunkSize
                minOf(offer.chunkSize.toLong(), f.size - off)
            }
            alreadyBytes += (f.size - missingBytes)
        }

        val startedMs = System.currentTimeMillis()
        transfers[sid] = TransferItem(
            id = sid,
            direction = TransferDirection.receiving,
            peerId = offer.senderDeviceId,
            peerName = offer.senderName.ifBlank { remoteHello?.deviceName ?: "Peer" },
            linkType = linkType,
            batchName = offer.batchName,
            fileCount = offer.files.size,
            totalBytes = offer.totalBytes,
            bytesTransferred = alreadyBytes,
            currentMBps = 0.0,
            averageMBps = 0.0,
            peakMBps = 0.0,
            lanes = maxOf(1, offer.parallelLanes),
            encrypted = offer.encrypt,
            state = TransferState.transferring
        )
        emitTransfers()
        registerSocket(sid, controlSock)

        val gcmKey = if (offer.encrypt) BeamlineCrypto.deriveChunkKey(token) else null
        val negotiatedChecksum = offer.checksumMode ?: if (offer.verifySha256) "sha256" else "none"
        val useMerkle = negotiatedChecksum == "merkle"
        val skipCrc = (offer.skipChunkCRC == true) && !offer.encrypt && !useMerkle
        val isBundle = offer.isBundle == true
        val ctx = IncomingSession(
            context = context,
            useDirectMediaStore = (!isBundle && context != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && alreadyBytes == 0L),
            sessionId = sid,
            token = token,
            files = offer.files.associateBy { it.fileId },
            stagingFolder = stagingFolder,
            gcmKey = gcmKey,
            useMerkle = useMerkle,
            skipCrc = skipCrc,
            resume = resume,
            totalBytes = offer.totalBytes,
            initialBytes = alreadyBytes,
            startMs = startedMs
        ) { cur, inst, avg, peak ->
            transfers.computeIfPresent(sid) { _, item ->
                item.copy(bytesTransferred = minOf(cur, offer.totalBytes), currentMBps = inst, averageMBps = avg, peakMBps = peak)
            }
            emitTransfers()
        }
        incomingSessions[sid] = ctx

        try {
            sendControlFrame(
                out,
                BeamlineConstants.FRAME_TRANSFER_ACCEPT,
                TransferAcceptPayload(
                    sessionId = sid,
                    accepted = true,
                    reason = null,
                    sessionToken = BeamlineCrypto.hexEncode(token),
                    lanes = maxOf(1, offer.parallelLanes),
                    chunkSize = offer.chunkSize,
                    encrypt = offer.encrypt,
                    verifySha256 = offer.verifySha256,
                    checksumMode = negotiatedChecksum,
                    skipChunkCRC = skipCrc,
                    resumeState = resumeStates
                )
            )

            val expectedHashes = mutableMapOf<Int, String>()
            val verified = mutableSetOf<Int>()
            val savedPaths = mutableListOf<String>()
            val savedUris = mutableListOf<String>()

            fun commitReady() {
                for (f in offer.files) {
                    if (f.fileId in verified) continue
                    val totalChunks = if (f.size == 0L) 0 else ((f.size + offer.chunkSize - 1) / offer.chunkSize).toInt()
                    if (!resume.isComplete(f.fileId, totalChunks)) continue
                    if (offer.verifySha256 && expectedHashes[f.fileId] == null) continue

                    ctx.closeFile(f.fileId)
                    transfers.computeIfPresent(sid) { _, cur -> cur.copy(state = TransferState.verifying) }
                    emitTransfers()

                    val inlineMerkleRoot = if (offer.verifySha256 && useMerkle) {
                        if (totalChunks == 0) BeamlineCrypto.merkleRootHex(emptyList())
                        else ctx.merkleRootHex(f.fileId, totalChunks)
                    } else null

                    val directTarget = ctx.directMediaTarget(f.fileId)
                    val appCtx = context
                    val savedPath: String?
                    var savedUriStr: String? = null
                    if (directTarget != null && appCtx != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        // Direct MediaStore write already landed in Downloads/Beamline (zero double copy!).
                        val ok = if (offer.verifySha256) {
                            val expected = expectedHashes[f.fileId]!!
                            val actual = inlineMerkleRoot ?: sha256OfUri(appCtx, directTarget.uri)
                            actual != null && actual.equals(expected, ignoreCase = true)
                        } else true
                        if (!ok) {
                            runCatching { appCtx.contentResolver.delete(directTarget.uri, null, null) }
                            savedPath = null
                        } else {
                            val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                            appCtx.contentResolver.update(directTarget.uri, done, null, null)
                            val actualName = queryUriMeta(appCtx, directTarget.uri)?.displayName
                            savedPath = if (!actualName.isNullOrBlank()) "Download/Beamline/$actualName" else directTarget.displayPath
                            savedUriStr = directTarget.uri.toString()
                            ctx.markDirectCommitted(f.fileId)
                        }
                    } else if (isBundle) {
                        val part = File(stagingFolder, "${f.fileId}.part")
                        val ok = if (offer.verifySha256) {
                            val expected = expectedHashes[f.fileId]!!
                            val actual = inlineMerkleRoot ?: BeamlineCrypto.sha256Hex(part)
                            actual.equals(expected, ignoreCase = true)
                        } else true
                        if (!ok) {
                            savedPath = null
                        } else {
                            val fallbackRoot = if (appCtx != null) File(appCtx.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "Beamline")
                            else File(store.stagingDir.parentFile, "received")
                            val (paths, uris) = BundlePacker.unpackToDestination(appCtx, part, fallbackRoot)
                            part.delete()
                            savedPaths.addAll(paths)
                            savedUris.addAll(uris)
                            savedPath = paths.firstOrNull() ?: "Download/Beamline"
                            savedUriStr = null // already added all uris
                        }
                    } else {
                        val part = File(stagingFolder, "${f.fileId}.part")
                        if (f.size == 0L && !part.exists()) part.createNewFile()
                        if (offer.verifySha256 && inlineMerkleRoot != null) {
                            if (!inlineMerkleRoot.equals(expectedHashes[f.fileId]!!, ignoreCase = true)) {
                                savedPath = null
                            } else {
                                val published = publishAndVerifyReceivedFile(part, f.relativePath, null)
                                savedPath = published?.first
                                savedUriStr = published?.second
                            }
                        } else {
                            val published = publishAndVerifyReceivedFile(
                                partFile = part,
                                rawRelativePath = f.relativePath,
                                expectedSha256 = if (offer.verifySha256) expectedHashes[f.fileId] else null
                            )
                            savedPath = published?.first
                            savedUriStr = published?.second
                        }
                        part.delete()
                    }
                    if (savedPath == null) {
                        sendControlFrame(out, BeamlineConstants.FRAME_FILE_VERIFIED, FileVerifiedPayload(sid, f.fileId, false, null, "${if (useMerkle) "Merkle" else "SHA-256"} mismatch on ${f.relativePath}"))
                        error("Integrity mismatch on ${f.relativePath}")
                    }
                    if (!isBundle) {
                        savedPaths.add(savedPath)
                        if (savedUriStr != null) savedUris.add(savedUriStr)
                    }
                    verified.add(f.fileId)
                    sendControlFrame(out, BeamlineConstants.FRAME_FILE_VERIFIED, FileVerifiedPayload(sid, f.fileId, true, savedPath, null))
                }
            }

            if (!offer.verifySha256) commitReady()

            while (verified.size < offer.files.size) {
                if (cancelledSessions.contains(sid)) {
                    transfers.computeIfPresent(sid) { _, cur -> cur.copy(state = TransferState.cancelled) }
                    emitTransfers()
                    return
                }
                if (!offer.verifySha256) {
                    commitReady()
                    if (verified.size == offer.files.size) break
                    Thread.sleep(50)
                    continue
                }
                val (cType, cBytes) = readControlFrame(inp)
                when (cType) {
                    BeamlineConstants.FRAME_FILE_HASH -> {
                        val fh = BeamlineConstants.json.decodeFromString<FileHashPayload>(String(cBytes, Charsets.UTF_8))
                        expectedHashes[fh.fileId] = fh.sha256
                        commitReady()
                    }
                    BeamlineConstants.FRAME_TRANSFER_CANCEL -> {
                        cancelTransfer(sid)
                        return
                    }
                    else -> Unit
                }
            }

            resume.deleteSidecar()
            stagingFolder.deleteRecursively()

            val elapsedMs = maxOf(1L, System.currentTimeMillis() - startedMs)
            val avgMBps = ((offer.totalBytes - alreadyBytes) / (1024.0 * 1024.0)) / (elapsedMs / 1000.0)
            sendControlFrame(
                out,
                BeamlineConstants.FRAME_SESSION_COMPLETE,
                SessionCompletePayload(sid, true, offer.totalBytes, elapsedMs, avgMBps, savedPaths)
            )
            finishSuccess(sid, offer.totalBytes, avgMBps, savedPaths, savedUris)
            onSpeedRecorded?.invoke(offer.senderDeviceId, linkType, avgMBps)
        } finally {
            ctx.closeAll()
            ctx.cleanupUncommittedDirectTargets()
            resume.flush()
            incomingSessions.remove(sid)
            sessionSockets.remove(sid)
        }
    }

    private fun handleIncomingDataLane(sock: Socket, inp: DataInputStream, out: DataOutputStream) {
        sock.use {
            val sidBytes = ByteArray(36)
            inp.readFully(sidBytes)
            val sid = String(sidBytes, Charsets.US_ASCII)
            val laneIdx = inp.readUnsignedShort()
            val mac = ByteArray(32)
            inp.readFully(mac)

            val bench = benchmarkSessions[sid]
            if (bench != null) {
                val expected = BeamlineCrypto.hmacSha256(bench.token, "$sid:$laneIdx".toByteArray(Charsets.UTF_8))
                if (!BeamlineCrypto.constantTimeEqual(expected, mac)) {
                    out.writeByte(0); out.flush(); return
                }
                out.writeByte(1); out.flush()
                bench.startMs.compareAndSet(0L, System.currentTimeMillis())
                val scratch = ByteArray(256 * 1024)
                try {
                    while (true) {
                        val ft = inp.readByte()
                        if (ft == BeamlineConstants.DATA_LANE_DONE) {
                            out.writeByte(BeamlineConstants.DATA_LANE_DONE_ACK.toInt())
                            out.flush()
                            break
                        }
                        if (ft != BeamlineConstants.DATA_BENCHMARK_BURST) break
                        inp.readInt() // seq
                        val len = inp.readInt()
                        if (len > BeamlineConstants.MAX_CHUNK_PAYLOAD_BYTES) break
                        var rem = len
                        while (rem > 0) {
                            val r = inp.read(scratch, 0, minOf(rem, scratch.size))
                            if (r <= 0) break
                            rem -= r
                        }
                        bench.bytes.addAndGet(len.toLong())
                    }
                } finally {
                    bench.endMs.set(System.currentTimeMillis())
                    if (bench.finishedLanes.incrementAndGet() >= bench.expectedLanes) {
                        bench.doneLatch.countDown()
                    }
                }
                return
            }

            val ctx = incomingSessions[sid] ?: run {
                out.writeByte(0); out.flush(); return
            }
            val expected = BeamlineCrypto.hmacSha256(ctx.token, "$sid:$laneIdx".toByteArray(Charsets.UTF_8))
            if (!BeamlineCrypto.constantTimeEqual(expected, mac)) {
                out.writeByte(0); out.flush(); return
            }
            registerSocket(sid, sock)
            out.writeByte(1); out.flush()

            var wireBuf = ByteArray(0)
            var plainBuf = ByteArray(0)
            while (!cancelledSessions.contains(sid)) {
                val ft = inp.readByte()
                if (ft == BeamlineConstants.DATA_LANE_DONE) {
                    ctx.resume.flush()
                    out.writeByte(BeamlineConstants.DATA_LANE_DONE_ACK.toInt())
                    out.flush()
                    break
                }
                if (ft != BeamlineConstants.DATA_CHUNK) error("Unexpected data frame $ft")
                val fileId = inp.readInt()
                val chunkIdx = inp.readInt()
                val offset = inp.readLong()
                val plaintextLen = inp.readInt()
                val wireLen = inp.readInt()
                val expectedCrc = inp.readInt().toLong() and 0xFFFFFFFFL
                require(wireLen in 0..BeamlineConstants.MAX_CHUNK_PAYLOAD_BYTES) { "Invalid wireLen $wireLen" }
                if (wireBuf.size < wireLen) {
                    wireBuf = ByteArray(wireLen)
                }
                inp.readFully(wireBuf, 0, wireLen)

                var status = 0
                val pt: ByteArray?
                val ptLen: Int
                val skipCrc: Boolean
                if (ctx.gcmKey != null) {
                    // Zero-allocation AES-256-GCM decrypt directly into reused plainBuf.
                    // GCM's 128-bit GHASH auth tag strictly supersedes CRC32.
                    if (plainBuf.size < plaintextLen) {
                        plainBuf = ByteArray(plaintextLen)
                    }
                    ptLen = try {
                        BeamlineCrypto.openChunkInto(wireBuf, wireLen, plainBuf, ctx.gcmKey, fileId, chunkIdx, offset, plaintextLen)
                    } catch (_: Throwable) {
                        status = 1; -1
                    }
                    pt = if (ptLen >= 0) plainBuf else null
                    skipCrc = true
                } else {
                    pt = wireBuf
                    ptLen = wireLen
                    skipCrc = false
                }

                if (pt != null) {
                    val crcOk = skipCrc || ctx.skipCrc || (BeamlineCrypto.crc32(pt, 0, ptLen) == expectedCrc)
                    if (ptLen != plaintextLen || !crcOk) {
                        status = 1
                    } else {
                        try {
                            if (ctx.useMerkle) {
                                ctx.recordMerkleChunk(fileId, chunkIdx, BeamlineCrypto.sha256Raw(pt, 0, ptLen))
                            }
                            val ch = ctx.channelFor(fileId)
                            val buf = ByteBuffer.wrap(pt, 0, ptLen)
                            var pos = offset
                            while (buf.hasRemaining()) {
                                pos += ch.write(buf, pos)
                            }
                            ctx.resume.markCompleted(fileId, chunkIdx)
                            ctx.addBytes(ptLen.toLong())
                        } catch (_: Throwable) {
                            status = 2
                        }
                    }
                }
                out.writeByte(BeamlineConstants.DATA_CHUNK_ACK.toInt())
                out.writeInt(fileId)
                out.writeInt(chunkIdx)
                out.writeByte(status)
                out.flush()
            }
        }
    }

    // MARK: - Storage Commit (Downloads/Beamline via MediaStore on Android 10+, single-pass SHA-256!)

    private fun publishAndVerifyReceivedFile(
        partFile: File,
        rawRelativePath: String,
        expectedSha256: String?
    ): Pair<String, String?>? {
        val safeRel = sanitizeRelativePath(rawRelativePath)
        val fileName = safeRel.substringAfterLast('/')
        val subFolder = safeRel.substringBeforeLast('/', missingDelimiterValue = "")
        val md = if (expectedSha256 != null) java.security.MessageDigest.getInstance("SHA-256") else null
        val copyBuf = ByteArray(2 * 1024 * 1024)

        val ctx = context
        if (ctx != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val relDir = if (subFolder.isEmpty()) "${Environment.DIRECTORY_DOWNLOADS}/Beamline"
            else "${Environment.DIRECTORY_DOWNLOADS}/Beamline/$subFolder"
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                put(MediaStore.Downloads.RELATIVE_PATH, relDir)
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val uri = ctx.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            if (uri != null) {
                ctx.contentResolver.openOutputStream(uri)?.use { dst ->
                    FileInputStream(partFile).use { src ->
                        while (true) {
                            val n = src.read(copyBuf)
                            if (n <= 0) break
                            md?.update(copyBuf, 0, n)
                            dst.write(copyBuf, 0, n)
                        }
                    }
                }
                if (expectedSha256 != null && md != null) {
                    val actual = BeamlineCrypto.hexEncode(md.digest())
                    if (!actual.equals(expectedSha256, ignoreCase = true)) {
                        runCatching { ctx.contentResolver.delete(uri, null, null) }
                        return null
                    }
                }
                val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                ctx.contentResolver.update(uri, done, null, null)
                return "$relDir/$fileName" to uri.toString()
            }
        }

        // Fallback (unit tests / pre-Q / direct path)
        if (expectedSha256 != null) {
            val actual = BeamlineCrypto.sha256Hex(partFile)
            if (!actual.equals(expectedSha256, ignoreCase = true)) return null
        }
        val root = if (ctx != null) File(ctx.getExternalFilesDir(Environment.DIRECTORY_DOWNLOADS), "Beamline")
        else File(store.stagingDir.parentFile, "received")
        val target = uniqueDestinationFile(root, safeRel)
        target.parentFile?.mkdirs()
        if (!partFile.renameTo(target)) {
            partFile.copyTo(target, overwrite = false)
        }
        return target.absolutePath to null
    }

    // MARK: - Helpers

    private fun makeHello(authNonce: String? = null, reqPair: Boolean? = null, known: Boolean? = null) = HelloPayload(
        protocolVersion = BeamlineConstants.PROTOCOL_VERSION,
        deviceId = store.deviceId,
        deviceName = store.deviceName,
        deviceModel = store.deviceModel,
        platform = "android",
        appVersion = BeamlineConstants.APP_VERSION,
        port = listenPort,
        capabilities = listOf("parallel", "resume", "sha256", "merkle", "bundle", "skip-crc", "batch", "direct-offset", "aes-gcm", "benchmark"),
        authNonce = authNonce,
        requiresPairing = reqPair,
        isKnownPeer = known
    )

    private inline fun <reified T> sendControlFrame(out: DataOutputStream, type: Byte, payload: T) {
        val jsonBytes = BeamlineConstants.json.encodeToString(payload).toByteArray(Charsets.UTF_8)
        require(jsonBytes.size <= BeamlineConstants.MAX_CONTROL_FRAME_BYTES) { "Control frame too large" }
        synchronized(out) {
            out.writeByte(type.toInt())
            out.writeInt(jsonBytes.size)
            out.write(jsonBytes)
            out.flush()
        }
    }

    private fun readControlFrame(inp: DataInputStream): Pair<Byte, ByteArray> {
        val type = inp.readByte()
        val len = inp.readInt()
        require(len in 0..BeamlineConstants.MAX_CONTROL_FRAME_BYTES) { "Control frame size invalid: $len" }
        val payload = ByteArray(len)
        inp.readFully(payload)
        return type to payload
    }

    private fun openSocket(host: String, port: Int, timeoutMs: Int): Socket {
        val sock = Socket()
        tuneSocket(sock)
        sock.connect(InetSocketAddress(host, port), timeoutMs)
        return sock
    }

    private fun tuneSocket(sock: Socket) {
        runCatching { sock.tcpNoDelay = true }
        runCatching { sock.keepAlive = true }
        runCatching { sock.trafficClass = 0x10 } // IPTOS_LOWDELAY throughput hint
        runCatching { sock.sendBufferSize = BeamlineConstants.SOCKET_BUFFER_BYTES }
        runCatching { sock.receiveBufferSize = BeamlineConstants.SOCKET_BUFFER_BYTES }
    }

    private fun registerSocket(sessionId: String, sock: Socket) {
        sessionSockets.computeIfAbsent(sessionId) { java.util.Collections.synchronizedList(mutableListOf()) }.add(sock)
    }

    private fun finishSuccess(
        sessionId: String,
        totalBytes: Long,
        avgMBps: Double,
        savedPaths: List<String>,
        savedUris: List<String> = emptyList()
    ): TransferItem {
        val finishedAt = System.currentTimeMillis()
        val updated = transfers.computeIfPresent(sessionId) { _, item ->
            item.copy(
                bytesTransferred = totalBytes,
                currentMBps = 0.0,
                averageMBps = avgMBps,
                peakMBps = maxOf(item.peakMBps, avgMBps),
                state = TransferState.completed,
                savedPaths = savedPaths,
                savedUris = savedUris,
                finishedAtMs = finishedAt
            )
        }!!
        val elapsedMs = maxOf(1L, finishedAt - updated.startedAtMs)
        store.appendHistory(
            TransferHistoryRecord(
                id = updated.id,
                direction = updated.direction,
                peerName = updated.peerName,
                linkType = updated.linkType,
                batchName = updated.batchName,
                fileCount = updated.fileCount,
                totalBytes = updated.totalBytes,
                averageMBps = updated.averageMBps,
                encrypted = updated.encrypted,
                state = TransferState.completed,
                savedPaths = savedPaths,
                savedUris = savedUris,
                finishedAtMs = finishedAt,
                elapsedMs = elapsedMs
            )
        )
        onHistoryChanged(store.history())
        emitTransfers()
        return updated
    }

    private fun markFailed(sessionId: String, message: String) {
        val updated = transfers.computeIfPresent(sessionId) { _, item ->
            item.copy(state = TransferState.failed, currentMBps = 0.0, errorMessage = message)
        }
        if (updated != null) {
            store.appendHistory(
                TransferHistoryRecord(
                    id = updated.id,
                    direction = updated.direction,
                    peerName = updated.peerName,
                    linkType = updated.linkType,
                    batchName = updated.batchName,
                    fileCount = updated.fileCount,
                    totalBytes = updated.totalBytes,
                    averageMBps = updated.averageMBps,
                    encrypted = updated.encrypted,
                    state = TransferState.failed,
                    savedPaths = emptyList(),
                    finishedAtMs = System.currentTimeMillis(),
                    errorMessage = message
                )
            )
            onHistoryChanged(store.history())
        }
        emitTransfers()
    }

    private fun emitTransfers() {
        onTransfersChanged(currentTransfers())
    }

    private data class UriMeta(val displayName: String, val size: Long)

    private fun queryUriMeta(ctx: Context, uri: Uri): UriMeta? {
        var name = ""
        var size = 0L
        runCatching {
            ctx.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { c ->
                if (c.moveToFirst()) {
                    val nIdx = c.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    val sIdx = c.getColumnIndex(OpenableColumns.SIZE)
                    if (nIdx >= 0 && !c.isNull(nIdx)) name = c.getString(nIdx).orEmpty()
                    if (sIdx >= 0 && !c.isNull(sIdx)) size = maxOf(0L, c.getLong(sIdx))
                }
            }
        }
        if (name.isBlank()) {
            name = uri.lastPathSegment?.substringAfterLast('/')?.substringAfterLast(':').orEmpty()
            if (name.isBlank()) name = "shared_${System.currentTimeMillis()}"
        }
        if (!name.contains('.')) {
            val mime = runCatching { ctx.contentResolver.getType(uri) }.getOrNull()
            val ext = if (!mime.isNullOrBlank()) android.webkit.MimeTypeMap.getSingleton().getExtensionFromMimeType(mime) else null
            if (!ext.isNullOrBlank()) name = "$name.$ext"
        }
        if (size <= 0L) {
            runCatching {
                ctx.contentResolver.openFileDescriptor(uri, "r")?.use { size = maxOf(0L, it.statSize) }
            }
        }
        return UriMeta(name, size)
    }

    private fun measureRttMs(out: DataOutputStream, inp: DataInputStream): Double? = runCatching {
        val t0 = System.nanoTime()
        sendControlFrame(out, BeamlineConstants.FRAME_PING, PingPongPayload(System.currentTimeMillis()))
        val (type, _) = readControlFrame(inp)
        if (type == BeamlineConstants.FRAME_PONG) (System.nanoTime() - t0) / 1_000_000.0 else null
    }.getOrNull()

    private fun adaptiveTuning(linkType: LinkType, rttMs: Double?): Pair<Int, Int> = when (linkType) {
        LinkType.thunderbolt, LinkType.wiredEthernet -> 4 to (4 * 1024 * 1024)
        LinkType.usbADB -> 4 to (4 * 1024 * 1024)
        LinkType.peerToPeerWiFi, LinkType.wifi, LinkType.manual -> when {
            rttMs != null && rttMs >= 20.0 -> 1 to (1 * 1024 * 1024)
            rttMs != null && rttMs >= 8.0 -> 2 to (2 * 1024 * 1024)
            else -> 4 to (2 * 1024 * 1024)
        }
    }

    private fun sha256OfUri(ctx: Context, uri: Uri): String? = runCatching {
        val md = java.security.MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(2 * 1024 * 1024)
        ctx.contentResolver.openInputStream(uri)?.use { input ->
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        } ?: return null
        BeamlineCrypto.hexEncode(md.digest())
    }.getOrNull()

    private data class DirectMediaTarget(val uri: Uri, val displayPath: String)

    private class IncomingSession(
        private val context: Context?,
        private val useDirectMediaStore: Boolean,
        val sessionId: String,
        val token: ByteArray,
        val files: Map<Int, FileMetadata>,
        val stagingFolder: File,
        val gcmKey: SecretKeySpec?,
        val useMerkle: Boolean,
        val skipCrc: Boolean,
        val resume: ResumeTracker,
        val totalBytes: Long,
        private val initialBytes: Long,
        private val startMs: Long,
        private val onProgress: (Long, Double, Double, Double) -> Unit
    ) {
        private val merkleMap = ConcurrentHashMap<Int, ConcurrentHashMap<Int, ByteArray>>()
        private val channels = ConcurrentHashMap<Int, FileChannel>()
        private val rafs = ConcurrentHashMap<Int, RandomAccessFile>()
        private val pfds = ConcurrentHashMap<Int, android.os.ParcelFileDescriptor>()
        private val directTargets = ConcurrentHashMap<Int, DirectMediaTarget>()
        private val committedDirectIds = ConcurrentHashMap.newKeySet<Int>()
        private val bytes = AtomicLong(initialBytes)
        private val winBytes = AtomicLong(0L)
        private val winStart = AtomicLong(startMs)
        private val lastEmit = AtomicLong(startMs)
        @Volatile private var ema = 0.0
        @Volatile private var peak = 0.0

        fun recordMerkleChunk(fileId: Int, chunkIdx: Int, digest: ByteArray) {
            merkleMap.computeIfAbsent(fileId) { ConcurrentHashMap() }[chunkIdx] = digest
        }

        fun merkleRootHex(fileId: Int, totalChunks: Int): String? {
            val fileMap = merkleMap[fileId] ?: return null
            if (fileMap.size < totalChunks) return null
            val ordered = ArrayList<ByteArray>(totalChunks)
            for (i in 0 until totalChunks) {
                ordered.add(fileMap[i] ?: return null)
            }
            return BeamlineCrypto.merkleRootHex(ordered)
        }

        fun directMediaTarget(fileId: Int): DirectMediaTarget? = directTargets[fileId]

        fun markDirectCommitted(fileId: Int) {
            committedDirectIds.add(fileId)
        }

        fun cleanupUncommittedDirectTargets() {
            val appCtx = context ?: return
            for ((id, target) in directTargets) {
                if (id !in committedDirectIds) {
                    runCatching { appCtx.contentResolver.delete(target.uri, null, null) }
                }
            }
            directTargets.clear()
        }

        fun channelFor(fileId: Int): FileChannel {
            return channels.computeIfAbsent(fileId) { id ->
                val meta = files[id] ?: error("Unknown fileId $id")

                // Fast path: write directly into pending MediaStore.Downloads file (zero double-copy!).
                val appCtx = context
                if (useDirectMediaStore && appCtx != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val created = runCatching {
                        val safeRel = sanitizeRelativePath(meta.relativePath)
                        val fileName = safeRel.substringAfterLast('/')
                        val subFolder = safeRel.substringBeforeLast('/', missingDelimiterValue = "")
                        val relDir = if (subFolder.isEmpty()) "${Environment.DIRECTORY_DOWNLOADS}/Beamline"
                        else "${Environment.DIRECTORY_DOWNLOADS}/Beamline/$subFolder"
                        val values = ContentValues().apply {
                            put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                            put(MediaStore.Downloads.RELATIVE_PATH, relDir)
                            put(MediaStore.Downloads.IS_PENDING, 1)
                        }
                        val uri = appCtx.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                            ?: error("MediaStore insert returned null")
                        val pfd = appCtx.contentResolver.openFileDescriptor(uri, "rw")
                            ?: run {
                                appCtx.contentResolver.delete(uri, null, null)
                                error("MediaStore rw pfd null")
                            }
                        val ch = java.io.FileOutputStream(pfd.fileDescriptor).channel
                        directTargets[id] = DirectMediaTarget(uri, "$relDir/$fileName")
                        pfds[id] = pfd
                        ch
                    }.getOrNull()
                    if (created != null) return@computeIfAbsent created
                }

                val f = File(stagingFolder, "$id.part")
                f.parentFile?.mkdirs()
                val raf = RandomAccessFile(f, "rw")
                if (meta.size > 0 && raf.length() < meta.size) {
                    raf.setLength(meta.size)
                }
                rafs[id] = raf
                raf.channel
            }
        }

        fun addBytes(n: Long) {
            val totalNow = bytes.addAndGet(n)
            winBytes.addAndGet(n)
            val now = System.currentTimeMillis()
            val prev = lastEmit.get()
            if (now - prev >= 150 || totalNow >= totalBytes) {
                if (lastEmit.compareAndSet(prev, now)) {
                    val ws = winStart.getAndSet(now)
                    val wb = winBytes.getAndSet(0L)
                    val wdt = maxOf(0.05, (now - ws) / 1000.0)
                    val inst = (wb / (1024.0 * 1024.0)) / wdt
                    ema = if (ema == 0.0) inst else ema * 0.65 + inst * 0.35
                    peak = maxOf(peak, inst)
                    val tdt = maxOf(0.001, (now - startMs) / 1000.0)
                    val avg = ((totalNow - initialBytes) / (1024.0 * 1024.0)) / tdt
                    onProgress(totalNow, ema, avg, peak)
                }
            }
        }

        fun closeFile(fileId: Int) {
            runCatching { channels.remove(fileId)?.close() }
            runCatching { rafs.remove(fileId)?.close() }
            runCatching { pfds.remove(fileId)?.close() }
        }

        fun closeAll() {
            channels.keys.toList().forEach { closeFile(it) }
        }
    }

    private class BenchmarkSession(
        val sessionId: String,
        val token: ByteArray,
        val expectedLanes: Int
    ) {
        val bytes = AtomicLong(0L)
        val startMs = AtomicLong(0L)
        val endMs = AtomicLong(0L)
        val finishedLanes = AtomicInteger(0)
        val doneLatch = CountDownLatch(1)
    }

    companion object {
        fun sanitizeRelativePath(raw: String): String {
            val parts = raw.replace('\\', '/')
                .split('/')
                .filter { it.isNotBlank() && it != "." && it != ".." }
            return if (parts.isEmpty()) "file_${System.currentTimeMillis()}" else parts.joinToString("/")
        }

        fun uniqueDestinationFile(root: File, relativePath: String): File {
            val candidate = File(root, relativePath)
            if (!candidate.exists()) return candidate
            val parent = candidate.parentFile ?: root
            val name = candidate.name
            val dot = name.lastIndexOf('.')
            val stem = if (dot > 0) name.substring(0, dot) else name
            val ext = if (dot > 0) name.substring(dot) else ""
            for (i in 1..9999) {
                val alt = File(parent, "$stem ($i)$ext")
                if (!alt.exists()) return alt
            }
            return File(parent, "$stem-${System.currentTimeMillis()}$ext")
        }
    }
}
