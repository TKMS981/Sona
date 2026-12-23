import Foundation
import Darwin
import os

public enum ProcessError: Error, Equatable, Sendable {
    case invalidArgument
    case launchFailed(String)
    case nonZeroExit(status: Int32, stderrTail: String)
    case outputLimitExceeded
    case timedOut
    case cancelled
}

public struct ProcessSpec: Sendable {
    public let binary: VerifiedBinary
    public let arguments: [String]
    public let environment: [String: String]
    public let workingDirectory: URL?
    public var stdoutLimit: Int
    public var stderrLimit: Int
    public var timeout: Duration?
    public var terminationGrace: Duration

    public init(
        binary: VerifiedBinary,
        arguments: [String],
        environment: [String: String],
        workingDirectory: URL? = nil,
        stdoutLimit: Int = 32 << 20,
        stderrLimit: Int = 4 << 20,
        timeout: Duration? = nil,
        terminationGrace: Duration = .seconds(3)
    ) {
        self.binary = binary
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.stdoutLimit = stdoutLimit
        self.stderrLimit = stderrLimit
        self.timeout = timeout
        self.terminationGrace = terminationGrace
    }
}

public struct ProcessResult: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderrTail: String
}

public enum ProcessLine: Sendable, Hashable {
    case stdout(String)
    case stderr(String)
}

/// Runs verified binaries **without a shell**: `executableURL` + `arguments` array,
/// stdin = /dev/null, environment built from scratch, bounded output, and a
/// SIGTERM → grace → SIGKILL shutdown that covers the whole process tree.
public enum SafeProcess {
    /// Run to completion, collecting stdout (bounded). Cancelling the calling task
    /// terminates the process tree.
    public static func run(_ spec: ProcessSpec, supervisor: ProcessSupervisor? = nil) async throws -> ProcessResult {
        let managed = try ManagedProcess(spec: spec, collectStdout: true)
        // Registered *before* launch, so a concurrent `terminateAll()` can never miss it.
        if let supervisor, !(await supervisor.register(managed)) { throw ProcessError.cancelled }
        defer { if let supervisor { Task { await supervisor.unregister(managed) } } }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<ProcessResult, any Error>) in
                managed.start(
                    onLine: { _ in },
                    onComplete: { outcome in cont.resume(with: outcome) }
                )
            }
        } onCancel: {
            managed.cancel()
        }
    }

    /// Stream stdout/stderr line by line. Ending iteration early (or cancelling the
    /// consuming task) terminates the process tree.
    public static func lines(_ spec: ProcessSpec, supervisor: ProcessSupervisor? = nil) -> AsyncThrowingStream<ProcessLine, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(4096)) { continuation in
            let managed: ManagedProcess
            do {
                managed = try ManagedProcess(spec: spec, collectStdout: false)
            } catch {
                continuation.finish(throwing: error)
                return
            }
            let launch = Task {
                // Register first, launch second: a process can never run unsupervised.
                if let supervisor, !(await supervisor.register(managed)) {
                    continuation.finish(throwing: ProcessError.cancelled)
                    return
                }
                // If the consumer already went away, `cancel()` has recorded it and
                // `start` terminates immediately after launch.
                managed.start(
                    onLine: { continuation.yield($0) },
                    onComplete: { outcome in
                        switch outcome {
                        case .success: continuation.finish()
                        case .failure(let e): continuation.finish(throwing: e)
                        }
                    }
                )
            }
            continuation.onTermination = { reason in
                if case .cancelled = reason { managed.cancel() }
                Task {
                    _ = await launch.value
                    if let supervisor { await supervisor.unregister(managed) }
                }
            }
        }
    }
}

