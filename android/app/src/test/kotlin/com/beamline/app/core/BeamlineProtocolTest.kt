package com.beamline.app.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class BeamlineProtocolTest {
    @Test
    fun crc32MatchesIEEEVector() {
        val vec = "123456789".toByteArray(Charsets.UTF_8)
        assertEquals(0xCBF43926L, BeamlineCrypto.crc32(vec))
        assertEquals(0L, BeamlineCrypto.crc32(ByteArray(0)))
    }

    @Test
    fun aesGcmRoundTripAndAadCheck() {
        val token = BeamlineCrypto.randomBytes(32)
        val key = BeamlineCrypto.deriveChunkKey(token)
        val plaintext = BeamlineCrypto.randomBytes(65536)
        val sealed = BeamlineCrypto.sealChunk(plaintext, key, fileId = 2, chunkIndex = 5, offset = 327680L)
        assertEquals(plaintext.size + 12 + 16, sealed.size)
        val opened = BeamlineCrypto.openChunk(sealed, key, fileId = 2, chunkIndex = 5, offset = 327680L, plaintextLength = plaintext.size)
        assertArrayEquals(plaintext, opened)
        val failed = runCatching {
            BeamlineCrypto.openChunk(sealed, key, fileId = 2, chunkIndex = 6, offset = 327680L, plaintextLength = plaintext.size)
        }.isFailure
        assertTrue(failed)
    }

    @Test
    fun resumeRangeMergeAndMissing() {
        var ranges = emptyList<ChunkRange>()
        ranges = ResumeTracker.insertRange(0, ranges)
        ranges = ResumeTracker.insertRange(2, ranges)
        ranges = ResumeTracker.insertRange(1, ranges)
        ranges = ResumeTracker.insertRange(5, ranges)
        ranges = ResumeTracker.insertRange(6, ranges)
        assertEquals(listOf(ChunkRange(0, 3), ChunkRange(5, 7)), ranges)
        assertEquals(listOf(3, 4, 7, 8), ResumeTracker.missingChunkIndices(9, ranges))
    }

    @Test
    fun loopbackParallelTransferTurboAndEncrypted() {
        val root = Files.createTempDirectory("beamline-kt-test").toFile()
        try {
            val src = File(root, "payload.bin")
            val data = BeamlineCrypto.randomBytes(5 * 1024 * 1024)
            src.writeBytes(data)
            val expectedSha = BeamlineCrypto.sha256Hex(data)

            val recvStore = BeamlineLocalStore(File(root, "rstate"), "RecvMac", "MacBook Air M5")
            recvStore.updateSettings { it.copy(verifySha256 = true, autoAcceptTrusted = true) }
            val sendStore = BeamlineLocalStore(File(root, "sstate"), "Pixel 11", "Pixel 11")
            sendStore.updateSettings { it.copy(chunkSizeMB = 1, parallelLanes = 4, encryptWired = false, encryptWireless = true) }

            val receiver = TransferEngine(null, recvStore)
            val port = receiver.start(0)
            try {
                val sender = TransferEngine(null, sendStore)
                val wiredPeer = PeerDevice("r", "RecvMac", "M5", "macos", listOf(PeerEndpoint("127.0.0.1", port, null, LinkType.usbADB, "adb")))
                val item1 = sender.sendFiles(wiredPeer, ConnectionMode.WIRED_ONLY, listOf(src))
                assertEquals(TransferState.completed, item1.state)
                assertEquals(expectedSha, BeamlineCrypto.sha256Hex(File(item1.savedPaths.first())))

                val wifiPeer = PeerDevice("r", "RecvMac", "M5", "macos", listOf(PeerEndpoint("127.0.0.1", port, null, LinkType.wifi, "udp")))
                val item2 = sender.sendFiles(wifiPeer, ConnectionMode.WIRELESS_ONLY, listOf(src))
                assertEquals(TransferState.completed, item2.state)
                assertTrue(item2.encrypted)
                assertEquals(expectedSha, BeamlineCrypto.sha256Hex(File(item2.savedPaths.first())))
            } finally {
                receiver.stop()
            }
        } finally {
            root.deleteRecursively()
        }
    }
}
