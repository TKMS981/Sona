import Foundation
import CoreServices

public enum EngineError: Error, Equatable, Sendable {
    case notConfigured
    case malformedArguments
    case metadataUnavailable(String)
    case noOutputFile
    /// The link is a playlist / multi-video post (entry count when known). Skim saves
    /// one video at a time.
    case playlistNotSupported(entries: Int?)
    /// Sona: the link is a live stream that has not ended.
    case liveStreamNotSupported
}

public struct DownloadRequest: Sendable {
    public let url: ValidatedURL
    /// Sent as `--referer` (embedding page) for hosts that refuse requests without it.
    public let referer: ValidatedURL?
    public let selector: FormatSelector
    public let mode: DownloadMode
    public let title: String
    public let destination: SafeDestination
    /// Streams in download order with size estimates (weights the progress gauge).
    public let parts: [StreamPart]

    public init(url: ValidatedURL, referer: ValidatedURL? = nil, selector: FormatSelector, mode: DownloadMode,
                title: String, destination: SafeDestination, parts: [StreamPart]? = nil) {
        self.url = url
        self.referer = referer
        self.selector = selector
        self.mode = mode
        self.title = title
        self.destination = destination
        self.parts = parts ?? selector.formatIDs.map { StreamPart(formatID: $0, bytes: nil) }
    }

    /// Per-stream share of the job when every stream's size is known, else nil.
    var streamWeights: [Double]? {
        guard parts.count > 1 else { return nil }
        let sizes = parts.compactMap(\.bytes)
        guard sizes.count == parts.count else { return nil }
        let total = sizes.reduce(0, +)
        guard total > 0 else { return nil }
        return sizes.map { Double($0) / Double(total) }
    }
}

