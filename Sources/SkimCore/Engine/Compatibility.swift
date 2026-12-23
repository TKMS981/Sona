import Foundation

// MARK: - Codec families

/// Video codec family, derived from yt-dlp's `vcodec` (`avc1.640028`, `vp09.00.40.08`, …).
public enum VideoCodecFamily: String, Sendable, Hashable {
    case avc, hevc, av1, vp9, vp8, other
    /// `vcodec` was `null`: yt-dlp does not know (common for direct files / generic pages).
    case unknown

    public init(codec: String?) {
        guard let codec else { self = .unknown; return }
        let head = codec.lowercased().split(separator: ".").first.map(String.init) ?? ""
        switch head {
        case "avc1", "avc3", "h264": self = .avc
        case "hvc1", "hev1", "hevc", "h265", "bytevc1": self = .hevc
        case "av01", "av1": self = .av1
        case "vp09", "vp9": self = .vp9
        case "vp08", "vp8": self = .vp8
        default: self = .other
        }
    }
}

/// Audio codec family, derived from yt-dlp's `acodec` (`mp4a.40.2`, `opus`, …).
public enum AudioCodecFamily: String, Sendable, Hashable {
    case aac, opus, vorbis, mp3, flac, other, unknown

    public init(codec: String?) {
        guard let codec else { self = .unknown; return }
        let head = codec.lowercased().split(separator: ".").first.map(String.init) ?? ""
        switch head {
        case "mp4a", "aac": self = .aac
        case "opus": self = .opus
        case "vorbis": self = .vorbis
        case "mp3": self = .mp3
        case "flac": self = .flac
        default: self = .other
        }
    }
}

// MARK: - Selection policy

/// Which streams to prefer when several exist at the same resolution.
public enum QualityPreference: String, CaseIterable, Sendable, Hashable, Identifiable {
    /// H.264 / HEVC (+ AV1 when hardware-decodable) with AAC, for MP4 / MOV: the file
    /// plays in QuickTime Player, Quick Look, Photos and iMovie. Falls back to the best
    /// stream when a resolution has no compatible variant.
    case compatible
    /// Highest frame rate, then bitrate, regardless of codec (often VP9 / AV1).
    case best

    public var id: String { rawValue }
}

public struct SelectionPolicy: Sendable, Hashable {
    public var preference: QualityPreference
    /// The container the user asked for. A row may end up in another one when the
    /// chosen codecs cannot be stored in it (see `VideoContainer.resolve`).
    public var container: VideoContainer
    /// The Mac can decode AV1 in hardware (Apple M3 and later). Without it, AVFoundation
    /// cannot play AV1, so it is not treated as compatible.
    public var hardwareAV1: Bool

    public init(preference: QualityPreference = .compatible, container: VideoContainer = .mp4, hardwareAV1: Bool = false) {
        self.preference = preference
        self.container = container
        self.hardwareAV1 = hardwareAV1
    }

    /// Video families to prefer, or nil for "no preference — take the best".
    func preferredVideo() -> Set<VideoCodecFamily>? {
        switch container {
        case .webm:
            return [.vp9, .vp8, .av1]
        case .mp4, .mov:
            guard preference == .compatible else { return nil }
            return hardwareAV1 && container == .mp4 ? [.avc, .hevc, .av1] : [.avc, .hevc]
        case .mkv:
            return nil
        }
    }

    /// Audio families to prefer, or nil for "no preference".
    func preferredAudio() -> Set<AudioCodecFamily>? {
        switch container {
        case .webm: return [.opus, .vorbis]
        case .mp4, .mov: return preference == .compatible ? [.aac] : nil
        case .mkv: return nil
        }
    }
}

// MARK: - Containers

