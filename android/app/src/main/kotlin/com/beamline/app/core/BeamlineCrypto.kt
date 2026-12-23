package com.beamline.app.core

import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.zip.CRC32
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

object BeamlineCrypto {
    private val rng = SecureRandom()
    private val hexChars = "0123456789abcdef".toCharArray()

    fun crc32(data: ByteArray, offset: Int = 0, length: Int = data.size): Long {
        val crc = CRC32()
        if (length > 0) crc.update(data, offset, length)
        return crc.value and 0xFFFFFFFFL
    }

    fun randomBytes(count: Int): ByteArray = ByteArray(count).also { rng.nextBytes(it) }

    fun randomHex(byteCount: Int = 32): String = hexEncode(randomBytes(byteCount))

    fun randomPin(): String = String.format("%06d", 100000 + rng.nextInt(900000))

    fun hexEncode(bytes: ByteArray): String {
        val out = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xFF
            out[i * 2] = hexChars[v ushr 4]
            out[i * 2 + 1] = hexChars[v and 0x0F]
        }
        return String(out)
    }

    fun hexDecode(hex: String): ByteArray? {
        val clean = hex.trim()
        if (clean.length % 2 != 0) return null
        val out = ByteArray(clean.length / 2)
        for (i in out.indices) {
            val hi = clean[i * 2].digitToIntOrNull(16) ?: return null
            val lo = clean[i * 2 + 1].digitToIntOrNull(16) ?: return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    fun hmacSha256(key: ByteArray, message: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(message)
    }

    fun hmacSha256Hex(key: ByteArray, message: String): String =
        hexEncode(hmacSha256(key, message.toByteArray(Charsets.UTF_8)))

    fun constantTimeEqual(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)

    fun sha256Hex(data: ByteArray): String {
        val md = MessageDigest.getInstance("SHA-256")
        return hexEncode(md.digest(data))
    }

    fun sha256Raw(data: ByteArray, offset: Int = 0, length: Int = data.size): ByteArray {
        val md = MessageDigest.getInstance("SHA-256")
        if (length > 0) md.update(data, offset, length)
        return md.digest()
    }

    /** Deterministic Merkle root matching Swift `BeamlineCrypto.merkleRootHex`. */
    fun merkleRootHex(chunkDigests: List<ByteArray>): String {
        val md = MessageDigest.getInstance("SHA-256")
        md.update("BLN-MERKLE-V1".toByteArray(Charsets.UTF_8))
        for (d in chunkDigests) {
            md.update(d)
        }
        return hexEncode(md.digest())
    }

    fun sha256Hex(file: File): String {
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(2 * 1024 * 1024)
        FileInputStream(file).use { input ->
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return hexEncode(md.digest())
    }

    fun deriveChunkKey(sessionToken: ByteArray): SecretKeySpec {
        val md = MessageDigest.getInstance("SHA-256")
        md.update(sessionToken)
        md.update(BeamlineConstants.GCM_KEY_SALT)
        return SecretKeySpec(md.digest(), "AES")
    }

    fun chunkAAD(fileId: Int, chunkIndex: Int, offset: Long, plaintextLength: Int): ByteArray {
        return ByteBuffer.allocate(20)
            .putInt(fileId)
            .putInt(chunkIndex)
            .putLong(offset)
            .putInt(plaintextLength)
            .array()
    }

    private val gcmCipher = ThreadLocal.withInitial { Cipher.getInstance("AES/GCM/NoPadding") }

    /** Wire format: [12B nonce][ciphertext][16B tag] matching Swift CryptoKit AES.GCM. */
    fun sealChunk(
        plaintext: ByteArray,
        key: SecretKeySpec,
        fileId: Int,
        chunkIndex: Int,
        offset: Long
    ): ByteArray {
        val nonce = randomBytes(12)
        val cipher = gcmCipher.get()!!
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
        cipher.updateAAD(chunkAAD(fileId, chunkIndex, offset, plaintext.size))
        val ctAndTag = cipher.doFinal(plaintext)
        val out = ByteArray(12 + ctAndTag.size)
        System.arraycopy(nonce, 0, out, 0, 12)
        System.arraycopy(ctAndTag, 0, out, 12, ctAndTag.size)
        return out
    }

    fun openChunk(
        wirePayload: ByteArray,
        key: SecretKeySpec,
        fileId: Int,
        chunkIndex: Int,
        offset: Long,
        plaintextLength: Int
    ): ByteArray = openChunkSlice(wirePayload, wirePayload.size, key, fileId, chunkIndex, offset, plaintextLength)

    fun openChunkSlice(
        wireBuf: ByteArray,
        wireLen: Int,
        key: SecretKeySpec,
        fileId: Int,
        chunkIndex: Int,
        offset: Long,
        plaintextLength: Int
    ): ByteArray {
        require(wireLen >= 28) { "Encrypted chunk too short" }
        val cipher = gcmCipher.get()!!
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, wireBuf, 0, 12))
        cipher.updateAAD(chunkAAD(fileId, chunkIndex, offset, plaintextLength))
        return cipher.doFinal(wireBuf, 12, wireLen - 12)
    }

    /** Zero-allocation AES-256-GCM decrypt directly into caller-provided `plainBuf`. */
    fun openChunkInto(
        wireBuf: ByteArray,
        wireLen: Int,
        plainBuf: ByteArray,
        key: SecretKeySpec,
        fileId: Int,
        chunkIndex: Int,
        offset: Long,
        plaintextLength: Int
    ): Int {
        require(wireLen >= 28) { "Encrypted chunk too short" }
        val cipher = gcmCipher.get()!!
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, wireBuf, 0, 12))
        cipher.updateAAD(chunkAAD(fileId, chunkIndex, offset, plaintextLength))
        return cipher.doFinal(wireBuf, 12, wireLen - 12, plainBuf, 0)
    }
}
