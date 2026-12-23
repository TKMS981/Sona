import Foundation
import Darwin

/// Path canonicalisation via realpath(3).
///
/// Foundation's `resolvingSymlinksInPath()` rewrites `/private/var/...` back to `/var/...`
/// (a symlink), which breaks prefix comparisons, so security checks use this instead.
enum FilePaths {
    /// Fully resolved path of an existing file or directory, or nil.
    static func real(_ path: String) -> String? {
        guard let p = realpath(path, nil) else { return nil }
        defer { free(p) }
        return String(cString: p)
    }

    /// `child` is strictly inside `directory` (both already canonical).
    static func isStrictlyInside(_ child: String, _ directory: String) -> Bool {
        let dir = directory.hasSuffix("/") ? directory : directory + "/"
        return child.hasPrefix(dir) && child.count > dir.count
    }
}