/// Tracks every running child so the app can shut all of them down on quit.
public actor ProcessSupervisor {
    private var running: [ObjectIdentifier: ManagedProcess] = [:]
    private var closed = false

    public init() {}

    /// Returns false once shutdown has begun — the caller must not launch.
    func register(_ p: ManagedProcess) -> Bool {
        guard !closed else { return false }
        running[ObjectIdentifier(p)] = p
        return true
    }
    func unregister(_ p: ManagedProcess) { running[ObjectIdentifier(p)] = nil }

    public var runningCount: Int { running.values.filter(\.isRunning).count }

    /// SIGTERM every tree, wait for the grace period, SIGKILL survivors. Returns when
    /// all direct children have been reaped.
    /// After this call no new process can be registered (app is quitting).
    public func terminateAll() async {
        closed = true
        let all = Array(running.values)
        await withTaskGroup(of: Void.self) { group in
            for p in all { group.addTask { await p.terminate() } }
        }
        running.removeAll()
    }
}

// MARK: - ManagedProcess

final class ManagedProcess: @unchecked Sendable {
    // `Process` is only touched in `init`, `start` and for its pid; all mutable state
    // shared with Foundation's handler queues lives in `state` behind an unfair lock.
    private let process = Process()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let spec: ProcessSpec
    private let collectStdout: Bool
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var started = false
        var exited = false
        var stdoutEOF = false
        var stderrEOF = false
        var completed = false
        var status: Int32 = 0
        var failure: ProcessError?
        var stdoutData = Data()
        var stdoutBytes = 0
        var stderrBytes = 0
        var stderrTail = RingText(capacity: 8 * 1024)
        var stdoutSplitter = LineSplitter()
        var stderrSplitter = LineSplitter()
        var onLine: (@Sendable (ProcessLine) -> Void)?
        var onComplete: (@Sendable (Result<ProcessResult, any Error>) -> Void)?
        var terminating = false
        /// Every descendant ever observed (polled while running). Lets us reach
        /// grandchildren that were orphaned to launchd when the root exited.
        var descendants: [ProcessTree.Member] = []
    }

    init(spec: ProcessSpec, collectStdout: Bool) throws {
        guard spec.arguments.allSatisfy({ !$0.contains("\0") && $0.utf8.count < 64 * 1024 }) else {
            throw ProcessError.invalidArgument
        }
        guard spec.environment.allSatisfy({ !$0.key.contains("=") && !$0.key.contains("\0") && !$0.value.contains("\0") }) else {
            throw ProcessError.invalidArgument
        }
        self.spec = spec
        self.collectStdout = collectStdout

        process.executableURL = spec.binary.url          // never a shell
        process.arguments = spec.arguments
        process.environment = spec.environment           // complete replacement, nothing inherited
        process.currentDirectoryURL = spec.workingDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.qualityOfService = .utility
    }

    var isRunning: Bool {
        state.withLock { $0.started && !$0.exited }
    }

    var processIdentifier: pid_t { process.processIdentifier }

    func start(
        onLine: @escaping @Sendable (ProcessLine) -> Void,
        onComplete: @escaping @Sendable (Result<ProcessResult, any Error>) -> Void
    ) {
        state.withLock {
            $0.onLine = onLine
            $0.onComplete = onComplete
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            self?.consume(h.availableData, stream: .stdout)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            self?.consume(h.availableData, stream: .stderr)
        }
        process.terminationHandler = { [weak self] p in
            self?.didExit(status: p.terminationStatus)
        }

        if let early = state.withLock({ $0.failure }) {
            // Cancelled before launch: never start the binary at all.
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            finish(.failure(early))
            return
        }
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            finish(.failure(ProcessError.launchFailed(String(describing: error))))
            return
        }
        // The parent's copies of the write ends must be closed, or EOF never arrives.
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let alreadyCancelled = state.withLock { s -> Bool in
            s.started = true
            return s.failure == .cancelled
        }
        if alreadyCancelled { Task { await self.terminate() } }

        let root = process.processIdentifier
        Task { [weak self] in
            while let self, self.isRunning {
                self.recordDescendants(of: root)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        if let timeout = spec.timeout {
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, self.isRunning else { return }
                self.fail(.timedOut)
            }
        }
    }

    /// Requested by task cancellation / stream termination.
    func cancel() { fail(.cancelled) }

    private func fail(_ error: ProcessError) {
        let shouldTerminate = state.withLock { s -> Bool in
            if s.failure == nil { s.failure = error }
            return s.started
        }
        if shouldTerminate { Task { await self.terminate() } }
    }

    /// SIGTERM the whole tree, wait `terminationGrace`, then SIGKILL anything left.
    func terminate() async {
        let (started, alreadyTerminating) = state.withLock { s -> (Bool, Bool) in
            defer { s.terminating = true }
            return (s.started && !s.exited, s.terminating)
        }
        guard started, !alreadyTerminating else { return }

        let root = process.processIdentifier
        recordDescendants(of: root)
        var members = ProcessTree.snapshot(root: root)
        let known = state.withLock { $0.descendants }
        members += known.filter { !members.contains($0) }
        ProcessTree.signal(members, SIGTERM)

        let deadline = ContinuousClock.now.advanced(by: spec.terminationGrace)
        while ContinuousClock.now < deadline {
            if !isRunning && !members.contains(where: ProcessTree.isAlive) { return }
            try? await Task.sleep(for: .milliseconds(50))
        }

        // Re-snapshot (children may have been spawned meanwhile) and merge.
        if isRunning {
            let fresh = ProcessTree.snapshot(root: root)
            members = fresh + members.filter { !fresh.contains($0) }
        }
        ProcessTree.signal(members, SIGKILL)

        // Wait for Foundation to reap the root so no zombie remains.
        let reapDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while isRunning && ContinuousClock.now < reapDeadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func recordDescendants(of root: pid_t) {
        let seen = ProcessTree.snapshot(root: root).filter { $0.pid != root }
        guard !seen.isEmpty else { return }
        state.withLock { s in
            for m in seen where !s.descendants.contains(m) { s.descendants.append(m) }
            if s.descendants.count > 256 { s.descendants.removeFirst(s.descendants.count - 256) }
        }
    }

    /// The root exited on its own: anything it left behind (e.g. an ffmpeg whose parent
    /// crashed) gets SIGTERM, then SIGKILL after the grace period.
    private func reapOrphans() async {
        let orphans = state.withLock { s -> [ProcessTree.Member] in
            s.terminating ? [] : s.descendants
        }.filter(ProcessTree.isAlive)
        guard !orphans.isEmpty else { return }
        ProcessTree.signal(orphans, SIGTERM)
        let deadline = ContinuousClock.now.advanced(by: spec.terminationGrace)
        while ContinuousClock.now < deadline, orphans.contains(where: ProcessTree.isAlive) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        ProcessTree.signal(orphans, SIGKILL)
    }

    // MARK: Output handling

    private enum Stream { case stdout, stderr }

    private func consume(_ data: Data, stream: Stream) {
        if data.isEmpty {
            switch stream {
            case .stdout: stdoutPipe.fileHandleForReading.readabilityHandler = nil
            case .stderr: stderrPipe.fileHandleForReading.readabilityHandler = nil
            }
            let (lines, onLine) = state.withLock { s -> ([ProcessLine], (@Sendable (ProcessLine) -> Void)?) in
                var out: [ProcessLine] = []
                switch stream {
                case .stdout:
                    s.stdoutEOF = true
                    if !collectStdout, let last = s.stdoutSplitter.flush() { out.append(.stdout(last)) }
                case .stderr:
                    s.stderrEOF = true
                    if let last = s.stderrSplitter.flush() {
                        s.stderrTail.append(last + "\n")
                        out.append(.stderr(last))
                    }
                }
                return (out, s.onLine)
            }
            lines.forEach { onLine?($0) }
            completeIfDone()
            return
        }

        let (lines, onLine, exceeded) = state.withLock { s -> ([ProcessLine], (@Sendable (ProcessLine) -> Void)?, Bool) in
            switch stream {
            case .stdout:
                s.stdoutBytes += data.count
                if s.stdoutBytes > spec.stdoutLimit { return ([], nil, true) }
                if collectStdout {
                    s.stdoutData.append(data)
                    return ([], nil, false)
                }
                return (s.stdoutSplitter.append(data).map(ProcessLine.stdout), s.onLine, false)
            case .stderr:
                s.stderrBytes += data.count
                if s.stderrBytes > spec.stderrLimit { return ([], nil, true) }
                let ls = s.stderrSplitter.append(data)
                ls.forEach { s.stderrTail.append($0 + "\n") }
                return (ls.map(ProcessLine.stderr), s.onLine, false)
            }
        }
        if exceeded { fail(.outputLimitExceeded); return }
        lines.forEach { onLine?($0) }
    }

    private func didExit(status: Int32) {
        state.withLock {
            $0.exited = true
            $0.status = status
        }
        completeIfDone()
        Task { [weak self] in await self?.reapOrphans() }
        // If a grandchild still holds the pipes open, don't wait for EOF forever.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.forceEOF()
        }
    }

    private func forceEOF() {
        let pending = state.withLock { !$0.completed }
        guard pending else { return }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        state.withLock {
            $0.stdoutEOF = true
            $0.stderrEOF = true
        }
        completeIfDone()
    }

    private func completeIfDone() {
        let result: Result<ProcessResult, any Error>? = state.withLock { s in
            guard s.exited, s.stdoutEOF, s.stderrEOF, !s.completed else { return nil }
            if let f = s.failure { return .failure(f) }
            let tail = s.stderrTail.text
            guard s.status == 0 else {
                return .failure(ProcessError.nonZeroExit(status: s.status, stderrTail: tail))
            }
            return .success(ProcessResult(status: s.status, stdout: s.stdoutData, stderrTail: tail))
        }
        if let result { finish(result) }
    }

    private func finish(_ result: Result<ProcessResult, any Error>) {
        let handler = state.withLock { s -> (@Sendable (Result<ProcessResult, any Error>) -> Void)? in
            guard !s.completed else { return nil }
            s.completed = true
            s.exited = true
            let h = s.onComplete
            s.onComplete = nil
            s.onLine = nil
            return h
        }
        try? stdoutPipe.fileHandleForReading.close()
        try? stderrPipe.fileHandleForReading.close()
        handler?(result)
    }
}

