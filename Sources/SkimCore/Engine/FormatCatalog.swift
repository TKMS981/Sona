import Foundation

/// Converts untrusted metadata into validated models and UI choices.
public enum FormatCatalog {
    public static let maxFormats = 500

    /// Extensions that, with unknown codecs, mean "audio only".
    static let audioExtensions: Set<String> = ["m4a", "mp3", "opus", "ogg", "oga", "aac", "flac", "wav", "weba", "mka"]

    static func metadata(from raw: RawVideoInfo) -> VideoMetadata {
        let formats = (raw.formats?.elements ?? []).prefix(maxFormats).compactMap(mediaFormat)
        return VideoMetadata(
            id: raw.id ?? "",
            title: raw.title.map(cleanDisplay) ?? "Untitled",
            uploader: (raw.channel ?? raw.uploader).map(cleanDisplay),
            duration: raw.duration.flatMap { $0 >= 0 && $0 < 1e7 ? $0 : nil },
            extractor: raw.extractorKey.map(cleanDisplay),
            formats: formats
        )
    }

    /// Throws `EngineError.playlistNotSupported` for playlists and multi-video posts:
    /// with `--flat-playlist` yt-dlp returns their entry list instead of formats.
    public static func decodeMetadata(_ data: Data) throws -> VideoMetadata {
        let raw = try JSONDecoder().decode(RawVideoInfo.self, from: data)
        if raw.type == "playlist" || raw.type == "multi_video" {
            throw EngineError.playlistNotSupported(entries: raw.entryCount)
        }
        // Sona: live streams are not supported.
        if raw.isLive == true { throw EngineError.liveStreamNotSupported }
        return metadata(from: raw)
    }

    static func mediaFormat(_ f: RawFormat) -> MediaFormat? {
        // Invalid IDs are dropped here, so they can never reach `-f`.
        guard let id = try? FormatID(f.formatID) else { return nil }
        // Storyboards / image tracks are useless to us.
        if f.ext == "mhtml" || f.formatNote == "storyboard" { return nil }

        let ext = (f.ext ?? "bin").lowercased()
        let width = f.width.flatMap(intInRange)
        let height = f.height.flatMap(intInRange)
        let video = presence(f.vcodec)
        let audio = presence(f.acodec)

        // yt-dlp: "none" = the stream is absent, null = unknown. Unknown is common for
        // direct files and generic pages; dropping those would leave no video rows at all.
        let hasVideo: Bool = switch video {
        case .present: true
        case .absent: false
        case .unknown:
            // Unknown video counts as video unless the file is plainly audio.
            !audioExtensions.contains(ext) && !(audio == .present && width == nil && height == nil)
        }
        let hasAudio: Bool = switch audio {
        case .present: true
        case .absent: false
        // Unknown audio next to a *known* video codec is a video-only stream (manifests
        // declare audio separately); next to unknown video it is a muxed file.
        case .unknown: video != .present
        }
        guard hasVideo || hasAudio else { return nil }

        let exact = f.filesize.flatMap(validBytes)
        let approx = f.filesizeApprox.flatMap(validBytes)
        return MediaFormat(
            formatID: id,
            ext: ext,
            width: width,
            height: height,
            fps: f.fps.flatMap { $0 > 0 && $0 < 1000 ? $0 : nil },
            videoCodec: hasVideo ? normalizeCodec(f.vcodec) : nil,
            audioCodec: hasAudio ? normalizeCodec(f.acodec) : nil,
            hasVideo: hasVideo,
            hasAudio: hasAudio,
            videoFamily: hasVideo ? (video == .present ? VideoCodecFamily(codec: f.vcodec) : .unknown) : nil,
            audioFamily: hasAudio ? (audio == .present ? AudioCodecFamily(codec: f.acodec) : .unknown) : nil,
            bitrate: f.tbr ?? f.vbr,
            audioBitrate: f.abr,
            size: exact ?? approx,
            sizeIsApproximate: exact == nil && approx != nil,
            note: f.formatNote.map(cleanDisplay)
        )
    }

    private enum Presence { case present, absent, unknown }

    private static func presence(_ codec: String?) -> Presence {
        guard let codec, !codec.isEmpty else { return .unknown }
        return codec == "none" ? .absent : .present
    }

    // MARK: Choices

