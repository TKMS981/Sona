import Foundation
import SkimCore
import WhisperBatchCore

/// Skim の機能（yt-dlp の操作）をリンク取り込みの形にまとめたもの。XPC サービスの中で動く。
public actor SkimEngine {
    private let binaries: BinaryManager
    private let supervisor = ProcessSupervisor()
    private let ytdlp: YtDlpActor
    private let workRoot: URL
    private var configured = false
    private var version: String?
    /// 直前に調べた内容。解析の直後の取り込みで、yt-dlp をもう一度起動して調べ直さないため
    private var recent: (url: ValidatedURL, metadata: VideoMetadata, at: ContinuousClock.Instant)?

    public init(locations: EngineLocations = .standard(),
                workRoot: URL = FileManager.default.temporaryDirectory) {
        let binaries = BinaryManager(locations: locations)
        self.binaries = binaries
        self.workRoot = workRoot
        ytdlp = YtDlpActor(binaries: binaries, supervisor: supervisor, workRoot: workRoot)
    }

    public func status() async -> LinkEngineStatus {
        // 設定画面を開くたびに探し直す（後からインストールした場合にも反映する）
        configured = false
        try? await configureIfNeeded()
        let tools = await ytdlp.binariesInUse
        let ffmpeg: VerifiedBinary? = if let found = tools.ffmpeg { found } else { await binaries.discoverFFmpeg() }
        return LinkEngineStatus(ytDlpVersion: configured ? version : nil,
                                ytDlpPath: configured ? tools.ytdlp?.url.path : nil,
                                hasFFmpeg: ffmpeg != nil)
    }

    public func analyze(_ link: String) async throws -> LinkMedia {
        let url = try Self.validate(link)
        let (metadata, hasFFmpeg) = try await metadata(url)
        let choices = Self.usableChoices(for: metadata, hasFFmpeg: hasFFmpeg)
        var heights: [Int?] = []
        var audio: [String] = []
        for choice in choices {
            switch choice.kind {
            case .video(let height): heights.append(height)
            case .source, .automatic: heights.append(nil)
            case .audio(let format): audio.append(format.rawValue)
            }
        }
        return LinkMedia(title: metadata.title, duration: metadata.duration, site: metadata.extractor,
                         videoHeights: heights, audioFormats: audio)
    }

    /// 取り込んで `output` に書き、内容の形式（拡張子）を返す
    public func fetch(_ link: String, target: LinkTarget, output: FileHandle,
                      progress: @escaping @Sendable (LinkProgress) -> Void) async throws -> String {
        let url = try Self.validate(link)
        progress(LinkProgress(stage: .analyzing))
        let (metadata, hasFFmpeg) = try await metadata(url)
        let plan = try Self.plan(target, metadata: metadata, hasFFmpeg: hasFFmpeg)

        let folder = try WorkDirectory(root: workRoot)
        defer { folder.cleanup() }
        let request = DownloadRequest(url: url, selector: plan.selector, mode: plan.mode, title: "media",
                                      destination: try SafeDestination(folder.url), parts: plan.parts)
        var saved: URL?
        var fraction = MonotonicFraction()
        do {
            progress(LinkProgress(stage: .downloading))
            for try await event in ytdlp.download(request) {
                switch event {
                case .stage(.merging):
                    progress(LinkProgress(stage: .converting))
                case .progress(let p):
                    fraction.record(p.fraction)
                    progress(LinkProgress(stage: .downloading,
                                          fraction: fraction.hasMeasurement ? fraction.peak : nil))
                case .saved(let file):
                    saved = file
                case .stage:
                    break
                }
            }
        } catch {
            throw Self.map(error)
        }
        try Task.checkCancellation()
        guard let saved else { throw LinkImportError.downloadFailed(detail: "no output file") }
        try Self.copy(saved, to: output)
        return saved.pathExtension.lowercased()
    }

    public func shutdown() async {
        await supervisor.terminateAll()
    }

    // MARK: - 準備

    private func configureIfNeeded() async throws {
        guard !configured else { return }
        switch await binaries.discoverYtDlp() {
        case .ready(let binary):
            let ffmpeg = await binaries.discoverFFmpeg()
            do {
                version = try await ytdlp.configure(ytdlp: binary, ffmpeg: ffmpeg)
            } catch {
                throw Self.map(error)
            }
            configured = true
        case .needsTrust, .integrityFailure:
            throw LinkImportError.toolUntrusted
        case .notFound:
            throw LinkImportError.toolMissing
        }
    }

    private func metadata(_ url: ValidatedURL) async throws -> (VideoMetadata, hasFFmpeg: Bool) {
        try await configureIfNeeded()
        if let recent, recent.url == url, ContinuousClock.now - recent.at < .seconds(600) {
            return (recent.metadata, await ytdlp.binariesInUse.ffmpeg != nil)
        }
        do {
            let metadata = try await ytdlp.fetchMetadata(url)
            recent = (url, metadata, .now)
            return (metadata, await ytdlp.binariesInUse.ffmpeg != nil)
        } catch {
            try Task.checkCancellation()
            throw Self.map(error)
        }
    }

    static func validate(_ link: String) throws -> ValidatedURL {
        let url: ValidatedURL
        do {
            url = try URLValidator.validate(link)
        } catch URLValidationError.privateNetworkHost {
            throw LinkImportError.privateNetwork
        } catch {
            throw LinkImportError.invalidURL
        }
        if PlaylistDetector.isPlaylistOnly(url) { throw LinkImportError.playlist }
        return url
    }

    /// ffmpeg がなければ、結合や変換が必要な形式は出さない
    static func usableChoices(for metadata: VideoMetadata, hasFFmpeg: Bool) -> [FormatChoice] {
        FormatCatalog.choices(for: metadata).filter { choice in
            if hasFFmpeg { return true }
            if case .audio = choice.kind { return false }
            return choice.selector.streamCount == 1
        }
    }

    struct Plan {
        var selector: FormatSelector
        var mode: DownloadMode
        var parts: [StreamPart]?
    }

    static func plan(_ target: LinkTarget, metadata: VideoMetadata, hasFFmpeg: Bool) throws -> Plan {
        let choices = usableChoices(for: metadata, hasFFmpeg: hasFFmpeg)
        switch target {
        case .transcription:
            if hasFFmpeg, let m4a = choices.first(where: { $0.kind == .audio(.m4a) }) {
                return Plan(selector: m4a.selector, mode: .audio(.m4a), parts: m4a.parts.isEmpty ? nil : m4a.parts)
            }
            // ffmpeg がないときは、そのまま読み込める形式（AAC / MP3 を含む 1 本のファイル）を選ぶ
            let readable = metadata.formats.filter { format in
                format.hasAudio && ["m4a", "mp3", "mp4", "m4v", "mov", "aac", "wav", "flac"].contains(format.ext)
                    && [.aac, .mp3, .flac, .unknown].contains(format.audioFamily ?? .unknown)
            }
            // 音声だけのものを優先し、同じ種類ならビットレートの低い方（小さいファイル）にする
            let best = readable.min { a, b in
                if a.hasVideo != b.hasVideo { return !a.hasVideo }
                return (a.bitrate ?? .infinity) < (b.bitrate ?? .infinity)
            }
            guard let best else { throw LinkImportError.ffmpegRequired }
            return Plan(selector: try FormatSelector([best.formatID]), mode: .videoAsDelivered,
                        parts: [StreamPart(formatID: best.formatID, bytes: best.size)])
        case .video(let height):
            let choice = choices.first { choice in
                switch choice.kind {
                case .video(let h): h == height
                case .source, .automatic: height == nil
                case .audio: false
                }
            }
            guard let choice else { throw LinkImportError.unsupportedSite }
            let mode: DownloadMode = if let container = choice.container, hasFFmpeg {
                .video(container)
            } else {
                .videoAsDelivered
            }
            return Plan(selector: choice.selector, mode: mode, parts: choice.parts.isEmpty ? nil : choice.parts)
        case .audio(let name):
            guard let format = AudioFormat(rawValue: name),
                  let choice = choices.first(where: { $0.kind == .audio(format) }) else {
                throw LinkImportError.ffmpegRequired
            }
            return Plan(selector: choice.selector, mode: .audio(format), parts: choice.parts.isEmpty ? nil : choice.parts)
        }
    }

    // MARK: - 失敗の分類

    static func map(_ error: any Error) -> any Error {
        switch error {
        case is CancellationError, is LinkImportError:
            return error
        case EngineError.playlistNotSupported:
            return LinkImportError.playlist
        case EngineError.liveStreamNotSupported:
            return LinkImportError.liveStream
        case EngineError.metadataUnavailable(let message):
            return classify(message)
        case ProcessError.cancelled:
            return CancellationError()
        case ProcessError.nonZeroExit(_, let tail):
            return classify(YtDlpActor.summarize(tail))
        case ProcessError.timedOut:
            return LinkImportError.downloadFailed(detail: "timed out")
        case is BinaryManagerError:
            return LinkImportError.toolUntrusted
        default:
            return LinkImportError.downloadFailed(detail: FormatCatalog.cleanDisplay(String(String(describing: error).prefix(300))))
        }
    }

    /// yt-dlp の `ERROR:` の行から理由を分類する
    static func classify(_ message: String) -> LinkImportError {
        let m = message.lowercased()
        func has(_ words: String...) -> Bool { words.contains { m.contains($0) } }
        if has("drm") { return .drmProtected }
        if has("unsupported url") { return .unsupportedSite }
        if has("sign in", "log in", "login", "logged-in", "members-only", "members only", "private video",
               "--cookies", "authentication", "subscribers", "premium", "purchase", "confirm your age",
               "http error 401", "http error 402") { return .signInRequired }
        if has("video unavailable", "has been removed", "not available", "does not exist",
               "http error 404", "http error 410") { return .unavailable }
        let detail = message.replacingOccurrences(of: "ERROR: ", with: "")
        return .downloadFailed(detail: detail.count > 160 ? detail.prefix(160) + "…" : detail)
    }

    private static func copy(_ file: URL, to output: FileHandle) throws {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        try output.truncate(atOffset: 0)
        while let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty {
            try Task.checkCancellation()
            try output.write(contentsOf: chunk)
        }
    }
}