// MARK: - Helpers

/// Splits a byte stream into lines on `\n` or `\r`. Over-long lines are truncated
/// (the remainder up to the next newline is discarded) to bound memory.
struct LineSplitter: Sendable {
    var maxLineBytes = 256 * 1024
    private var buffer = Data()
    private var discarding = false

    mutating func append(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data {
            if byte == 0x0A || byte == 0x0D {
                if discarding {
                    discarding = false
                } else if !buffer.isEmpty {
                    lines.append(String(decoding: buffer, as: UTF8.self))
                }
                buffer.removeAll(keepingCapacity: true)
            } else if !discarding {
                buffer.append(byte)
                if buffer.count >= maxLineBytes {
                    lines.append(String(decoding: buffer, as: UTF8.self))
                    buffer.removeAll(keepingCapacity: true)
                    discarding = true
                }
            }
        }
        return lines
    }

    mutating func flush() -> String? {
        defer { buffer.removeAll(); discarding = false }
        return buffer.isEmpty || discarding ? nil : String(decoding: buffer, as: UTF8.self)
    }
}

/// Keeps the last `capacity` characters of text (for error messages).
struct RingText: Sendable {
    let capacity: Int
    private(set) var text = ""

    init(capacity: Int) { self.capacity = capacity }

    mutating func append(_ s: String) {
        text += s
        if text.count > capacity { text = String(text.suffix(capacity)) }
    }
}
