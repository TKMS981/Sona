import Foundation

public enum FormatValidationError: Error, Equatable, Sendable {
    case invalidFormatID(String)
    case emptySelector
    case tooManyStreams
}

/// A yt-dlp `format_id` that came from remote metadata and was checked against
/// `^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}$`.
///
/// The first character can never be `-`, so the value can never be read as an option,
/// even if it were placed somewhere other than directly after `-f`. Hyphens later in
/// the ID are allowed (`hls-1080`, `248-drc`, `dash-video=…` is rejected because of `=`).
public struct FormatID: Sendable, Hashable, CustomStringConvertible {
    public let rawValue: String
    public var description: String { rawValue }

    public static let maxLength = 64

    public init(_ raw: String) throws(FormatValidationError) {
        guard Self.isValid(raw) else { throw .invalidFormatID(raw) }
        rawValue = raw
    }

    public static func isValid(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard (1...maxLength).contains(bytes.count) else { return false }
        // Reject any non-ASCII outright: utf8 count == unicodeScalars count.
        guard bytes.count == raw.unicodeScalars.count else { return false }
        guard isLeading(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy(isTrailing)
    }

    private static func isLeading(_ b: UInt8) -> Bool {
        b.isASCIIAlphanumeric || b == UInt8(ascii: "_")
    }

    private static func isTrailing(_ b: UInt8) -> Bool {
        isLeading(b) || b == UInt8(ascii: ".") || b == UInt8(ascii: "-")
    }
}

/// The value passed to `-f`. Built only from validated `FormatID`s joined with `+`,
/// or from a fixed constant — never from free text.
public struct FormatSelector: Sendable, Hashable, CustomStringConvertible {
    public let argument: String
    /// Number of separate streams yt-dlp will download (used to detect the merge phase).
    public let streamCount: Int
    /// The validated IDs, in order (empty for the fixed constants).
    public let formatIDs: [FormatID]

    public var description: String { argument }

    /// `137+140` style. 1–2 streams.
    public init(_ ids: [FormatID]) throws(FormatValidationError) {
        guard !ids.isEmpty else { throw .emptySelector }
        guard ids.count <= 2 else { throw .tooManyStreams }
        argument = ids.map(\.rawValue).joined(separator: "+")
        streamCount = ids.count
        formatIDs = ids
    }

    private init(constant: String, streamCount: Int) {
        argument = constant
        self.streamCount = streamCount
        formatIDs = []
    }

    /// Fixed fallbacks. These literals are part of the binary, not user input.
    public static let bestAudio = FormatSelector(constant: "bestaudio/best", streamCount: 1)
    public static let bestVideoAudio = FormatSelector(constant: "bestvideo*+bestaudio/best", streamCount: 2)
}
