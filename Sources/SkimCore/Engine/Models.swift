import Foundation

// MARK: - Raw yt-dlp JSON (untrusted)

/// Decoded from `--dump-single-json`. Every field is optional/lenient: remote sites
/// control this data, so a malformed field must never crash or abort parsing.
struct RawVideoInfo: Decodable, Sendable {
    let id: String?
    let title: String?
    let uploader: String?
    let channel: String?
    let duration: Double?
    let extractorKey: String?
    let webpageURL: String?
    let thumbnail: String?
    let formats: LossyArray<RawFormat>?
    let type: String?
    /// Number of playlist entries (only for `_type: playlist / multi_video`).
    let entryCount: Int?
    /// Sona: a live stream never ends, so it is refused before downloading.
    let isLive: Bool?

    enum CodingKeys: String, CodingKey {
        case id, title, uploader, channel, duration, thumbnail, formats, entries
        case extractorKey = "extractor_key"
        case webpageURL = "webpage_url"
        case type = "_type"
        case isLive = "is_live"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.lenientString(.id)
        title = c.lenientString(.title)
        uploader = c.lenientString(.uploader)
        channel = c.lenientString(.channel)
        duration = c.lenientDouble(.duration)
        extractorKey = c.lenientString(.extractorKey)
        webpageURL = c.lenientString(.webpageURL)
        thumbnail = c.lenientString(.thumbnail)
        formats = try? c.decodeIfPresent(LossyArray<RawFormat>.self, forKey: .formats)
        type = c.lenientString(.type)
        isLive = try? c.decodeIfPresent(Bool.self, forKey: .isLive)
        entryCount = (try? c.decodeIfPresent(LossyArray<AnyObjectShape>.self, forKey: .entries))?.elements.count
    }
}

/// Decodes any JSON object without reading it (used to count playlist entries).
struct AnyObjectShape: Decodable, Sendable {
    init(from decoder: any Decoder) throws { _ = try decoder.container(keyedBy: AnyKey.self) }
    struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

struct RawFormat: Decodable, Sendable {
    let formatID: String
    let ext: String?
    let vcodec: String?
    let acodec: String?
    let width: Double?
    let height: Double?
    let fps: Double?
    let tbr: Double?
    let abr: Double?
    let vbr: Double?
    let filesize: Double?
    let filesizeApprox: Double?
    let formatNote: String?
    let proto: String?

    enum CodingKeys: String, CodingKey {
        case ext, vcodec, acodec, width, height, fps, tbr, abr, vbr, filesize
        case formatID = "format_id"
        case filesizeApprox = "filesize_approx"
        case formatNote = "format_note"
        case proto = "protocol"
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = c.lenientString(.formatID) else {
            throw DecodingError.keyNotFound(CodingKeys.formatID, .init(codingPath: c.codingPath, debugDescription: "format_id"))
        }
        formatID = id
        ext = c.lenientString(.ext)
        vcodec = c.lenientString(.vcodec)
        acodec = c.lenientString(.acodec)
        width = c.lenientDouble(.width)
        height = c.lenientDouble(.height)
        fps = c.lenientDouble(.fps)
        tbr = c.lenientDouble(.tbr)
        abr = c.lenientDouble(.abr)
        vbr = c.lenientDouble(.vbr)
        filesize = c.lenientDouble(.filesize)
        filesizeApprox = c.lenientDouble(.filesizeApprox)
        formatNote = c.lenientString(.formatNote)
        proto = c.lenientString(.proto)
    }
}

/// Decodes an array, silently skipping elements that fail to decode.
struct LossyArray<Element: Decodable & Sendable>: Decodable, Sendable {
    let elements: [Element]

    init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        var out: [Element] = []
        while !c.isAtEnd {
            if let e = try? c.decode(Element.self) {
                out.append(e)
            } else {
                _ = try? c.decode(Discard.self)
            }
        }
        elements = out
    }

    private struct Discard: Decodable {}
}