extension VideoContainer {
    /// Whether ffmpeg can (re)mux these streams into this container without re-encoding.
    /// `audio == nil` means the output has no audio stream. Unknown codecs are not accepted
    /// (see `resolve`). MOV, for one, cannot hold VP9 / Opus: yt-dlp aborts the remux
    /// with "Conversion failed!".
    public func accepts(video: VideoCodecFamily, audio: AudioCodecFamily?) -> Bool {
        func audioIn(_ allowed: Set<AudioCodecFamily>) -> Bool {
            audio.map(allowed.contains) ?? true
        }
        switch self {
        case .mkv:
            return true
        case .mp4:
            return [.avc, .hevc, .av1, .vp9].contains(video) && audioIn([.aac, .opus, .mp3, .flac])
        case .mov:
            return [.avc, .hevc].contains(video) && audioIn([.aac, .mp3])
        case .webm:
            return [.vp9, .vp8, .av1].contains(video) && audioIn([.opus, .vorbis])
        }
    }

    /// The container a download will actually use. Falls back to MKV (which holds any
    /// codec) instead of letting the remux fail.
    ///
    /// With unknown codecs a forced remux could fail just the same, so the requested
    /// container is kept only when the source already is that container (or it is MKV);
    /// otherwise the result is `nil` = "as delivered" (no remux; yt-dlp picks MP4 or MKV
    /// if it has to merge).
    public static func resolve(
        requested: VideoContainer,
        video: VideoCodecFamily,
        audio: AudioCodecFamily?,
        sourceExtension: String?
    ) -> VideoContainer? {
        if video == .unknown || audio == .unknown {
            if requested == .mkv { return .mkv }
            let ext = sourceExtension?.lowercased()
            let matches: Bool = switch requested {
            case .mp4: ext == "mp4" || ext == "m4v"
            case .mov: ext == "mov"
            case .webm: ext == "webm"
            case .mkv: true
            }
            return matches ? requested : nil
        }
        return requested.accepts(video: video, audio: audio) ? requested : .mkv
    }
}

/// Will the saved file play in QuickTime Player / Quick Look (AVFoundation)?
///
/// Measured on macOS 27 / Apple M5: H.264 + AAC and AV1 + AAC in MP4 play; VP9 in MP4
/// does not decode at all (AVFoundation error -11833) and Quick Look cannot thumbnail it.
public enum Playback: String, Sendable, Hashable {
    case native
    /// Needs a third-party player (VLC, IINA).
    case external
    /// Codecs were not reported; cannot tell.
    case unknown

    public static func evaluate(
        container: VideoContainer?,
        video: VideoCodecFamily,
        audio: AudioCodecFamily?,
        hardwareAV1: Bool
    ) -> Playback {
        guard let container, video != .unknown, audio != .unknown else { return .unknown }
        guard container == .mp4 || container == .mov else { return .external }
        let videoOK = video == .avc || video == .hevc || (video == .av1 && hardwareAV1)
        let audioOK = audio == nil || audio == .aac || audio == .mp3
        return videoOK && audioOK ? .native : .external
    }
}

// MARK: - Playlists

/// Recognises links that point at a playlist rather than at one video, so Skim can say so
/// before asking yt-dlp to walk hundreds of entries.
public enum PlaylistDetector {
    static let youTubeHosts: Set<String> = [
        "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com",
    ]

    /// `youtube.com/playlist?list=…`, or a `/watch` link with `list=` but no `v=`.
    /// (`watch?v=…&list=…` is a single video: yt-dlp runs with `--no-playlist`.)
    public static func isPlaylistOnly(_ url: ValidatedURL) -> Bool {
        guard youTubeHosts.contains(url.host),
              let comps = URLComponents(url: url.url, resolvingAgainstBaseURL: false)
        else { return false }
        let items = comps.queryItems ?? []
        let hasList = items.contains { $0.name == "list" && !($0.value ?? "").isEmpty }
        let hasVideo = items.contains { $0.name == "v" && !($0.value ?? "").isEmpty }
        switch comps.path {
        case "/playlist": return hasList
        case "/watch": return hasList && !hasVideo
        default: return false
        }
    }
}
