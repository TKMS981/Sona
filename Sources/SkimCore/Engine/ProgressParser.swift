import Foundation

/// Parses the tagged lines emitted by the templates in `ArgumentBuilder`.
public enum ProgressParser {
    public enum Line: Sendable, Hashable {
        /// `formatID`: the stream being downloaded (nil when not reported / invalid).
        /// `fragmentIndex` / `fragmentCount`: fragments done / total for HLS & DASH.
        case progress(status: String, downloaded: Int64?, total: Int64?, speed: Double?, eta: Double?,
                      formatID: FormatID?, fragmentIndex: Int64?, fragmentCount: Int64?)
        case finalPath(String)
        case merging
        case postProcessing
        case other
    }

    public static func parse(_ line: String) -> Line {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: ArgumentBuilder.progressPrefix), range.lowerBound == trimmed.startIndex {
            let fields = trimmed[range.upperBound...].split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            // 9 fields (format_id + fragment counters); the older 6- and 7-field forms are
            // still accepted.
            guard [6, 7, 9].contains(fields.count) else { return .other }
            let downloaded = int(fields[1])
            let total = int(fields[2]) ?? int(fields[3])
            let formatID = fields.count >= 7 ? try? FormatID(fields[6]) : nil
            let fragmentIndex = fields.count == 9 ? int(fields[7]) : nil
            let fragmentCount = fields.count == 9 ? int(fields[8]).flatMap { $0 > 0 ? $0 : nil } : nil
            return .progress(status: fields[0], downloaded: downloaded, total: total,
                             speed: double(fields[4]), eta: double(fields[5]), formatID: formatID,
                             fragmentIndex: fragmentIndex, fragmentCount: fragmentCount)
        }
        if let range = trimmed.range(of: ArgumentBuilder.filepathPrefix), range.lowerBound == trimmed.startIndex {
            let json = String(trimmed[range.upperBound...])
            // `%(filepath)j` → a JSON string literal.
            guard let data = json.data(using: .utf8),
                  let path = try? JSONDecoder().decode(String.self, from: data),
                  path.hasPrefix("/"), !path.contains("\0")
            else { return .other }
            return .finalPath(path)
        }
        if trimmed.hasPrefix("[Merger]") { return .merging }
        if trimmed.hasPrefix("[ExtractAudio]") || trimmed.hasPrefix("[VideoConvertor]") || trimmed.hasPrefix("[FixupM3u8]") {
            return .postProcessing
        }
        return .other
    }

    private static func int(_ s: String) -> Int64? {
        if let i = Int64(s), i >= 0 { return i }
        if let d = Double(s), d.isFinite, d >= 0, d < 9e18 { return Int64(d) }
        return nil
    }

    private static func double(_ s: String) -> Double? {
        guard let d = Double(s), d.isFinite, d >= 0 else { return nil }
        return d
    }
}
