import Foundation
import CryptoKit
import Security
import zlib

public enum BeamlineCrypto {
    /// IEEE CRC32 matching Java/Android `java.util.zip.CRC32`.
    public static func crc32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            var c = zlib.crc32(0, nil, 0)
            var remaining = raw.count
            var offset = 0
            let step = Int(uInt.max)
            while remaining > 0 {
                let n = min(remaining, step)
                c = zlib.crc32(c, ptr.advanced(by: offset), uInt(n))
                offset += n
                remaining -= n
            }
            return UInt32(c & 0xFFFFFFFF)
        }
    }

    public static func crc32(pointer: UnsafeRawPointer, count: Int) -> UInt32 {
        guard count > 0 else { return 0 }
        let ptr = pointer.assumingMemoryBound(to: Bytef.self)
        return UInt32(zlib.crc32(0, ptr, uInt(count)) & 0xFFFFFFFF)
    }

    public static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        if status != errSecSuccess {
            for i in 0..<count {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return Data(bytes)
    }

    public static func randomHex(byteCount: Int = 32) -> String {
        hexEncode(randomBytes(count: byteCount))
    }

    public static func randomPin() -> String {
        let value = Int.random(in: 100000...999999)
        return String(format: "%06d", value)
    }

    public static func hexEncode(_ data: Data) -> String {
        let chars: [Character] = Array("0123456789abcdef")
        var out = String()
        out.reserveCapacity(data.count * 2)
        for b in data {
            out.append(chars[Int(b >> 4)])
            out.append(chars[Int(b & 0x0F)])
        }
        return out
    }

    public static func hexDecode(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    public static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    public static func hmacSHA256Hex(key: Data, message: String) -> String {
        hexEncode(hmacSHA256(key: key, message: Data(message.utf8)))
    }

    public static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) {
            diff |= x ^ y
        }
        return diff == 0
    }

    public static func sha256Hex(_ data: Data) -> String {
        hexEncode(Data(SHA256.hash(data: data)))
    }

    public static func sha256Raw(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// Deterministic Merkle-style root over ordered per-chunk SHA-256 digests:
    /// SHA-256("BLN-MERKLE-V1" || H(chunk_0) || H(chunk_1) || ... || H(chunk_{n-1})).
    /// Matches Kotlin `BeamlineCrypto.merkleRootHex`.
    public static func merkleRootHex(chunkDigests: [Data]) -> String {
        var hasher = SHA256()
        hasher.update(data: Data("BLN-MERKLE-V1".utf8))
        for digest in chunkDigests {
            hasher.update(data: digest)
        }
        return hexEncode(Data(hasher.finalize()))
    }

    /// Derive the 32-byte AES-256-GCM chunk key from sessionToken.
    public static func deriveChunkKey(sessionToken: Data) -> SymmetricKey {
        var material = Data()
        material.reserveCapacity(sessionToken.count + BeamlineConstants.gcmKeySalt.count)
        material.append(sessionToken)
        material.append(BeamlineConstants.gcmKeySalt)
        let digest = SHA256.hash(data: material)
        return SymmetricKey(data: digest)
    }

    /// AAD binding chunk metadata to prevent replay/reordering attacks.
    public static func chunkAAD(fileId: UInt32, chunkIndex: UInt32, offset: UInt64, plaintextLength: UInt32) -> Data {
        var buf = Data(capacity: 20)
        buf.appendBE(fileId)
        buf.appendBE(chunkIndex)
        buf.appendBE(offset)
        buf.appendBE(plaintextLength)
        return buf
    }

    /// Wire format: [12-byte nonce][ciphertext][16-byte tag]
    public static func sealChunk(
        plaintext: Data,
        key: SymmetricKey,
        fileId: UInt32,
        chunkIndex: UInt32,
        offset: UInt64
    ) throws -> Data {
        let nonceBytes = randomBytes(count: 12)
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let aad = chunkAAD(
            fileId: fileId,
            chunkIndex: chunkIndex,
            offset: offset,
            plaintextLength: UInt32(plaintext.count)
        )
        let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        var out = Data(capacity: 12 + sealed.ciphertext.count + 16)
        out.append(nonceBytes)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    public static func openChunk(
        wirePayload: Data,
        key: SymmetricKey,
        fileId: UInt32,
        chunkIndex: UInt32,
        offset: UInt64,
        plaintextLength: UInt32
    ) throws -> Data {
        guard wirePayload.count >= 28 else {
            throw BeamlineError.protocolViolation("Encrypted chunk too short")
        }
        let s = wirePayload.startIndex
        let nonceData = wirePayload[s..<(s + 12)]
        let tagStart = wirePayload.endIndex - 16
        let ciphertext = wirePayload[(s + 12)..<tagStart]
        let tag = wirePayload[tagStart..<wirePayload.endIndex]
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        let aad = chunkAAD(
            fileId: fileId,
            chunkIndex: chunkIndex,
            offset: offset,
            plaintextLength: plaintextLength
        )
        return try AES.GCM.open(box, using: key, authenticating: aad)
    }

    /// Streams SHA-256 of a local file without loading it into RAM.
    public static func sha256OfFile(at path: String, bufferSize: Int = 4 * 1024 * 1024) throws -> String {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else {
            throw BeamlineError.ioError("Failed to open file for SHA-256: \(path)")
        }
        defer { Darwin.close(fd) }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while true {
            let n = buffer.withUnsafeMutableBytes { ptr -> ssize_t in
                Darwin.read(fd, ptr.baseAddress, bufferSize)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw BeamlineError.ioError("Read error computing SHA-256: errno \(errno)")
            }
            if n == 0 { break }
            buffer.withUnsafeBytes { ptr in
                if let base = ptr.baseAddress {
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: n))
                }
            }
        }
        return hexEncode(Data(hasher.finalize()))
    }
}

public extension Data {
    mutating func appendBE(_ value: UInt16) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendBE(_ value: UInt32) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendBE(_ value: UInt64) {
        var v = value.bigEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readUInt16BE(at offset: Int) -> UInt16 {
        let s = startIndex + offset
        return (UInt16(self[s]) << 8) | UInt16(self[s + 1])
    }

    func readUInt32BE(at offset: Int) -> UInt32 {
        let s = startIndex + offset
        return (UInt32(self[s]) << 24)
            | (UInt32(self[s + 1]) << 16)
            | (UInt32(self[s + 2]) << 8)
            | UInt32(self[s + 3])
    }

    func readUInt64BE(at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(at: offset))
        let lo = UInt64(readUInt32BE(at: offset + 4))
        return (hi << 32) | lo
    }
}
