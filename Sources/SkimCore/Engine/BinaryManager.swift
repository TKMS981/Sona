import Foundation
import Darwin

public struct EngineLocations: Sendable {
    /// Skim-managed binaries (mode 0700).
    public var managedDirectory: URL
    /// Manifest + trust store (mode 0700).
    public var stateDirectory: URL
    public var homebrewPrefixes: [String]
    public var yoinksDirectory: URL

    public init(managedDirectory: URL, stateDirectory: URL, homebrewPrefixes: [String], yoinksDirectory: URL) {
        self.managedDirectory = managedDirectory
        self.stateDirectory = stateDirectory
        self.homebrewPrefixes = homebrewPrefixes
        self.yoinksDirectory = yoinksDirectory
    }

    public static func standard() -> EngineLocations {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let state = support.appendingPathComponent("Skim", isDirectory: true)
        return EngineLocations(
            managedDirectory: state.appendingPathComponent("bin", isDirectory: true),
            stateDirectory: state,
            homebrewPrefixes: ["/opt/homebrew", "/usr/local"],
            yoinksDirectory: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".yoinks/bin", isDirectory: true)
        )
    }
}

/// A binary that passed structural checks but needs explicit user consent (TOFU).
public struct TrustCandidate: Sendable, Hashable {
    public let path: String
    public let sha256: String
    /// Non-nil when a previously pinned hash no longer matches (binary was replaced).
    public let previouslyPinnedSHA256: String?
}

public enum YtDlpDiscovery: Sendable, Hashable {
    case ready(VerifiedBinary)
    case needsTrust(TrustCandidate)
    /// The managed copy exists but its hash differs from the manifest.
    case integrityFailure(path: String)
    case notFound
}

public enum BinaryManagerError: Error, Equatable, Sendable {
    case invalidReleaseTag(String)
    case assetMissing(String)
    case digestMissing
    case checksumSourcesDisagree(api: String, sums: String)
    case trustCandidateChanged
    case verification(BinaryVerificationError)
    case checksum(ChecksumError)
}