    /// Video rows (one per height, chosen by `policy`), a SOURCE row for streams without a
    /// reported resolution, an AUTO row when there is no format list, then audio rows.
    public static func choices(for meta: VideoMetadata, policy: SelectionPolicy = SelectionPolicy()) -> [FormatChoice] {
        let audioOnly = meta.formats.filter { $0.hasAudio && !$0.hasVideo }
        let pairedAudio = pick(audioOnly, preferred: policy.preferredAudio().map { set in { $0.audioFamily.map(set.contains) ?? false } }, rank: audioRank)

        var rows: [FormatChoice] = []
        let videos = meta.formats.filter(\.hasVideo)
        let preferVideo = policy.preferredVideo().map { set in { (f: MediaFormat) in f.videoFamily.map(set.contains) ?? false } }

        let byHeight = Dictionary(grouping: videos.compactMap { f in f.height.map { ($0, f) } }, by: \.0)
        for h in byHeight.keys.sorted(by: >) {
            guard let f = pick(byHeight[h]!.map(\.1), preferred: preferVideo, rank: videoRank) else { continue }
            if let row = videoRow(.video(height: h), f, pairedAudio: pairedAudio, meta: meta, policy: policy) {
                rows.append(row)
            }
        }
        if let f = pick(videos.filter { $0.height == nil }, preferred: preferVideo, rank: videoRank),
           let row = videoRow(.source, f, pairedAudio: pairedAudio, meta: meta, policy: policy) {
            rows.append(row)
        }
        if rows.isEmpty && meta.formats.isEmpty {
            rows.append(FormatChoice(
                kind: .automatic, selector: .bestVideoAudio, height: nil, fps: nil, codec: nil,
                bitrate: nil, estimatedSize: nil, isEstimatedSize: false,
                container: VideoContainer.resolve(requested: policy.container, video: .unknown, audio: .unknown, sourceExtension: nil),
                playback: .unknown, parts: []
            ))
        }

        rows += audioRows(meta: meta, audioOnly: audioOnly)
        return rows
    }

    private static func videoRow(
        _ kind: FormatChoice.Kind, _ f: MediaFormat, pairedAudio: MediaFormat?,
        meta: VideoMetadata, policy: SelectionPolicy
    ) -> FormatChoice? {
        let audio = f.hasAudio ? nil : pairedAudio
        let streams = [f] + (audio.map { [$0] } ?? [])
        guard let selector = try? FormatSelector(streams.map(\.formatID)) else { return nil }

        let videoFamily = f.videoFamily ?? .unknown
        let audioFamily: AudioCodecFamily? = f.hasAudio ? (f.audioFamily ?? .unknown) : audio?.audioFamily
        let container = VideoContainer.resolve(
            requested: policy.container, video: videoFamily, audio: audioFamily, sourceExtension: f.ext
        )
        let total = totalSize(of: streams, duration: meta.duration)
        return FormatChoice(
            kind: kind, selector: selector, height: f.height, fps: f.fps,
            codec: f.videoCodec, bitrate: f.bitrate,
            estimatedSize: total?.bytes, isEstimatedSize: total?.isEstimate ?? false,
            container: container,
            playback: Playback.evaluate(container: container, video: videoFamily, audio: audioFamily, hardwareAV1: policy.hardwareAV1),
            parts: streams.map { StreamPart(formatID: $0.formatID, bytes: sizeEstimate(of: $0, duration: meta.duration)?.bytes) }
        )
    }

    private static func audioRows(meta: VideoMetadata, audioOnly: [MediaFormat]) -> [FormatChoice] {
        let bestAudio = pick(audioOnly, preferred: nil, rank: audioRank)
        // M4A from an AAC source is a remux, not a re-encode.
        let bestAAC = pick(audioOnly, preferred: { $0.audioFamily == .aac }, rank: audioRank)

        return AudioFormat.allCases.map { audioFormat in
            let source = audioFormat == .m4a ? bestAAC : bestAudio
            let selector = source.flatMap { try? FormatSelector([$0.formatID]) } ?? .bestAudio
            let (codecLabel, bitrateValue, estimatedBytes): (String, Double?, Int64?) = switch audioFormat {
            case .mp3:
                ("mp3", 320, meta.duration.map { Int64($0 * 320_000 / 8) })
            case .wav:
                ("pcm", 1536, meta.duration.map { Int64($0 * 1_536_000 / 8) })
            case .m4a:
                ("aac", 256, meta.duration.map { Int64($0 * 256_000 / 8) })
            case .flac:
                ("flac", nil, nil)
            }
            return FormatChoice(
                kind: .audio(audioFormat), selector: selector, height: nil, fps: nil,
                // Converted output: always an estimate from the target bitrate.
                codec: codecLabel, bitrate: bitrateValue, estimatedSize: estimatedBytes,
                isEstimatedSize: estimatedBytes != nil,
                container: nil,
                // QuickTime / Quick Look play MP3, AAC, WAV and FLAC.
                playback: .native,
                parts: source.map { [StreamPart(formatID: $0.formatID, bytes: sizeEstimate(of: $0, duration: meta.duration)?.bytes)] } ?? []
            )
        }
    }

