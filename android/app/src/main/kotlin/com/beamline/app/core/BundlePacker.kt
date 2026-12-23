package com.beamline.app.core

import android.content.ContentValues
import android.content.Context
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream

/**
 * Zero-compression `tar`-style streaming bundle format (`BLB1`).
 * Byte-exact match with macOS `BundlePacker.swift`.
 */
object BundlePacker {
    val MAGIC = byteArrayOf(0x42, 0x4C, 0x42, 0x31) // "BLB1"
    const val MIN_FILE_COUNT = 8
    const val MAX_AVERAGE_FILE_BYTES = 2L * 1024L * 1024L

    fun shouldBundle(files: List<FileMetadata>): Boolean {
        if (files.size < MIN_FILE_COUNT) return false
        val total = files.sumOf { it.size }
        return (total / files.size) < MAX_AVERAGE_FILE_BYTES
    }

    fun packSources(sources: List<TransferEngine.OutgoingSource>, outFile: File): Long {
        outFile.parentFile?.mkdirs()
        var totalWritten = 0L
        DataOutputStream(BufferedOutputStream(FileOutputStream(outFile), 1024 * 1024)).use { out ->
            out.write(MAGIC)
            out.writeInt(sources.size)
            totalWritten += 8L

            for (src in sources) {
                val pathBytes = src.meta.relativePath.toByteArray(Charsets.UTF_8)
                require(pathBytes.size <= 65535) { "Relative path too long in bundle" }
                out.writeShort(pathBytes.size)
                out.write(pathBytes)
                out.writeLong(src.meta.size)
                out.writeLong(src.meta.mtimeMs)
                totalWritten += 2L + pathBytes.size + 16L

                var offset = 0L
                val bufStep = 1024 * 1024
                while (offset < src.meta.size) {
                    val len = minOf(bufStep.toLong(), src.meta.size - offset).toInt()
                    val chunk = src.openStreamAtOffset(offset, len)
                    out.write(chunk)
                    offset += chunk.size
                    totalWritten += chunk.size
                }
            }
            out.flush()
        }
        return totalWritten
    }

    fun unpackToDestination(
        context: Context?,
        bundleFile: File,
        fallbackRoot: File
    ): Pair<List<String>, List<String>> {
        val savedPaths = mutableListOf<String>()
        val savedUris = mutableListOf<String>()
        val copyBuf = ByteArray(1024 * 1024)

        DataInputStream(BufferedInputStream(FileInputStream(bundleFile), 1024 * 1024)).use { inp ->
            val magic = ByteArray(4)
            inp.readFully(magic)
            check(magic.contentEquals(MAGIC)) { "Invalid BLB1 bundle magic" }
            val count = inp.readInt()

            for (i in 0 until count) {
                val pathLen = inp.readUnsignedShort()
                val pathBytes = ByteArray(pathLen)
                inp.readFully(pathBytes)
                val rawPath = String(pathBytes, Charsets.UTF_8)
                var remaining = inp.readLong()
                inp.readLong() // mtimeMs

                val safeRel = TransferEngine.sanitizeRelativePath(rawPath)
                val fileName = safeRel.substringAfterLast('/')
                val subFolder = safeRel.substringBeforeLast('/', missingDelimiterValue = "")

                if (context != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val relDir = if (subFolder.isEmpty()) "${Environment.DIRECTORY_DOWNLOADS}/Beamline"
                    else "${Environment.DIRECTORY_DOWNLOADS}/Beamline/$subFolder"
                    val values = ContentValues().apply {
                        put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                        put(MediaStore.Downloads.RELATIVE_PATH, relDir)
                        put(MediaStore.Downloads.IS_PENDING, 1)
                    }
                    val uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                    if (uri != null) {
                        context.contentResolver.openOutputStream(uri)?.use { dst ->
                            while (remaining > 0) {
                                val want = minOf(remaining, copyBuf.size.toLong()).toInt()
                                val n = inp.read(copyBuf, 0, want)
                                check(n > 0) { "Unexpected EOF unpacking bundle" }
                                dst.write(copyBuf, 0, n)
                                remaining -= n
                            }
                        }
                        val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
                        context.contentResolver.update(uri, done, null, null)
                        savedPaths.add("$relDir/$fileName")
                        savedUris.add(uri.toString())
                        continue
                    }
                }

                // Fallback (unit tests / pre-Q)
                val target = TransferEngine.uniqueDestinationFile(fallbackRoot, safeRel)
                target.parentFile?.mkdirs()
                BufferedOutputStream(FileOutputStream(target), 256 * 1024).use { dst ->
                    while (remaining > 0) {
                        val want = minOf(remaining, copyBuf.size.toLong()).toInt()
                        val n = inp.read(copyBuf, 0, want)
                        check(n > 0) { "Unexpected EOF unpacking bundle" }
                        dst.write(copyBuf, 0, n)
                        remaining -= n
                    }
                }
                savedPaths.add(target.absolutePath)
            }
        }
        return savedPaths to savedUris
    }
}
