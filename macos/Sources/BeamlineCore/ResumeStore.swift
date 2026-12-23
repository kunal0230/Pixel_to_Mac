import Foundation
import CryptoKit

/// Tracks completed chunk ranges for resumable multi-lane transfers.
public final class ResumeTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let sidecarURL: URL
    private var state: PersistedResumeState
    private var dirtyCount = 0
    private var deleted = false

    public struct PersistedResumeState: Codable, Sendable {
        public var fingerprint: String
        public var sessionId: String
        public var chunkSize: Int
        public var files: [String: [ChunkRange]] // fileId as String key for clean JSON
        public var updatedAt: Date
    }

    public static func fingerprint(senderDeviceId: String, files: [FileMetadata], chunkSize: Int) -> String {
        var material = "\(senderDeviceId)|\(chunkSize)"
        for f in files.sorted(by: { $0.fileId < $1.fileId }) {
            material += "|\(f.fileId):\(f.relativePath):\(f.size):\(f.mtimeMs)"
        }
        return BeamlineCrypto.sha256Hex(Data(material.utf8)).prefix(24).description
    }

    public init(stagingRoot: URL, fingerprint: String, sessionId: String, chunkSize: Int) {
        self.sidecarURL = stagingRoot.appendingPathComponent("\(fingerprint).resume.json")
        if let data = try? Data(contentsOf: sidecarURL),
           let loaded = try? JSONDecoder().decode(PersistedResumeState.self, from: data),
           loaded.fingerprint == fingerprint,
           loaded.chunkSize == chunkSize {
            self.state = loaded
        } else {
            self.state = PersistedResumeState(
                fingerprint: fingerprint,
                sessionId: sessionId,
                chunkSize: chunkSize,
                files: [:],
                updatedAt: Date()
            )
        }
    }

    public var effectiveSessionId: String {
        lock.lock()
        defer { lock.unlock() }
        return state.sessionId
    }

    public func resumeFileStates(for files: [FileMetadata]) -> [ResumeFileState] {
        lock.lock()
        defer { lock.unlock() }
        return files.map { f in
            let ranges = state.files[String(f.fileId)] ?? []
            return ResumeFileState(fileId: f.fileId, completedRanges: ranges, chunkSize: state.chunkSize)
        }
    }

    public func markCompleted(fileId: UInt32, chunkIndex: UInt32) {
        var shouldFlush = false
        lock.lock()
        let key = String(fileId)
        var ranges = state.files[key] ?? []
        Self.insert(chunkIndex: chunkIndex, into: &ranges)
        state.files[key] = ranges
        state.updatedAt = Date()
        dirtyCount += 1
        if dirtyCount >= 8 {
            dirtyCount = 0
            shouldFlush = true
        }
        lock.unlock()
        if shouldFlush {
            flush()
        }
    }

    public func isComplete(fileId: UInt32, totalChunks: UInt32) -> Bool {
        if totalChunks == 0 { return true }
        lock.lock()
        defer { lock.unlock() }
        let ranges = state.files[String(fileId)] ?? []
        return ranges.count == 1 && ranges[0].start == 0 && ranges[0].end >= totalChunks
    }

    public func completedChunkCount(fileId: UInt32) -> UInt32 {
        lock.lock()
        defer { lock.unlock() }
        let ranges = state.files[String(fileId)] ?? []
        return ranges.reduce(0) { $0 + ($1.end - $1.start) }
    }

    public func flush() {
        lock.lock()
        guard !deleted else { lock.unlock(); return }
        let snapshot = state
        lock.unlock()
        try? FileManager.default.createDirectory(
            at: sidecarURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: sidecarURL, options: .atomic)
        }
    }

    public func deleteSidecar() {
        lock.lock()
        deleted = true
        lock.unlock()
        try? FileManager.default.removeItem(at: sidecarURL)
    }

    public static func insert(chunkIndex: UInt32, into ranges: inout [ChunkRange]) {
        let end = chunkIndex &+ 1
        var merged = ChunkRange(start: chunkIndex, end: end)
        var out: [ChunkRange] = []
        out.reserveCapacity(ranges.count + 1)
        var placed = false

        for r in ranges {
            if r.end < merged.start {
                out.append(r)
            } else if merged.end < r.start {
                if !placed {
                    out.append(merged)
                    placed = true
                }
                out.append(r)
            } else {
                merged.start = min(merged.start, r.start)
                merged.end = max(merged.end, r.end)
            }
        }
        if !placed {
            out.append(merged)
        }
        ranges = out
    }

    public static func missingChunkIndices(totalChunks: UInt32, completedRanges: [ChunkRange]) -> [UInt32] {
        guard totalChunks > 0 else { return [] }
        let sorted = completedRanges.sorted { $0.start < $1.start }
        var missing: [UInt32] = []
        var cursor: UInt32 = 0
        for r in sorted {
            if r.start > cursor {
                for c in cursor..<min(r.start, totalChunks) {
                    missing.append(c)
                }
            }
            if r.end > cursor {
                cursor = min(r.end, totalChunks)
            }
            if cursor >= totalChunks { break }
        }
        if cursor < totalChunks {
            for c in cursor..<totalChunks {
                missing.append(c)
            }
        }
        return missing
    }
}
