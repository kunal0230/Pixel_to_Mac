package com.beamline.app.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files

class CrossPlatformInteropTest {
    @Test
    fun kotlinClientSendsToSwiftMacServer() {
        val portEnv = System.getenv("BEAMLINE_MAC_PORT")?.toIntOrNull()
        val macOutDir = System.getenv("BEAMLINE_MAC_OUTDIR")
        assumeTrue("BEAMLINE_MAC_PORT not set; skipping live cross-platform test", portEnv != null && !macOutDir.isNullOrBlank())

        val root = Files.createTempDirectory("beamline-interop").toFile()
        try {
            val src = File(root, "cross_platform_test.bin")
            val data = BeamlineCrypto.randomBytes(12 * 1024 * 1024)
            src.writeBytes(data)
            val expectedSha = BeamlineCrypto.sha256Hex(data)

            val store = BeamlineLocalStore(File(root, "state"), "Pixel 11 Test", "Pixel 11")
            store.updateSettings {
                it.copy(chunkSizeMB = 2, parallelLanes = 4, encryptWired = false, encryptWireless = true, verifySha256 = true)
            }
            val client = TransferEngine(null, store)

            // 1) Hello probe Kotlin -> Swift
            val hello = client.probeEndpoint("127.0.0.1", portEnv!!, timeoutMs = 4000)
            assertEquals("macos", hello.platform)
            assertEquals(1, hello.protocolVersion)

            // 2) Turbo raw wired transfer Kotlin -> Swift
            val wiredPeer = PeerDevice(hello.deviceId, hello.deviceName, hello.deviceModel, hello.platform, listOf(PeerEndpoint("127.0.0.1", portEnv, null, LinkType.usbADB, "adb")))
            val item1 = client.sendFiles(wiredPeer, ConnectionMode.WIRED_ONLY, listOf(src))
            assertEquals(TransferState.completed, item1.state)
            val macFile1 = File(macOutDir!!, "cross_platform_test.bin")
            assertTrue("Expected received file on Mac at $macFile1", macFile1.exists())
            assertEquals(expectedSha, BeamlineCrypto.sha256Hex(macFile1))
            println("INTEROP Kotlin->Swift Turbo RAW 12 MB: ${BeamlineFormat.speed(item1.averageMBps)} (SHA-256 MATCH!)")

            // 3) Encrypted AES-256-GCM wireless transfer Kotlin -> Swift (same file resent -> tests resume sidecar non-resurrection!)
            val wifiPeer = PeerDevice(hello.deviceId, hello.deviceName, hello.deviceModel, hello.platform, listOf(PeerEndpoint("127.0.0.1", portEnv, null, LinkType.wifi, "udp")))
            val item2 = client.sendFiles(wifiPeer, ConnectionMode.WIRELESS_ONLY, listOf(src))
            assertEquals(TransferState.completed, item2.state)
            assertTrue(item2.encrypted)
            val macFile2 = File(macOutDir, "cross_platform_test (1).bin")
            assertTrue("Expected second received file on Mac at $macFile2", macFile2.exists())
            assertEquals(expectedSha, BeamlineCrypto.sha256Hex(macFile2))
            println("INTEROP Kotlin->Swift AES-256-GCM 12 MB: ${BeamlineFormat.speed(item2.averageMBps)} (SHA-256 MATCH!)")

            // 4) Benchmark Kotlin -> Swift
            val report = client.runBenchmark(wiredPeer, ConnectionMode.WIRED_ONLY, durationMs = 1500L)
            assertTrue(report.megabytesPerSec > 100.0)
            println("INTEROP Kotlin->Swift Benchmark (${report.lanes} lanes): ${BeamlineFormat.speed(report.megabytesPerSec)} (${String.format("%.2f", report.gigabitsPerSec)} Gbps)")
        } finally {
            root.deleteRecursively()
        }
    }
}