extension KeyedDecodingContainer {
    /// Strings are capped at 4 KiB so absurd remote values cannot balloon UI state.
    func lenientString(_ key: Key) -> String? {
        guard let s = try? decodeIfPresent(String.self, forKey: key) else { return nil }
        return s.utf8.count > 4096 ? String(s.prefix(1024)) : s
    }

    func lenientDouble(_ key: Key) -> Double? {
        if let d = try? decodeIfPresent(Double.self, forKey: key), d.isFinite { return d }
        if let s = try? decodeIfPresent(String.self, forKey: key), let d = Double(s), d.isFinite { return d }
        return nil
    }
}

// MARK: - Public, validated models

public struct VideoMetadata: Sendable, Hashable {
    public let id: String
    public let title: String
    public let uploader: String?
    public let duration: TimeInterval?
    public let extractor: String?
    public let formats: [MediaFormat]
}

public struct MediaFormat: Sendable, Hashable, Identifiable {
    public var id: FormatID { formatID }
    public let formatID: FormatID
    public let ext: String
    public let width: Int?
    public let height: Int?
    public let fps: Double?
    /// Display codec name, nil when absent or unknown.
    public let videoCodec: String?
    public let audioCodec: String?
    /// Whether the stream carries video / audio. yt-dlp reports `"none"` for "absent" and
    /// `null` for "unknown"; unknown is inferred (direct files usually report neither).
    public let hasVideo: Bool
    public let hasAudio: Bool
    /// nil when the stream has no video / audio.
    public let videoFamily: VideoCodecFamily?
    public let audioFamily: AudioCodecFamily?
    /// kbit/s
    public let bitrate: Double?
    public let audioBitrate: Double?
    /// bytes: `filesize`, else `filesize_approx`.
    public let size: Int64?
    /// True when `size` came from `filesize_approx` rather than `filesize`.
    public let sizeIsApproximate: Bool
    public let note: String?
}

/// One stream a selector downloads, with its size when known (for weighting progress).
public struct StreamPart: Sendable, Hashable {
    public let formatID: FormatID
    public let bytes: Int64?

    public init(formatID: FormatID, bytes: Int64?) {
        self.formatID = formatID
        self.bytes = bytes
    }
}

/// One selectable row in the UI.
public struct FormatChoice: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case video(height: Int)
        /// A video stream whose resolution was not reported (direct files, generic pages).
        case source
        /// No usable format list at all: let yt-dlp pick (`bestvideo*+bestaudio/best`).
        case automatic
        case audio(AudioFormat)

        var idSuffix: String {
            switch self {
            case .video: ""
            case .source: "#source"
            case .automatic: "#auto"
            case .audio(let f): "#\(f.rawValue)"
            }
        }

        public var isVideo: Bool {
            if case .audio = self { false } else { true }
        }
    }

    public var id: String { selector.argument + kind.idSuffix }
    public let kind: Kind
    public let selector: FormatSelector
    public let height: Int?
    public let fps: Double?
    public let codec: String?
    public let bitrate: Double?
    /// Total bytes for everything the selector downloads (video + paired audio).
    public let estimatedSize: Int64?
    /// True when any part of `estimatedSize` is approximate (`filesize_approx`,
    /// bitrate × duration, or a target-bitrate estimate for converted audio).
    /// The UI prefixes such sizes with "≈".
    public let isEstimatedSize: Bool
    /// The container the file will really be saved in (video rows), after falling back
    /// from one that cannot hold the chosen codecs. nil for audio rows.
    public let container: VideoContainer?
    /// Whether the saved file will play in QuickTime / Quick Look.
    public let playback: Playback
    /// The streams downloaded, in yt-dlp's download order, with sizes for weighting.
    public let parts: [StreamPart]
}

public enum VideoContainer: String, CaseIterable, Sendable, Hashable, Identifiable {
    case mp4, mkv, mov, webm
    public var id: String { rawValue }
    public var label: String { rawValue.uppercased() }
}

public enum AudioFormat: String, CaseIterable, Sendable, Hashable, Identifiable {
    case mp3, wav, m4a, flac
    public var id: String { rawValue }
    public var label: String { rawValue.uppercased() }
}