    /// Highest-ranked candidate, restricted to `preferred` ones when any exist.
    private static func pick(
        _ candidates: [MediaFormat],
        preferred: ((MediaFormat) -> Bool)?,
        rank: (MediaFormat) -> (Double, Double)
    ) -> MediaFormat? {
        let pool = preferred.map { p in candidates.filter(p) }.flatMap { $0.isEmpty ? nil : $0 } ?? candidates
        return pool.max { rank($0) < rank($1) }
    }

    private static func videoRank(_ f: MediaFormat) -> (Double, Double) { (f.fps ?? 0, f.bitrate ?? 0) }
    private static func audioRank(_ f: MediaFormat) -> (Double, Double) { (f.audioBitrate ?? f.bitrate ?? 0, 0) }

    // MARK: Sizes

    /// Size of one format: `filesize`, then `filesize_approx`, then bitrate × duration.
    ///
    /// HLS / DASH-manifest formats (`m3u8_native`) usually carry neither size field, and
    /// on YouTube they are often the highest-bitrate variant per height, so without the
    /// bitrate fallback the SIZE column would read "—" for every row.
    static func sizeEstimate(of f: MediaFormat, duration: Double?) -> (bytes: Int64, isEstimate: Bool)? {
        if let s = f.size { return (s, f.sizeIsApproximate) }
        let kbps = f.bitrate.flatMap { $0 > 0 ? $0 : nil }
            ?? (f.hasVideo ? nil : f.audioBitrate.flatMap { $0 > 0 ? $0 : nil })
        guard let kbps, let duration, duration > 0,
              let bytes = validBytes(kbps * 1000 / 8 * duration)
        else { return nil }
        return (bytes, true)
    }

    /// Sum over every stream the selector downloads. If any stream's size is unknown the
    /// total is unknown (nil) — a video-only figure would silently under-report.
    static func totalSize(of parts: [MediaFormat], duration: Double?) -> (bytes: Int64, isEstimate: Bool)? {
        var bytes: Int64 = 0
        var estimate = false
        for p in parts {
            guard let s = sizeEstimate(of: p, duration: duration) else { return nil }
            let (sum, overflow) = bytes.addingReportingOverflow(s.bytes)
            guard !overflow else { return nil }
            bytes = sum
            estimate = estimate || s.isEstimate
        }
        return (bytes, estimate)
    }

    private static func validBytes(_ d: Double) -> Int64? {
        d.isFinite && d > 0 && d < 1e13 ? Int64(d) : nil
    }

    static func normalizeCodec(_ c: String?) -> String? {
        guard let c, !c.isEmpty, c != "none" else { return nil }
        let head = c.split(separator: ".").first.map(String.init) ?? c
        return cleanDisplay(String(head.prefix(16)))
    }

    private static func intInRange(_ d: Double) -> Int? {
        d > 0 && d < 100_000 ? Int(d) : nil
    }

    /// Strip control / bidi-format characters from strings that will be displayed.
    public static func cleanDisplay(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            switch u.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                if u == "\n" || u == "\t" { out.append(" ") }
            default:
                out.append(u)
            }
        }
        return String(out).trimmingCharacters(in: .whitespaces)
    }

    // MARK: Batch selection

    public static func pickBatchChoice(
        from choices: [FormatChoice],
        target: BatchTarget
    ) -> FormatChoice? {
        switch target {
        case .audio(let format):
            return choices.first { $0.kind == .audio(format) }
        case .video(let maxRes):
            let videos = choices.filter(\.kind.isVideo)
            guard !videos.isEmpty else { return nil }
            if let maxH = maxRes.maxHeight {
                if let match = videos.first(where: { ($0.height ?? Int.max) <= maxH }) {
                    return match
                }
                if let lowestExplicit = videos.last(where: { $0.height != nil }) {
                    return lowestExplicit
                }
            }
            return videos.first
        }
    }
}

public enum BatchResolution: String, CaseIterable, Sendable, Hashable, Identifiable {
    case best, p1080, p720
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .best: "BEST"
        case .p1080: "1080P"
        case .p720: "720P"
        }
    }
    public var maxHeight: Int? {
        switch self {
        case .best: nil
        case .p1080: 1080
        case .p720: 720
        }
    }
}

public enum BatchTarget: Sendable, Hashable {
    case video(BatchResolution)
    case audio(AudioFormat)
}
