import Foundation

/// Builds the child-process environment from scratch. Nothing is inherited from Skim's
/// own environment, so `DYLD_*`, `PYTHONPATH`, `PYTHONSTARTUP`, proxy variables etc.
/// can never leak into yt-dlp / ffmpeg.
public enum ProcessEnvironment {
    public static let baseSearchPath = ["/usr/bin", "/bin"]

    public static func minimal(
        home: String = NSHomeDirectory(),
        temporaryDirectory: String,
        extraSearchPaths: [String] = []
    ) -> [String: String] {
        let pathEntries = (extraSearchPaths + baseSearchPath).filter(isSafePathEntry)
        var seen = Set<String>()
        let path = pathEntries.filter { seen.insert($0).inserted }.joined(separator: ":")

        return [
            "PATH": path,
            "HOME": isSafePathEntry(home) ? home : "/var/empty",
            "TMPDIR": isSafePathEntry(temporaryDirectory) ? temporaryDirectory : "/var/empty",
            "LC_ALL": "en_US.UTF-8",
            "LANG": "en_US.UTF-8",
            "PYTHONIOENCODING": "utf-8",
            "PYTHONDONTWRITEBYTECODE": "1",
            "PYTHONNOUSERSITE": "1",
            "NO_COLOR": "1",
        ]
    }

    /// Absolute, no `:` (PATH separator), no NUL / newline, no `..` components.
    static func isSafePathEntry(_ p: String) -> Bool {
        guard p.hasPrefix("/"), !p.contains(":"), !p.contains("\0"), !p.contains("\n") else { return false }
        return !p.split(separator: "/").contains("..")
    }
}