/// Locates, verifies, pins and installs the external engine binaries.
public actor BinaryManager {
    public static let ytDlpAssetName = "yt-dlp_macos"
    public static let latestReleaseAPI = URL(string: "https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")!
    public static let maxBinaryBytes = 200 << 20

    private let locations: EngineLocations
    private let fetcher: any ReleaseFetching

    public init(locations: EngineLocations = .standard(), fetcher: any ReleaseFetching = GitHubReleaseFetcher()) {
        self.locations = locations
        self.fetcher = fetcher
    }

    // MARK: Policies

    public nonisolated func policy(for origin: BinaryOrigin) -> BinaryTrustPolicy {
        switch origin {
        case .managed:
            BinaryTrustPolicy(allowedRealRoots: [locations.managedDirectory.path])
        case .homebrew:
            BinaryTrustPolicy(
                allowedRealRoots: locations.homebrewPrefixes.map { $0 + "/Cellar" },
                trustedWritableGroups: [BinaryTrustPolicy.adminGroup]
            )
        case .yoinks:
            BinaryTrustPolicy(allowedRealRoots: [locations.yoinksDirectory.path], trustedOwners: [getuid()])
        case .system:
            BinaryTrustPolicy(allowedRealRoots: ["/bin", "/usr/bin"], trustedOwners: [0])
        }
    }

    private var managedYtDlpPath: String { locations.managedDirectory.appendingPathComponent("yt-dlp").path }
    private var manifestURL: URL { locations.stateDirectory.appendingPathComponent("managed.json") }
    private var trustStoreURL: URL { locations.stateDirectory.appendingPathComponent("trust.json") }

    // MARK: Discovery

    /// Order: managed → Homebrew → ~/.yoinks (TOFU).
    public func discoverYtDlp() -> YtDlpDiscovery {
        if FileManager.default.fileExists(atPath: managedYtDlpPath) {
            if let manifest = loadManifest() {
                if let b = try? BinaryVerifier.verify(
                    path: managedYtDlpPath, origin: .managed, policy: policy(for: .managed),
                    expectedSHA256: manifest.sha256
                ) {
                    return .ready(b)
                }
            }
            return .integrityFailure(path: managedYtDlpPath)
        }

        for prefix in locations.homebrewPrefixes {
            let path = prefix + "/bin/yt-dlp"
            if let b = try? BinaryVerifier.verify(path: path, origin: .homebrew, policy: policy(for: .homebrew)) {
                return .ready(b)
            }
        }

        let yoinksPath = locations.yoinksDirectory.appendingPathComponent("yt-dlp").path
        if let b = try? BinaryVerifier.verify(path: yoinksPath, origin: .yoinks, policy: policy(for: .yoinks)) {
            let pinned = loadTrustStore()[b.url.path]
            if let pinned, ChecksumVerifier.digestsMatch(pinned, b.sha256) { return .ready(b) }
            return .needsTrust(TrustCandidate(path: b.url.path, sha256: b.sha256, previouslyPinnedSHA256: pinned))
        }
        return .notFound
    }

    /// Pin a TOFU candidate after the user approved it. Re-verifies so the file the user
    /// saw is exactly the file that gets pinned.
    public func trust(_ candidate: TrustCandidate) throws -> VerifiedBinary {
        let b: VerifiedBinary
        do {
            b = try BinaryVerifier.verify(
                path: candidate.path, origin: .yoinks, policy: policy(for: .yoinks),
                expectedSHA256: candidate.sha256
            )
        } catch {
            throw BinaryManagerError.trustCandidateChanged
        }
        var store = loadTrustStore()
        store[b.url.path] = b.sha256
        try writeJSON(store, to: trustStoreURL)
        return b
    }

    public func discoverFFmpeg() -> VerifiedBinary? {
        for prefix in locations.homebrewPrefixes {
            if let b = try? BinaryVerifier.verify(path: prefix + "/bin/ffmpeg", origin: .homebrew, policy: policy(for: .homebrew)) {
                return b
            }
        }
        return nil
    }

    /// Called immediately before every launch.
    public func revalidate(_ binary: VerifiedBinary) throws -> VerifiedBinary {
        do {
            return try BinaryVerifier.revalidate(binary, policy: policy(for: binary.origin))
        } catch {
            throw BinaryManagerError.verification(error)
        }
    }

    // MARK: Install (GitHub Releases, SHA-256 verified)

    struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let digest: String?
            let size: Int?
        }
        let tagName: String
        let assets: [Asset]
        enum CodingKeys: String, CodingKey { case tagName = "tag_name", assets }
    }

    /// `2025.10.22` or `2025.10.22.1` — anything else could alter the URL path.
    static func validateTag(_ tag: String) throws(BinaryManagerError) -> String {
        let parts = tag.split(separator: ".", omittingEmptySubsequences: false)
        guard (3...4).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.count <= 8 && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              parts[0].count == 4
        else { throw .invalidReleaseTag(tag) }
        return tag
    }

    /// Downloads the latest `yt-dlp_macos`, and only makes it executable if its SHA-256
    /// matches **both** the release's `SHA2-256SUMS` and the GitHub API asset digest.
    @discardableResult
    public func installLatestYtDlp() async throws -> VerifiedBinary {
        let releaseData = try await fetcher.data(from: Self.latestReleaseAPI, maxBytes: 2 << 20)
        let release = try JSONDecoder().decode(GitHubRelease.self, from: releaseData)
        let tag = try Self.validateTag(release.tagName)

        guard let asset = release.assets.first(where: { $0.name == Self.ytDlpAssetName }) else {
            throw BinaryManagerError.assetMissing(Self.ytDlpAssetName)
        }
        guard let rawDigest = asset.digest else { throw BinaryManagerError.digestMissing }

        // URLs are constructed from the validated tag; asset URLs from JSON are ignored.
        let base = "https://github.com/yt-dlp/yt-dlp/releases/download/\(tag)/"
        let sumsData = try await fetcher.data(from: URL(string: base + "SHA2-256SUMS")!, maxBytes: 64 << 10)

        let apiDigest: String
        let sumsDigest: String
        do {
            apiDigest = try ChecksumVerifier.normalizeDigest(rawDigest)
            sumsDigest = try ChecksumVerifier.digest(for: Self.ytDlpAssetName, inSumsFile: String(decoding: sumsData, as: UTF8.self))
        } catch {
            throw BinaryManagerError.checksum(error)
        }
        guard ChecksumVerifier.digestsMatch(apiDigest, sumsDigest) else {
            throw BinaryManagerError.checksumSourcesDisagree(api: apiDigest, sums: sumsDigest)
        }

        try ensurePrivateDirectory(locations.stateDirectory)
        try ensurePrivateDirectory(locations.managedDirectory)

        let staging = locations.managedDirectory.appendingPathComponent(".staging-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try await fetcher.download(from: URL(string: base + Self.ytDlpAssetName)!, maxBytes: Self.maxBinaryBytes, to: staging)

        // Not executable until verified.
        chmod(staging.path, 0o600)
        do {
            try ChecksumVerifier.verify(fileAt: staging, expected: sumsDigest)
        } catch {
            throw BinaryManagerError.checksum(error)
        }
        chmod(staging.path, 0o700)

        let finalPath = managedYtDlpPath
        guard rename(staging.path, finalPath) == 0 else {
            throw BinaryManagerError.verification(.unresolvable(finalPath))
        }
        try writeJSON(Manifest(sha256: sumsDigest, tag: tag), to: manifestURL)

        do {
            return try BinaryVerifier.verify(
                path: finalPath, origin: .managed, policy: policy(for: .managed), expectedSHA256: sumsDigest
            )
        } catch {
            throw BinaryManagerError.verification(error)
        }
    }

    // MARK: Persistence

    struct Manifest: Codable, Equatable {
        let sha256: String
        let tag: String
    }

    private func loadManifest() -> Manifest? {
        guard let data = try? Data(contentsOf: manifestURL),
              let m = try? JSONDecoder().decode(Manifest.self, from: data),
              (try? ChecksumVerifier.normalizeDigest(m.sha256)) != nil
        else { return nil }
        return m
    }

    private func loadTrustStore() -> [String: String] {
        guard let data = try? Data(contentsOf: trustStoreURL),
              let s = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return s
    }

    private func writeJSON(_ value: some Encodable, to url: URL) throws {
        try ensurePrivateDirectory(url.deletingLastPathComponent())
        let data = try JSONEncoder().encode(value)
        try data.write(to: url, options: [.atomic])
        chmod(url.path, 0o600)
    }

    private func ensurePrivateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(url.path, 0o700)
    }
}