public enum DownloadMode: Sendable, Hashable {
    case video(VideoContainer)
    /// Keep the container the source delivers (codecs unknown, so a forced remux could fail).
    case videoAsDelivered
    case audio(AudioFormat)

    public var isAudio: Bool {
        if case .audio = self { true } else { false }
    }
}

public enum DownloadStage: Int, Sendable, Hashable, CaseIterable, Comparable {
    case analyzing, extracting, merging, saved
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public struct DownloadProgress: Sendable, Hashable {
    public var downloadedBytes: Int64?
    public var totalBytes: Int64?
    /// bytes/s
    public var speed: Double?
    /// seconds
    public var eta: Double?
    /// 1-based index of the stream currently downloading (for `a+b` selectors).
    public var streamIndex: Int
    public var streamCount: Int
    /// Share of the whole job per stream (sums to 1), from the catalog's size estimates.
    /// nil → streams are weighted equally.
    public var weights: [Double]?
    /// HLS / DASH: fragments completed and total (nil for plain HTTP downloads).
    public var fragmentIndex: Int64?
    public var fragmentCount: Int64?

    public init(downloadedBytes: Int64?, totalBytes: Int64?, speed: Double? = nil, eta: Double? = nil,
                streamIndex: Int = 1, streamCount: Int = 1, weights: [Double]? = nil,
                fragmentIndex: Int64? = nil, fragmentCount: Int64? = nil) {
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.speed = speed
        self.eta = eta
        self.streamIndex = streamIndex
        self.streamCount = streamCount
        self.weights = weights
        self.fragmentIndex = fragmentIndex
        self.fragmentCount = fragmentCount
    }

    /// 0...1 within the current stream.
    ///
    /// For fragmented downloads the byte ratio is only trusted between the fragments done
    /// and the next fragment boundary: yt-dlp's early `total_bytes_estimate` equals the
    /// bytes received, which would read as 100 % (measured on YouTube HLS: first line
    /// `1024 / 1024`, fragment 0 of 42).
    public var streamFraction: Double? {
        var ratio: Double?
        if let total = totalBytes, total > 0, let done = downloadedBytes {
            ratio = min(max(Double(done) / Double(total), 0), 1)
        }
        guard let n = fragmentCount, n > 0, let i = fragmentIndex, i >= 0 else { return ratio }
        let lo = min(Double(i) / Double(n), 1)
        let hi = min(Double(i + 1) / Double(n), 1)
        return ratio.map { min(max($0, lo), hi) } ?? lo
    }

    /// 0...1 across all streams. With weights, a 90 MB video + 3.5 MB audio job spends
    /// ~96 % of the gauge on the video instead of 50 %.
    public var fraction: Double? {
        guard let within = streamFraction else { return nil }
        let n = max(streamCount, 1)
        let i = min(max(streamIndex, 1), n)
        if let w = weights, w.count == n, w.allSatisfy({ $0.isFinite && $0 >= 0 }), w.reduce(0, +) > 0 {
            let sum = w.reduce(0, +)
            let before = w.prefix(i - 1).reduce(0, +)
            return min((before + within * w[i - 1]) / sum, 1)
        }
        return min((Double(i - 1) + within) / Double(n), 1)
    }
}

/// High-water mark of download progress, so the displayed figure never moves backwards.
///
/// yt-dlp revises `total_bytes_estimate` upwards mid-download (typical for HLS), which
/// makes the raw `downloaded / total` ratio dip. The UI shows the peak instead.
public struct MonotonicFraction: Sendable, Hashable {
    public private(set) var peak: Double = 0
    /// True once any update carried a measurable fraction.
    public private(set) var hasMeasurement = false

    public init() {}

    public mutating func record(_ fraction: Double?) {
        guard let f = fraction, f.isFinite else { return }
        peak = max(peak, min(max(f, 0), 1))
        hasMeasurement = true
    }

    public mutating func reset() {
        peak = 0
        hasMeasurement = false
    }
}

public enum DownloadEvent: Sendable, Hashable {
    case stage(DownloadStage)
    case progress(DownloadProgress)
    case saved(URL)
}
