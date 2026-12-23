import Foundation
import Darwin

/// Enumerates and signals a process and all of its descendants.
///
/// `Process.terminate()` only reaches the direct child. yt-dlp (a PyInstaller bootloader
/// that forks the real Python interpreter) spawns ffmpeg as a grandchild, so the whole
/// tree has to be signalled. A snapshot is taken *before* the root dies, because
/// orphans are re-parented to launchd and could no longer be found via the root.
enum ProcessTree {
    struct Member: Hashable, Sendable {
        let pid: pid_t
        /// Start time (µs since epoch) — guards against PID reuse before SIGKILL.
        let startTime: UInt64
    }

    /// Descendants deepest-first, root last.
    static func snapshot(root: pid_t, maxDepth: Int = 16) -> [Member] {
        var ordered: [Member] = []
        var visited = Set<pid_t>()

        func visit(_ pid: pid_t, depth: Int) {
            guard depth <= maxDepth, visited.insert(pid).inserted else { return }
            for child in children(of: pid) { visit(child, depth: depth + 1) }
            if let start = startTime(of: pid) { ordered.append(Member(pid: pid, startTime: start)) }
        }
        visit(root, depth: 0)
        return ordered
    }

    static func children(of pid: pid_t) -> [pid_t] {
        var capacity = 64
        while capacity <= 8192 {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let n = buffer.withUnsafeMutableBytes { raw in
                proc_listchildpids(pid, raw.baseAddress, Int32(raw.count))
            }
            guard n >= 0 else { return [] }
            if Int(n) < capacity { return Array(buffer.prefix(Int(n))).filter { $0 > 0 } }
            capacity *= 4
        }
        return []
    }

    static func startTime(of pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec &* 1_000_000 &+ info.pbi_start_tvusec
    }

    static func isAlive(_ m: Member) -> Bool {
        guard kill(m.pid, 0) == 0 || errno == EPERM else { return false }
        return startTime(of: m.pid) == m.startTime
    }

    /// Sends `signal` to every member that is still the same process.
    static func signal(_ members: [Member], _ sig: Int32) {
        for m in members where isAlive(m) {
            kill(m.pid, sig)
        }
    }
}