/// Owns the configured engine binaries and runs yt-dlp jobs.
public actor YtDlpActor {
    private let binaries: BinaryManager
    private let supervisor: ProcessSupervisor
    private let workRoot: URL

    private var ytdlp: VerifiedBinary?
    private var ffmpeg: VerifiedBinary?
    private var capabilities = YtDlpCapabilities(supportsNoPluginDirs: false)
    public private(set) var version: String?

    public init(binaries: BinaryManager, supervisor: ProcessSupervisor, workRoot: URL = FileManager.default.temporaryDirectory) {
        self.binaries = binaries
        self.supervisor = supervisor
        self.workRoot = workRoot
    }

    /// Installs the binaries and probes the yt-dlp version (for capability gating).
    @discardableResult
    public func configure(ytdlp: VerifiedBinary, ffmpeg: VerifiedBinary?) async throws -> String {
        // Nothing is stored until the probe succeeds, so a binary that fails to start (or
        // whose capabilities are unknown) can never be used for a job.
        self.ytdlp = nil
        self.ffmpeg = nil
        let yt = try await binaries.revalidate(ytdlp)
        try await probe(yt)
        self.ytdlp = yt
        self.ffmpeg = ffmpeg
        return version ?? ""
    }

    /// The binaries currently in use (they can change after a Homebrew upgrade).
    public var binariesInUse: (ytdlp: VerifiedBinary?, ffmpeg: VerifiedBinary?) { (ytdlp, ffmpeg) }

    /// Runs `--version` and sets the capability gates.
    private func probe(_ yt: VerifiedBinary) async throws {
        let work = try WorkDirectory(root: workRoot)
        defer { work.cleanup() }
        let result = try await SafeProcess.run(
            ProcessSpec(
                binary: yt,
                arguments: ArgumentBuilder.version(),
                environment: environment(work: work),
                workingDirectory: work.url,
                stdoutLimit: 4096,
                timeout: .seconds(30)
            ),
            supervisor: supervisor
        )
        let v = FormatCatalog.cleanDisplay(String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        capabilities = YtDlpCapabilities(versionString: v)
        version = String(v.prefix(32))
    }

    // MARK: Re-validation (with Homebrew re-discovery)

    /// Re-checks yt-dlp before a launch. A Homebrew copy that no longer verifies (after
    /// `brew upgrade` the Cellar path changes and `brew cleanup` removes the old one) is
    /// looked up again through normal discovery — the same trust checks as at start-up —
    /// and re-probed. Managed and `~/.yoinks` copies are pinned by hash: a failure there
    /// means the file was changed, so it is never "re-discovered" around.
    private func validatedYtDlp() async throws -> VerifiedBinary {
        guard let ytdlp else { throw EngineError.notConfigured }
        do {
            return try await binaries.revalidate(ytdlp)
        } catch {
            guard ytdlp.origin == .homebrew,
                  case .ready(let fresh) = await binaries.discoverYtDlp(),
                  fresh.origin == .homebrew
            else { throw error }
            try await probe(fresh)
            self.ytdlp = fresh
            return fresh
        }
    }

    /// Same for ffmpeg (only ever discovered from Homebrew).
    private func validatedFFmpeg() async throws -> VerifiedBinary? {
        guard let ffmpeg else { return nil }
        do {
            return try await binaries.revalidate(ffmpeg)
        } catch {
            guard ffmpeg.origin == .homebrew, let fresh = await binaries.discoverFFmpeg() else { throw error }
            self.ffmpeg = fresh
            return fresh
        }
    }

    public func fetchMetadata(_ url: ValidatedURL, referer: ValidatedURL? = nil) async throws -> VideoMetadata {
        let yt = try await validatedYtDlp()
        let argv = ArgumentBuilder.metadata(url: url, referer: referer, capabilities: capabilities)
        guard ArgumentBuilder.isWellFormed(argv, url: url) else { throw EngineError.malformedArguments }

        let work = try WorkDirectory(root: workRoot)
        defer { work.cleanup() }
        do {
            let result = try await SafeProcess.run(
                ProcessSpec(
                    binary: yt, arguments: argv, environment: environment(work: work),
                    workingDirectory: work.url, stdoutLimit: 32 << 20, timeout: .seconds(90)
                ),
                supervisor: supervisor
            )
            return try FormatCatalog.decodeMetadata(result.stdout)
        } catch let ProcessError.nonZeroExit(_, tail) {
            throw EngineError.metadataUnavailable(Self.summarize(tail))
        }
    }

    public nonisolated func download(_ request: DownloadRequest) -> AsyncThrowingStream<DownloadEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.performDownload(request) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Task.isCancelled ? ProcessError.cancelled : error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func performDownload(_ req: DownloadRequest, emit: @Sendable (DownloadEvent) -> Void) async throws {
        let yt = try await validatedYtDlp()
        let ff = try await validatedFFmpeg()

        let work = try WorkDirectory(root: workRoot)
        defer { work.cleanup() }

        let argv = ArgumentBuilder.download(
            url: req.url, referer: req.referer, selector: req.selector, mode: req.mode,
            workDirectory: work, ffmpeg: ff, capabilities: capabilities
        )
        guard ArgumentBuilder.isWellFormed(argv, url: req.url) else { throw EngineError.malformedArguments }

        emit(.stage(.extracting))
        var finalPath: String?
        var finished = 0
        var stage = DownloadStage.extracting
        // AUTO rows (constant selector) report one stream: yt-dlp may download one or two,
        // and the monotonic display keeps the gauge from dropping on the second.
        let streams = req.mode.isAudio ? 1 : max(req.parts.count, 1)
        let weights = streams == req.parts.count ? req.streamWeights : nil

        let lines = SafeProcess.lines(
            ProcessSpec(
                binary: yt, arguments: argv, environment: environment(work: work, ffmpeg: ff),
                // Streaming mode keeps no output in memory (lines are bounded by
                // LineSplitter), so the cap only guards against a runaway child; it must
                // not cut off progress output of a legitimately long download.
                workingDirectory: work.url, stdoutLimit: 1 << 30, stderrLimit: 256 << 20
            ),
            supervisor: supervisor
        )

        for try await line in lines {
            let text: String
            switch line {
            case .stdout(let s), .stderr(let s): text = s
            }
            switch ProgressParser.parse(text) {
            case let .progress(status, downloaded, total, speed, eta, formatID, fragmentIndex, fragmentCount):
                if status == "finished" {
                    finished += 1
                    if finished >= streams, stage < .merging {
                        stage = .merging
                        emit(.stage(.merging))
                    }
                } else if stage == .extracting {
                    // Which stream: by reported format_id, else by how many have finished.
                    let index = formatID.flatMap { id in req.parts.firstIndex { $0.formatID == id } }
                        .map { $0 + 1 } ?? min(finished + 1, streams)
                    emit(.progress(DownloadProgress(
                        downloadedBytes: downloaded, totalBytes: total, speed: speed, eta: eta,
                        streamIndex: min(index, streams), streamCount: streams, weights: weights,
                        fragmentIndex: fragmentIndex, fragmentCount: fragmentCount
                    )))
                }
            case .merging, .postProcessing:
                if stage < .merging {
                    stage = .merging
                    emit(.stage(.merging))
                }
            case .finalPath(let p):
                finalPath = p
            case .other:
                break
            }
        }
        try Task.checkCancellation()

        guard let finalPath else { throw EngineError.noOutputFile }
        // `place` re-checks that the file lies inside the work directory, is a regular file
        // (not a symlink), has an allowed extension, and moves it without overwriting.
        let saved = try req.destination.place(URL(fileURLWithPath: finalPath), from: work.url, title: req.title)
        Self.markQuarantined(saved)
        emit(.saved(saved))
        emit(.stage(.saved))
    }

    /// Tag the saved file like a browser download (`com.apple.quarantine`), so the system
    /// treats it as Internet-sourced content. Best effort; the origin URL is not recorded.
    static func markQuarantined(_ url: URL) {
        var file = url
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineAgentNameKey as String: "Sona",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
        ]
        try? file.setResourceValues(values)
    }

    /// HOME points at the per-job work directory: yt-dlp then cannot pick up anything
    /// from the user's real home (config, `~/.yt-dlp-plugins`, `~/.config/yt-dlp/plugins`,
    /// `.netrc`) even on versions too old for `--no-plugin-dirs`.
    private func environment(work: WorkDirectory, ffmpeg: VerifiedBinary? = nil) -> [String: String] {
        ProcessEnvironment.minimal(
            home: work.url.path,
            temporaryDirectory: work.url.path,
            extraSearchPaths: ffmpeg.map { [$0.url.deletingLastPathComponent().path] } ?? []
        )
    }

    /// Last `ERROR:` line, stripped of control characters, for display.
    public static func summarize(_ stderr: String) -> String {
        let lines = stderr.split(whereSeparator: \.isNewline).map(String.init)
        let pick = lines.last(where: { $0.hasPrefix("ERROR:") }) ?? lines.last ?? "yt-dlp failed"
        return FormatCatalog.cleanDisplay(String(pick.prefix(300)))
    }
}
