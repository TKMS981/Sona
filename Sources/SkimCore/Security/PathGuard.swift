import Foundation
import Darwin

public enum PathGuardError: Error, Equatable, Sendable {
    case notAbsolute
    case notADirectory(String)
    case notWritable(String)
    case systemLocation(String)
    case invalidComponent(String)
    case escapesDestination(String)
    case sourceOutsideWorkDirectory(String)
    case sourceNotRegularFile(String)
    case noFreeName
    case moveFailed(Int32)
}

/// A destination directory that exists, is a real directory (symlinks resolved)
/// and is not a system location. Everything Skim saves goes through `place(_:…)`.
public struct SafeDestination: Sendable, Hashable {
    /// Fully resolved, symlink-free directory path.
    public let directory: URL

    private static let forbiddenPrefixes = [
        "/System", "/bin", "/sbin", "/usr", "/etc", "/private/etc", "/private/var/db",
        "/Library", "/Applications", "/dev", "/cores", "/opt",
    ]

    public init(_ candidate: URL) throws(PathGuardError) {
        guard candidate.isFileURL, candidate.path.hasPrefix("/") else { throw .notAbsolute }
        guard let path = FilePaths.real(candidate.path) else { throw .notADirectory(candidate.path) }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            throw .notADirectory(path)
        }
        if path == "/" || Self.forbiddenPrefixes.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            throw .systemLocation(path)
        }
        guard access(path, W_OK) == 0 else { throw .notWritable(path) }
        directory = URL(fileURLWithPath: path, isDirectory: true)
    }

    public static func defaultDownloads() throws(PathGuardError) -> SafeDestination {
        let url = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
        return try SafeDestination(url)
    }

    /// Resolve `filename` inside the destination. `filename` must be exactly one path component.
    public func resolve(filename: String) throws(PathGuardError) -> URL {
        guard !filename.isEmpty, filename != ".", filename != "..",
              !filename.contains("/"), !filename.contains("\0"),
              filename.utf8.count <= 255
        else { throw .invalidComponent(filename) }

        // No `standardizedFileURL`: it would rewrite /private/var → /var. The component is
        // already proven to be a single, non-dot name, so plain appending is exact.
        let candidate = directory.appendingPathComponent(filename, isDirectory: false)
        guard candidate.deletingLastPathComponent().path == directory.path,
              FilePaths.isStrictlyInside(candidate.path, directory.path)
        else { throw .escapesDestination(candidate.path) }
        return candidate
    }

    /// Move a finished file out of a work directory into the destination, under a sanitised
    /// name. Never overwrites: an existing name gets " (2)", " (3)", … appended.
    ///
    /// - Parameters:
    ///   - source: path reported by yt-dlp (`after_move:filepath`). Must be a regular file
    ///     (not a symlink) located inside `workDirectory`.
    @discardableResult
    public func place(
        _ source: URL,
        from workDirectory: URL,
        title: String
    ) throws -> URL {
        guard let work = FilePaths.real(workDirectory.path) else {
            throw PathGuardError.sourceOutsideWorkDirectory(workDirectory.path)
        }
        // The source itself must not be a symlink (lstat on the path exactly as reported).
        var st = stat()
        guard lstat(source.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw PathGuardError.sourceNotRegularFile(source.path)
        }
        // Then its canonical location (catches "work/../x" and symlinked parents).
        guard let resolvedSrc = FilePaths.real(source.path),
              FilePaths.isStrictlyInside(resolvedSrc, work)
        else {
            throw PathGuardError.sourceOutsideWorkDirectory(source.path)
        }
        let src = URL(fileURLWithPath: resolvedSrc)

        let ext = try FilenameSanitizer.validateExtension(src.pathExtension)
        let stem = FilenameSanitizer.sanitizeStem(title)

        for attempt in 1...999 {
            let name = attempt == 1 ? "\(stem).\(ext)" : "\(stem) (\(attempt)).\(ext)"
            let dest = try resolve(filename: name)
            switch Self.exclusiveMove(from: resolvedSrc, to: dest.path) {
            case .moved:
                return dest
            case .exists:
                continue
            case .failed(let code):
                throw PathGuardError.moveFailed(code)
            }
        }
        throw PathGuardError.noFreeName
    }

    private enum MoveResult { case moved, exists, failed(Int32) }

    /// Atomic no-clobber move. Across volumes: exclusive copy to a unique temporary name
    /// in the destination directory, then an exclusive rename — so a failed save never
    /// leaves a truncated file under the final name, and nothing else is ever removed.
    private static func exclusiveMove(from src: String, to dst: String) -> MoveResult {
        if renamex_np(src, dst, UInt32(RENAME_EXCL)) == 0 { return .moved }
        let err = errno
        if err == EEXIST { return .exists }
        guard err == EXDEV else { return .failed(err) }

        let dir = (dst as NSString).deletingLastPathComponent
        let partial = (dir as NSString).appendingPathComponent(".skim-partial-\(UUID().uuidString)")
        let flags = copyfile_flags_t(COPYFILE_DATA | COPYFILE_STAT | COPYFILE_XATTR | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        guard copyfile(src, partial, nil, flags) == 0 else {
            let copyErr = errno
            if copyErr != EEXIST { unlink(partial) }   // unique name → only ever our own file
            return .failed(copyErr)
        }
        if renamex_np(partial, dst, UInt32(RENAME_EXCL)) == 0 {
            unlink(src)
            return .moved
        }
        let renameErr = errno
        unlink(partial)
        return renameErr == EEXIST ? .exists : .failed(renameErr)
    }
}

/// A per-job scratch directory (mode 0700) that yt-dlp writes into. Removed on `cleanup()`.
public struct WorkDirectory: Sendable {
    public let url: URL

    public init(root: URL = FileManager.default.temporaryDirectory) throws {
        let rootPath = FilePaths.real(root.path) ?? root.standardizedFileURL.path
        let base = URL(fileURLWithPath: rootPath, isDirectory: true)
            .appendingPathComponent("Skim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: base, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        url = base
    }

    public func cleanup() {
        try? FileManager.default.removeItem(at: url)
    }
}
