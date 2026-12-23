package com.beamline.app.core

import android.content.Context
import android.os.Build
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import java.io.File
import java.util.UUID

@Serializable
data class PersistedAppState(
    val deviceId: String,
    val deviceName: String,
    val deviceModel: String,
    val pairingPin: String,
    val settings: BeamlineSettings = BeamlineSettings(),
    val pairedPeers: Map<String, PairedPeerRecord> = emptyMap(),
    val history: List<TransferHistoryRecord> = emptyList()
)

class BeamlineLocalStore(baseDir: File, defaultDeviceName: String, defaultModel: String) {
    private val lock = Any()
    private val stateFile = File(baseDir, "beamline_state.json")
    val stagingDir = File(baseDir, "staging").apply { mkdirs() }
    private var state: PersistedAppState

    init {
        baseDir.mkdirs()
        state = runCatching {
            if (stateFile.exists()) {
                BeamlineConstants.json.decodeFromString<PersistedAppState>(stateFile.readText())
            } else null
        }.getOrNull() ?: PersistedAppState(
            deviceId = UUID.randomUUID().toString().lowercase(),
            deviceName = defaultDeviceName,
            deviceModel = defaultModel,
            pairingPin = BeamlineCrypto.randomPin()
        ).also { saveLocked(it) }
    }

    val deviceId: String get() = synchronized(lock) { state.deviceId }
    val deviceName: String get() = synchronized(lock) { state.deviceName }
    val deviceModel: String get() = synchronized(lock) { state.deviceModel }
    val pairingPin: String get() = synchronized(lock) { state.pairingPin }
    val settings: BeamlineSettings get() = synchronized(lock) { state.settings }

    fun regeneratePin(): String = synchronized(lock) {
        val pin = BeamlineCrypto.randomPin()
        state = state.copy(pairingPin = pin)
        saveLocked(state)
        pin
    }

    fun updateSettings(transform: (BeamlineSettings) -> BeamlineSettings): BeamlineSettings = synchronized(lock) {
        val next = transform(state.settings)
        state = state.copy(settings = next)
        saveLocked(state)
        next
    }

    fun isTrusted(peerId: String): Boolean = synchronized(lock) { state.pairedPeers.containsKey(peerId) }

    fun pairSecret(peerId: String): ByteArray? = synchronized(lock) {
        state.pairedPeers[peerId]?.pairSecretHex?.let { BeamlineCrypto.hexDecode(it) }
    }

    fun pairedPeers(): List<PairedPeerRecord> = synchronized(lock) {
        state.pairedPeers.values.sortedByDescending { it.pairedAtMs }
    }

    fun savePairedPeer(record: PairedPeerRecord) = synchronized(lock) {
        val map = state.pairedPeers.toMutableMap()
        map[record.id] = record
        state = state.copy(pairedPeers = map)
        saveLocked(state)
    }

    fun removePairedPeer(peerId: String) = synchronized(lock) {
        val map = state.pairedPeers.toMutableMap()
        map.remove(peerId)
        state = state.copy(pairedPeers = map)
        saveLocked(state)
    }

    fun history(): List<TransferHistoryRecord> = synchronized(lock) { state.history }

    fun appendHistory(record: TransferHistoryRecord) = synchronized(lock) {
        val updated = (listOf(record) + state.history).take(200)
        state = state.copy(history = updated)
        saveLocked(state)
    }

    fun clearHistory() = synchronized(lock) {
        state = state.copy(history = emptyList())
        saveLocked(state)
    }

    fun stagingCacheSizeBytes(): Long =
        stagingDir.walkTopDown().filter { it.isFile }.sumOf { it.length() }

    fun clearStagingCache(excludingSessionIds: Set<String> = emptySet()): Long {
        val before = stagingCacheSizeBytes()
        stagingDir.listFiles()?.forEach { child ->
            val name = child.name
            if (name in excludingSessionIds || excludingSessionIds.any { name.startsWith(it) }) return@forEach
            runCatching { child.deleteRecursively() }
        }
        val after = stagingCacheSizeBytes()
        return maxOf(0L, before - after)
    }

    private fun saveLocked(s: PersistedAppState) {
        runCatching {
            val tmp = File(stateFile.parentFile, "${stateFile.name}.tmp")
            tmp.writeText(BeamlineConstants.json.encodeToString(s))
            tmp.renameTo(stateFile)
        }
    }

    companion object {
        fun fromContext(context: Context): BeamlineLocalStore {
            val model = Build.MODEL.ifBlank { "Pixel" }
            val friendlyName = if (model.contains("Pixel", ignoreCase = true)) model else "Pixel ($model)"
            return BeamlineLocalStore(context.filesDir, friendlyName, model)
        }
    }
}
