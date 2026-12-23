package com.beamline.app.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import java.io.File

@Serializable
data class PersistedResumeState(
    val fingerprint: String,
    val sessionId: String,
    val chunkSize: Int,
    val files: Map<String, List<ChunkRange>> = emptyMap(),
    val updatedAtMs: Long = System.currentTimeMillis()
)

class ResumeTracker(
    stagingRoot: File,
    private val fingerprint: String,
    initialSessionId: String,
    private val chunkSize: Int
) {
    private val sidecarFile = File(stagingRoot, "$fingerprint.resume.json")
    private val lock = Any()
    private var state: PersistedResumeState
    private var dirtyCount = 0
    private var deleted = false

    init {
        state = runCatching {
            if (sidecarFile.exists()) {
                val loaded = BeamlineConstants.json.decodeFromString<PersistedResumeState>(sidecarFile.readText())
                if (loaded.fingerprint == fingerprint && loaded.chunkSize == chunkSize) loaded else null
            } else null
        }.getOrNull() ?: PersistedResumeState(
            fingerprint = fingerprint,
            sessionId = initialSessionId,
            chunkSize = chunkSize
        )
    }

    val effectiveSessionId: String
        get() = synchronized(lock) { state.sessionId }

    fun resumeFileStates(files: List<FileMetadata>): List<ResumeFileState> = synchronized(lock) {
        files.map { f ->
            ResumeFileState(
                fileId = f.fileId,
                completedRanges = state.files[f.fileId.toString()].orEmpty(),
                chunkSize = state.chunkSize
            )
        }
    }

    fun markCompleted(fileId: Int, chunkIndex: Int) {
        val shouldFlush: Boolean
        synchronized(lock) {
            val key = fileId.toString()
            val updated = insertRange(chunkIndex, state.files[key].orEmpty())
            val newMap = state.files.toMutableMap()
            newMap[key] = updated
            state = state.copy(files = newMap, updatedAtMs = System.currentTimeMillis())
            dirtyCount++
            shouldFlush = dirtyCount >= 32
            if (shouldFlush) dirtyCount = 0
        }
        if (shouldFlush) flush()
    }

    fun isComplete(fileId: Int, totalChunks: Int): Boolean {
        if (totalChunks == 0) return true
        return synchronized(lock) {
            val ranges = state.files[fileId.toString()].orEmpty()
            ranges.size == 1 && ranges[0].start == 0 && ranges[0].end >= totalChunks
        }
    }

    fun flush() {
        val snapshot = synchronized(lock) {
            if (deleted) return
            state
        }
        runCatching {
            sidecarFile.parentFile?.mkdirs()
            val tmp = File(sidecarFile.parentFile, "${sidecarFile.name}.tmp")
            tmp.writeText(BeamlineConstants.json.encodeToString(snapshot))
            tmp.renameTo(sidecarFile)
        }
    }

    fun deleteSidecar() {
        synchronized(lock) { deleted = true }
        runCatching { sidecarFile.delete() }
    }

    companion object {
        fun fingerprint(senderDeviceId: String, files: List<FileMetadata>, chunkSize: Int): String {
            val sb = StringBuilder()
            sb.append(senderDeviceId).append('|').append(chunkSize)
            files.sortedBy { it.fileId }.forEach { f ->
                sb.append('|').append(f.fileId).append(':').append(f.relativePath).append(':').append(f.size).append(':').append(f.mtimeMs)
            }
            return BeamlineCrypto.sha256Hex(sb.toString().toByteArray(Charsets.UTF_8)).take(24)
        }

        fun insertRange(chunkIndex: Int, ranges: List<ChunkRange>): List<ChunkRange> {
            var mergedStart = chunkIndex
            var mergedEnd = chunkIndex + 1
            val out = ArrayList<ChunkRange>(ranges.size + 1)
            var placed = false
            for (r in ranges) {
                if (r.end < mergedStart) {
                    out.add(r)
                } else if (mergedEnd < r.start) {
                    if (!placed) {
                        out.add(ChunkRange(mergedStart, mergedEnd))
                        placed = true
                    }
                    out.add(r)
                } else {
                    mergedStart = minOf(mergedStart, r.start)
                    mergedEnd = maxOf(mergedEnd, r.end)
                }
            }
            if (!placed) out.add(ChunkRange(mergedStart, mergedEnd))
            return out
        }

        fun missingChunkIndices(totalChunks: Int, completedRanges: List<ChunkRange>): List<Int> {
            if (totalChunks <= 0) return emptyList()
            val sorted = completedRanges.sortedBy { it.start }
            val missing = ArrayList<Int>()
            var cursor = 0
            for (r in sorted) {
                if (r.start > cursor) {
                    val limit = minOf(r.start, totalChunks)
                    for (c in cursor until limit) missing.add(c)
                }
                if (r.end > cursor) cursor = minOf(r.end, totalChunks)
                if (cursor >= totalChunks) break
            }
            if (cursor < totalChunks) {
                for (c in cursor until totalChunks) missing.add(c)
            }
            return missing
        }
    }
}
