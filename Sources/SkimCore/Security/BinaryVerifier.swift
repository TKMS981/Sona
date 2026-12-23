import Foundation
import Darwin

public enum BinaryOrigin: String, Sendable, Codable, Hashable {
    /// Downloaded by Skim from GitHub Releases and checksum-verified.
    case managed
    /// Homebrew (`/opt/homebrew`, `/usr/local`). Trusted by ownership / permission checks.
    case homebrew
    /// `~/.yoinks/bin`. Written by another tool → trust-on-first-use with pinned SHA-256.
    case yoinks
    /// Explicit test / system location (e.g. `/bin`), used only by tests.
    case system
}

public enum BinaryVerificationError: Error, Equatable, Sendable {
    case notAbsolute(String)
    case unresolvable(String)
    case outsideAllowedRoots(String)
    case notRegularFile(String)
    case notExecutable(String)
    case writableByOthers(String)
    case untrustedOwner(String, uid_t)
    case insecureAncestor(String)
    case hashChanged(path: String, expected: String, actual: String)
    case checksum(ChecksumError)
}

/// An executable whose real path, permissions and SHA-256 have been checked.
/// `SafeProcess` only accepts this type, so an unchecked path cannot be executed.
public struct VerifiedBinary: Sendable, Hashable {
    /// Symlink-resolved real path.
    public let url: URL
    public let sha256: String
    public let origin: BinaryOrigin

    fileprivate init(url: URL, sha256: String, origin: BinaryOrigin) {
        self.url = url
        self.sha256 = sha256
        self.origin = origin
    }
}

public struct BinaryTrustPolicy: Sendable {
    /// Real (resolved) directory prefixes the binary must live under.
    public var allowedRealRoots: [String]
    /// UIDs allowed to own the binary and every ancestor directory.
    public var trustedOwners: Set<uid_t>
    /// Groups whose write bit is tolerated. Homebrew keeps `Cellar/` group-writable by
    /// `admin` (gid 80); members of that group can already modify the system via sudo,
    /// so this does not widen the trust boundary. Empty for every other origin.
    public var trustedWritableGroups: Set<gid_t>

    public init(
        allowedRealRoots: [String],
        trustedOwners: Set<uid_t> = [0, getuid()],
        trustedWritableGroups: Set<gid_t> = []
    ) {
        self.allowedRealRoots = allowedRealRoots.map { Self.canonical($0) }
        self.trustedOwners = trustedOwners
        self.trustedWritableGroups = trustedWritableGroups
    }

    public static let adminGroup: gid_t = 80

    /// Is the mode/group combination acceptable with respect to "others can write"?
    func writeBitsAcceptable(mode: mode_t, gid: gid_t) -> Bool {
        if mode & S_IWOTH != 0 { return false }
        if mode & S_IWGRP != 0 { return trustedWritableGroups.contains(gid) }
        return true
    }

    /// Roots that do not exist (yet) are kept verbatim; they simply never match.
    static func canonical(_ p: String) -> String {
        let r = FilePaths.real(p) ?? URL(fileURLWithPath: p).standardizedFileURL.path
        return r.count > 1 && r.hasSuffix("/") ? String(r.dropLast()) : r
    }
}

public enum BinaryVerifier {
    /// Full inspection: path → realpath → root allow-list → file type/mode/owner →
    /// every ancestor directory → SHA-256.
    public static func verify(
        path: String,
        origin: BinaryOrigin,
        policy: BinaryTrustPolicy,
        expectedSHA256: String? = nil
    ) throws(BinaryVerificationError) -> VerifiedBinary {
        guard path.hasPrefix("/") else { throw .notAbsolute(path) }

        guard let real = realPath(path) else { throw .unresolvable(path) }
        guard policy.allowedRealRoots.contains(where: { FilePaths.isStrictlyInside(real, $0) }) else {
            throw .outsideAllowedRoots(real)
        }

        var st = stat()
        guard lstat(real, &st) == 0 else { throw .unresolvable(real) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { throw .notRegularFile(real) }
        guard st.st_mode & S_IXUSR != 0, access(real, X_OK) == 0 else { throw .notExecutable(real) }
        guard policy.writeBitsAcceptable(mode: st.st_mode, gid: st.st_gid) else { throw .writableByOthers(real) }
        guard policy.trustedOwners.contains(st.st_uid) else { throw .untrustedOwner(real, st.st_uid) }

        try checkAncestors(of: real, policy: policy)

        let digest: String
        do { digest = try ChecksumVerifier.sha256(ofFileAt: URL(fileURLWithPath: real)) } catch { throw .checksum(error) }

        if let expectedSHA256 {
            let expected: String
            do { expected = try ChecksumVerifier.normalizeDigest(expectedSHA256) } catch { throw .checksum(error) }
            guard ChecksumVerifier.digestsMatch(expected, digest) else {
                throw .hashChanged(path: real, expected: expected, actual: digest)
            }
        }
        return VerifiedBinary(url: URL(fileURLWithPath: real), sha256: digest, origin: origin)
    }

    /// Re-check immediately before launch: same checks, and the hash must be unchanged.
    public static func revalidate(
        _ binary: VerifiedBinary,
        policy: BinaryTrustPolicy
    ) throws(BinaryVerificationError) -> VerifiedBinary {
        try verify(path: binary.url.path, origin: binary.origin, policy: policy, expectedSHA256: binary.sha256)
    }

    static func realPath(_ path: String) -> String? { FilePaths.real(path) }

    /// No ancestor directory may be group/world-writable (that would allow swapping the
    /// binary) unless it is root-owned and sticky, and each must have a trusted owner.
    private static func checkAncestors(of real: String, policy: BinaryTrustPolicy) throws(BinaryVerificationError) {
        var dir = (real as NSString).deletingLastPathComponent
        while true {
            var st = stat()
            guard lstat(dir, &st) == 0 else { throw .unresolvable(dir) }
            let rootSticky = st.st_uid == 0 && st.st_mode & S_ISVTX != 0
            if !policy.writeBitsAcceptable(mode: st.st_mode, gid: st.st_gid) && !rootSticky {
                throw .insecureAncestor(dir)
            }
            // root-owned system ancestors (/, /Users, /private …) are always acceptable.
            guard st.st_uid == 0 || policy.trustedOwners.contains(st.st_uid) else { throw .insecureAncestor(dir) }
            if dir == "/" { break }
            dir = (dir as NSString).deletingLastPathComponent
        }
    }
}
