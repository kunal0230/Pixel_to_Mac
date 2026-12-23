import Foundation
import Darwin

/// Zero-compression `tar`-style streaming bundle format (`BLB1`) for small-file batches.
/// Eliminates per-file open/write/close, MediaStore indexing, and TCP metadata stalls.
public enum BundlePacker {
    public static let magic: [UInt8] = [0x42, 0x4C, 0x42, 0x31] // "BLB1"
    public static let minFileCount = 8
    public static let maxAverageFileBytes: UInt64 = 2 * 1024 * 1024

    public static func shouldBundle(files: [FileMetadata]) -> Bool {
        guard files.count >= minFileCount else { return false }
        let total = files.reduce(UInt64(0)) { $0 + $1.size }
        return (total / UInt64(files.count)) < maxAverageFileBytes
    }

    /// Packs `(url, meta)` entries sequentially into a single temporary `.blb` file.
    public static func pack(entries: [(url: URL, meta: FileMetadata)], to bundleURL: URL) throws -> UInt64 {
        try FileManager.default.createDirectory(at: bundleURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bundleURL.path, contents: nil)
        let outFd = Darwin.open(bundleURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard outFd >= 0 else {
            throw BeamlineError.ioError("Failed to create bundle file: errno \(errno)")
        }
        defer { Darwin.close(outFd) }

        var header = Data(capacity: 8)
        header.append(contentsOf: magic)
        header.appendBE(UInt32(entries.count))
        try writeAll(fd: outFd, data: header)

        var copyBuf = [UInt8](repeating: 0, count: 1024 * 1024)
        var totalWritten = UInt64(header.count)

        for entry in entries {
            let pathData = Data(entry.meta.relativePath.utf8)
            guard pathData.count <= Int(UInt16.max) else { continue }
            var recHdr = Data(capacity: 2 + pathData.count + 16)
            recHdr.appendBE(UInt16(pathData.count))
            recHdr.append(pathData)
            recHdr.appendBE(entry.meta.size)
            recHdr.appendBE(UInt64(bitPattern: entry.meta.mtimeMs))
            try writeAll(fd: outFd, data: recHdr)
            totalWritten += UInt64(recHdr.count)

            if entry.meta.size > 0 {
                let inFd = Darwin.open(entry.url.path, O_RDONLY)
                guard inFd >= 0 else {
                    throw BeamlineError.ioError("Failed to read '\(entry.url.path)' while bundling")
                }
                defer { Darwin.close(inFd) }
                var remaining = entry.meta.size
                while remaining > 0 {
                    let want = Int(min(remaining, UInt64(copyBuf.count)))
                    let n = copyBuf.withUnsafeMutableBytes { ptr -> ssize_t in
                        Darwin.read(inFd, ptr.baseAddress, want)
                    }
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw BeamlineError.ioError("Bundle read error: errno \(errno)")
                    }
                    if n == 0 {
                        throw BeamlineError.ioError("Unexpected EOF bundling '\(entry.meta.relativePath)'")
                    }
                    try copyBuf.withUnsafeBytes { ptr in
                        guard let base = ptr.baseAddress else { return }
                        try writeAll(fd: outFd, pointer: base, count: n)
                    }
                    remaining -= UInt64(n)
                    totalWritten += UInt64(n)
                }
            }
        }
        return totalWritten
    }

    /// Unpacks a `BLB1` bundle file into `destinationRoot`, sanitizing paths & avoiding overwrites.
    public static func unpack(bundleURL: URL, into destinationRoot: URL) throws -> [String] {
        let inFd = Darwin.open(bundleURL.path, O_RDONLY)
        guard inFd >= 0 else {
            throw BeamlineError.ioError("Failed to open bundle for unpacking: \(bundleURL.path)")
        }
        defer { Darwin.close(inFd) }

        let hdr = try readExact(fd: inFd, count: 8)
        guard Array(hdr[0..<4]) == magic else {
            throw BeamlineError.protocolViolation("Invalid bundle magic")
        }
        let count = Int(hdr.readUInt32BE(at: 4))
        var savedPaths: [String] = []
        savedPaths.reserveCapacity(count)
        var copyBuf = [UInt8](repeating: 0, count: 1024 * 1024)
        let fm = FileManager.default

        for _ in 0..<count {
            let pathLenData = try readExact(fd: inFd, count: 2)
            let pathLen = Int(pathLenData.readUInt16BE(at: 0))
            let pathData = try readExact(fd: inFd, count: pathLen)
            let rawPath = String(data: pathData, encoding: .utf8) ?? "file_\(UUID().uuidString.prefix(8))"
            let meta = try readExact(fd: inFd, count: 16)
            var remaining = meta.readUInt64BE(at: 0)
            let safeRel = TransferEngine.sanitizeRelativePath(rawPath)
            let target = TransferEngine.uniqueDestinationURL(root: destinationRoot, relativePath: safeRel)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

            let outFd = Darwin.open(target.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard outFd >= 0 else {
                throw BeamlineError.ioError("Failed to create unpacked file '\(target.path)'")
            }
            while remaining > 0 {
                let want = Int(min(remaining, UInt64(copyBuf.count)))
                let n = copyBuf.withUnsafeMutableBytes { ptr -> ssize_t in
                    Darwin.read(inFd, ptr.baseAddress, want)
                }
                if n <= 0 {
                    Darwin.close(outFd)
                    if n < 0 && errno == EINTR { continue }
                    throw BeamlineError.ioError("Unexpected EOF unpacking bundle")
                }
                try copyBuf.withUnsafeBytes { ptr in
                    guard let base = ptr.baseAddress else { return }
                    try writeAll(fd: outFd, pointer: base, count: n)
                }
                remaining -= UInt64(n)
            }
            Darwin.close(outFd)
            savedPaths.append(target.path)
        }
        return savedPaths
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            try writeAll(fd: fd, pointer: base, count: raw.count)
        }
    }

    private static func writeAll(fd: Int32, pointer: UnsafeRawPointer, count: Int) throws {
        var sent = 0
        while sent < count {
            let n = Darwin.write(fd, pointer.advanced(by: sent), count - sent)
            if n < 0 {
                if errno == EINTR { continue }
                throw BeamlineError.ioError("Bundle write error: errno \(errno)")
            }
            sent += n
        }
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        var got = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while got < count {
                let n = Darwin.read(fd, base.advanced(by: got), count - got)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw BeamlineError.ioError("Bundle read error: errno \(errno)")
                }
                if n == 0 {
                    throw BeamlineError.ioError("Unexpected EOF in bundle")
                }
                got += n
            }
        }
        return data
    }
}
