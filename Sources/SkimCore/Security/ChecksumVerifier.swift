import Foundation
import CryptoKit

public enum ChecksumError: Error, Equatable, Sendable {
    case unreadable(String)
    case malformedDigest(String)
    case entryNotFound(String)
    case mismatch(expected: String, actual: String)
}

public enum ChecksumVerifier {
    /// Streaming SHA-256 of a file (1 MiB chunks). Returns lower-case hex.
    public static func sha256(ofFileAt url: URL) throws(ChecksumError) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw .unreadable(url.path) }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do { chunk = try handle.read(upToCount: 1 << 20) } catch { throw .unreadable(url.path) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hex(hasher.finalize())
    }

    public static func sha256(of data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    /// Normalises and validates a hex digest (64 hex chars). Accepts a `sha256:` prefix
    /// as used by the GitHub Releases API `digest` field.
    public static func normalizeDigest(_ raw: String) throws(ChecksumError) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("sha256:") { s.removeFirst("sha256:".count) }
        guard s.utf8.count == 64, s.utf8.allSatisfy(\.isHexDigit) else { throw .malformedDigest(raw) }
        return s
    }

    /// Parses a `sha256sum`-style file (`<hex>  <name>` or `<hex> *<name>`), e.g. yt-dlp's
    /// `SHA2-256SUMS`, and returns the digest for `filename`. Duplicate conflicting entries fail.
    public static func digest(for filename: String, inSumsFile text: String) throws(ChecksumError) -> String {
        var found: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            var name = parts[1].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") { name.removeFirst() }
            guard name == filename else { continue }
            let digest = try normalizeDigest(String(parts[0]))
            if let found, found != digest { throw .malformedDigest("conflicting entries for \(filename)") }
            found = digest
        }
        guard let found else { throw .entryNotFound(filename) }
        return found
    }

    /// Constant-time comparison of two normalised hex digests.
    public static func digestsMatch(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count, x.count == 64 else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    public static func verify(fileAt url: URL, expected: String) throws(ChecksumError) {
        let expectedNorm = try normalizeDigest(expected)
        let actual = try sha256(ofFileAt: url)
        guard digestsMatch(expectedNorm, actual) else { throw .mismatch(expected: expectedNorm, actual: actual) }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
